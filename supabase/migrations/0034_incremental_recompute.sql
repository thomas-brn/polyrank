-- =====================================================================
-- PolyRank : recalcul Elo incrémental
--
-- recompute_ratings() rejouait TOUS les matchs à chaque appel, puis vidait
-- (truncate) et réécrivait classements et historiques. Avec ~4 400 matchs,
-- l'appel dépassait le statement_timeout de 8 s du rôle `authenticated` :
-- la transaction était annulée, l'Elo et les deltas restaient figés.
--
-- Désormais :
--   1. Chaque changement qui touche l'Elo (match créé, modifié, supprimé,
--      passé en amical ou non, participant ajouté, retiré ou repointé) pose,
--      par trigger, un point de reprise par jeu dans `rating_dirty` :
--      la plus ancienne date de match concernée.
--   2. recompute_ratings() ne rejoue, pour chaque jeu marqué, que les matchs
--      joués à partir de ce point. L'état de chaque joueur et de chaque duo
--      juste avant le point de reprise est relu dans l'historique, qui stocke
--      désormais la note exacte (non arrondie) et les compteurs.
--   3. Les participants sont chargés avec les matchs en une seule requête
--      (plus deux requêtes par match).
--   4. Plus de TRUNCATE : seules les lignes d'historique à partir du point de
--      reprise sont supprimées, sans verrou exclusif sur les tables lues par
--      les pages profil, joueur et match.
--
-- Le résultat est identique au rejeu complet (même ordre, mêmes notes
-- exactes). recompute_ratings(true) force le rejeu complet (admin ou
-- éditeur SQL). Si le recalcul échoue, le point de reprise reste en place et
-- l'appel suivant rattrape le retard.
-- =====================================================================

-- ---------------------------------------------------------------------
-- 1. État complet dans les historiques
-- ---------------------------------------------------------------------
alter table public.rating_history
  add column if not exists rating_raw numeric,
  add column if not exists played     int,
  add column if not exists won        int,
  add column if not exists lost       int;

alter table public.duo_rating_history
  add column if not exists rating_raw numeric,
  add column if not exists played     int,
  add column if not exists won        int,
  add column if not exists lost       int;

-- ---------------------------------------------------------------------
-- 2. Points de reprise
-- ---------------------------------------------------------------------
create table if not exists public.rating_dirty (
  game_id    uuid primary key references public.games (id) on delete cascade,
  from_at    timestamptz not null,
  updated_at timestamptz not null default now()
);

-- Table interne : aucun accès client, seules les fonctions security definer
-- ci-dessous y écrivent.
alter table public.rating_dirty enable row level security;
revoke all on public.rating_dirty from public, anon, authenticated;

create or replace function public.mark_ratings_dirty(p_game_id uuid, p_from timestamptz)
returns void
language sql
security definer
set search_path = public
as $$
  insert into public.rating_dirty (game_id, from_at)
  values (p_game_id, p_from)
  on conflict (game_id) do update
    set from_at    = least(public.rating_dirty.from_at, excluded.from_at),
        updated_at = now();
$$;
revoke execute on function public.mark_ratings_dirty(uuid, timestamptz) from public, anon, authenticated;

-- Un match compte pour l'Elo s'il n'est pas amical. Seules ces colonnes
-- influencent le rejeu : un changement de statut (contestation, appel), de
-- score ou de lieu ne pose pas de point de reprise.
create or replace function public.matches_mark_ratings_dirty()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if tg_op = 'UPDATE'
     and (old.game_id, old.played_at, old.created_at, old.winner_side, old.is_friendly, old.format)
         is not distinct from
         (new.game_id, new.played_at, new.created_at, new.winner_side, new.is_friendly, new.format) then
    return null;
  end if;

  if tg_op <> 'INSERT' and not old.is_friendly then
    perform public.mark_ratings_dirty(old.game_id, old.played_at);
  end if;
  if tg_op <> 'DELETE' and not new.is_friendly then
    perform public.mark_ratings_dirty(new.game_id, new.played_at);
  end if;
  return null;
