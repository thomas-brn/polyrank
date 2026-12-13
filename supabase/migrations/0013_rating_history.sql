-- =====================================================================
-- PolyRank — historique d'élo (courbe d'évolution dans les profils)
--
-- Ajoute rating_history : la note d'un joueur après chaque match, par
-- périmètre (GLOBAL, 1V1), pour tracer sa courbe d'élo dans le temps.
-- recompute_ratings() est étendue pour (re)remplir cet historique au rejeu.
--
-- Réf : docs/ELO.md (section 7)
-- =====================================================================

create table public.rating_history (
  id         bigint generated always as identity primary key,
  game_id    uuid not null references public.games (id) on delete cascade,
  profile_id uuid not null references public.profiles (id) on delete cascade,
  scope      text not null check (scope in ('GLOBAL', '1V1')),
  match_id   uuid references public.matches (id) on delete set null,
  rating     numeric(8,2) not null,
  played_at  timestamptz not null,
  created_at timestamptz not null default now()
);
create index on public.rating_history (game_id, profile_id, scope, played_at);

-- Lecture publique (courbe affichée sur les profils), aucune écriture utilisateur.
alter table public.rating_history enable row level security;
create policy "rating_history_select_all" on public.rating_history for select using (true);

-- ---------------------------------------------------------------------
-- Moteur Elo (idem 0012) + capture de l'historique à chaque match.
-- ---------------------------------------------------------------------
create or replace function public.recompute_ratings()
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  K  constant numeric := 40;    -- facteur K (cf. docs/ELO.md)
  R0 constant numeric := 1000;  -- élo de départ
  m       record;
  a_ids   uuid[];
  b_ids   uuid[];
  na      int;
  nb      int;
  ra      numeric;
  rb      numeric;
  ea      numeric;
  d       numeric;     -- gain du vainqueur (>= 0), pris du côté gagnant
  da      numeric;     -- delta signé pour le camp A
  db      numeric;     -- delta signé pour le camp B
  a_won   boolean;
  a_lo uuid; a_hi uuid;
  b_lo uuid; b_hi uuid;
