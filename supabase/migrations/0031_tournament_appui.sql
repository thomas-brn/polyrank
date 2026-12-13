-- =====================================================================
-- PolyRank — matchs d'appui et barrage « tous jouent » (retours de test)
--
-- 1. MATCH D'APPUI. Quand une égalité parfaite sur tous les critères sportifs
--    (victoires, confrontation directe, différence de buts, buts marqués)
--    décide d'une qualification, les ex æquo rejouent au lieu d'être
--    départagés par l'Elo : un match à deux, une mini-poule à trois ou plus.
--    Cas couverts :
--      - dans une poule, à la frontière des qualifiés (et, avec barrage, des
--        barragistes) ;
--      - toutes contre toutes : pour le titre ;
--      - entre poules : pour les places en barrage.
--    Si le match d'appui finit lui-même à égalité parfaite (cercle à trois),
--    l'Elo au lancement tranche : pas d'appui d'appui.
--    Stockage : un groupe `kind = 'APPUI'` (une mini-poule), rattaché à sa
--    poule (`parent_group_id`, null entre poules), avec ses rencontres en
--    phase 'APPUI'. La phase finale attend que les appuis soient joués.
--
-- 2. BARRAGE, TOUS JOUENT. Plus aucun qualifié d'office : pour M places
--    manquantes, 2M barragistes jouent M barrages. On prend tous les
--    premiers non qualifiés de chaque poule (les 3e si 2 qualifiés), puis on
--    complète avec les meilleurs suivants (les 4e) ; s'il y a plus de 3e que
--    nécessaire, ce sont les 2M meilleurs. Les barrages opposent le meilleur
--    barragiste au moins bon, en évitant de rejouer un match de poule.
-- =====================================================================

-- =====================================================================
-- Schéma
-- =====================================================================
alter table public.tournament_groups
  add column kind text not null default 'POULE' check (kind in ('POULE', 'APPUI')),
  add column parent_group_id uuid references public.tournament_groups (id) on delete cascade,
  add column members uuid[],
  add column stake text;

-- La contrainte de colonne sur `phase` porte un nom généré : on la retrouve.
do $$
declare
  v_name text;
begin
  select conname into v_name
    from pg_constraint
   where conrelid = 'public.tournament_ties'::regclass
     and contype = 'c'
     and conname not in ('tournament_ties_group_matches_phase', 'tournament_ties_bo_only_in_bracket')
     and pg_get_constraintdef(oid) like '%phase%''POULE''%''ARBRE''%';
  execute format('alter table public.tournament_ties drop constraint %I', v_name);
end $$;

alter table public.tournament_ties
  add constraint tournament_ties_phase_check check (phase in ('POULE', 'ARBRE', 'APPUI'));

alter table public.tournament_ties drop constraint tournament_ties_group_matches_phase;
alter table public.tournament_ties
  add constraint tournament_ties_group_matches_phase
  check ((phase in ('POULE', 'APPUI')) = (group_id is not null));

-- =====================================================================
-- Classement d'une poule, matchs d'appui compris : les équipes départagées
-- par un appui joué échangent leurs places selon le résultat de l'appui.
-- Mêmes colonnes que tournament_group_standings.
-- =====================================================================
create or replace function public.tournament_group_ranking(p_group_id uuid)
returns table (
  entrant_id    uuid,
  rank          int,
  played        int,
  won           int,
  lost          int,
  goals_for     int,
  goals_against int,
  goal_diff     int,
  h2h_won       int,
  seed          int,
  status        text
)
language sql
stable
security definer
set search_path = public
as $$
  with base as (
    select * from tournament_group_standings(p_group_id)
  ),
  appui as (
    select a.entrant_id, g.id as gid, a.rank as arank
      from tournament_groups g
      cross join lateral tournament_group_standings(g.id) a
     where g.parent_group_id = p_group_id
       and g.kind = 'APPUI'
       and not exists (
         select 1 from tournament_ties t
          where t.group_id = g.id and t.status not in ('TERMINE', 'FORFAIT')
       )
  ),
  -- Places occupées par les ex æquo, redistribuées dans l'ordre de l'appui.
  slots as (
    select a.gid, b.rank,
           row_number() over (partition by a.gid order by b.rank) as k
      from appui a
      join base b on b.entrant_id = a.entrant_id
  ),
  moved as (
    select a.entrant_id, s.rank as new_rank
      from appui a
      join slots s on s.gid = a.gid and s.k = a.arank
  )
  select b.entrant_id, coalesce(m.new_rank, b.rank)::int, b.played, b.won, b.lost,
         b.goals_for, b.goals_against, b.goal_diff, b.h2h_won, b.seed, b.status
    from base b
    left join moved m on m.entrant_id = b.entrant_id;
