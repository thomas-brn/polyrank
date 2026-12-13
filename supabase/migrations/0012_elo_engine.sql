-- =====================================================================
-- PolyRank — moteur d'élo + validation automatique des matchs
--
-- 1. Validation auto : un match est VALIDE dès sa création (l'élo s'applique
--    immédiatement). La validation manuelle par l'adversaire disparaît ;
--    restent la contestation et l'appel (statuts CONTESTE / EN_APPEL).
-- 2. Tables de notes : player_ratings (périmètres GLOBAL, 1V1) et duo_ratings (2v2).
-- 3. recompute_ratings() : rejeu chronologique complet (Elo standard, départ 1000, K=40).
--
-- Réf : docs/ELO.md, docs/DECISIONS.md
-- =====================================================================

-- ---------------------------------------------------------------------
-- 1. Nouveau cycle de vie : validation automatique
-- ---------------------------------------------------------------------
-- Migre les anciens statuts vers le nouveau modèle (présomption de validité).
update public.matches
   set status = 'VALIDE'
 where status in ('SOUMIS', 'MODIFIE', 'REVALIDE');

alter table public.matches drop constraint if exists matches_status_check;
alter table public.matches
  alter column status set default 'VALIDE';
alter table public.matches
  add constraint matches_status_check check (status in ('VALIDE', 'CONTESTE', 'EN_APPEL'));

-- La validation manuelle par l'adversaire n'existe plus.
drop function if exists public.validate_match(uuid);

-- ---------------------------------------------------------------------
-- 2. Tables de notes (élo)
-- ---------------------------------------------------------------------
-- Élo par joueur et par jeu, pour un périmètre (GLOBAL = tous les matchs, 1V1 = matchs 1 contre 1).
-- Le "meilleur 2v2" d'un joueur se dérive de duo_ratings (max sur ses duos).
create table public.player_ratings (
  game_id    uuid not null references public.games (id) on delete cascade,
  profile_id uuid not null references public.profiles (id) on delete cascade,
  scope      text not null check (scope in ('GLOBAL', '1V1')),
  rating     numeric(8,2) not null default 1000,
  played     int  not null default 0,
  won        int  not null default 0,
  lost       int  not null default 0,
  updated_at timestamptz not null default now(),
  primary key (game_id, profile_id, scope)
);
create index on public.player_ratings (game_id, scope, rating desc);

-- Élo par duo (paire de joueurs) et par jeu, sur les matchs stricts 2v2.
-- La paire est stockée triée (profile_lo < profile_hi) pour garantir l'unicité.
create table public.duo_ratings (
  game_id    uuid not null references public.games (id) on delete cascade,
  profile_lo uuid not null references public.profiles (id) on delete cascade,
  profile_hi uuid not null references public.profiles (id) on delete cascade,
  rating     numeric(8,2) not null default 1000,
  played     int  not null default 0,
  won        int  not null default 0,
  lost       int  not null default 0,
  updated_at timestamptz not null default now(),
  primary key (game_id, profile_lo, profile_hi),
  constraint duo_order check (profile_lo < profile_hi)
);
create index on public.duo_ratings (game_id, rating desc);

-- RLS : lecture publique (classements), aucune écriture utilisateur.
-- Seule la fonction recompute_ratings() (security definer) écrit dans ces tables.
alter table public.player_ratings enable row level security;
alter table public.duo_ratings    enable row level security;
create policy "player_ratings_select_all" on public.player_ratings for select using (true);
create policy "duo_ratings_select_all"    on public.duo_ratings    for select using (true);