begin
  perform pg_advisory_xact_lock(hashtext('recompute_ratings'));

  drop table if exists _pr;
  drop table if exists _dr;
  drop table if exists _hist;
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
    game_id uuid, profile_id uuid, scope text,
    match_id uuid, rating numeric, played_at timestamptz
  ) on commit drop;

  for m in
    select id, game_id, winner_side, played_at
      from public.matches
     order by played_at asc, created_at asc, id asc
  loop
    if m.winner_side not in ('A', 'B') then
      continue;
    end if;
    a_won := (m.winner_side = 'A');

    select array_agg(profile_id) into a_ids
      from public.match_participants
     where match_id = m.id and side = 'A' and profile_id is not null;
    select array_agg(profile_id) into b_ids
      from public.match_participants
     where match_id = m.id and side = 'B' and profile_id is not null;

    na := coalesce(array_length(a_ids, 1), 0);
    nb := coalesce(array_length(b_ids, 1), 0);
    if na = 0 or nb = 0 then
      continue;
    end if;

    -- ===================== Périmètre GLOBAL =====================
    select coalesce(avg(coalesce(p.rating, R0)), R0) into ra
      from unnest(a_ids) t(pid)
      left join _pr p on p.game_id = m.game_id and p.profile_id = t.pid and p.scope = 'GLOBAL';
    select coalesce(avg(coalesce(p.rating, R0)), R0) into rb
      from unnest(b_ids) t(pid)
      left join _pr p on p.game_id = m.game_id and p.profile_id = t.pid and p.scope = 'GLOBAL';

    ea := 1 / (1 + power(10, (rb - ra) / 400));
    d  := case when a_won then K * (1 - ea) else K * ea end;
    da := case when a_won then d else -d end;
    db := -da;

    insert into _pr (game_id, profile_id, scope, rating, played, won, lost)
    select m.game_id, t.pid, 'GLOBAL',
           R0 + da, 1, case when a_won then 1 else 0 end, case when a_won then 0 else 1 end
      from unnest(a_ids) t(pid)
    on conflict (game_id, profile_id, scope) do update
      set rating = _pr.rating + da, played = _pr.played + 1,
          won = _pr.won + case when a_won then 1 else 0 end,
          lost = _pr.lost + case when a_won then 0 else 1 end;

    insert into _pr (game_id, profile_id, scope, rating, played, won, lost)
    select m.game_id, t.pid, 'GLOBAL',
           R0 + db, 1, case when a_won then 0 else 1 end, case when a_won then 1 else 0 end
      from unnest(b_ids) t(pid)
    on conflict (game_id, profile_id, scope) do update
      set rating = _pr.rating + db, played = _pr.played + 1,
          won = _pr.won + case when a_won then 0 else 1 end,
          lost = _pr.lost + case when a_won then 1 else 0 end;

    -- Historique GLOBAL : note de chaque joueur après ce match.
    insert into _hist (game_id, profile_id, scope, match_id, rating, played_at)
    select m.game_id, t.pid, 'GLOBAL', m.id, pr.rating, m.played_at
      from unnest(a_ids || b_ids) t(pid)
      join _pr pr on pr.game_id = m.game_id and pr.profile_id = t.pid and pr.scope = 'GLOBAL';

    -- ===================== Périmètre 1V1 =====================
    if na = 1 and nb = 1 then
      ra := coalesce((select rating from _pr
                       where game_id = m.game_id and profile_id = a_ids[1] and scope = '1V1'), R0);
      rb := coalesce((select rating from _pr
                       where game_id = m.game_id and profile_id = b_ids[1] and scope = '1V1'), R0);
      ea := 1 / (1 + power(10, (rb - ra) / 400));
      d  := case when a_won then K * (1 - ea) else K * ea end;
      da := case when a_won then d else -d end;
      db := -da;

      insert into _pr (game_id, profile_id, scope, rating, played, won, lost)
      values (m.game_id, a_ids[1], '1V1', R0 + da, 1,
              case when a_won then 1 else 0 end, case when a_won then 0 else 1 end)
      on conflict (game_id, profile_id, scope) do update
        set rating = _pr.rating + da, played = _pr.played + 1,
            won = _pr.won + case when a_won then 1 else 0 end,
            lost = _pr.lost + case when a_won then 0 else 1 end;

      insert into _pr (game_id, profile_id, scope, rating, played, won, lost)
      values (m.game_id, b_ids[1], '1V1', R0 + db, 1,
              case when a_won then 0 else 1 end, case when a_won then 1 else 0 end)
      on conflict (game_id, profile_id, scope) do update
        set rating = _pr.rating + db, played = _pr.played + 1,
            won = _pr.won + case when a_won then 0 else 1 end,
            lost = _pr.lost + case when a_won then 1 else 0 end;

      insert into _hist (game_id, profile_id, scope, match_id, rating, played_at)
      select m.game_id, t.pid, '1V1', m.id, pr.rating, m.played_at
        from unnest(array[a_ids[1], b_ids[1]]) t(pid)
        join _pr pr on pr.game_id = m.game_id and pr.profile_id = t.pid and pr.scope = '1V1';
    end if;

    -- ===================== Périmètre 2V2 (duo) =====================
    if na = 2 and nb = 2 then
      a_lo := least(a_ids[1], a_ids[2]); a_hi := greatest(a_ids[1], a_ids[2]);
      b_lo := least(b_ids[1], b_ids[2]); b_hi := greatest(b_ids[1], b_ids[2]);

      ra := coalesce((select rating from _dr
                       where game_id = m.game_id and lo = a_lo and hi = a_hi), R0);
      rb := coalesce((select rating from _dr
                       where game_id = m.game_id and lo = b_lo and hi = b_hi), R0);
      ea := 1 / (1 + power(10, (rb - ra) / 400));
      d  := case when a_won then K * (1 - ea) else K * ea end;
      da := case when a_won then d else -d end;
      db := -da;

      insert into _dr (game_id, lo, hi, rating, played, won, lost)
      values (m.game_id, a_lo, a_hi, R0 + da, 1,
              case when a_won then 1 else 0 end, case when a_won then 0 else 1 end)
      on conflict (game_id, lo, hi) do update
        set rating = _dr.rating + da, played = _dr.played + 1,
            won = _dr.won + case when a_won then 1 else 0 end,
            lost = _dr.lost + case when a_won then 0 else 1 end;

      insert into _dr (game_id, lo, hi, rating, played, won, lost)
      values (m.game_id, b_lo, b_hi, R0 + db, 1,
              case when a_won then 0 else 1 end, case when a_won then 1 else 0 end)
      on conflict (game_id, lo, hi) do update
        set rating = _dr.rating + db, played = _dr.played + 1,
            won = _dr.won + case when a_won then 0 else 1 end,
            lost = _dr.lost + case when a_won then 1 else 0 end;
    end if;
  end loop;

  truncate public.player_ratings;
  truncate public.duo_ratings;
  truncate public.rating_history;

  insert into public.player_ratings (game_id, profile_id, scope, rating, played, won, lost, updated_at)
    select game_id, profile_id, scope, round(rating, 2), played, won, lost, now() from _pr;
  insert into public.duo_ratings (game_id, profile_lo, profile_hi, rating, played, won, lost, updated_at)
    select game_id, lo, hi, round(rating, 2), played, won, lost, now() from _dr;
  insert into public.rating_history (game_id, profile_id, scope, match_id, rating, played_at)
    select game_id, profile_id, scope, match_id, round(rating, 2), played_at from _hist;
end;
$$;

-- Remplit l'historique à partir des matchs existants.
select public.recompute_ratings();