$$;

-- Un appui (mêmes membres, même poule) existe-t-il et est-il entièrement joué ?
create or replace function public.tournament_appui_decided(
  p_tournament_id uuid,
  p_members uuid[],
  p_parent uuid
)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (
    select 1 from tournament_groups g
     where g.tournament_id = p_tournament_id
       and g.kind = 'APPUI'
       and g.members = p_members
       and g.parent_group_id is not distinct from p_parent
       and not exists (
         select 1 from tournament_ties t
          where t.group_id = g.id and t.status not in ('TERMINE', 'FORFAIT')
       )
  );
$$;

-- =====================================================================
-- Candidats au barrage : l'équipe classée p_rank de chaque poule (parmi les
-- éligibles), classées entre poules au ratio, appuis entre poules compris.
-- `keys` sert à détecter les égalités parfaites entre poules.
-- =====================================================================
create or replace function public.tournament_barrage_candidates(
  p_tournament_id uuid,
  p_as_of timestamptz,
  p_rank int
)
returns table (ord int, entrant_id uuid, group_id uuid, keys text)
language sql
stable
security definer
set search_path = public
as $$
  with cand as (
    select x.entrant_id, x.group_id,
           concat_ws('|',
             x.won::numeric / nullif(x.played, 0),
             (x.goals_for - x.goals_against)::numeric / nullif(x.played, 0),
             x.goals_for::numeric / nullif(x.played, 0)) as keys,
           row_number() over (
             order by x.won::numeric / nullif(x.played, 0) desc nulls last,
                      (x.goals_for - x.goals_against)::numeric / nullif(x.played, 0) desc nulls last,
                      x.goals_for::numeric / nullif(x.played, 0) desc nulls last,
                      e.seed_rating desc nulls last,
                      e.seed
           ) as base_ord
      from (
        select g.id as group_id, r.*,
               row_number() over (partition by g.id order by r.rank) as qual_rank
          from tournament_groups g
          cross join lateral tournament_group_ranking(g.id) r
          join tournament_entrants e2 on e2.id = r.entrant_id
         where g.tournament_id = p_tournament_id
           and g.kind = 'POULE'
           and (e2.status = 'ACTIF' or e2.abandoned_at > p_as_of)
      ) x
      join tournament_entrants e on e.id = x.entrant_id
     where x.qual_rank = p_rank
  ),
  appui as (
    select a.entrant_id, g.id as gid, a.rank as arank
      from tournament_groups g
      cross join lateral tournament_group_standings(g.id) a
     where g.tournament_id = p_tournament_id
       and g.kind = 'APPUI'
       and g.parent_group_id is null
       and not exists (
         select 1 from tournament_ties t
          where t.group_id = g.id and t.status not in ('TERMINE', 'FORFAIT')
       )
  ),
  slots as (
    select a.gid, c.base_ord,
           row_number() over (partition by a.gid order by c.base_ord) as k
      from appui a
      join cand c on c.entrant_id = a.entrant_id
  ),
  moved as (
    select a.entrant_id, s.base_ord as new_ord
      from appui a
      join slots s on s.gid = a.gid and s.k = a.arank
  )
  select coalesce(m.new_ord, c.base_ord)::int, c.entrant_id, c.group_id, c.keys
    from cand c
    left join moved m on m.entrant_id = c.entrant_id
   order by 1;