end;
$$;
revoke execute on function public.matches_mark_ratings_dirty() from public, anon, authenticated;

drop trigger if exists matches_mark_ratings_dirty on public.matches;
create trigger matches_mark_ratings_dirty
  after insert or update or delete on public.matches
  for each row execute function public.matches_mark_ratings_dirty();

-- Participants : le match parent donne le jeu et la date. Quand le match est
-- supprimé, ses participants partent en cascade et le match n'existe plus :
-- c'est alors le trigger de `matches` qui a posé le point de reprise.
create or replace function public.participants_mark_ratings_dirty()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_game_id  uuid;
  v_at       timestamptz;
  v_friendly boolean;
begin
  if tg_op = 'UPDATE'
     and (old.match_id, old.side, old.profile_id)
         is not distinct from
         (new.match_id, new.side, new.profile_id) then
    return null;
  end if;

  if tg_op <> 'INSERT' then
    select game_id, played_at, is_friendly into v_game_id, v_at, v_friendly
      from public.matches where id = old.match_id;
    if found and not v_friendly then
      perform public.mark_ratings_dirty(v_game_id, v_at);
    end if;
  end if;

  if tg_op <> 'DELETE' then
    select game_id, played_at, is_friendly into v_game_id, v_at, v_friendly
      from public.matches where id = new.match_id;
    if found and not v_friendly then
      perform public.mark_ratings_dirty(v_game_id, v_at);
    end if;
  end if;
  return null;
end;
$$;
revoke execute on function public.participants_mark_ratings_dirty() from public, anon, authenticated;

drop trigger if exists participants_mark_ratings_dirty on public.match_participants;
create trigger participants_mark_ratings_dirty
  after insert or update or delete on public.match_participants
  for each row execute function public.participants_mark_ratings_dirty();

-- ---------------------------------------------------------------------
-- 3. Moteur incrémental
-- ---------------------------------------------------------------------
-- La signature change (paramètre p_full) : on retire l'ancienne version sans
-- argument pour éviter deux surcharges. Les appels existants
-- `recompute_ratings()` (app, moteur de tournoi, réclamation de profil
-- legacy) résolvent vers la nouvelle grâce à la valeur par défaut.
drop function if exists public.recompute_ratings();

create or replace function public.recompute_ratings(p_full boolean default false)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  K  constant numeric := 40;
  R0 constant numeric := 1000;
  g       record;
  m       record;
  v_from  timestamptz;
  v_seq   bigint := 0;
  a_ids   uuid[];
  b_ids   uuid[];
  na      int;
  nb      int;
  ra      numeric;
  rb      numeric;
  ea      numeric;
  d       numeric;
  da      numeric;
  db      numeric;
  a_won   boolean;
  a_lo uuid; a_hi uuid;
  b_lo uuid; b_hi uuid;
