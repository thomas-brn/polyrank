-- =====================================================================
-- PolyRank — tournoi « vivant » (retours de test)
--
--   1. Unicité des noms d'équipe et des invités dans un tournoi
--   2. Tables / setups : attribution automatique des rencontres, équitable
--      entre les poules, sans qu'une équipe joue sur deux tables à la fois
--   3. Moteur de recalcul `tournament_refresh` : la structure est une
--      fonction déterministe de ses résultats (docs/TOURNOIS.md, section 9)
--   4. Correction d'un résultat, avec aperçu de l'impact (rien n'est écrit)
--   5. Composition d'équipe vivante : remplacement, départ, renfort
--   6. Abandon d'une équipe
--
-- Toutes les mutations d'un tournoi verrouillent d'abord la ligne du
-- tournoi : elles sont sérialisées, ce qui évite les interblocages entre
-- une saisie et une correction simultanées.
-- =====================================================================

-- =====================================================================
-- 1. Noms uniques
-- =====================================================================
create unique index tournament_entrants_label_uniq
  on public.tournament_entrants (tournament_id, lower(btrim(label)))
  where label is not null;

create unique index tournament_entrant_players_guest_uniq
  on public.tournament_entrant_players (tournament_id, lower(btrim(guest_name)))
  where guest_name is not null and left_at is null;

-- =====================================================================
-- 2. Tables / setups
-- =====================================================================
alter table public.tournament_ties
  add column table_number int check (table_number between 1 and 6),
  add column assigned_at  timestamptz;

alter table public.tournament_events drop constraint tournament_events_type_check;
alter table public.tournament_events add constraint tournament_events_type_check
  check (type in (
    'LANCEMENT', 'RESULTAT', 'CORRECTION', 'DETACHEMENT',
    'ABANDON_EQUIPE', 'ABANDON_JOUEUR', 'REMPLACEMENT',
    'CHANGEMENT_BO', 'FORFAIT', 'CLOTURE',
    'REOUVERTURE', 'CHANGEMENT_TABLES'));

-- Une rencontre « en attente de résultat » occupe sa table.
create or replace function public.tournament_tie_is_open(p_status text)
returns boolean
language sql
immutable
as $$
  select p_status in ('PRET', 'EN_COURS', 'A_REJOUER');
$$;

-- Remplit les tables libres avec les rencontres jouables, par priorité :
--   1. une série déjà entamée (BO3 à 1-0) qui aurait perdu sa table ;
--   2. l'arbre : tour le plus ancien d'abord ;
--   3. les poules : la poule la MOINS avancée d'abord (elles avancent de
--      front même quand il n'y a pas une table par poule) ;
--   4. les équipes qui ont le moins joué d'abord (repos) ;
--   5. l'ordre du calendrier.
-- Une équipe ne peut jamais occuper deux tables en même temps.
-- Une table attribuée ne bouge plus : les joueurs peuvent s'y fier.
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

-- Changer le nombre de tables en cours de route (un setup tombe en panne…).
create or replace function public.set_tournament_tables(p_tournament_id uuid, p_tables int)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  if not is_tournament_organizer(p_tournament_id) then
    raise exception 'Seul un organisateur peut changer le nombre de tables';
  end if;
  if p_tables not between 1 and 6 then
    raise exception 'Entre 1 et 6 tables';
  end if;

  perform 1 from tournaments where id = p_tournament_id for update;

  update tournaments
     set params = jsonb_set(params, '{tables}', to_jsonb(p_tables))
   where id = p_tournament_id;

  -- Les rencontres des tables supprimées retournent dans la file.
  update tournament_ties
     set table_number = null, assigned_at = null
   where tournament_id = p_tournament_id
     and table_number > p_tables
     and tournament_tie_is_open(status);

  insert into tournament_events (tournament_id, actor_id, type, payload)
  values (p_tournament_id, auth.uid(), 'CHANGEMENT_TABLES',
          jsonb_build_object('tables', p_tables));

  perform tournament_assign_tables(p_tournament_id);
end;
$$;

grant execute on function public.set_tournament_tables(uuid, int) to authenticated;

-- =====================================================================
-- 3. Moteur de recalcul
-- =====================================================================

-- Qualifiés d'un « poules + finales », dans l'ordre des têtes de série de
-- l'arbre : tous les premiers (dans l'ordre des poules), puis les deuxièmes.
-- Une équipe qui a abandonné AVANT p_as_of ne se qualifie pas ; si elle
-- abandonne après la construction de l'arbre, elle y reste et y perd par
-- forfait (on ne requalifie pas un autre en douce).
create or replace function public.tournament_qualified_seeds(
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
           s.entrant_id,
           row_number() over (partition by g.id order by s.rank) as qual_rank
      from tournament_groups g
      cross join lateral tournament_group_standings(g.id) s
      join tournament_entrants e on e.id = s.entrant_id
     where g.tournament_id = p_tournament_id
       and (e.status = 'ACTIF' or e.abandoned_at > p_as_of)
  )
  select coalesce(array_agg(entrant_id order by qual_rank, group_pos), array[]::uuid[])
    from ranked
   where qual_rank <= (
     select coalesce((params ->> 'qualifies_par_poule')::int, 2)
       from tournaments where id = p_tournament_id
   );