$$;

-- Paramètres du barrage « tous jouent » : places manquantes et faisabilité.
create or replace function public.tournament_barrage_shape(
  p_tournament_id uuid,
  p_as_of timestamptz,
  out missing int,
  out near int,          -- presque qualifiés disponibles (un par poule au plus)
  out next_rank int,     -- suivants disponibles (rang q + 2)
  out feasible boolean
)
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_t    tournaments%rowtype;
  v_q    int;
  v_d    int;
  v_size int := 1;
begin
  select * into v_t from tournaments where id = p_tournament_id;
  feasible := false;
  if v_t.type <> 'POULES_FINALES' or not coalesce((v_t.params ->> 'barrage')::boolean, false) then
    return;
  end if;

  v_q := coalesce((v_t.params ->> 'qualifies_par_poule')::int, 2);
  v_d := coalesce(array_length(tournament_direct_seeds(p_tournament_id, p_as_of), 1), 0);
  while v_size < v_d loop v_size := v_size * 2; end loop;
  missing := v_size - v_d;

  select count(*) into near from tournament_barrage_candidates(p_tournament_id, p_as_of, v_q + 1);
  select count(*) into next_rank from tournament_barrage_candidates(p_tournament_id, p_as_of, v_q + 2);

  feasible := missing > 0
          and near >= missing
          and (near >= 2 * missing or next_rank >= 2 * missing - near);
end;
$$;

-- =====================================================================
-- Qualifiés directs : classement avec appuis, poules seulement.
-- =====================================================================
create or replace function public.tournament_direct_seeds(
  p_tournament_id uuid,
  p_as_of timestamptz
)
returns uuid[]
language sql
stable
security definer
set search_path = public
as $$
  with ranked as (
    select g.position as group_pos,
           r.entrant_id,
           row_number() over (partition by g.id order by r.rank) as qual_rank
      from tournament_groups g
      cross join lateral tournament_group_ranking(g.id) r
      join tournament_entrants e on e.id = r.entrant_id
     where g.tournament_id = p_tournament_id
       and g.kind = 'POULE'
       and (e.status = 'ACTIF' or e.abandoned_at > p_as_of)
  )
  select coalesce(array_agg(entrant_id order by qual_rank, group_pos), array[]::uuid[])
    from ranked
   where qual_rank <= (
     select coalesce((params ->> 'qualifies_par_poule')::int, 2)
       from tournaments where id = p_tournament_id
   );
$$;

-- =====================================================================
-- Têtes de série de la phase finale : les directs, puis les 2M barragistes.
-- =====================================================================
create or replace function public.tournament_qualified_seeds(
  p_tournament_id uuid,
  p_as_of timestamptz
)
returns uuid[]
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_q      int;
  v_direct uuid[];
  v_shape  record;
  v_m      int;
  v_b      uuid[];
  v_bg     uuid[];
  v_i      int;
  v_j      int;
  v_k      int;
  v_tmp    uuid;