begin
  -- Le rejeu complet coûte cher : réservé aux admins (ou à l'éditeur SQL,
  -- où auth.uid() est nul).
  if p_full and auth.uid() is not null and not public.is_admin() then
    raise exception 'Le recalcul complet est réservé aux admins.';
  end if;

  perform pg_advisory_xact_lock(hashtext('recompute_ratings'));

  if p_full then
    insert into public.rating_dirty (game_id, from_at)
    select id, '-infinity'::timestamptz from public.games
    on conflict (game_id) do update
      set from_at = '-infinity'::timestamptz, updated_at = now();
  end if;

  drop table if exists _pr;
  drop table if exists _dr;
  drop table if exists _hist;
  drop table if exists _duo_hist;
  create temp table _pr (
    game_id uuid, profile_id uuid, scope text,
    rating numeric, played int, won int, lost int,
    primary key (game_id, profile_id, scope)
  ) on commit drop;
  create temp table _dr (
    game_id uuid, lo uuid, hi uuid,
    rating numeric, played int, won int, lost int,
    primary key (game_id, lo, hi)
  ) on commit drop;
  create temp table _hist (
    seq bigint, game_id uuid, profile_id uuid, scope text, match_id uuid,
    rating numeric, played int, won int, lost int, played_at timestamptz
  ) on commit drop;
  create temp table _duo_hist (
    seq bigint, game_id uuid, lo uuid, hi uuid, match_id uuid,
    rating numeric, played int, won int, lost int, played_at timestamptz
  ) on commit drop;

  -- Un jeu à la fois : l'Elo d'un jeu ne dépend que de ses propres matchs.
  for g in delete from public.rating_dirty returning game_id, from_at loop
    v_from := g.from_at;

    truncate _pr, _dr, _hist, _duo_hist;

    -- Historique antérieur à cette migration (sans note exacte ni
    -- compteurs) : impossible d'en repartir, on rejoue tout le jeu.
    if v_from > '-infinity'::timestamptz and (
         exists (select 1 from public.rating_history
                  where game_id = g.game_id and played_at < v_from
                    and (rating_raw is null or played is null))
      or exists (select 1 from public.duo_rating_history
                  where game_id = g.game_id and played_at < v_from
                    and (rating_raw is null or played is null))
    ) then
      v_from := '-infinity'::timestamptz;
    end if;

    -- ============ État juste avant le point de reprise ============
    -- Dernière ligne d'historique de chaque joueur / duo avant v_from.
    -- L'ordre des id reproduit l'ordre du rejeu (voir les insert plus bas).
    insert into _pr (game_id, profile_id, scope, rating, played, won, lost)
    select distinct on (profile_id, scope)
           game_id, profile_id, scope, rating_raw, played, won, lost
      from public.rating_history
     where game_id = g.game_id and played_at < v_from
     order by profile_id, scope, id desc;

    insert into _dr (game_id, lo, hi, rating, played, won, lost)
    select distinct on (profile_lo, profile_hi)
           game_id, profile_lo, profile_hi, rating_raw, played, won, lost
      from public.duo_rating_history
     where game_id = g.game_id and played_at < v_from
     order by profile_lo, profile_hi, id desc;

    -- ============ Rejeu à partir du point de reprise ============
    -- Les matchs amicaux (is_friendly = true) sont exclus du calcul Elo.
    -- Participants agrégés dans la même requête (un seul passage).
    for m in
      select mt.id, mt.format, mt.winner_side, mt.played_at,
             array_agg(mp.profile_id) filter (where mp.side = 'A' and mp.profile_id is not null) as a_ids,
             array_agg(mp.profile_id) filter (where mp.side = 'B' and mp.profile_id is not null) as b_ids
        from public.matches mt
        left join public.match_participants mp on mp.match_id = mt.id
       where mt.game_id = g.game_id
         and not mt.is_friendly
         and mt.played_at >= v_from
         and mt.winner_side in ('A', 'B')
       group by mt.id
       order by mt.played_at asc, mt.created_at asc, mt.id asc
    loop
      a_ids := m.a_ids;
      b_ids := m.b_ids;
      na := coalesce(array_length(a_ids, 1), 0);
      nb := coalesce(array_length(b_ids, 1), 0);

      if na = 0 or nb = 0 then
        continue;
      end if;

      a_won := (m.winner_side = 'A');
      v_seq := v_seq + 1;

      -- ===================== Périmètre GLOBAL (tous les matchs) =====================
      select coalesce(avg(coalesce(p.rating, R0)), R0) into ra
        from unnest(a_ids) t(pid)
        left join _pr p on p.game_id = g.game_id and p.profile_id = t.pid and p.scope = 'GLOBAL';
      select coalesce(avg(coalesce(p.rating, R0)), R0) into rb
        from unnest(b_ids) t(pid)
        left join _pr p on p.game_id = g.game_id and p.profile_id = t.pid and p.scope = 'GLOBAL';

      ea := 1 / (1 + power(10, (rb - ra) / 400));
      d  := case when a_won then K * (1 - ea) else K * ea end;
      da := case when a_won then d else -d end;
      db := -da;

      insert into _pr (game_id, profile_id, scope, rating, played, won, lost)
      select g.game_id, t.pid, 'GLOBAL',
             R0 + da, 1, case when a_won then 1 else 0 end, case when a_won then 0 else 1 end
        from unnest(a_ids) t(pid)
      on conflict (game_id, profile_id, scope) do update
        set rating = _pr.rating + da, played = _pr.played + 1,
            won = _pr.won + case when a_won then 1 else 0 end,
            lost = _pr.lost + case when a_won then 0 else 1 end;

      insert into _pr (game_id, profile_id, scope, rating, played, won, lost)
      select g.game_id, t.pid, 'GLOBAL',
             R0 + db, 1, case when a_won then 0 else 1 end, case when a_won then 1 else 0 end
        from unnest(b_ids) t(pid)
      on conflict (game_id, profile_id, scope) do update
        set rating = _pr.rating + db, played = _pr.played + 1,
            won = _pr.won + case when a_won then 0 else 1 end,
            lost = _pr.lost + case when a_won then 1 else 0 end;

      insert into _hist (seq, game_id, profile_id, scope, match_id, rating, played, won, lost, played_at)
      select v_seq, g.game_id, t.pid, 'GLOBAL', m.id, pr.rating, pr.played, pr.won, pr.lost, m.played_at
        from unnest(a_ids || b_ids) t(pid)
        join _pr pr on pr.game_id = g.game_id and pr.profile_id = t.pid and pr.scope = 'GLOBAL';

      -- ===================== Périmètre 1V1 (un contre un) =====================
      if m.format = '1V1' and na = 1 and nb = 1 then
        ra := coalesce((select rating from _pr
                         where game_id = g.game_id and profile_id = a_ids[1] and scope = '1V1'), R0);
        rb := coalesce((select rating from _pr
                         where game_id = g.game_id and profile_id = b_ids[1] and scope = '1V1'), R0);
        ea := 1 / (1 + power(10, (rb - ra) / 400));
        d  := case when a_won then K * (1 - ea) else K * ea end;
        da := case when a_won then d else -d end;
        db := -da;

        insert into _pr (game_id, profile_id, scope, rating, played, won, lost)
        values (g.game_id, a_ids[1], '1V1', R0 + da, 1,
                case when a_won then 1 else 0 end, case when a_won then 0 else 1 end)
        on conflict (game_id, profile_id, scope) do update
          set rating = _pr.rating + da, played = _pr.played + 1,
              won = _pr.won + case when a_won then 1 else 0 end,
              lost = _pr.lost + case when a_won then 0 else 1 end;

        insert into _pr (game_id, profile_id, scope, rating, played, won, lost)
        values (g.game_id, b_ids[1], '1V1', R0 + db, 1,
                case when a_won then 0 else 1 end, case when a_won then 1 else 0 end)
        on conflict (game_id, profile_id, scope) do update
          set rating = _pr.rating + db, played = _pr.played + 1,
              won = _pr.won + case when a_won then 0 else 1 end,
              lost = _pr.lost + case when a_won then 1 else 0 end;

        insert into _hist (seq, game_id, profile_id, scope, match_id, rating, played, won, lost, played_at)
        select v_seq, g.game_id, t.pid, '1V1', m.id, pr.rating, pr.played, pr.won, pr.lost, m.played_at
          from unnest(array[a_ids[1], b_ids[1]]) t(pid)
          join _pr pr on pr.game_id = g.game_id and pr.profile_id = t.pid and pr.scope = '1V1';
      end if;

      -- ===================== Périmètre 2V2 (duo, paire = entité) =====================
      if m.format = '2V2' and na = 2 and nb = 2 then
        a_lo := least(a_ids[1], a_ids[2]); a_hi := greatest(a_ids[1], a_ids[2]);
        b_lo := least(b_ids[1], b_ids[2]); b_hi := greatest(b_ids[1], b_ids[2]);

        ra := coalesce((select rating from _dr
                         where game_id = g.game_id and lo = a_lo and hi = a_hi), R0);
        rb := coalesce((select rating from _dr
                         where game_id = g.game_id and lo = b_lo and hi = b_hi), R0);
        ea := 1 / (1 + power(10, (rb - ra) / 400));
        d  := case when a_won then K * (1 - ea) else K * ea end;
        da := case when a_won then d else -d end;
        db := -da;

        insert into _dr (game_id, lo, hi, rating, played, won, lost)
        values (g.game_id, a_lo, a_hi, R0 + da, 1,
                case when a_won then 1 else 0 end, case when a_won then 0 else 1 end)
        on conflict (game_id, lo, hi) do update
          set rating = _dr.rating + da, played = _dr.played + 1,
              won = _dr.won + case when a_won then 1 else 0 end,
              lost = _dr.lost + case when a_won then 0 else 1 end;

        insert into _dr (game_id, lo, hi, rating, played, won, lost)
        values (g.game_id, b_lo, b_hi, R0 + db, 1,
                case when a_won then 0 else 1 end, case when a_won then 1 else 0 end)
        on conflict (game_id, lo, hi) do update
          set rating = _dr.rating + db, played = _dr.played + 1,
              won = _dr.won + case when a_won then 0 else 1 end,
              lost = _dr.lost + case when a_won then 1 else 0 end;

        insert into _duo_hist (seq, game_id, lo, hi, match_id, rating, played, won, lost, played_at)
        select v_seq, g.game_id, dr.lo, dr.hi, m.id, dr.rating, dr.played, dr.won, dr.lost, m.played_at
          from _dr dr
         where dr.game_id = g.game_id
           and ((dr.lo = a_lo and dr.hi = a_hi) or (dr.lo = b_lo and dr.hi = b_hi));
      end if;
    end loop;

    -- ============ Écriture ============
    -- Historique : on remplace seulement la partie rejouée. Insertion dans
    -- l'ordre du rejeu, pour que l'ordre des id reste l'ordre chronologique
    -- (l'app calcule les deltas d'un match à partir de cet ordre).
    delete from public.rating_history
     where game_id = g.game_id and played_at >= v_from;
    delete from public.duo_rating_history
     where game_id = g.game_id and played_at >= v_from;

    insert into public.rating_history
      (game_id, profile_id, scope, match_id, rating, rating_raw, played, won, lost, played_at)
    select game_id, profile_id, scope, match_id, round(rating, 2), rating, played, won, lost, played_at
      from _hist
     order by seq, profile_id, scope;

    insert into public.duo_rating_history
      (game_id, profile_lo, profile_hi, match_id, rating, rating_raw, played, won, lost, played_at)
    select game_id, lo, hi, match_id, round(rating, 2), rating, played, won, lost, played_at
      from _duo_hist
     order by seq, lo, hi;

    -- Classements du jeu : état final (joueurs restaurés + rejoués).
    delete from public.player_ratings where game_id = g.game_id;
    delete from public.duo_ratings    where game_id = g.game_id;

    insert into public.player_ratings (game_id, profile_id, scope, rating, played, won, lost, updated_at)
    select game_id, profile_id, scope, round(rating, 2), played, won, lost, now() from _pr;
    insert into public.duo_ratings (game_id, profile_lo, profile_hi, rating, played, won, lost, updated_at)
    select game_id, lo, hi, round(rating, 2), played, won, lost, now() from _dr;
  end loop;
end;
$$;

revoke execute on function public.recompute_ratings(boolean) from public, anon;
grant execute on function public.recompute_ratings(boolean) to authenticated;

-- ---------------------------------------------------------------------
-- 4. Remplissage : rejeu complet (note exacte et compteurs dans
--    l'historique), puis rechargement du cache de schéma PostgREST.
-- ---------------------------------------------------------------------
select public.recompute_ratings(true);

notify pgrst, 'reload schema';
