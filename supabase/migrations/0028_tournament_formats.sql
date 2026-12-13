-- =====================================================================
-- PolyRank — formats de poule élargis (retours de test)
--
--   - poules visées de 3 à 6 équipes (au lieu de 3 ou 4) ;
--   - jusqu'à n - 1 qualifiés par poule, n étant la taille de la plus
--     petite poule (au lieu de 1 ou 2) ;
--   - plus aucun format refusé parce qu'il serait trop long : un tournoi
--     peut se jouer sur plusieurs jours. L'écran de lancement affiche la
--     durée estimée, c'est à l'organisateur de juger.
--
-- Seule start_tournament change ; le reste du moteur gérait déjà des
-- poules et des qualifiés de taille quelconque.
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