begin
  v_direct := tournament_direct_seeds(p_tournament_id, p_as_of);
  select * into v_shape from tournament_barrage_shape(p_tournament_id, p_as_of);
  if not coalesce(v_shape.feasible, false) then
    return v_direct;
  end if;

  select coalesce((params ->> 'qualifies_par_poule')::int, 2) into v_q
    from tournaments where id = p_tournament_id;
  v_m := v_shape.missing;

  if v_shape.near >= 2 * v_m then
    -- Assez de presque qualifiés : les 2M meilleurs.
    select array_agg(entrant_id order by ord), array_agg(group_id order by ord)
      into v_b, v_bg
      from tournament_barrage_candidates(p_tournament_id, p_as_of, v_q + 1)
     where ord <= 2 * v_m;
  else
    -- Tous les presque qualifiés, complétés par les meilleurs suivants.
    select array_agg(entrant_id order by lvl, ord), array_agg(group_id order by lvl, ord)
      into v_b, v_bg
      from (
        select 1 as lvl, ord, entrant_id, group_id
          from tournament_barrage_candidates(p_tournament_id, p_as_of, v_q + 1)
        union all
        select 2, ord, entrant_id, group_id
          from tournament_barrage_candidates(p_tournament_id, p_as_of, v_q + 2)
         where ord <= 2 * v_m - v_shape.near
      ) z;
  end if;

  -- Les barrages opposent le i-ème au (2M + 1 - i)-ème. On évite qu'ils
  -- rejouent un match de poule en échangeant les moins bien classés.
  for v_i in 1..v_m loop
    v_j := 2 * v_m + 1 - v_i;
    if v_bg[v_i] = v_bg[v_j] then
      for v_k in (v_m + 1)..(2 * v_m) loop
        if v_k <> v_j
           and v_bg[v_k] <> v_bg[v_i]
           and v_bg[v_j] <> v_bg[2 * v_m + 1 - v_k] then
          v_tmp := v_b[v_j];  v_b[v_j] := v_b[v_k];  v_b[v_k] := v_tmp;
          v_tmp := v_bg[v_j]; v_bg[v_j] := v_bg[v_k]; v_bg[v_k] := v_tmp;
          exit;
        end if;
      end loop;
    end if;
  end loop;

  return v_direct || v_b;
end;
$$;

-- =====================================================================
-- Appuis nécessaires, d'après les résultats des poules (toutes jouées).
-- Étape 1 : dans chaque poule, aux frontières qui comptent. Étape 2 (une
-- fois les appuis de poule joués) : entre poules, pour les places en barrage.
-- =====================================================================
create or replace function public.tournament_required_appuis(
  p_tournament_id uuid,
  p_as_of timestamptz
)
returns table (members uuid[], parent_group_id uuid, stake text)
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_t       tournaments%rowtype;
  v_q       int;
  v_shape   record;
  v_cuts    int[];
  v_g       record;
  v_k       int;
  v_a       record;
  v_b       record;
  v_members uuid[];
  v_seen    text[] := array[]::text[];
  v_pending boolean := false;
  v_rank    int;
  v_cut     int;
  v_keys    text;
  v_next    text;