$$;

-- Occupants attendus du premier tour d'un arbre, pour une liste de têtes de
-- série donnée. Même placement que tournament_build_bracket.
create or replace function public.tournament_first_round_slots(p_seeds uuid[])
returns table (slot_position int, entrant_a uuid, entrant_b uuid)
language plpgsql
immutable
as $$
declare
  v_n     int := coalesce(array_length(p_seeds, 1), 0);
  v_size  int := 1;
  v_order int[];
  v_p     int;
begin
  while v_size < v_n loop v_size := v_size * 2; end loop;
  v_size := greatest(v_size, 2);
  v_order := tournament_bracket_order(v_size);
  for v_p in 1..(v_size / 2) loop
    slot_position := v_p;
    entrant_a := case when v_order[2 * v_p - 1] <= v_n then p_seeds[v_order[2 * v_p - 1]] end;
    entrant_b := case when v_order[2 * v_p] <= v_n then p_seeds[v_order[2 * v_p]] end;
    return next;
  end loop;
end;
$$;

-- Vide une case dont les occupants changent. Ses manches ne sont pas perdues :
-- par défaut elles sont DÉTACHÉES (restent dans l'historique et à l'Elo),
-- ou supprimées si l'organisateur l'a choisi.
create or replace function public.tournament_reset_tie(
  p_tie_id uuid,
  p_a uuid,
  p_b uuid,
  p_cancel boolean
)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_tie  tournament_ties%rowtype;
  v_legs int;
begin
  select * into v_tie from tournament_ties where id = p_tie_id;
  select count(*) into v_legs from matches where tie_id = p_tie_id;

  if v_legs > 0 then
    if p_cancel then
      delete from matches where tie_id = p_tie_id;
    else
      update matches set tie_id = null, leg = null where tie_id = p_tie_id;
    end if;

    insert into tournament_events (tournament_id, tie_id, actor_id, type, payload)
    values (v_tie.tournament_id, p_tie_id, auth.uid(), 'DETACHEMENT',
            jsonb_build_object('manches', v_legs, 'annulees', p_cancel));
  end if;

  update tournament_ties
     set entrant_a = p_a,
         entrant_b = p_b,
         winner_entrant_id = null,
         forfeit_entrant_id = null,
         forfeit_reason = null,
         table_number = null,
         assigned_at = null,
         status = case
                    when p_a is not null and p_b is not null then
                      case when v_legs > 0 then 'A_REJOUER' else 'PRET' end
                    else 'EN_ATTENTE'
                  end
   where id = p_tie_id;
end;
$$;

