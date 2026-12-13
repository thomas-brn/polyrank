-- =====================================================================
-- PolyRank — Elo varié pour les faux joueurs  (OPTIONNEL)
--
-- Sans matchs, tous les faux joueurs sont à 1000 : le tirage par tête de
-- série (`seeding = ELO`) ne peut pas être testé, l'ordre retombe sur la date
-- de création. Ce script crée des matchs 1v1 réels entre faux joueurs pour
-- étaler les Elo : le mieux placé dans l'alphabet gagne toujours.
--
-- Résultat avec 24 joueurs et 4 tours : les Elo vont d'environ 1080
-- (Test-Ana, tête de série 1) à environ 925 (fin de l'alphabet), et
-- décroissent globalement dans l'ordre alphabétique. Des ex æquo subsistent
-- entre joueurs qui ne se sont jamais rencontrés, c'est normal avec 4 matchs
-- chacun ; le départage retombe alors sur la date de création.
-- Contrôle utile : la tête de série 1 d'un tournoi doit être Test-Ana.
--
-- ⚠️ Ce script écrit de VRAIS matchs dans la base :
--   - ils apparaissent dans /matchs (historique public) ;
--   - chaque faux joueur joue 4 matchs, donc sous le seuil de 5 du
--     classement joueurs : ils n'y apparaissent pas par défaut ;
--   - le classement Villes, lui, prend tout le monde dès 1 match : il sera
--     temporairement faussé jusqu'au nettoyage.
-- `cleanup_fake_players.sql` supprime ces matchs et recalcule l'Elo.
--
-- Prérequis : seed_fake_players.sql. Idempotent : ne fait rien deux fois.
-- =====================================================================

do $$
declare
  -- Jeu visé. Mettre 'coincoin' pour tester l'autre mode (scores ignorés).
  c_game_slug constant text := 'fifachamp';
  c_rounds    constant int  := 4;   -- matchs joués par joueur

  v_game_id   uuid;
  v_has_score boolean;
  v_players   uuid[];
  v_n         int;
  v_m         int;                  -- n - 1, joueurs en rotation
  v_r         int;
  v_i         int;
  v_a         int;
  v_b         int;
  v_hi        int;
  v_lo        int;
  v_match     uuid;
  v_when      timestamptz;
  v_count     int := 0;
begin
  select id, has_score into v_game_id, v_has_score
    from public.games where slug = c_game_slug;
  if v_game_id is null then
    raise exception 'Jeu % introuvable', c_game_slug;
  end if;

  select array_agg(id order by pseudo) into v_players
    from public.profiles where pseudo like 'Test-%';

  v_n := coalesce(array_length(v_players, 1), 0);
  if v_n < 4 or v_n % 2 = 1 then
    raise exception 'Il faut un nombre pair de faux joueurs (au moins 4), vu %', v_n;
  end if;

  if exists (
    select 1 from public.matches m
     where m.created_by = any(v_players) and m.game_id = v_game_id
  ) then
    raise notice 'Des matchs de faux joueurs existent déjà pour % : rien à faire.', c_game_slug;
    return;
  end if;

  -- Méthode du tourniquet : le dernier joueur est fixe, les autres tournent.
  -- Aucune paire ne se répète, chaque joueur joue une fois par tour.
  v_m := v_n - 1;
  for v_r in 0..(c_rounds - 1) loop
    for v_i in 0..(v_n / 2 - 1) loop
      if v_i = 0 then
        v_a := v_n;
        v_b := v_r % v_m + 1;
      else
        v_a := (v_r + v_i) % v_m + 1;
        v_b := (v_r - v_i + v_m) % v_m + 1;
      end if;

      -- Le mieux classé sur l'alphabet gagne : l'Elo final est monotone.
      v_lo := least(v_a, v_b);
      v_hi := greatest(v_a, v_b);
      v_when := now() - make_interval(days => c_rounds - v_r, mins => v_i * 7);

      insert into public.matches (
        game_id, created_by, format, played_at, status, winner_side,
        score_a, score_b, is_friendly
      ) values (
        v_game_id, v_players[v_lo], '1V1', v_when, 'VALIDE', 'A',
        case when v_has_score then 3 end,
        case when v_has_score then 1 end,
        false
      )
      returning id into v_match;

      insert into public.match_participants (match_id, side, profile_id, is_creator)
      values (v_match, 'A', v_players[v_lo], true),
             (v_match, 'B', v_players[v_hi], false);

      insert into public.match_events (match_id, actor_id, type)
      values (v_match, v_players[v_lo], 'SOUMISSION');

      v_count := v_count + 1;
    end loop;
  end loop;

  perform public.recompute_ratings();

  raise notice '% matchs créés pour %, Elo recalculé.', v_count, c_game_slug;
end $$;

-- Contrôle : l'Elo doit décroître de Test-Ana à Test-Yasmine.
select p.pseudo,
       r.rating as elo_global,
       r.played,
       r.won
  from public.player_ratings r
  join public.profiles p on p.id = r.profile_id
 where p.pseudo like 'Test-%' and r.scope = 'GLOBAL'
 order by r.rating desc;