begin
  select * into v_t from tournaments where id = p_tournament_id;
  if v_t.type not in ('ROUND_ROBIN', 'POULES_FINALES') then return; end if;
  if exists (
    select 1 from tournament_ties
     where tournament_id = p_tournament_id and phase = 'POULE'
       and status not in ('TERMINE', 'FORFAIT')
  ) then
    return;
  end if;

  v_q := case when v_t.type = 'ROUND_ROBIN' then 1
              else coalesce((v_t.params ->> 'qualifies_par_poule')::int, 2) end;
  select * into v_shape from tournament_barrage_shape(p_tournament_id, p_as_of);

  v_cuts := array[v_q];
  if coalesce(v_shape.feasible, false) then
    v_cuts := v_cuts || (v_q + 1);
    if v_shape.near < 2 * v_shape.missing then
      v_cuts := v_cuts || (v_q + 2);
    end if;
  end if;

  -- Étape 1 : égalités parfaites à cheval sur une frontière, dans une poule.
  for v_g in
    select id, name from tournament_groups
     where tournament_id = p_tournament_id and kind = 'POULE'
     order by position
  loop
    foreach v_k in array v_cuts loop
      select * into v_a from (
        select s.*, row_number() over (order by s.rank) as pos
          from tournament_group_standings(v_g.id) s
          join tournament_entrants e on e.id = s.entrant_id
         where e.status = 'ACTIF' or e.abandoned_at > p_as_of
      ) x where x.pos = v_k;
      select * into v_b from (
        select s.*, row_number() over (order by s.rank) as pos
          from tournament_group_standings(v_g.id) s
          join tournament_entrants e on e.id = s.entrant_id
         where e.status = 'ACTIF' or e.abandoned_at > p_as_of
      ) x where x.pos = v_k + 1;

      continue when v_a.entrant_id is null or v_b.entrant_id is null;
      continue when (v_a.won, v_a.h2h_won, v_a.goal_diff, v_a.goals_for)
                    is distinct from (v_b.won, v_b.h2h_won, v_b.goal_diff, v_b.goals_for);

      select array_agg(s.entrant_id order by s.entrant_id) into v_members
        from tournament_group_standings(v_g.id) s
        join tournament_entrants e on e.id = s.entrant_id
       where (e.status = 'ACTIF' or e.abandoned_at > p_as_of)
         and (s.won, s.h2h_won, s.goal_diff, s.goals_for)
             = (v_a.won, v_a.h2h_won, v_a.goal_diff, v_a.goals_for);

      continue when v_members::text = any(v_seen);
      v_seen := v_seen || v_members::text;

      members := v_members;
      parent_group_id := v_g.id;
      stake := case
                 when v_t.type = 'ROUND_ROBIN' then 'Titre'
                 when v_k = v_q then 'Qualification, ' || v_g.name
                 else 'Place en barrage, ' || v_g.name
               end;
      return next;

      if not tournament_appui_decided(p_tournament_id, v_members, v_g.id) then
        v_pending := true;
      end if;
    end loop;
  end loop;

  -- Étape 2 : entre poules, une fois connus les barragistes de chaque poule.
  if coalesce(v_shape.feasible, false) and not v_pending then
    if v_shape.near >= 2 * v_shape.missing then
      v_rank := v_q + 1;
      v_cut := 2 * v_shape.missing;
    else
      v_rank := v_q + 2;
      v_cut := 2 * v_shape.missing - v_shape.near;
    end if;

    select c.keys into v_keys
      from tournament_barrage_candidates(p_tournament_id, p_as_of, v_rank) c
     where c.ord = v_cut;
    select c.keys into v_next
      from tournament_barrage_candidates(p_tournament_id, p_as_of, v_rank) c
     where c.ord = v_cut + 1;

    if v_keys is not null and v_next is not null and v_keys = v_next then
      select array_agg(c.entrant_id order by c.entrant_id) into v_members
        from tournament_barrage_candidates(p_tournament_id, p_as_of, v_rank) c
       where c.keys = v_keys;
      members := v_members;
      parent_group_id := null;
      stake := 'Place en barrage';
      return next;
    end if;
  end if;
end;
$$;

-- =====================================================================
-- Crée les appuis manquants, supprime ceux qui n'ont plus lieu d'être
-- (après une correction). Les manches d'un appui supprimé sont détachées
-- (ou annulées si l'organisateur l'a choisi), comme dans l'arbre.
-- =====================================================================
create or replace function public.tournament_sync_appuis(
  p_tournament_id uuid,
  p_as_of timestamptz,
  p_cancel boolean
)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_g      record;
  v_req    record;
  v_gid    uuid;
  v_name   text;
  v_parent text;
  v_pos    int;
  v_legs   int;
  v_i      int;
  v_j      int;
