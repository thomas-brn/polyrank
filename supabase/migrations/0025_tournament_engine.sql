-- =====================================================================
-- PolyRank — moteur de tournoi (palier 1)
--
-- RPC publiques :
--   start_tournament(id, type, params)   fige le format, génère la structure
--   report_tie_result(tie, ...)          saisit une manche, propage si décidée
--   forfeit_tie(tie, entrant, reason)    forfait sur une rencontre
--   close_tournament(id)                 clôture manuelle
--   tournament_group_standings(group)    classement d'une poule (lecture)
--
-- Règles structurantes (docs/TOURNOIS.md) :
--   - une manche = une ligne `matches` ; l'Elo passe par recompute_ratings()
--   - is_friendly = not tournaments.is_rated, uniforme sur tout le tournoi
--   - vainqueur d'une rencontre = première équipe à ceil(best_of / 2) manches
--   - un forfait ne crée aucun match, donc aucun Elo
--   - pas de contestation sur un match de tournoi (l'organisateur arbitre)
-- =====================================================================

-- =====================================================================
-- Helpers de lecture
-- =====================================================================

-- Joueurs actuellement actifs d'une équipe (profils tagués et invités).
create or replace function public.tournament_entrant_lineup(p_entrant_id uuid)
returns table (profile_id uuid, guest_name text)
language sql
stable
as $$
  select ep.profile_id, ep.guest_name
    from public.tournament_entrant_players ep
   where ep.entrant_id = p_entrant_id
     and ep.left_at is null
   order by ep.joined_at, ep.created_at;
$$;

-- L'utilisateur courant joue-t-il (activement) dans cette rencontre ?
create or replace function public.is_tie_player(p_tie_id uuid)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (
    select 1
      from public.tournament_ties t
      join public.tournament_entrant_players ep
        on ep.entrant_id in (t.entrant_a, t.entrant_b)
     where t.id = p_tie_id
       and ep.left_at is null
       and ep.profile_id = auth.uid()
  );
$$;

-- Ordre de placement des têtes de série dans un arbre de taille p_size :
-- [1] -> [1,2] -> [1,4,2,3] -> [1,8,4,5,2,7,3,6] ...
-- Les paires du premier tour sont (ordre[1], ordre[2]), (ordre[3], ordre[4]), etc.
create or replace function public.tournament_bracket_order(p_size int)
returns int[]
language plpgsql
immutable
as $$
declare
  v_order int[] := array[1];
  v_next  int[];
  v_len   int;
  v_seed  int;
begin
  while coalesce(array_length(v_order, 1), 0) < p_size loop
    v_len  := array_length(v_order, 1);
    v_next := array[]::int[];
    foreach v_seed in array v_order loop
      v_next := v_next || v_seed || (2 * v_len + 1 - v_seed);
    end loop;
    v_order := v_next;
  end loop;
  return v_order;
end;
$$;

-- =====================================================================
-- Propagation : écrit le vainqueur (et le perdant, pour la petite finale)
-- dans les cases suivantes. Idempotent.
-- =====================================================================
create or replace function public.tournament_propagate_tie(p_tie_id uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_tie   tournament_ties%rowtype;
  v_loser uuid;
begin
  select * into v_tie from tournament_ties where id = p_tie_id;
  if not found or v_tie.winner_entrant_id is null then
    return;
  end if;

  if v_tie.next_tie_id is not null then
    if v_tie.next_slot = 'A' then
      update tournament_ties set entrant_a = v_tie.winner_entrant_id where id = v_tie.next_tie_id;
    else
      update tournament_ties set entrant_b = v_tie.winner_entrant_id where id = v_tie.next_tie_id;
    end if;
  end if;

  -- Perdant vers la petite finale (le forfait d'un exempté n'a pas de perdant).
  if v_tie.loser_tie_id is not null then
    v_loser := case
                 when v_tie.winner_entrant_id = v_tie.entrant_a then v_tie.entrant_b
                 else v_tie.entrant_a
               end;
    if v_loser is not null then
      if v_tie.loser_slot = 'A' then
        update tournament_ties set entrant_a = v_loser where id = v_tie.loser_tie_id;
      else
        update tournament_ties set entrant_b = v_loser where id = v_tie.loser_tie_id;
      end if;
    end if;
  end if;

  -- Une case dont les deux équipes sont connues devient jouable.
  update tournament_ties
     set status = 'PRET'
   where id in (v_tie.next_tie_id, v_tie.loser_tie_id)
     and entrant_a is not null
     and entrant_b is not null
     and status = 'EN_ATTENTE';
end;
$$;

-- Résout une rencontre par forfait (aucun match créé, donc aucun Elo).
create or replace function public.tournament_resolve_forfeit(
  p_tie_id uuid,
  p_winner uuid,
  p_forfeiter uuid,
  p_reason text
)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  update tournament_ties
     set status = 'FORFAIT',
         winner_entrant_id = p_winner,
         forfeit_entrant_id = p_forfeiter,
         forfeit_reason = p_reason
   where id = p_tie_id;

  perform tournament_propagate_tie(p_tie_id);
end;
$$;

-- =====================================================================
-- Génération de l'arbre
-- p_entrants : équipes ordonnées par tête de série (index = seed)
-- p_bo       : { "0": best_of de la finale, "1": des demies, ... }
-- =====================================================================
create or replace function public.tournament_build_bracket(
  p_tournament_id uuid,
  p_entrants uuid[],
  p_petite_finale boolean,
  p_bo jsonb
)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_n      int := coalesce(array_length(p_entrants, 1), 0);
  v_size   int := 1;
  v_rounds int := 0;
  v_order  int[];
  v_pf_id  uuid;
  v_r      int;
  v_p      int;
  v_count  int;
  v_label  text;
  v_bo     int;
  v_a      uuid;
  v_b      uuid;
  v_next   uuid;
  v_tie    record;
begin
  if v_n < 2 then
    raise exception 'Il faut au moins 2 équipes pour un arbre';
  end if;

  while v_size < v_n loop
    v_size := v_size * 2;
    v_rounds := v_rounds + 1;
  end loop;

  v_order := tournament_bracket_order(v_size);

  -- Identifiants pré-générés : les liens next_tie_id pointent vers le tour suivant.
  drop table if exists _bracket;
  create temp table _bracket (round int, position int, id uuid) on commit drop;
  for v_r in 1..v_rounds loop
    for v_p in 1..(v_size / (2 ^ v_r)::int) loop
      insert into _bracket values (v_r, v_p, gen_random_uuid());
    end loop;
  end loop;

  if p_petite_finale and v_rounds >= 2 then
    v_pf_id := gen_random_uuid();
  end if;

  -- Insertion des tours de la finale vers le premier tour (contrainte de FK).
  for v_r in reverse v_rounds..1 loop
    v_count := v_size / (2 ^ v_r)::int;
    v_bo := coalesce((p_bo ->> (v_rounds - v_r)::text)::int, 1);

    v_label := case v_rounds - v_r
                 when 0 then 'Finale'
                 when 1 then 'Demi-finale'
                 when 2 then 'Quart de finale'
                 when 3 then 'Huitième de finale'
                 else 'Tour ' || v_r
               end;

    for v_p in 1..v_count loop
      v_a := null;
      v_b := null;
      if v_r = 1 then
        v_a := case when v_order[2 * v_p - 1] <= v_n then p_entrants[v_order[2 * v_p - 1]] end;
        v_b := case when v_order[2 * v_p] <= v_n then p_entrants[v_order[2 * v_p]] end;
      end if;

      select id into v_next from _bracket
       where round = v_r + 1 and position = ceil(v_p / 2.0)::int;

      insert into tournament_ties (
        id, tournament_id, phase, round, position, label,
        entrant_a, entrant_b, best_of,
        next_tie_id, next_slot, loser_tie_id, loser_slot, status
      )
      select b.id, p_tournament_id, 'ARBRE', v_r, v_p,
             v_label || case when v_count > 1 then ' ' || v_p else '' end,
             v_a, v_b, v_bo,
             v_next,
             case when v_next is not null then
               case when v_p % 2 = 1 then 'A' else 'B' end
             end,
             case when v_pf_id is not null and v_r = v_rounds - 1 then v_pf_id end,
             case when v_pf_id is not null and v_r = v_rounds - 1 then
               case when v_p = 1 then 'A' else 'B' end
             end,
             case when v_a is not null and v_b is not null then 'PRET' else 'EN_ATTENTE' end
        from _bracket b
       where b.round = v_r and b.position = v_p;
    end loop;

    -- La petite finale vit au même tour que la finale, insérée avant les demies.
    if v_pf_id is not null and v_r = v_rounds then
      insert into tournament_ties (
        id, tournament_id, phase, round, position, label, best_of, status
      ) values (
        v_pf_id, p_tournament_id, 'ARBRE', v_rounds, 2, 'Petite finale',
        coalesce((p_bo ->> 'petite_finale')::int, 1), 'EN_ATTENTE'
      );
    end if;
  end loop;

  -- Exemptés du premier tour : une seule équipe présente, elle passe.
  for v_tie in
    select id, entrant_a, entrant_b from tournament_ties
     where tournament_id = p_tournament_id and phase = 'ARBRE' and round = 1
       and (entrant_a is null) <> (entrant_b is null)
  loop
    perform tournament_resolve_forfeit(
      v_tie.id, coalesce(v_tie.entrant_a, v_tie.entrant_b), null, 'Exempté (bye)'
    );
  end loop;
end;
$$;

-- =====================================================================
-- Génération des poules (serpentin sur les têtes de série)
-- =====================================================================
create or replace function public.tournament_build_groups(
  p_tournament_id uuid,
  p_entrants uuid[],
  p_nb_groups int,
  p_rencontres int
)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_n        int := coalesce(array_length(p_entrants, 1), 0);
  v_group_ids uuid[] := array[]::uuid[];
  v_members  uuid[][];
  v_g        int;
  v_k        int;
  v_row      int;
  v_idx      int;
  v_r        int;
  v_i        int;
  v_j        int;
  v_pos      int;
  v_members_of uuid[];
  v_id       uuid;
begin
  for v_g in 1..p_nb_groups loop
    insert into tournament_groups (tournament_id, name, position)
    values (p_tournament_id, 'Poule ' || chr(64 + v_g), v_g)
    returning id into v_id;
    v_group_ids := v_group_ids || v_id;
  end loop;

  for v_g in 1..p_nb_groups loop
    v_members_of := array[]::uuid[];

    -- Serpentin : 1->A, 2->B, 3->C, 4->C, 5->B, 6->A ... (groupes équilibrés)
    for v_k in 0..(v_n - 1) loop
      v_row := v_k / p_nb_groups;
      v_idx := v_k % p_nb_groups;
      if v_row % 2 = 1 then
        v_idx := p_nb_groups - 1 - v_idx;
      end if;
      if v_idx + 1 = v_g then
        v_members_of := v_members_of || p_entrants[v_k + 1];
      end if;
    end loop;

    if coalesce(array_length(v_members_of, 1), 0) < 2 then
      raise exception 'Poule % avec moins de 2 équipes : réduis le nombre de poules', v_g;
    end if;

    -- Chaque rencontre (journée) compte séparément au classement.
    for v_r in 1..p_rencontres loop
      v_pos := 0;
      for v_i in 1..(array_length(v_members_of, 1) - 1) loop
        for v_j in (v_i + 1)..array_length(v_members_of, 1) loop
          v_pos := v_pos + 1;
          insert into tournament_ties (
            tournament_id, phase, group_id, round, position, label,
            entrant_a, entrant_b, best_of, status
          ) values (
            p_tournament_id, 'POULE', v_group_ids[v_g], v_r, v_pos,
            'Poule ' || chr(64 + v_g) ||
              case when p_rencontres > 1 then ' · J' || v_r else '' end,
            v_members_of[v_i], v_members_of[v_j], 1, 'PRET'
          );
        end loop;
      end loop;
    end loop;
  end loop;
end;
$$;

-- =====================================================================
-- start_tournament : fige le format, calcule les têtes de série, génère tout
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

  -- Paramètres normalisés, avec leurs défauts.
  v_rencontres := coalesce((p_params ->> 'rencontres')::int, 1);
  v_taille     := coalesce((p_params ->> 'taille_poule')::int, 3);
  v_qualifies  := coalesce((p_params ->> 'qualifies_par_poule')::int, 2);
  v_petite     := coalesce((p_params ->> 'petite_finale')::boolean, true);
  v_bo         := coalesce(p_params -> 'best_of_par_tour', '{}'::jsonb);

  if v_rencontres not between 1 and 4 then
    raise exception 'Le nombre de rencontres par paire doit être entre 1 et 4';
  end if;
  if v_taille not between 3 and 4 then
    raise exception 'La taille de poule visée doit être 3 ou 4';
  end if;
  if v_qualifies not between 1 and 2 then
    raise exception 'Le nombre de qualifiés par poule doit être 1 ou 2';
  end if;
  if exists (
    select 1 from jsonb_each_text(v_bo) as e(k, v) where v::int not in (1, 3, 5)
  ) then
    raise exception 'Un best_of doit valoir 1, 3 ou 5';
  end if;

  -- Équipes : au moins un joueur actif chacune.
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

  -- Têtes de série. seed_rating : Elo global figé (sert aussi au départage).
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

  -- Garde-fou de volume : une soirée, pas un marathon.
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
    'tables', coalesce((p_params ->> 'tables')::int, 2)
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
end;
$$;

grant execute on function public.start_tournament(uuid, text, jsonb) to authenticated;

-- =====================================================================
-- Classement d'une poule
-- Départage : victoires, confrontation directe, différence de buts,
-- buts marqués, Elo au lancement, ordre du tirage. Jamais de pile ou face.
-- =====================================================================
create or replace function public.tournament_group_standings(p_group_id uuid)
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
as $$
  with members as (
    select distinct e.id, e.seed, e.seed_rating, e.status
      from tournament_ties t
      join tournament_entrants e on e.id in (t.entrant_a, t.entrant_b)
     where t.group_id = p_group_id
  ),
  -- Une ligne par (équipe, rencontre jouée), avec son adversaire et ses buts.
  results as (
    select t.id as tie_id,
           t.entrant_a as me, t.entrant_b as foe,
           t.winner_entrant_id = t.entrant_a as i_won,
           coalesce(sum(m.score_a), 0)::int as gf,
           coalesce(sum(m.score_b), 0)::int as ga
      from tournament_ties t
      left join matches m on m.tie_id = t.id
     where t.group_id = p_group_id
       and t.status in ('TERMINE', 'FORFAIT')
       and t.entrant_a is not null and t.entrant_b is not null
     group by t.id, t.entrant_a, t.entrant_b, t.winner_entrant_id
    union all
    select t.id, t.entrant_b, t.entrant_a,
           t.winner_entrant_id = t.entrant_b,
           coalesce(sum(m.score_b), 0)::int,
           coalesce(sum(m.score_a), 0)::int
      from tournament_ties t
      left join matches m on m.tie_id = t.id
     where t.group_id = p_group_id
       and t.status in ('TERMINE', 'FORFAIT')
       and t.entrant_a is not null and t.entrant_b is not null
     group by t.id, t.entrant_a, t.entrant_b, t.winner_entrant_id
  ),
  base as (
    select m.id,
           count(r.tie_id)::int as played,
           count(r.tie_id) filter (where r.i_won)::int as won,
           count(r.tie_id) filter (where not r.i_won)::int as lost,
           coalesce(sum(r.gf), 0)::int as gf,
           coalesce(sum(r.ga), 0)::int as ga
      from members m
      left join results r on r.me = m.id
     group by m.id
  ),
  -- Confrontation directe : victoires contre les équipes à égalité de victoires.
  h2h as (
    select b.id,
           count(r.tie_id) filter (where r.i_won)::int as h2h_won
      from base b
      left join results r on r.me = b.id
      left join base ob on ob.id = r.foe and ob.won = b.won
     where r.tie_id is null or ob.id is not null
     group by b.id
  )
  select m.id,
         row_number() over (
           order by b.won desc,
                    coalesce(h.h2h_won, 0) desc,
                    (b.gf - b.ga) desc,
                    b.gf desc,
                    m.seed_rating desc nulls last,
                    m.seed
         )::int,
         b.played, b.won, b.lost, b.gf, b.ga, (b.gf - b.ga)::int,
         coalesce(h.h2h_won, 0), m.seed, m.status
    from members m
    join base b on b.id = m.id
    left join h2h h on h.id = m.id;
$$;

-- =====================================================================
-- Phase finale d'un tournoi « poules + finales » : construite quand toutes
-- les poules sont terminées. Croisement : les premiers d'abord, puis les
-- deuxièmes (un premier et un deuxième d'une même poule ne peuvent pas se
-- croiser au premier tour).
-- =====================================================================
create or replace function public.tournament_build_finals(p_tournament_id uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_t         tournaments%rowtype;
  v_qualifies int;
  v_petite    boolean;
  v_bo        jsonb;
  v_seeds     uuid[];
  v_g         record;
  v_rank      int;
begin
  select * into v_t from tournaments where id = p_tournament_id;
  if v_t.type <> 'POULES_FINALES' then return; end if;

  -- Déjà construite, ou poules encore en cours ?
  if exists (select 1 from tournament_ties
              where tournament_id = p_tournament_id and phase = 'ARBRE') then
    return;
  end if;
  if exists (select 1 from tournament_ties
              where tournament_id = p_tournament_id and phase = 'POULE'
                and status not in ('TERMINE', 'FORFAIT')) then
    return;
  end if;

  v_qualifies := coalesce((v_t.params ->> 'qualifies_par_poule')::int, 2);
  v_petite    := coalesce((v_t.params ->> 'petite_finale')::boolean, true);
  v_bo        := coalesce(v_t.params -> 'best_of_par_tour', '{}'::jsonb);

  v_seeds := array[]::uuid[];
  for v_rank in 1..v_qualifies loop
    for v_g in
      select id from tournament_groups
       where tournament_id = p_tournament_id order by position
    loop
      v_seeds := v_seeds || (
        select s.entrant_id from tournament_group_standings(v_g.id) s
         where s.rank = v_rank and s.status = 'ACTIF'
      );
    end loop;
  end loop;

  v_seeds := array_remove(v_seeds, null);
  if coalesce(array_length(v_seeds, 1), 0) < 2 then
    raise exception 'Pas assez de qualifiés pour construire la phase finale';
  end if;

  perform tournament_build_bracket(p_tournament_id, v_seeds, v_petite, v_bo);
end;
$$;

-- =====================================================================
-- Clôture : vainqueur figé quand tout est joué
-- =====================================================================
create or replace function public.tournament_try_close(p_tournament_id uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_t      tournaments%rowtype;
  v_winner uuid;
begin
  select * into v_t from tournaments where id = p_tournament_id;
  if v_t.status <> 'EN_COURS' then return; end if;

  if exists (select 1 from tournament_ties
              where tournament_id = p_tournament_id
                and status not in ('TERMINE', 'FORFAIT')) then
    return;
  end if;

  if v_t.type = 'POULES_FINALES'
     and not exists (select 1 from tournament_ties
                      where tournament_id = p_tournament_id and phase = 'ARBRE') then
    return;  -- les poules sont finies mais la phase finale n'existe pas encore
  end if;

  if v_t.type = 'ROUND_ROBIN' then
    select s.entrant_id into v_winner
      from tournament_groups g,
           tournament_group_standings(g.id) s
     where g.tournament_id = p_tournament_id and s.rank = 1
     limit 1;
  else
    select winner_entrant_id into v_winner
      from tournament_ties
     where tournament_id = p_tournament_id and phase = 'ARBRE'
       and next_tie_id is null and label = 'Finale'
     limit 1;
  end if;

  update tournaments
     set status = 'TERMINE', finished_at = now(), winner_entrant_id = v_winner
   where id = p_tournament_id;

  insert into tournament_events (tournament_id, actor_id, type, payload)
  values (p_tournament_id, auth.uid(), 'CLOTURE',
          jsonb_build_object('vainqueur', v_winner));
end;
$$;

create or replace function public.close_tournament(p_tournament_id uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  if not is_tournament_organizer(p_tournament_id) then
    raise exception 'Seul un organisateur peut clôturer ce tournoi';
  end if;
  perform tournament_try_close(p_tournament_id);
end;
$$;

grant execute on function public.close_tournament(uuid) to authenticated;

-- =====================================================================
-- report_tie_result : saisie d'une manche
-- =====================================================================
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
  v_tie      tournament_ties%rowtype;
  v_t        tournaments%rowtype;
  v_actor    uuid := auth.uid();
  v_has_score boolean;
  v_na       int;
  v_nb       int;
  v_leg      int;
  v_match_id uuid;
  v_wins_a   int;
  v_wins_b   int;
  v_needed   int;
  v_winner   uuid;
begin
  if v_actor is null then
    raise exception 'Non authentifié';
  end if;

  select * into v_tie from tournament_ties where id = p_tie_id for update;
  if not found then raise exception 'Rencontre introuvable'; end if;

  select * into v_t from tournaments where id = v_tie.tournament_id;
  if v_t.status <> 'EN_COURS' then
    raise exception 'Ce tournoi n''est pas en cours';
  end if;
  if v_tie.status not in ('PRET', 'EN_COURS', 'A_REJOUER') then
    raise exception 'Cette rencontre n''attend pas de résultat';
  end if;
  if v_tie.entrant_a is null or v_tie.entrant_b is null then
    raise exception 'Les deux équipes ne sont pas encore connues';
  end if;
  if exists (
    select 1 from tournament_entrants
     where id in (v_tie.entrant_a, v_tie.entrant_b) and status = 'ABANDON'
  ) then
    raise exception 'Une équipe a abandonné : déclare un forfait';
  end if;

  -- Saisie : les joueurs de la rencontre, ou un organisateur.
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

  -- Vainqueur de la rencontre : première équipe à ceil(best_of / 2) manches.
  select count(*) filter (where winner_side = 'A'),
         count(*) filter (where winner_side = 'B')
    into v_wins_a, v_wins_b
    from matches where tie_id = p_tie_id;

  v_needed := ceil(v_tie.best_of / 2.0);

  if v_wins_a >= v_needed or v_wins_b >= v_needed then
    v_winner := case when v_wins_a >= v_needed then v_tie.entrant_a else v_tie.entrant_b end;
    update tournament_ties
       set status = 'TERMINE', winner_entrant_id = v_winner
     where id = p_tie_id;
    perform tournament_propagate_tie(p_tie_id);
  else
    update tournament_ties set status = 'EN_COURS' where id = p_tie_id;
  end if;

  insert into tournament_events (tournament_id, tie_id, actor_id, type, payload)
  values (v_t.id, p_tie_id, v_actor, 'RESULTAT',
          jsonb_build_object('match_id', v_match_id, 'leg', v_leg,
                             'winner_side', p_winner_side,
                             'score_a', p_score_a, 'score_b', p_score_b));

  if v_t.is_rated then
    perform recompute_ratings();
  end if;

  perform tournament_build_finals(v_t.id);
  perform tournament_try_close(v_t.id);

  return v_match_id;
end;
$$;

grant execute on function public.report_tie_result(uuid, text, int, int, jsonb) to authenticated;

-- =====================================================================
-- forfeit_tie : une équipe ne se présente pas (aucun match, aucun Elo)
-- =====================================================================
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
  v_winner uuid;
begin
  if v_actor is null then raise exception 'Non authentifié'; end if;

  select * into v_tie from tournament_ties where id = p_tie_id for update;
  if not found then raise exception 'Rencontre introuvable'; end if;

  select * into v_t from tournaments where id = v_tie.tournament_id;
  if not is_tournament_organizer(v_t.id) then
    raise exception 'Seul un organisateur peut déclarer un forfait';
  end if;
  if v_t.status <> 'EN_COURS' then
    raise exception 'Ce tournoi n''est pas en cours';
  end if;
  if p_entrant_id not in (v_tie.entrant_a, v_tie.entrant_b) then
    raise exception 'Cette équipe ne joue pas cette rencontre';
  end if;

  v_winner := case when p_entrant_id = v_tie.entrant_a
                   then v_tie.entrant_b else v_tie.entrant_a end;

  perform tournament_resolve_forfeit(p_tie_id, v_winner, p_entrant_id, p_reason);

  insert into tournament_events (tournament_id, tie_id, actor_id, type, payload)
  values (v_t.id, p_tie_id, v_actor, 'FORFAIT',
          jsonb_build_object('forfait', p_entrant_id, 'raison', p_reason));

  perform tournament_build_finals(v_t.id);
  perform tournament_try_close(v_t.id);
end;
$$;

grant execute on function public.forfeit_tie(uuid, uuid, text) to authenticated;

-- =====================================================================
-- Pas de contestation dans un tournoi : l'organisateur arbitre.
-- On bloque au niveau des RPC existantes, pas seulement dans l'UI.
-- =====================================================================
create or replace function public.tournament_match_guard(p_match_id uuid)
returns void
language plpgsql
stable
security definer
set search_path = public
as $$
begin
  if exists (select 1 from matches where id = p_match_id and tie_id is not null) then
    raise exception 'Match de tournoi : demande à l''organisateur de corriger le résultat';
  end if;
end;
$$;

-- Garde-fou au niveau base : un match de tournoi ne se modifie ni ne se
-- supprime par les chemins ordinaires (page « modifier », bouton supprimer).
-- Seuls le moteur (drapeau de transaction) et les admins passent.
create or replace function public.matches_tournament_guard()
returns trigger
language plpgsql
as $$
begin
  if coalesce(current_setting('polyrank.engine', true), '') = 'on'
     or public.is_admin() then
    return case when tg_op = 'DELETE' then old else new end;
  end if;

  if tg_op = 'DELETE' then
    if old.tie_id is not null then
      raise exception 'Match de tournoi : l''organisateur seul peut le corriger ou le retirer';
    end if;
    return old;
  end if;

  -- Un « set null » de tie_id (suppression du tournoi) reste permis :
  -- seuls les champs de résultat sont verrouillés.
  if old.tie_id is not null and (
       new.winner_side is distinct from old.winner_side
    or new.score_a     is distinct from old.score_a
    or new.score_b     is distinct from old.score_b
    or new.stats       is distinct from old.stats
    or new.status      is distinct from old.status
    or new.is_friendly is distinct from old.is_friendly
  ) then
    raise exception 'Match de tournoi : l''organisateur seul peut corriger le résultat';
  end if;

  return new;
end;
$$;

create trigger matches_tournament_guard
  before update or delete on public.matches
  for each row execute function public.matches_tournament_guard();

-- Contestation et demande de suppression : refusées sur un match de tournoi.
-- Corps identiques aux migrations 0015 / 0016, avec le garde-fou en tête.
CREATE OR REPLACE FUNCTION public.contest_match(p_match_id UUID, p_proposed JSONB)
RETURNS VOID
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
  v_creator_side TEXT;
  v_actor UUID := auth.uid();
BEGIN
  IF v_actor IS NULL THEN
    RAISE EXCEPTION 'Non authentifié';
  END IF;

  PERFORM public.tournament_match_guard(p_match_id);

  IF NOT EXISTS (SELECT 1 FROM matches WHERE id = p_match_id AND status = 'VALIDE') THEN
    RAISE EXCEPTION 'Ce match ne peut pas être contesté';
  END IF;

  SELECT side INTO v_creator_side
  FROM match_participants
  WHERE match_id = p_match_id AND is_creator = true
  LIMIT 1;

  IF NOT EXISTS (
    SELECT 1 FROM match_participants
    WHERE match_id = p_match_id
      AND profile_id = v_actor
      AND side != v_creator_side
  ) THEN
    RAISE EXCEPTION 'Tu n''es pas autorisé à contester ce match';
  END IF;

  UPDATE matches
  SET status = 'CONTESTE', proposed_changes = p_proposed
  WHERE id = p_match_id;

  INSERT INTO match_events (match_id, actor_id, type)
  VALUES (p_match_id, v_actor, 'CONTESTATION');
END;
$$;

CREATE OR REPLACE FUNCTION public.request_deletion(p_match_id UUID, p_reason TEXT)
RETURNS VOID
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
  v_creator_side TEXT;
  v_actor UUID := auth.uid();
BEGIN
  IF v_actor IS NULL THEN
    RAISE EXCEPTION 'Non authentifié';
  END IF;

  PERFORM public.tournament_match_guard(p_match_id);

  IF coalesce(trim(p_reason), '') = '' THEN
    RAISE EXCEPTION 'Un motif est requis';
  END IF;

  IF NOT EXISTS (SELECT 1 FROM matches WHERE id = p_match_id AND status = 'VALIDE') THEN
    RAISE EXCEPTION 'Ce match ne peut pas faire l''objet d''une demande de suppression';
  END IF;

  SELECT side INTO v_creator_side
  FROM match_participants
  WHERE match_id = p_match_id AND is_creator = true
  LIMIT 1;

  IF NOT EXISTS (
    SELECT 1 FROM match_participants
    WHERE match_id = p_match_id
      AND profile_id = v_actor
      AND side != v_creator_side
  ) THEN
    RAISE EXCEPTION 'Tu n''es pas autorisé à demander la suppression de ce match';
  END IF;

  UPDATE matches
  SET status = 'EN_APPEL',
      proposed_changes = jsonb_build_object('action', 'DELETE', 'reason', trim(p_reason))
  WHERE id = p_match_id;

  INSERT INTO match_events (match_id, actor_id, type, note)
  VALUES (p_match_id, v_actor, 'DEMANDE_SUPPRESSION', trim(p_reason));
END;
$$;
