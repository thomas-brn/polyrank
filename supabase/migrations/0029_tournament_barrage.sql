-- =====================================================================
-- PolyRank — barrage des « presque qualifiés » (retours de test)
--
-- Quand les qualifiés directs ne remplissent pas un arbre de 4, 8, 16…,
-- l'organisateur peut compléter l'arbre avec les premiers non qualifiés de
-- chaque poule (les 3e, si 2 qualifiés par poule) au lieu de donner des
-- exemptions aux mieux classés. Option `params.barrage`, désactivée par défaut.
--
-- Règle, pour M places manquantes et C presque qualifiés (un par poule) :
--   - C < M        : impossible, on garde les exemptés classiques ;
--   - C >= 2M      : les 2M meilleurs jouent M barrages ;
--   - M <= C < 2M  : les (2M - C) meilleurs sont qualifiés d'office, les
--                    autres jouent (C - M) barrages.
-- Exemple : 3 poules de 5, 2 qualifiés = 6, arbre à 8. Le meilleur 3e est
-- qualifié d'office, les deux 3e suivants jouent un barrage.
--
-- Mise en œuvre : les barragistes sont ajoutés à la fin des têtes de série.
-- L'arbre construit est alors le double, et son premier tour ne contient
-- que les barrages (tous les autres y sont exemptés). La requalification
-- après une correction passe par la même fonction, donc reste cohérente.
-- =====================================================================

-- Qualifiés directs (l'ancienne tournament_qualified_seeds).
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

-- Qualifiés directs, puis barragistes si l'option est active.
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
  v_params  jsonb;
  v_q       int;
  v_direct  uuid[];
  v_cands   uuid[];
  v_d       int;
  v_size    int := 1;
  v_missing int;
  v_c       int;
begin
  select params into v_params from tournaments where id = p_tournament_id;
  v_direct := tournament_direct_seeds(p_tournament_id, p_as_of);

  if not coalesce((v_params ->> 'barrage')::boolean, false) then
    return v_direct;
  end if;

  v_d := coalesce(array_length(v_direct, 1), 0);
  while v_size < v_d loop v_size := v_size * 2; end loop;
  v_missing := v_size - v_d;
  if v_missing = 0 then
    return v_direct;                       -- l'arbre est déjà propre
  end if;

  -- Les « presque qualifiés » : le premier non qualifié de chaque poule,
  -- classés entre poules (au ratio, car les poules peuvent être inégales).
  v_q := coalesce((v_params ->> 'qualifies_par_poule')::int, 2);
  select coalesce(array_agg(entrant_id order by
           won::numeric / nullif(played, 0) desc nulls last,
           (goals_for - goals_against)::numeric / nullif(played, 0) desc nulls last,
           goals_for::numeric / nullif(played, 0) desc nulls last,
           seed_rating desc nulls last,
           seed), array[]::uuid[])
    into v_cands
    from (
      select s.entrant_id, s.won, s.played, s.goals_for, s.goals_against,
             e.seed_rating, e.seed,
             row_number() over (partition by g.id order by s.rank) as qual_rank
        from tournament_groups g
        cross join lateral tournament_group_standings(g.id) s
        join tournament_entrants e on e.id = s.entrant_id
       where g.tournament_id = p_tournament_id
         and (e.status = 'ACTIF' or e.abandoned_at > p_as_of)
    ) ranked
   where qual_rank = v_q + 1;

  v_c := coalesce(array_length(v_cands, 1), 0);
  if v_c < v_missing then
    return v_direct;                       -- pas assez de monde : exemptés classiques
  end if;

  -- On en prend au plus deux par place manquante. Les meilleurs d'entre eux
  -- héritent des exemptions (qualifiés d'office), les autres se retrouvent au
  -- premier tour, entre eux : c'est le barrage.
  return v_direct || v_cands[1:least(v_c, 2 * v_missing)];
end;
$$;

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

  -- Des barragistes ont été ajoutés : le premier tour n'est pas un vrai tour
  -- d'arbre mais le barrage. On renomme ses rencontres jouées (les cases des
  -- qualifiés d'office restent des exemptions).
  if coalesce(array_length(v_seeds, 1), 0)
     > coalesce(array_length(tournament_direct_seeds(p_tournament_id, now()), 1), 0) then
    update tournament_ties t
       set label = case when x.total > 1 then 'Barrage ' || x.rn else 'Barrage' end
      from (
        select id,
               row_number() over (order by position) as rn,
               count(*) over () as total
          from tournament_ties
         where tournament_id = p_tournament_id and phase = 'ARBRE' and round = 1
           and entrant_a is not null and entrant_b is not null
      ) x
     where t.id = x.id;
  end if;
end;
$$;

-- Lancement : nouveau paramètre `barrage`.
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
  if v_taille not between 3 and 6 then
    raise exception 'La taille de poule visée doit être comprise entre 3 et 6';
  end if;
  if v_qualifies < 1 then
    raise exception 'Il faut au moins un qualifié par poule';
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

  -- Dans une poule de n équipes, on peut qualifier jusqu'à n - 1 équipes :
  -- la limite est donc fixée par la plus petite poule.
  if p_type = 'POULES_FINALES' then
    v_nb_groups := greatest(2, v_n / v_taille);
    if v_qualifies > v_n / v_nb_groups - 1 then
      raise exception 'Au plus % qualifié(s) par poule : la plus petite poule compte % équipes',
        v_n / v_nb_groups - 1, v_n / v_nb_groups;
    end if;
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


  v_params := jsonb_build_object(
    'rencontres', v_rencontres,
    'taille_poule', v_taille,
    'qualifies_par_poule', v_qualifies,
    'petite_finale', v_petite,
    'best_of_par_tour', v_bo,
    'tables', v_tables,
    'barrage', coalesce((p_params ->> 'barrage')::boolean, false)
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