begin
  for v_g in
    select * from tournament_groups
     where tournament_id = p_tournament_id and kind = 'APPUI'
  loop
    continue when exists (
      select 1 from tournament_required_appuis(p_tournament_id, p_as_of) r
       where r.members = v_g.members
         and r.parent_group_id is not distinct from v_g.parent_group_id
    );

    select count(*) into v_legs
      from matches where tie_id in (select id from tournament_ties where group_id = v_g.id);
    if v_legs > 0 then
      if p_cancel then
        delete from matches
         where tie_id in (select id from tournament_ties where group_id = v_g.id);
      else
        update matches set tie_id = null, leg = null
         where tie_id in (select id from tournament_ties where group_id = v_g.id);
      end if;
      insert into tournament_events (tournament_id, actor_id, type, payload)
      values (p_tournament_id, auth.uid(), 'DETACHEMENT',
              jsonb_build_object('appui', v_g.name, 'manches', v_legs, 'annulees', p_cancel));
    end if;

    delete from tournament_groups where id = v_g.id;
  end loop;

  for v_req in
    select distinct r.members, r.parent_group_id, r.stake
      from tournament_required_appuis(p_tournament_id, p_as_of) r
  loop
    continue when exists (
      select 1 from tournament_groups
       where tournament_id = p_tournament_id and kind = 'APPUI'
         and members = v_req.members
         and parent_group_id is not distinct from v_req.parent_group_id
    );

    select name into v_parent from tournament_groups where id = v_req.parent_group_id;
    v_name := case when array_length(v_req.members, 1) = 2
                   then 'Match d''appui' else 'Mini-poule d''appui' end
              || ' · ' || coalesce(v_parent, 'barrage');
    select greatest(100, coalesce(max(position), 0) + 1) into v_pos
      from tournament_groups where tournament_id = p_tournament_id;

    insert into tournament_groups (
      tournament_id, name, position, kind, parent_group_id, members, stake
    ) values (
      p_tournament_id, v_name, v_pos, 'APPUI', v_req.parent_group_id, v_req.members, v_req.stake
    )
    returning id into v_gid;

    v_pos := 0;
    for v_i in 1..(array_length(v_req.members, 1) - 1) loop
      for v_j in (v_i + 1)..array_length(v_req.members, 1) loop
        v_pos := v_pos + 1;
        insert into tournament_ties (
          tournament_id, phase, group_id, round, position, label,
          entrant_a, entrant_b, best_of, status
        ) values (
          p_tournament_id, 'APPUI', v_gid, 1, v_pos, v_name,
          v_req.members[v_i], v_req.members[v_j], 1, 'PRET'
        );
      end loop;
    end loop;
  end loop;
end;
$$;

-- =====================================================================
-- Moteur de recalcul : les appuis s'intercalent entre poules et arbre.
-- =====================================================================
create or replace function public.tournament_refresh(
  p_tournament_id uuid,
  p_cancel_invalid boolean default false
)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_t        tournaments%rowtype;
  v_tie      record;
  v_slot     record;
  v_max      int;
  v_r        int;
  v_exp_a    uuid;
  v_exp_b    uuid;
  v_fin_a    boolean;
  v_fin_b    boolean;
  v_built_at timestamptz;
  v_done     boolean;
  v_winner   uuid;