-- ---------------------------------------------------------------------
-- 3. Moteur Elo : rejeu chronologique complet
-- ---------------------------------------------------------------------
-- Recalcule TOUTES les notes depuis l'historique des matchs. Idempotent.
-- Appelé par l'app après chaque création / modification / suppression de match.
-- Stratégie v1 : rejeu complet (déterministe, simple, correct). Optimisable en
-- incrémental plus tard si le volume l'exige.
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
  -- Sérialise les recalculs concurrents (deux matchs saisis en même temps).
  perform pg_advisory_xact_lock(hashtext('recompute_ratings'));

  -- Accumulateurs en mémoire pour le rejeu.
  drop table if exists _pr;
  drop table if exists _dr;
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

  -- Rejoue tous les matchs dans l'ordre chronologique.
  -- Tous les matchs existants comptent (présomption de validité) : un match
  -- invalidé est corrigé ou supprimé, jamais conservé "rejeté".
  for m in
    select id, game_id, winner_side
      from public.matches
     order by played_at asc, created_at asc, id asc
  loop
    -- Pas d'égalité dans le modèle Elo : on ignore les nuls.
    if m.winner_side not in ('A', 'B') then
      continue;
    end if;
    a_won := (m.winner_side = 'A');

    -- Joueurs tagués (avec compte) de chaque côté ; les invités ne sont pas notés.
    select array_agg(profile_id) into a_ids
      from public.match_participants
     where match_id = m.id and side = 'A' and profile_id is not null;
    select array_agg(profile_id) into b_ids
      from public.match_participants
     where match_id = m.id and side = 'B' and profile_id is not null;

    na := coalesce(array_length(a_ids, 1), 0);
    nb := coalesce(array_length(b_ids, 1), 0);

    -- Au moins un joueur identifié de chaque côté, sinon non classable.
    if na = 0 or nb = 0 then
      continue;
    end if;

    -- ===================== Périmètre GLOBAL (tous les matchs) =====================
    -- Force d'une équipe = moyenne des élos de ses joueurs tagués.
    select coalesce(avg(coalesce(p.rating, R0)), R0) into ra
      from unnest(a_ids) t(pid)
      left join _pr p on p.game_id = m.game_id and p.profile_id = t.pid and p.scope = 'GLOBAL';
    select coalesce(avg(coalesce(p.rating, R0)), R0) into rb
      from unnest(b_ids) t(pid)
      left join _pr p on p.game_id = m.game_id and p.profile_id = t.pid and p.scope = 'GLOBAL';

    ea := 1 / (1 + power(10, (rb - ra) / 400));
    d  := case when a_won then K * (1 - ea) else K * ea end;  -- gain du vainqueur
    da := case when a_won then d else -d end;
    db := -da;

    insert into _pr (game_id, profile_id, scope, rating, played, won, lost)
    select m.game_id, t.pid, 'GLOBAL',
           R0 + da, 1, case when a_won then 1 else 0 end, case when a_won then 0 else 1 end
      from unnest(a_ids) t(pid)
    on conflict (game_id, profile_id, scope) do update
      set rating = _pr.rating + da,
          played = _pr.played + 1,
          won    = _pr.won + case when a_won then 1 else 0 end,
          lost   = _pr.lost + case when a_won then 0 else 1 end;

    insert into _pr (game_id, profile_id, scope, rating, played, won, lost)
    select m.game_id, t.pid, 'GLOBAL',
           R0 + db, 1, case when a_won then 0 else 1 end, case when a_won then 1 else 0 end
      from unnest(b_ids) t(pid)
    on conflict (game_id, profile_id, scope) do update
      set rating = _pr.rating + db,
          played = _pr.played + 1,
          won    = _pr.won + case when a_won then 0 else 1 end,
          lost   = _pr.lost + case when a_won then 1 else 0 end;

    -- ===================== Périmètre 1V1 (un contre un) =====================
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
    end if;

    -- ===================== Périmètre 2V2 (duo, paire = entité) =====================
    if na = 2 and nb = 2 then
      a_lo := least(a_ids[1], a_ids[2]); a_hi := greatest(a_ids[1], a_ids[2]);
      b_lo := least(b_ids[1], b_ids[2]); b_hi := greatest(b_ids[1], b_ids[2]);

      -- Le duo est noté comme un joueur : son propre élo affronte celui du duo adverse.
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

  -- Réécrit les tables de notes à partir des accumulateurs.
  truncate public.player_ratings;
  truncate public.duo_ratings;

  insert into public.player_ratings (game_id, profile_id, scope, rating, played, won, lost, updated_at)
    select game_id, profile_id, scope, round(rating, 2), played, won, lost, now() from _pr;
  insert into public.duo_ratings (game_id, profile_lo, profile_hi, rating, played, won, lost, updated_at)
    select game_id, lo, hi, round(rating, 2), played, won, lost, now() from _dr;
end;
$$;

-- L'app déclenche le recalcul (security definer => écrit dans les tables de notes).
grant execute on function public.recompute_ratings() to authenticated;

-- Initialise les notes à partir des matchs existants.
select public.recompute_ratings();