-- Statut et vainqueur d'une case, à occupants connus.
-- p_final_a / p_final_b : l'occupant de ce côté ne peut plus changer
-- (tirage du premier tour, ou rencontre d'origine déjà décidée).
create or replace function public.tournament_settle_tie(
  p_tie_id uuid,
  p_final_a boolean,
  p_final_b boolean
)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_tie    tournament_ties%rowtype;
  v_needed int;
  v_wa     int := 0;
  v_wb     int := 0;
  v_legs   int := 0;
  v_leg    record;
  v_winner uuid;
  v_ab_a   boolean;
  v_ab_b   boolean;
  v_status text;
  v_was_open boolean;
begin
  select * into v_tie from tournament_ties where id = p_tie_id;

  -- Forfait prononcé (exempté, forfait déclaré, abandon) : définitif tant
  -- que les occupants ne changent pas (sinon tournament_reset_tie l'a levé).
  if v_tie.status = 'FORFAIT' then
    return;
  end if;

  -- 1. Les manches jouées décident, dans l'ordre chronologique.
  v_needed := ceil(v_tie.best_of / 2.0);
  for v_leg in
    select winner_side from matches where tie_id = p_tie_id order by leg
  loop
    v_legs := v_legs + 1;
    continue when v_winner is not null;        -- manches sans enjeu
    if v_leg.winner_side = 'A' then v_wa := v_wa + 1; end if;
    if v_leg.winner_side = 'B' then v_wb := v_wb + 1; end if;
    if v_wa >= v_needed then v_winner := v_tie.entrant_a; end if;
    if v_wb >= v_needed then v_winner := v_tie.entrant_b; end if;
  end loop;

  if v_winner is not null then
    update tournament_ties
       set status = 'TERMINE', winner_entrant_id = v_winner
     where id = p_tie_id;
    return;
  end if;

  -- 2. Pas de vainqueur sur le terrain : abandon ou case vide définitive.
  select coalesce(bool_or(id = v_tie.entrant_a and status = 'ABANDON'), false),
         coalesce(bool_or(id = v_tie.entrant_b and status = 'ABANDON'), false)
    into v_ab_a, v_ab_b
    from tournament_entrants
   where id in (v_tie.entrant_a, v_tie.entrant_b);

  if v_tie.entrant_a is not null and v_tie.entrant_b is not null and (v_ab_a or v_ab_b) then
    update tournament_ties
       set status = 'FORFAIT',
           winner_entrant_id = case
             when v_ab_a and v_ab_b then null
             when v_ab_a then v_tie.entrant_b
             else v_tie.entrant_a end,
           forfeit_entrant_id = case when v_ab_a then v_tie.entrant_a else v_tie.entrant_b end,
           forfeit_reason = 'Abandon'
     where id = p_tie_id;
    return;
  end if;

  if (v_tie.entrant_a is null and p_final_a) or (v_tie.entrant_b is null and p_final_b) then
    if v_tie.entrant_a is not null or v_tie.entrant_b is not null then
      -- Un seul côté possible : qualifié d'office.
      update tournament_ties
         set status = 'FORFAIT',
             winner_entrant_id = coalesce(v_tie.entrant_a, v_tie.entrant_b),
             forfeit_reason = 'Qualifié d''office'
       where id = p_tie_id;
      return;
    elsif p_final_a and p_final_b then
      update tournament_ties
         set status = 'FORFAIT', winner_entrant_id = null, forfeit_reason = 'Aucune équipe'
       where id = p_tie_id;
      return;
    end if;
  end if;

  -- 3. Encore à jouer.
  v_status := case
                when v_legs > 0 then 'EN_COURS'
                when v_tie.entrant_a is not null and v_tie.entrant_b is not null then
                  case when v_tie.status = 'A_REJOUER' then 'A_REJOUER' else 'PRET' end
                else 'EN_ATTENTE'
              end;

  v_was_open := tournament_tie_is_open(v_tie.status);
  update tournament_ties
     set status = v_status,
         winner_entrant_id = null,
         -- Une case qui se rouvre repasse par la file des tables.
         table_number = case when v_was_open then table_number end,
         assigned_at  = case when v_was_open then assigned_at end
   where id = p_tie_id;
end;
$$;

-- Recalcule toute la structure depuis les résultats, puis clôt ou rouvre le
-- tournoi et remplit les tables. Idempotent : sans changement, ne fait rien.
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

  -- 1. Poules : chaque rencontre, depuis ses manches.
  for v_tie in
    select id from tournament_ties
     where tournament_id = p_tournament_id and phase = 'POULE'
  loop
    perform tournament_settle_tie(v_tie.id, true, true);
  end loop;

  -- 2. Poules + finales : phase finale construite, ou requalifiée.
  if v_t.type = 'POULES_FINALES' and not exists (
       select 1 from tournament_ties
        where tournament_id = p_tournament_id and phase = 'POULE'
          and status not in ('TERMINE', 'FORFAIT')
     ) then
    select min(created_at) into v_built_at
      from tournament_ties
     where tournament_id = p_tournament_id and phase = 'ARBRE';

    if v_built_at is null then
      perform tournament_build_finals(p_tournament_id);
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

  -- 3. Arbre, tour par tour : chaque case reçoit ce que ses rencontres
  -- d'origine lui envoient. Une case dont les occupants changent est vidée.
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
      select s.entrant_id into v_winner
        from tournament_groups g
        cross join lateral tournament_group_standings(g.id) s
       where g.tournament_id = p_tournament_id and s.rank = 1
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

-- Phase finale : les qualifiés excluent désormais les équipes ayant abandonné,
-- et c'est tournament_refresh qui l'appelle (puis remplit les tables).
create or replace function public.tournament_build_finals(p_tournament_id uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_t     tournaments%rowtype;
  v_seeds uuid[];
begin
  select * into v_t from tournaments where id = p_tournament_id;
  if v_t.type <> 'POULES_FINALES' then return; end if;

  if exists (select 1 from tournament_ties
              where tournament_id = p_tournament_id and phase = 'ARBRE') then
    return;
  end if;
  if exists (select 1 from tournament_ties
              where tournament_id = p_tournament_id and phase = 'POULE'
                and status not in ('TERMINE', 'FORFAIT')) then
    return;
  end if;

  v_seeds := tournament_qualified_seeds(p_tournament_id, now());
  if coalesce(array_length(v_seeds, 1), 0) < 2 then
    raise exception 'Pas assez de qualifiés pour construire la phase finale';
  end if;

  perform tournament_build_bracket(
    p_tournament_id, v_seeds,
    coalesce((v_t.params ->> 'petite_finale')::boolean, true),
    coalesce(v_t.params -> 'best_of_par_tour', '{}'::jsonb)
  );
end;
$$;

-- =====================================================================
-- Points d'entrée recréés : verrou du tournoi d'abord, puis le moteur.
-- =====================================================================

create or replace function public.start_tournament(
  p_tournament_id uuid,
  p_type text,
  p_params jsonb default '{}'::jsonb
)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_t          tournaments%rowtype;
  v_actor      uuid := auth.uid();
  v_n          int;
  v_entrants   uuid[];
  v_rencontres int;
  v_taille     int;
  v_qualifies  int;
  v_petite     boolean;
  v_bo         jsonb;
  v_tables     int;
  v_nb_groups  int;
  v_params     jsonb;
  v_total      int;
begin
  if v_actor is null then
    raise exception 'Non authentifié';
  end if;

  select * into v_t from tournaments where id = p_tournament_id for update;
  if not found then raise exception 'Tournoi introuvable'; end if;
  if not is_tournament_organizer(p_tournament_id) then
    raise exception 'Seul un organisateur peut lancer ce tournoi';
  end if;
  if v_t.status <> 'BROUILLON' then
    raise exception 'Ce tournoi est déjà lancé';
  end if;
  if p_type not in ('ELIM_SIMPLE', 'ROUND_ROBIN', 'POULES_FINALES') then
    raise exception 'Type de tournoi inconnu : %', p_type;
  end if;

  v_rencontres := coalesce((p_params ->> 'rencontres')::int, 1);
  v_taille     := coalesce((p_params ->> 'taille_poule')::int, 3);
  v_qualifies  := coalesce((p_params ->> 'qualifies_par_poule')::int, 2);
  v_petite     := coalesce((p_params ->> 'petite_finale')::boolean, true);
  v_bo         := coalesce(p_params -> 'best_of_par_tour', '{}'::jsonb);
  v_tables     := coalesce((p_params ->> 'tables')::int, 2);

  if v_rencontres not between 1 and 4 then
    raise exception 'Le nombre de rencontres par paire doit être entre 1 et 4';
  end if;
  if v_taille not between 3 and 4 then
    raise exception 'La taille de poule visée doit être 3 ou 4';
  end if;
  if v_qualifies not between 1 and 2 then
    raise exception 'Le nombre de qualifiés par poule doit être 1 ou 2';
  end if;
  if v_tables not between 1 and 6 then
    raise exception 'Entre 1 et 6 tables';
  end if;
  if exists (
    select 1 from jsonb_each_text(v_bo) as e(k, v) where v::int not in (1, 3, 5)
  ) then
    raise exception 'Un best_of doit valoir 1, 3 ou 5';
  end if;

  if exists (
    select 1 from tournament_entrants e
     where e.tournament_id = p_tournament_id
       and not exists (
         select 1 from tournament_entrant_players ep
          where ep.entrant_id = e.id and ep.left_at is null
       )
  ) then
    raise exception 'Une équipe inscrite n''a aucun joueur';
  end if;

  select count(*) into v_n from tournament_entrants where tournament_id = p_tournament_id;
  if v_n < 2 then
    raise exception 'Il faut au moins 2 équipes inscrites';
  end if;
  if p_type = 'POULES_FINALES' and v_n < 6 then
    raise exception 'Le format poules + finales demande au moins 6 équipes';
  end if;

  update tournament_entrants e
     set seed_rating = coalesce((
           select avg(coalesce(pr.rating, 1000))
             from tournament_entrant_players ep
             left join player_ratings pr
               on pr.profile_id = ep.profile_id
              and pr.game_id = v_t.game_id
              and pr.scope = 'GLOBAL'
            where ep.entrant_id = e.id and ep.left_at is null
         ), 1000)
   where e.tournament_id = p_tournament_id;

  if v_t.seeding = 'MANUEL' then
    if exists (
      select 1 from tournament_entrants
       where tournament_id = p_tournament_id and seed is null
    ) then
      raise exception 'Tête de série manquante : renseigne toutes les places ou change le mode de tirage';
    end if;
  else
    with ordered as (
      select id, row_number() over (
               order by case when v_t.seeding = 'ALEATOIRE' then random() end,
                        seed_rating desc,
                        created_at
             ) as rn
        from tournament_entrants
       where tournament_id = p_tournament_id
    )
    update tournament_entrants e
       set seed = o.rn
      from ordered o
     where e.id = o.id;
  end if;

  select array_agg(id order by seed) into v_entrants
    from tournament_entrants where tournament_id = p_tournament_id;

  if p_type = 'ROUND_ROBIN' then
    v_total := v_rencontres * v_n * (v_n - 1) / 2;
  elsif p_type = 'ELIM_SIMPLE' then
    v_total := v_n - 1;
  else
    v_nb_groups := greatest(2, v_n / v_taille);
    v_total := v_rencontres * v_nb_groups
             * ((v_n / v_nb_groups) * ((v_n / v_nb_groups) - 1) / 2)
             + v_nb_groups * v_qualifies;
  end if;
  if v_total > 100 then
    raise exception 'Ce format demande environ % matchs : c''est trop pour un tournoi', v_total;
  end if;

  v_params := jsonb_build_object(
    'rencontres', v_rencontres,
    'taille_poule', v_taille,
    'qualifies_par_poule', v_qualifies,
    'petite_finale', v_petite,
    'best_of_par_tour', v_bo,
    'tables', v_tables
  );

  update tournaments
     set type = p_type,
         params = v_params,
         status = 'EN_COURS',
         started_at = now()
   where id = p_tournament_id;

  if p_type = 'ELIM_SIMPLE' then
    perform tournament_build_bracket(p_tournament_id, v_entrants, v_petite, v_bo);
  elsif p_type = 'ROUND_ROBIN' then
    perform tournament_build_groups(p_tournament_id, v_entrants, 1, v_rencontres);
  else
    perform tournament_build_groups(
      p_tournament_id, v_entrants, greatest(2, v_n / v_taille), v_rencontres
    );
  end if;

  insert into tournament_events (tournament_id, actor_id, type, payload)
  values (p_tournament_id, v_actor, 'LANCEMENT',
          jsonb_build_object('type', p_type, 'params', v_params, 'equipes', v_n));

  perform tournament_refresh(p_tournament_id);
end;
$$;

create or replace function public.report_tie_result(
  p_tie_id uuid,
  p_winner_side text,
  p_score_a int default null,
  p_score_b int default null,
  p_stats jsonb default null
)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  v_tie       tournament_ties%rowtype;
  v_t         tournaments%rowtype;
  v_actor     uuid := auth.uid();
  v_has_score boolean;
  v_na        int;
  v_nb        int;
  v_leg       int;
  v_match_id  uuid;
begin
  if v_actor is null then
    raise exception 'Non authentifié';
  end if;

  select t.* into v_t
    from tournaments t
    join tournament_ties x on x.tournament_id = t.id
   where x.id = p_tie_id
     for update of t;
  if not found then raise exception 'Rencontre introuvable'; end if;

  select * into v_tie from tournament_ties where id = p_tie_id;

  if v_t.status <> 'EN_COURS' then
    raise exception 'Ce tournoi n''est pas en cours';
  end if;
  if not tournament_tie_is_open(v_tie.status) then
    raise exception 'Cette rencontre n''attend pas de résultat';
  end if;
  if v_tie.entrant_a is null or v_tie.entrant_b is null then
    raise exception 'Les deux équipes ne sont pas encore connues';
  end if;

  if not is_tournament_organizer(v_t.id)
     and not (v_t.score_entry = 'JOUEURS' and is_tie_player(p_tie_id)) then
    raise exception 'Tu ne peux pas saisir le résultat de cette rencontre';
  end if;

  if p_winner_side not in ('A', 'B') then
    raise exception 'Un match de tournoi doit désigner un vainqueur';
  end if;

  select has_score into v_has_score from games where id = v_t.game_id;
  if v_has_score then
    if p_score_a is null or p_score_b is null or p_score_a < 0 or p_score_b < 0 then
      raise exception 'Score manquant ou négatif';
    end if;
    if p_score_a = p_score_b then
      raise exception 'Un match de tournoi ne peut pas se terminer sur une égalité';
    end if;
    if (p_score_a > p_score_b) <> (p_winner_side = 'A') then
      raise exception 'Le score ne correspond pas au vainqueur indiqué';
    end if;
  end if;

  select count(*) into v_na from tournament_entrant_lineup(v_tie.entrant_a);
  select count(*) into v_nb from tournament_entrant_lineup(v_tie.entrant_b);
  if v_na = 0 or v_nb = 0 then
    raise exception 'Une équipe n''a plus de joueur actif';
  end if;

  select coalesce(max(leg), 0) + 1 into v_leg from matches where tie_id = p_tie_id;

  insert into matches (
    game_id, created_by, format, played_at, location, status, winner_side,
    score_a, score_b, stats, is_friendly, tournament_id, tie_id, leg,
    side_a_label, side_b_label
  ) values (
    v_t.game_id, v_actor, v_na || 'V' || v_nb, now(), v_t.location, 'VALIDE',
    p_winner_side,
    case when v_has_score then p_score_a end,
    case when v_has_score then p_score_b end,
    p_stats, not v_t.is_rated, v_t.id, p_tie_id, v_leg,
    (select label from tournament_entrants where id = v_tie.entrant_a),
    (select label from tournament_entrants where id = v_tie.entrant_b)
  )
  returning id into v_match_id;

  insert into match_participants (match_id, side, profile_id, guest_name, is_creator)
  select v_match_id, 'A', l.profile_id, l.guest_name,
         l.profile_id is not null and l.profile_id = v_actor
    from tournament_entrant_lineup(v_tie.entrant_a) l;

  insert into match_participants (match_id, side, profile_id, guest_name, is_creator)
  select v_match_id, 'B', l.profile_id, l.guest_name,
         l.profile_id is not null and l.profile_id = v_actor
    from tournament_entrant_lineup(v_tie.entrant_b) l;

  insert into match_events (match_id, actor_id, type)
  values (v_match_id, v_actor, 'SOUMISSION');

  insert into tournament_events (tournament_id, tie_id, actor_id, type, payload)
  values (v_t.id, p_tie_id, v_actor, 'RESULTAT',
          jsonb_build_object('match_id', v_match_id, 'leg', v_leg,
                             'winner_side', p_winner_side,
                             'score_a', p_score_a, 'score_b', p_score_b));

  perform tournament_refresh(v_t.id);

  if v_t.is_rated then
    perform recompute_ratings();
  end if;

  return v_match_id;
end;
$$;

create or replace function public.forfeit_tie(
  p_tie_id uuid,
  p_entrant_id uuid,
  p_reason text default null
)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_tie   tournament_ties%rowtype;
  v_t     tournaments%rowtype;
  v_actor uuid := auth.uid();
begin
  if v_actor is null then raise exception 'Non authentifié'; end if;

  select t.* into v_t
    from tournaments t
    join tournament_ties x on x.tournament_id = t.id
   where x.id = p_tie_id
     for update of t;
  if not found then raise exception 'Rencontre introuvable'; end if;

  select * into v_tie from tournament_ties where id = p_tie_id;

  if not is_tournament_organizer(v_t.id) then
    raise exception 'Seul un organisateur peut déclarer un forfait';
  end if;
  if v_t.status <> 'EN_COURS' then
    raise exception 'Ce tournoi n''est pas en cours';
  end if;
  if not tournament_tie_is_open(v_tie.status) then
    raise exception 'Cette rencontre est déjà décidée';
  end if;
  if p_entrant_id not in (v_tie.entrant_a, v_tie.entrant_b) then
    raise exception 'Cette équipe ne joue pas cette rencontre';
  end if;

  update tournament_ties
     set status = 'FORFAIT',
         winner_entrant_id = case when p_entrant_id = entrant_a then entrant_b else entrant_a end,
         forfeit_entrant_id = p_entrant_id,
         forfeit_reason = p_reason
   where id = p_tie_id;

  insert into tournament_events (tournament_id, tie_id, actor_id, type, payload)
  values (v_t.id, p_tie_id, v_actor, 'FORFAIT',
          jsonb_build_object('forfait', p_entrant_id, 'raison', p_reason));

  perform tournament_refresh(v_t.id);
end;
$$;

-- =====================================================================
-- 4. Correction d'un résultat
-- =====================================================================

-- Photographie de la structure, pour comparer avant / après.
create or replace function public.tournament_snapshot(p_tournament_id uuid)
returns jsonb
language sql
stable
security definer
set search_path = public
as $$
  select jsonb_build_object(
    'status', t.status,
    'winner', t.winner_entrant_id,
    'ties', coalesce((
      select jsonb_object_agg(x.id, jsonb_build_object(
               'label', x.label,
               'a', x.entrant_a,
               'b', x.entrant_b,
               'winner', x.winner_entrant_id,
               'status', x.status,
               'legs', (select count(*) from matches m where m.tie_id = x.id)))
        from tournament_ties x where x.tournament_id = t.id
    ), '{}'::jsonb)
  )
  from tournaments t where t.id = p_tournament_id;
$$;

-- Contrôles communs, puis écriture de la manche corrigée.
create or replace function public.tournament_apply_correction(
  p_match_id uuid,
  p_winner_side text,
  p_score_a int,
  p_score_b int,
  p_stats jsonb
)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  v_m         matches%rowtype;
  v_t         tournaments%rowtype;
  v_has_score boolean;
begin
  select * into v_m from matches where id = p_match_id;
  if not found or v_m.tie_id is null then
    raise exception 'Ce match n''appartient à aucune rencontre de tournoi';
  end if;

  select * into v_t from tournaments where id = v_m.tournament_id for update;

  if not is_tournament_organizer(v_t.id) then
    raise exception 'Seul un organisateur peut corriger un résultat';
  end if;
  if v_t.status not in ('EN_COURS', 'TERMINE') then
    raise exception 'Ce tournoi n''est pas modifiable';
  end if;
  if p_winner_side not in ('A', 'B') then
    raise exception 'Un match de tournoi doit désigner un vainqueur';
  end if;

  select has_score into v_has_score from games where id = v_t.game_id;
  if v_has_score then
    if p_score_a is null or p_score_b is null or p_score_a < 0 or p_score_b < 0 then
      raise exception 'Score manquant ou négatif';
    end if;
    if p_score_a = p_score_b then
      raise exception 'Un match de tournoi ne peut pas se terminer sur une égalité';
    end if;
    if (p_score_a > p_score_b) <> (p_winner_side = 'A') then
      raise exception 'Le score ne correspond pas au vainqueur indiqué';
    end if;
  end if;

  perform set_config('polyrank.engine', 'on', true);

  update matches
     set winner_side = p_winner_side,
         score_a = case when v_has_score then p_score_a end,
         score_b = case when v_has_score then p_score_b end,
         stats = coalesce(p_stats, stats)
   where id = p_match_id;

  insert into match_events (match_id, actor_id, type, note)
  values (p_match_id, auth.uid(), 'MODIFICATION', 'Correction par l''organisateur du tournoi');

  insert into tournament_events (tournament_id, tie_id, actor_id, type, payload)
  values (v_t.id, v_m.tie_id, auth.uid(), 'CORRECTION',
          jsonb_build_object(
            'match_id', p_match_id,
            'avant', jsonb_build_object('winner_side', v_m.winner_side,
                                        'score_a', v_m.score_a, 'score_b', v_m.score_b),
            'apres', jsonb_build_object('winner_side', p_winner_side,
                                        'score_a', p_score_a, 'score_b', p_score_b)));

  return v_t.id;
end;
$$;

-- Aperçu : applique la correction pour de vrai, compare, puis ANNULE tout.
-- Rien n'est écrit. Retourne les rencontres impactées.
create or replace function public.preview_match_correction(
  p_match_id uuid,
  p_winner_side text,
  p_score_a int default null,
  p_score_b int default null
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_tid    uuid;
  v_before jsonb;
  v_after  jsonb;
  v_tie    uuid;
  v_out    jsonb := '[]'::jsonb;
  v_b      jsonb;
  v_a      jsonb;
  v_corr   uuid;
begin
  select tournament_id, tie_id into v_tid, v_corr from matches where id = p_match_id;
  if v_tid is null then
    raise exception 'Ce match n''appartient à aucun tournoi';
  end if;

  v_before := tournament_snapshot(v_tid);

  begin
    perform tournament_apply_correction(p_match_id, p_winner_side, p_score_a, p_score_b, null);
    perform tournament_refresh(v_tid, false);
    v_after := tournament_snapshot(v_tid);
    raise exception 'polyrank_preview_rollback';
  exception when raise_exception then
    if sqlerrm <> 'polyrank_preview_rollback' then
      raise;
    end if;
  end;

  for v_tie in select jsonb_object_keys(v_before -> 'ties') loop
    v_b := v_before -> 'ties' -> v_tie::text;
    v_a := v_after  -> 'ties' -> v_tie::text;
    if v_b - 'label' is distinct from v_a - 'label' then
      v_out := v_out || jsonb_build_array(jsonb_build_object(
        'tie_id', v_tie,
        'label', v_b ->> 'label',
        'corrigee', v_tie = v_corr,
        'avant', v_b,
        'apres', v_a,
        'manches_detachees',
          greatest(0, (v_b ->> 'legs')::int - (v_a ->> 'legs')::int)
      ));
    end if;
  end loop;

  return jsonb_build_object(
    'rencontres', v_out,
    'tournoi', jsonb_build_object(
      'avant', jsonb_build_object('status', v_before ->> 'status', 'winner', v_before ->> 'winner'),
      'apres', jsonb_build_object('status', v_after ->> 'status', 'winner', v_after ->> 'winner')
    )
  );
end;
$$;

grant execute on function public.preview_match_correction(uuid, text, int, int) to authenticated;

create or replace function public.correct_match_result(
  p_match_id uuid,
  p_winner_side text,
  p_score_a int default null,
  p_score_b int default null,
  p_stats jsonb default null,
  p_cancel_invalid boolean default false
)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_tid uuid;
begin
  if auth.uid() is null then raise exception 'Non authentifié'; end if;

  v_tid := tournament_apply_correction(p_match_id, p_winner_side, p_score_a, p_score_b, p_stats);
  perform tournament_refresh(v_tid, p_cancel_invalid);

  -- Un match a changé (et d'autres ont pu être détachés ou annulés) :
  -- l'Elo se recalcule, que le tournoi soit classé ou non.
  perform recompute_ratings();
end;
$$;

grant execute on function public.correct_match_result(uuid, text, int, int, jsonb, boolean) to authenticated;

-- =====================================================================
-- 5. Composition d'équipe vivante
-- =====================================================================
create or replace function public.change_entrant_lineup(
  p_entrant_id uuid,
  p_out_player uuid default null,        -- tournament_entrant_players.id qui sort
  p_in_profile uuid default null,        -- joueur tagué qui entre
  p_in_guest text default null           -- ou invité qui entre
)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_e      tournament_entrants%rowtype;
  v_t      tournaments%rowtype;
  v_actor  uuid := auth.uid();
  v_active int;
  v_type   text;
begin
  if v_actor is null then raise exception 'Non authentifié'; end if;

  select t.* into v_t
    from tournaments t
    join tournament_entrants e on e.tournament_id = t.id
   where e.id = p_entrant_id
     for update of t;
  if not found then raise exception 'Équipe introuvable'; end if;

  select * into v_e from tournament_entrants where id = p_entrant_id;

  if not is_tournament_organizer(v_t.id) then
    raise exception 'Seul un organisateur peut modifier une équipe';
  end if;
  if v_t.status not in ('BROUILLON', 'EN_COURS') then
    raise exception 'Ce tournoi n''est plus modifiable';
  end if;
  if v_e.status = 'ABANDON' then
    raise exception 'Cette équipe a abandonné';
  end if;
  if p_out_player is null and p_in_profile is null and nullif(btrim(p_in_guest), '') is null then
    raise exception 'Rien à changer';
  end if;

  if p_out_player is not null then
    update tournament_entrant_players
       set left_at = now()
     where id = p_out_player and entrant_id = p_entrant_id and left_at is null;
    if not found then
      raise exception 'Ce joueur ne fait pas partie de l''équipe';
    end if;
  end if;

  if p_in_profile is not null or nullif(btrim(p_in_guest), '') is not null then
    insert into tournament_entrant_players (entrant_id, tournament_id, profile_id, guest_name)
    values (p_entrant_id, v_t.id, p_in_profile,
            case when p_in_profile is null then btrim(p_in_guest) end);
  end if;

  select count(*) into v_active
    from tournament_entrant_players where entrant_id = p_entrant_id and left_at is null;

  if v_active = 0 then
    raise exception 'Une équipe doit garder au moins un joueur : déclare plutôt l''abandon de l''équipe';
  end if;
  if v_active > v_t.team_size then
    raise exception 'Une équipe compte au plus % joueur(s) dans ce tournoi', v_t.team_size;
  end if;

  v_type := case
              when p_out_player is not null
               and p_in_profile is null and nullif(btrim(p_in_guest), '') is null
                then 'ABANDON_JOUEUR'
              else 'REMPLACEMENT'
            end;

  insert into tournament_events (tournament_id, actor_id, type, payload)
  values (v_t.id, v_actor, v_type,
          jsonb_build_object('equipe', p_entrant_id, 'sortant', p_out_player,
                             'entrant_profil', p_in_profile, 'entrant_invite', p_in_guest));
end;
$$;

grant execute on function public.change_entrant_lineup(uuid, uuid, uuid, text) to authenticated;

-- =====================================================================
-- 6. Abandon d'une équipe
-- Les rencontres déjà jouées restent acquises ; toutes celles à venir
-- deviennent des forfaits (tournament_settle_tie s'en charge).
-- =====================================================================
create or replace function public.abandon_entrant(p_entrant_id uuid, p_reason text default null)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_t     tournaments%rowtype;
  v_actor uuid := auth.uid();
begin
  if v_actor is null then raise exception 'Non authentifié'; end if;

  select t.* into v_t
    from tournaments t
    join tournament_entrants e on e.tournament_id = t.id
   where e.id = p_entrant_id
     for update of t;
  if not found then raise exception 'Équipe introuvable'; end if;

  if not is_tournament_organizer(v_t.id) then
    raise exception 'Seul un organisateur peut déclarer un abandon';
  end if;
  if v_t.status <> 'EN_COURS' then
    raise exception 'Ce tournoi n''est pas en cours';
  end if;

  update tournament_entrants
     set status = 'ABANDON', abandoned_at = now()
   where id = p_entrant_id and status = 'ACTIF';
  if not found then
    raise exception 'Cette équipe a déjà abandonné';
  end if;

  insert into tournament_events (tournament_id, actor_id, type, payload)
  values (v_t.id, v_actor, 'ABANDON_EQUIPE',
          jsonb_build_object('equipe', p_entrant_id, 'raison', p_reason));

  perform tournament_refresh(v_t.id);
end;
$$;

grant execute on function public.abandon_entrant(uuid, text) to authenticated;

-- =====================================================================
-- Reprise des tournois déjà en cours : on leur attribue leurs tables.
-- =====================================================================
select public.tournament_assign_tables(id)
  from public.tournaments
 where status = 'EN_COURS';