begin
  perform set_config('polyrank.engine', 'on', true);

  select * into v_t from tournaments where id = p_tournament_id for update;
  if v_t.status not in ('EN_COURS', 'TERMINE') then return; end if;

  -- 1. Poules et appuis : chaque rencontre, depuis ses manches.
  for v_tie in
    select id from tournament_ties
     where tournament_id = p_tournament_id and phase in ('POULE', 'APPUI')
  loop
    perform tournament_settle_tie(v_tie.id, true, true);
  end loop;

  -- 2. Poules finies : matchs d'appui si besoin, puis phase finale.
  if v_t.type in ('POULES_FINALES', 'ROUND_ROBIN') and not exists (
       select 1 from tournament_ties
        where tournament_id = p_tournament_id and phase = 'POULE'
          and status not in ('TERMINE', 'FORFAIT')
     ) then
    select min(created_at) into v_built_at
      from tournament_ties
     where tournament_id = p_tournament_id and phase = 'ARBRE';

    perform tournament_sync_appuis(p_tournament_id, coalesce(v_built_at, now()), p_cancel_invalid);

    if v_t.type = 'POULES_FINALES' then
      if v_built_at is null then
        -- La phase finale attend que tous les appuis soient joués.
        if not exists (
          select 1 from tournament_ties
           where tournament_id = p_tournament_id and phase = 'APPUI'
             and status not in ('TERMINE', 'FORFAIT')
        ) then
          perform tournament_build_finals(p_tournament_id);
        end if;
      else
        for v_slot in
          select * from tournament_first_round_slots(
            tournament_qualified_seeds(p_tournament_id, v_built_at)
          )
        loop
          select id, entrant_a, entrant_b into v_tie
            from tournament_ties
           where tournament_id = p_tournament_id and phase = 'ARBRE'
             and round = 1 and position = v_slot.slot_position;
          if v_tie.entrant_a is distinct from v_slot.entrant_a
             or v_tie.entrant_b is distinct from v_slot.entrant_b then
            perform tournament_reset_tie(v_tie.id, v_slot.entrant_a, v_slot.entrant_b,
                                         p_cancel_invalid);
          end if;
        end loop;
      end if;
    end if;
  end if;

  -- 3. Arbre, tour par tour.
  select max(round) into v_max
    from tournament_ties where tournament_id = p_tournament_id and phase = 'ARBRE';

  for v_r in 1..coalesce(v_max, 0) loop
    for v_tie in
      select * from tournament_ties
       where tournament_id = p_tournament_id and phase = 'ARBRE' and round = v_r
       order by position
    loop
      if v_r = 1 then
        v_exp_a := v_tie.entrant_a;  v_fin_a := true;
        v_exp_b := v_tie.entrant_b;  v_fin_b := true;
      else
        v_exp_a := null; v_fin_a := false;
        v_exp_b := null; v_fin_b := false;

        select f.status in ('TERMINE', 'FORFAIT'),
               case when f.status in ('TERMINE', 'FORFAIT') then
                 case when f.next_tie_id = v_tie.id then f.winner_entrant_id
                      when f.winner_entrant_id = f.entrant_a then f.entrant_b
                      when f.winner_entrant_id = f.entrant_b then f.entrant_a
                 end
               end
          into v_fin_a, v_exp_a
          from tournament_ties f
         where (f.next_tie_id = v_tie.id and f.next_slot = 'A')
            or (f.loser_tie_id = v_tie.id and f.loser_slot = 'A');

        select f.status in ('TERMINE', 'FORFAIT'),
               case when f.status in ('TERMINE', 'FORFAIT') then
                 case when f.next_tie_id = v_tie.id then f.winner_entrant_id
                      when f.winner_entrant_id = f.entrant_a then f.entrant_b
                      when f.winner_entrant_id = f.entrant_b then f.entrant_a
                 end
               end
          into v_fin_b, v_exp_b
          from tournament_ties f
         where (f.next_tie_id = v_tie.id and f.next_slot = 'B')
            or (f.loser_tie_id = v_tie.id and f.loser_slot = 'B');

        v_fin_a := coalesce(v_fin_a, false);
        v_fin_b := coalesce(v_fin_b, false);

        if v_exp_a is distinct from v_tie.entrant_a
           or v_exp_b is distinct from v_tie.entrant_b then
          perform tournament_reset_tie(v_tie.id, v_exp_a, v_exp_b, p_cancel_invalid);
        end if;
      end if;

      perform tournament_settle_tie(v_tie.id, v_fin_a, v_fin_b);
    end loop;
  end loop;

  -- 4. Clôture, ou réouverture si une correction a rouvert une rencontre.
  v_done := not exists (
    select 1 from tournament_ties
     where tournament_id = p_tournament_id and status not in ('TERMINE', 'FORFAIT')
  );
  if v_t.type = 'POULES_FINALES' and not exists (
       select 1 from tournament_ties
        where tournament_id = p_tournament_id and phase = 'ARBRE') then
    v_done := false;
  end if;

  if v_done then
    if v_t.type = 'ROUND_ROBIN' then
      select r.entrant_id into v_winner
        from tournament_groups g
        cross join lateral tournament_group_ranking(g.id) r
       where g.tournament_id = p_tournament_id and g.kind = 'POULE' and r.rank = 1
       limit 1;
    else
      select winner_entrant_id into v_winner
        from tournament_ties
       where tournament_id = p_tournament_id and phase = 'ARBRE'
         and round = v_max and position = 1;
    end if;

    if v_t.status = 'EN_COURS' or v_t.winner_entrant_id is distinct from v_winner then
      update tournaments
         set status = 'TERMINE',
             finished_at = coalesce(finished_at, now()),
             winner_entrant_id = v_winner
       where id = p_tournament_id;

      insert into tournament_events (tournament_id, actor_id, type, payload)
      values (p_tournament_id, auth.uid(), 'CLOTURE',
              jsonb_build_object('vainqueur', v_winner));
    end if;
  elsif v_t.status = 'TERMINE' then
    update tournaments
       set status = 'EN_COURS', finished_at = null, winner_entrant_id = null
     where id = p_tournament_id;

    insert into tournament_events (tournament_id, actor_id, type)
    values (p_tournament_id, auth.uid(), 'REOUVERTURE');
  end if;

  -- 5. Tables.
  perform tournament_assign_tables(p_tournament_id);
end;
$$;

-- Clôture manuelle : même vainqueur que le moteur (appuis compris).
create or replace function public.tournament_try_close(p_tournament_id uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  perform tournament_refresh(p_tournament_id);
end;
$$;

-- =====================================================================
-- Tables : les matchs d'appui passent en premier, ils bloquent la suite.
-- =====================================================================
create or replace function public.tournament_assign_tables(p_tournament_id uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_t      tournaments%rowtype;
  v_tables int;
  v_table  int;
  v_pick   uuid;
begin
  select * into v_t from tournaments where id = p_tournament_id;
  if v_t.status <> 'EN_COURS' then return; end if;

  v_tables := least(6, greatest(1, coalesce((v_t.params ->> 'tables')::int, 2)));

  for v_table in 1..v_tables loop
    continue when exists (
      select 1 from tournament_ties
       where tournament_id = p_tournament_id
         and table_number = v_table
         and tournament_tie_is_open(status)
    );

    select c.id into v_pick
      from tournament_ties c
     where c.tournament_id = p_tournament_id
       and tournament_tie_is_open(c.status)
       and c.table_number is null
       and c.entrant_a is not null and c.entrant_b is not null
       and not exists (
         select 1 from tournament_ties o
          where o.tournament_id = p_tournament_id
            and o.id <> c.id
            and o.table_number is not null
            and tournament_tie_is_open(o.status)
            and (o.entrant_a in (c.entrant_a, c.entrant_b)
                 or o.entrant_b in (c.entrant_a, c.entrant_b))
       )
     order by
       (c.status = 'EN_COURS') desc,
       (c.phase = 'APPUI') desc,
       (c.phase = 'ARBRE') desc,
       case when c.phase = 'ARBRE' then c.round end,
       (select count(*) filter (where g.table_number is not null
                                   or g.status in ('TERMINE', 'FORFAIT'))::numeric
               / nullif(count(*), 0)
          from tournament_ties g where g.group_id = c.group_id),
       (select count(*) from tournament_ties p
         where p.tournament_id = p_tournament_id
           and (p.table_number is not null or p.status in ('TERMINE', 'FORFAIT'))
           and (p.entrant_a in (c.entrant_a, c.entrant_b)
                or p.entrant_b in (c.entrant_a, c.entrant_b))),
       (select position from tournament_groups where id = c.group_id),
       c.round, c.position, c.id
     limit 1;

    if v_pick is not null then
      update tournament_ties
         set table_number = v_table, assigned_at = clock_timestamp()
       where id = v_pick;
    end if;
  end loop;
end;
$$;

grant execute on function public.tournament_group_ranking(uuid) to anon, authenticated;
