\set ON_ERROR_STOP on
-- ============ helpers de test ============
create or replace function t_assert(p_ok boolean, p_msg text) returns void
language plpgsql as $$
begin
  if not p_ok then raise exception 'ASSERT: %', p_msg; end if;
end $$;

-- Joueurs
insert into profiles (id, pseudo)
select gen_random_uuid(), 'J' || i from generate_series(1, 20) i;

create or replace function t_player(p_n int) returns uuid
language sql stable as $$
  select id from profiles where pseudo = 'J' || p_n;
$$;

create or replace function t_game(p_slug text) returns uuid
language sql stable as $$ select id from games where slug = p_slug $$;

-- Crée un tournoi avec p_n équipes de 1 joueur (J1..Jn), J1 est le créateur.
create or replace function t_make(p_name text, p_slug text, p_rated boolean default true)
returns uuid language plpgsql as $$
declare v_id uuid;
begin
  perform set_config('polyrank.uid', t_player(1)::text, true);
  insert into tournaments (game_id, name, created_by, is_rated)
  values (t_game(p_slug), p_name, t_player(1), p_rated)
  returning id into v_id;
  return v_id;
end $$;

create or replace function t_add_solo(p_t uuid, p_n int) returns uuid
language plpgsql as $$
declare v_e uuid;
begin
  insert into tournament_entrants (tournament_id, label) values (p_t, 'Équipe J' || p_n)
  returning id into v_e;
  insert into tournament_entrant_players (entrant_id, tournament_id, profile_id)
  values (v_e, p_t, t_player(p_n));
  return v_e;
end $$;

-- Joue toutes les rencontres prêtes : entrant_a gagne 2-1.
create or replace function t_play_all(p_t uuid) returns int
language plpgsql as $$
declare v_tie uuid; v_n int := 0;
begin
  loop
    select id into v_tie from tournament_ties
     where tournament_id = p_t and status in ('PRET', 'EN_COURS', 'A_REJOUER')
       and entrant_a is not null and entrant_b is not null
     order by phase desc, round, position limit 1;
    exit when v_tie is null;
    perform report_tie_result(v_tie, 'A', 2, 1);
    v_n := v_n + 1;
    if v_n > 200 then raise exception 'boucle infinie'; end if;
  end loop;
  return v_n;
end $$;

-- Poule d'une équipe (pour vérifier le croisement des qualifiés).
create or replace function t_poule_of(p_entrant uuid) returns uuid
language sql stable as $$
  select group_id from tournament_ties
   where phase = 'POULE' and p_entrant in (entrant_a, entrant_b) limit 1;
$$;

-- Fait gagner p_winner sur le score p_gw - p_gl, quel que soit son côté.
create or replace function t_win(p_tie uuid, p_winner uuid, p_gw int, p_gl int)
returns void language plpgsql as $$
declare v_a uuid;
begin
  select entrant_a into v_a from tournament_ties where id = p_tie;
  if v_a = p_winner then
    perform report_tie_result(p_tie, 'A', p_gw, p_gl);
  else
    perform report_tie_result(p_tie, 'B', p_gl, p_gw);
  end if;
end $$;

-- Corrige la manche 1 d'une rencontre pour que p_winner l'emporte p_gw - p_gl.
create or replace function t_correct_win(p_tie uuid, p_winner uuid, p_gw int, p_gl int,
                                         p_cancel boolean default false)
returns void language plpgsql as $$
declare v_a uuid; v_m uuid;
begin
  select entrant_a into v_a from tournament_ties where id = p_tie;
  select id into v_m from matches where tie_id = p_tie and leg = 1;
  if v_a = p_winner then
    perform correct_match_result(v_m, 'A', p_gw, p_gl, null, p_cancel);
  else
    perform correct_match_result(v_m, 'B', p_gl, p_gw, null, p_cancel);
  end if;
end $$;

-- Joue toutes les rencontres ouvertes d'une phase donnée (entrant_a gagne).
create or replace function t_play_phase(p_t uuid, p_phase text) returns int
language plpgsql as $$
declare v_tie uuid; v_n int := 0;
begin
  loop
    select id into v_tie from tournament_ties
     where tournament_id = p_t and phase = p_phase and tournament_tie_is_open(status)
       and entrant_a is not null and entrant_b is not null
     order by round, position limit 1;
    exit when v_tie is null;
    perform report_tie_result(v_tie, 'A', 2, 1);
    v_n := v_n + 1;
    if v_n > 200 then raise exception 'boucle infinie'; end if;
  end loop;
  return v_n;
end $$;

-- Match d'appui entre deux équipes : p_winner l'emporte.
create or replace function t_appui_win(p_t uuid, p_winner uuid, p_loser uuid)
returns void language plpgsql as $$
declare v_tie uuid;
begin
  select id into v_tie from tournament_ties
   where tournament_id = p_t and phase = 'APPUI'
     and entrant_a in (p_winner, p_loser) and entrant_b in (p_winner, p_loser);
  perform t_win(v_tie, p_winner, 2, 0);
end $$;

-- Rencontre opposant deux équipes données.
create or replace function t_tie_between(p_t uuid, p_x uuid, p_y uuid) returns uuid
language sql stable as $$
  select id from tournament_ties
   where tournament_id = p_t and entrant_a in (p_x, p_y) and entrant_b in (p_x, p_y)
   limit 1;
$$;

-- ============ 1. Élimination directe, 6 équipes, 2 exemptés ============
do $$
declare v_t uuid; v_i int; v_ties int; v_byes int; v_matches int; v_status text;
begin
  v_t := t_make('Élim 6', 'fifachamp');
  for v_i in 1..6 loop perform t_add_solo(v_t, v_i); end loop;
  perform start_tournament(v_t, 'ELIM_SIMPLE', '{"petite_finale": true}');

  select count(*) into v_ties from tournament_ties where tournament_id = v_t;
  perform t_assert(v_ties = 8, 'arbre de 8 : 7 cases + petite finale, vu ' || v_ties);

  select count(*) into v_byes from tournament_ties
   where tournament_id = v_t and status = 'FORFAIT';
  perform t_assert(v_byes = 2, '2 exemptés attendus, vu ' || v_byes);

  -- Les exemptés sont les têtes de série 1 et 2.
  perform t_assert((
    select bool_and(e.seed in (1, 2)) from tournament_ties t
      join tournament_entrants e on e.id = t.winner_entrant_id
     where t.tournament_id = v_t and t.status = 'FORFAIT'
  ), 'les exemptés doivent être les seeds 1 et 2');

  perform t_play_all(v_t);

  select status into v_status from tournaments where id = v_t;
  perform t_assert(v_status = 'TERMINE', 'tournoi clôturé automatiquement, vu ' || v_status);
  perform t_assert((select winner_entrant_id from tournaments where id = v_t) is not null,
                   'vainqueur figé');

  select count(*) into v_matches from matches where tournament_id = v_t;
  perform t_assert(v_matches = 6, '6 manches (5 + petite finale), vu ' || v_matches);

  -- Aucun match amical : le tournoi est classé, et l'Elo a bougé.
  perform t_assert((select bool_and(not is_friendly) from matches where tournament_id = v_t),
                   'tournoi classé : is_friendly = false partout');
  perform t_assert((select count(*) from player_ratings
                     where game_id = t_game('fifachamp') and scope = '1V1') > 0,
                   'Elo 1v1 alimenté par le tournoi');
  -- Le vainqueur de la finale est bien le vainqueur du tournoi.
  perform t_assert((
    select t.winner_entrant_id = (select winner_entrant_id from tournaments where id = v_t)
      from tournament_ties t where t.tournament_id = v_t and t.label = 'Finale'
  ), 'vainqueur du tournoi = vainqueur de la finale');
  raise notice 'OK 1 : élimination directe 6 équipes';
end $$;

-- ============ 2. Round robin, 4 équipes, 2 rencontres ============
do $$
declare v_t uuid; v_i int; v_ties int; v_played int; v_rank1 uuid;
begin
  v_t := t_make('RR 4', 'coincoin');
  for v_i in 1..4 loop perform t_add_solo(v_t, v_i); end loop;
  perform start_tournament(v_t, 'ROUND_ROBIN', '{"rencontres": 2}');

  select count(*) into v_ties from tournament_ties where tournament_id = v_t;
  perform t_assert(v_ties = 12, '2 x 6 rencontres attendues, vu ' || v_ties);
  perform t_assert((select count(*) from tournament_groups where tournament_id = v_t) = 1,
                   'une seule poule');

  v_played := t_play_all(v_t);
  perform t_assert(v_played = 12, '12 manches jouées, vu ' || v_played);

  -- CoinCoin n'a pas de score : les colonnes doivent rester nulles.
  perform t_assert((select bool_and(score_a is null and score_b is null)
                      from matches where tournament_id = v_t),
                   'jeu sans score : score_a/score_b nuls');

  -- Classement : 4 lignes, rangs 1..4, le seed 1 gagne tout (entrant_a gagne).
  perform t_assert((select count(*) from tournament_groups g,
                          tournament_group_standings(g.id)
                     where g.tournament_id = v_t) = 4, 'classement à 4 lignes');
  select s.entrant_id into v_rank1
    from tournament_groups g, tournament_group_standings(g.id) s
   where g.tournament_id = v_t and s.rank = 1;
  perform t_assert(v_rank1 = (select winner_entrant_id from tournaments where id = v_t),
                   'vainqueur = premier de la poule');
  perform t_assert((select sum(played) from tournament_groups g,
                          tournament_group_standings(g.id) s
                     where g.tournament_id = v_t) = 24,
                   'chaque rencontre compte pour ses deux équipes');
  raise notice 'OK 2 : round robin 4 équipes, 2 rencontres';
end $$;

-- ============ 3. Poules + finales, 12 équipes ============
do $$
declare v_t uuid; v_i int; v_groups int; v_poule int; v_arbre int;
begin
  v_t := t_make('Poules 12', 'fifachamp');
  for v_i in 1..12 loop perform t_add_solo(v_t, v_i); end loop;
  perform start_tournament(v_t, 'POULES_FINALES',
    '{"taille_poule": 3, "qualifies_par_poule": 2, "petite_finale": false}');

  select count(*) into v_groups from tournament_groups where tournament_id = v_t;
  perform t_assert(v_groups = 4, '4 poules de 3, vu ' || v_groups);

  select count(*) into v_poule from tournament_ties
   where tournament_id = v_t and phase = 'POULE';
  perform t_assert(v_poule = 12, '4 poules x 3 rencontres = 12, vu ' || v_poule);

  -- La phase finale n'existe pas avant la fin des poules.
  perform t_assert((select count(*) from tournament_ties
                     where tournament_id = v_t and phase = 'ARBRE') = 0,
                   'pas d''arbre avant la fin des poules');

  perform t_play_all(v_t);

  select count(*) into v_arbre from tournament_ties
   where tournament_id = v_t and phase = 'ARBRE';
  perform t_assert(v_arbre = 7, '8 qualifiés : 7 cases, vu ' || v_arbre);
  perform t_assert((select status from tournaments where id = v_t) = 'TERMINE',
                   'tournoi terminé');

  -- Croisement : aucun duel entre deux qualifiés d'une même poule au 1er tour.
  perform t_assert(not exists (
    select 1
      from tournament_ties t
     where t.tournament_id = v_t and t.phase = 'ARBRE' and t.round = 1
       and t.entrant_a is not null and t.entrant_b is not null
       and t_poule_of(t.entrant_a) = t_poule_of(t.entrant_b)
  ), 'deux qualifiés d''une même poule se croisent au premier tour');
  raise notice 'OK 3 : poules + finales 12 équipes';
end $$;

-- ============ 4. Permissions ============
do $$
declare v_t uuid; v_tie uuid; v_err text;
begin
  v_t := t_make('Perms', 'fifachamp');
  perform t_add_solo(v_t, 1);
  perform t_add_solo(v_t, 2);
  perform start_tournament(v_t, 'ELIM_SIMPLE', '{"petite_finale": false}');
  select id into v_tie from tournament_ties where tournament_id = v_t;

  -- Un tiers qui ne joue pas et n'organise pas : refusé.
  perform set_config('polyrank.uid', t_player(9)::text, true);
  begin
    perform report_tie_result(v_tie, 'A', 3, 0);
    raise exception 'ASSERT: un tiers a pu saisir le résultat';
  exception when others then
    v_err := sqlerrm;
    perform t_assert(v_err like '%pas saisir%', 'mauvaise erreur : ' || v_err);
  end;

  -- Un joueur de la rencontre : accepté (mode JOUEURS).
  perform set_config('polyrank.uid', t_player(2)::text, true);
  perform report_tie_result(v_tie, 'B', 0, 3);
  perform t_assert((select status from tournament_ties where id = v_tie) = 'TERMINE',
                   'rencontre résolue par un joueur');
  raise notice 'OK 4 : permissions de saisie';
end $$;

-- ============ 5. Garde-fous : pas de contestation ni d'édition ============
do $$
declare v_m uuid; v_err text;
begin
  select id into v_m from matches where tie_id is not null limit 1;
  perform set_config('polyrank.uid', t_player(5)::text, true);

  begin
    perform contest_match(v_m, '{"winner_side": "B"}');
    raise exception 'ASSERT: contestation acceptée sur un match de tournoi';
  exception when others then
    v_err := sqlerrm;
    perform t_assert(v_err like '%tournoi%', 'mauvaise erreur : ' || v_err);
  end;

  begin
    update matches set winner_side = 'B' where id = v_m;
    raise exception 'ASSERT: édition directe acceptée';
  exception when others then
    v_err := sqlerrm;
    perform t_assert(v_err like '%tournoi%', 'mauvaise erreur : ' || v_err);
  end;

  begin
    delete from matches where id = v_m;
    raise exception 'ASSERT: suppression directe acceptée';
  exception when others then
    v_err := sqlerrm;
    perform t_assert(v_err like '%tournoi%', 'mauvaise erreur : ' || v_err);
  end;
  raise notice 'OK 5 : garde-fous sur les matchs de tournoi';
end $$;

-- ============ 6. Équipes de 2, invités, tournoi amical ============
do $$
declare v_t uuid; v_e1 uuid; v_e2 uuid; v_tie uuid; v_m uuid;
begin
  perform set_config('polyrank.uid', t_player(1)::text, true);
  insert into tournaments (game_id, name, created_by, team_size, is_rated)
  values (t_game('fifachamp'), 'Duos amical', t_player(1), 2, false)
  returning id into v_t;

  insert into tournament_entrants (tournament_id, label) values (v_t, 'Duo 1') returning id into v_e1;
  insert into tournament_entrant_players (entrant_id, tournament_id, profile_id)
  values (v_e1, v_t, t_player(1)), (v_e1, v_t, t_player(2));

  insert into tournament_entrants (tournament_id, label) values (v_t, 'Duo 2') returning id into v_e2;
  insert into tournament_entrant_players (entrant_id, tournament_id, profile_id, guest_name)
  values (v_e2, v_t, t_player(3), null), (v_e2, v_t, null, 'Bob sans compte');

  perform start_tournament(v_t, 'ELIM_SIMPLE', '{"petite_finale": false}');
  select id into v_tie from tournament_ties where tournament_id = v_t;
  v_m := report_tie_result(v_tie, 'A', 4, 2);

  perform t_assert((select format from matches where id = v_m) = '2V2',
                   'format 2V2 déduit de la composition');
  perform t_assert((select is_friendly from matches where id = v_m),
                   'tournoi non classé : manches amicales');
  perform t_assert((select count(*) from match_participants where match_id = v_m) = 4,
                   '4 participants enregistrés');
  perform t_assert((select count(*) from match_participants
                     where match_id = v_m and guest_name = 'Bob sans compte') = 1,
                   'invité conservé comme participant');
  raise notice 'OK 6 : duos, invités, tournoi amical';
end $$;

-- ============ 7. Anti-doublon et garde-fous de lancement ============
do $$
declare v_t uuid; v_e uuid; v_err text;
begin
  v_t := t_make('Doublons', 'fifachamp');
  perform t_add_solo(v_t, 1);
  insert into tournament_entrants (tournament_id) values (v_t) returning id into v_e;
  begin
    insert into tournament_entrant_players (entrant_id, tournament_id, profile_id)
    values (v_e, v_t, t_player(1));
    raise exception 'ASSERT: doublon accepté';
  exception when unique_violation then null;
  end;

  -- Équipe sans joueur : lancement refusé.
  begin
    perform start_tournament(v_t, 'ELIM_SIMPLE', '{}');
    raise exception 'ASSERT: lancement avec une équipe vide';
  exception when others then
    v_err := sqlerrm;
    perform t_assert(v_err like '%aucun joueur%', 'mauvaise erreur : ' || v_err);
  end;

  -- Moins de 6 équipes en poules + finales : refusé.
  perform t_add_solo(v_t, 2);
  delete from tournament_entrants where id = v_e;
  perform t_add_solo(v_t, 3);
  begin
    perform start_tournament(v_t, 'POULES_FINALES', '{}');
    raise exception 'ASSERT: poules + finales à 3 équipes';
  exception when others then
    v_err := sqlerrm;
    perform t_assert(v_err like '%6 équipes%', 'mauvaise erreur : ' || v_err);
  end;

  -- Volume : round robin trop gros.
  begin
    perform start_tournament(v_t, 'ROUND_ROBIN', '{"rencontres": 5}');
    raise exception 'ASSERT: rencontres = 5 accepté';
  exception when others then
    v_err := sqlerrm;
    perform t_assert(v_err like '%entre 1 et 4%', 'mauvaise erreur : ' || v_err);
  end;
  raise notice 'OK 7 : anti-doublon et garde-fous de lancement';
end $$;

-- ============ 8. BO3 : deux manches gagnantes ============
do $$
declare v_t uuid; v_tie uuid; v_i int;
begin
  v_t := t_make('BO3', 'fifachamp');
  for v_i in 1..2 loop perform t_add_solo(v_t, v_i); end loop;
  perform start_tournament(v_t, 'ELIM_SIMPLE',
    '{"petite_finale": false, "best_of_par_tour": {"0": 3}}');
  select id into v_tie from tournament_ties where tournament_id = v_t;
  perform t_assert((select best_of from tournament_ties where id = v_tie) = 3, 'finale en BO3');

  perform report_tie_result(v_tie, 'A', 2, 1);
  perform t_assert((select status from tournament_ties where id = v_tie) = 'EN_COURS',
                   'une manche ne suffit pas en BO3');
  perform report_tie_result(v_tie, 'B', 0, 1);
  perform t_assert((select status from tournament_ties where id = v_tie) = 'EN_COURS',
                   '1-1 : toujours en cours');
  perform report_tie_result(v_tie, 'A', 3, 0);
  perform t_assert((select status from tournament_ties where id = v_tie) = 'TERMINE',
                   '2 manches gagnées : rencontre finie');
  perform t_assert((select count(*) from matches where tie_id = v_tie) = 3,
                   '3 manches enregistrées');
  perform t_assert((select status from tournaments where id = v_t) = 'TERMINE', 'tournoi fini');
  raise notice 'OK 8 : BO3';
end $$;

-- ============ 9. Forfait ============
do $$
declare v_t uuid; v_tie uuid; v_i int; v_loser uuid;
begin
  v_t := t_make('Forfait', 'fifachamp');
  for v_i in 1..2 loop perform t_add_solo(v_t, v_i); end loop;
  perform start_tournament(v_t, 'ELIM_SIMPLE', '{"petite_finale": false}');
  select id, entrant_b into v_tie, v_loser from tournament_ties where tournament_id = v_t;

  perform set_config('polyrank.uid', t_player(1)::text, true);
  perform forfeit_tie(v_tie, v_loser, 'Ne s''est pas présenté');

  perform t_assert((select status from tournament_ties where id = v_tie) = 'FORFAIT', 'statut forfait');
  perform t_assert((select count(*) from matches where tie_id = v_tie) = 0,
                   'un forfait ne crée aucun match');
  perform t_assert((select winner_entrant_id from tournaments where id = v_t) <> v_loser,
                   'le forfait ne gagne pas');
  raise notice 'OK 9 : forfait';
end $$;

-- ============ 10. Départage d'une poule : cas circulaire ============
-- A bat B 5-0, B bat C 3-0, C bat A 1-0 : une victoire chacun, confrontation
-- directe circulaire, donc c'est la différence de buts qui tranche.
do $$
declare v_t uuid; v_a uuid; v_b uuid; v_c uuid; v_rank int[];
begin
  v_t := t_make('Circulaire', 'fifachamp');
  v_a := t_add_solo(v_t, 1);
  v_b := t_add_solo(v_t, 2);
  v_c := t_add_solo(v_t, 3);
  perform start_tournament(v_t, 'ROUND_ROBIN', '{"rencontres": 1}');

  perform t_win(t_tie_between(v_t, v_a, v_b), v_a, 5, 0);
  perform t_win(t_tie_between(v_t, v_b, v_c), v_b, 3, 0);
  perform t_win(t_tie_between(v_t, v_a, v_c), v_c, 1, 0);

  perform t_assert((
    select bool_and(s.won = 1) from tournament_groups g, tournament_group_standings(g.id) s
     where g.tournament_id = v_t
  ), 'une victoire chacun');

  select array[
    (select s.rank from tournament_groups g, tournament_group_standings(g.id) s
      where g.tournament_id = v_t and s.entrant_id = v_a),
    (select s.rank from tournament_groups g, tournament_group_standings(g.id) s
      where g.tournament_id = v_t and s.entrant_id = v_b),
    (select s.rank from tournament_groups g, tournament_group_standings(g.id) s
      where g.tournament_id = v_t and s.entrant_id = v_c)
  ] into v_rank;

  -- Diff : A +4, B -2 (3 buts pour), C -2 (1 but pour) -> A, B, C
  perform t_assert(v_rank = array[1, 2, 3],
                   'départage attendu A,B,C, vu ' || v_rank::text);
  raise notice 'OK 10 : départage circulaire par différence de buts';
end $$;

-- ============ 11. Brouillons : purge des créations abandonnées ============
do $$
declare
  v_game uuid := t_game('fifachamp');
  v_moi  uuid := t_player(1);
  v_lui  uuid := t_player(2);
  v_vieux uuid; v_recent uuid; v_rempli uuid; v_autrui uuid; v_n int;
begin
  perform set_config('polyrank.uid', v_moi::text, true);

  insert into tournaments (game_id, name, created_by, created_at)
  values (v_game, 'Vieux vide', v_moi, now() - interval '3 days') returning id into v_vieux;

  insert into tournaments (game_id, name, created_by)
  values (v_game, 'Tout frais', v_moi) returning id into v_recent;

  insert into tournaments (game_id, name, created_by, created_at)
  values (v_game, 'Vieux rempli', v_moi, now() - interval '3 days') returning id into v_rempli;
  insert into tournament_entrants (tournament_id) values (v_rempli);

  insert into tournaments (game_id, name, created_by, created_at)
  values (v_game, 'Chez autrui', v_lui, now() - interval '3 days') returning id into v_autrui;

  select delete_stale_tournament_drafts() into v_n;
  perform t_assert(v_n = 1, 'un seul brouillon purgé, vu ' || v_n);
  perform t_assert(not exists (select 1 from tournaments where id = v_vieux),
                   'brouillon vide et ancien supprimé');
  perform t_assert(exists (select 1 from tournaments where id = v_recent),
                   'brouillon récent conservé (création en cours)');
  perform t_assert(exists (select 1 from tournaments where id = v_rempli),
                   'brouillon avec équipes conservé (travail en cours)');
  perform t_assert(exists (select 1 from tournaments where id = v_autrui),
                   'brouillon d''un autre organisateur conservé');

  -- Suppression manuelle : les équipes suivent en cascade.
  delete from tournaments where id = v_rempli;
  perform t_assert(not exists (select 1 from tournament_entrants where tournament_id = v_rempli),
                   'les équipes suivent le brouillon supprimé');
  raise notice 'OK 11 : purge et suppression des brouillons';
end $$;

-- ============ 12. Tables : attribution équitable entre les poules ============
do $$
declare
  v_t uuid; v_i int; v_tie uuid; v_open int; v_spread int; v_steps int := 0;
begin
  v_t := t_make('Tables', 'coincoin');
  for v_i in 1..12 loop perform t_add_solo(v_t, v_i); end loop;
  perform start_tournament(v_t, 'POULES_FINALES',
    '{"taille_poule": 3, "qualifies_par_poule": 2, "petite_finale": false, "tables": 2}');

  select count(*) into v_open from tournament_ties
   where tournament_id = v_t and table_number is not null and tournament_tie_is_open(status);
  perform t_assert(v_open = 2, '2 rencontres sur les 2 tables au lancement, vu ' || v_open);

  perform t_assert((
    select count(distinct group_id) from tournament_ties
     where tournament_id = v_t and table_number is not null and tournament_tie_is_open(status)
  ) = 2, 'les deux tables servent deux poules différentes');

  -- On joue uniquement ce qui est sur une table, comme en vrai : la rencontre
  -- lancée la première finit la première.
  loop
    select id into v_tie from tournament_ties
     where tournament_id = v_t and table_number is not null and tournament_tie_is_open(status)
     order by assigned_at, table_number limit 1;
    exit when v_tie is null;

    -- Jamais une équipe sur deux tables à la fois.
    perform t_assert(not exists (
      select 1 from tournament_ties x
        join tournament_ties y on y.tournament_id = x.tournament_id and y.id <> x.id
       where x.tournament_id = v_t
         and x.table_number is not null and tournament_tie_is_open(x.status)
         and y.table_number is not null and tournament_tie_is_open(y.status)
         and (y.entrant_a in (x.entrant_a, x.entrant_b) or y.entrant_b in (x.entrant_a, x.entrant_b))
    ), 'une équipe occupe deux tables');

    -- Les poules avancent de front : entre deux poules, jamais plus d'une
    -- rencontre lancée (sur une table ou terminée) d'écart.
    select max(n) - min(n) into v_spread from (
      select count(*) filter (where table_number is not null
                                 or status in ('TERMINE', 'FORFAIT')) as n
        from tournament_ties where tournament_id = v_t and phase = 'POULE'
       group by group_id) z;
    perform t_assert(v_spread <= 1, 'poules déséquilibrées, écart ' || v_spread);

    perform report_tie_result(v_tie, 'A');
    v_steps := v_steps + 1;
    exit when v_steps > 50;
  end loop;

  perform t_assert((select status from tournaments where id = v_t) = 'TERMINE',
                   'tournoi mené au bout uniquement via les tables');
  perform t_assert((select max(table_number) from tournament_ties where tournament_id = v_t) = 2,
                   'jamais plus de 2 tables');
  raise notice 'OK 12 : tables attribuées équitablement (% rencontres jouées)', v_steps;
end $$;

-- ============ 13. Correction en cascade, aperçu sans écriture ============
do $$
declare
  v_t uuid; v_i int; v_semi1 uuid; v_final uuid; v_petite uuid; v_m uuid;
  v_before jsonb; v_preview jsonb; v_detached int;
begin
  v_t := t_make('Cascade', 'fifachamp');
  for v_i in 1..4 loop perform t_add_solo(v_t, v_i); end loop;
  perform start_tournament(v_t, 'ELIM_SIMPLE', '{"petite_finale": true}');
  perform t_play_all(v_t);
  perform t_assert((select status from tournaments where id = v_t) = 'TERMINE', 'terminé');

  select id into v_semi1 from tournament_ties
   where tournament_id = v_t and round = 1 and position = 1;
  select id into v_final from tournament_ties
   where tournament_id = v_t and label = 'Finale';
  select id into v_petite from tournament_ties
   where tournament_id = v_t and label = 'Petite finale';
  select id into v_m from matches where tie_id = v_semi1;

  -- Aperçu : la demie change de vainqueur, finale et petite finale sautent.
  v_before := tournament_snapshot(v_t);
  v_preview := preview_match_correction(v_m, 'B', 0, 2);
  perform t_assert(tournament_snapshot(v_t) = v_before, 'l''aperçu a écrit en base');
  perform t_assert(jsonb_array_length(v_preview -> 'rencontres') = 3,
                   '3 rencontres impactées, vu ' || jsonb_array_length(v_preview -> 'rencontres'));
  perform t_assert(v_preview #>> '{tournoi,apres,status}' = 'EN_COURS',
                   'l''aperçu annonce la réouverture');

  -- Application : détacher (défaut).
  perform correct_match_result(v_m, 'B', 0, 2);
  perform t_assert((select status from tournament_ties where id = v_final) = 'A_REJOUER',
                   'finale à rejouer');
  perform t_assert((select status from tournament_ties where id = v_petite) = 'A_REJOUER',
                   'petite finale à rejouer (le perdant de la demie a changé)');
  select count(*) into v_detached from matches where tournament_id = v_t and tie_id is null;
  perform t_assert(v_detached = 2, '2 manches détachées mais conservées, vu ' || v_detached);
  perform t_assert((select status from tournaments where id = v_t) = 'EN_COURS', 'tournoi rouvert');
  perform t_assert((select winner_entrant_id from tournaments where id = v_t) is null,
                   'plus de vainqueur tant que la finale n''est pas rejouée');

  -- On rejoue : le tournoi se referme.
  perform t_play_all(v_t);
  perform t_assert((select status from tournaments where id = v_t) = 'TERMINE', 'refermé');
  raise notice 'OK 13 : correction en cascade, aperçu sans écriture';
end $$;

-- ============ 14. Correction du score seul : aucun impact ============
do $$
declare v_t uuid; v_i int; v_m uuid; v_preview jsonb;
begin
  v_t := t_make('Score seul', 'fifachamp');
  for v_i in 1..4 loop perform t_add_solo(v_t, v_i); end loop;
  perform start_tournament(v_t, 'ELIM_SIMPLE', '{"petite_finale": false}');
  perform t_play_all(v_t);
  select id into v_m from matches
   where tournament_id = v_t and tie_id = (
     select id from tournament_ties where tournament_id = v_t and round = 1 and position = 1);

  v_preview := preview_match_correction(v_m, 'A', 5, 0);
  perform t_assert(jsonb_array_length(v_preview -> 'rencontres') = 0,
                   'même vainqueur : rien ne bouge');
  perform correct_match_result(v_m, 'A', 5, 0);
  perform t_assert((select score_a from matches where id = v_m) = 5, 'score corrigé');
  perform t_assert((select status from tournaments where id = v_t) = 'TERMINE', 'reste terminé');
  raise notice 'OK 14 : correction de score sans cascade';
end $$;

-- ============ 15. Correction avec annulation des manches invalidées ============
do $$
declare v_t uuid; v_i int; v_m uuid; v_final uuid;
begin
  v_t := t_make('Annulation', 'fifachamp');
  for v_i in 1..4 loop perform t_add_solo(v_t, v_i); end loop;
  perform start_tournament(v_t, 'ELIM_SIMPLE', '{"petite_finale": false}');
  perform t_play_all(v_t);
  select id into v_final from tournament_ties where tournament_id = v_t and label = 'Finale';
  select id into v_m from matches
   where tie_id = (select id from tournament_ties where tournament_id = v_t and round = 1 and position = 2);

  perform correct_match_result(v_m, 'B', 0, 1, null, true);
  perform t_assert((select count(*) from matches where tournament_id = v_t and tie_id is null) = 0,
                   'rien de détaché : les manches invalidées sont supprimées');
  perform t_assert((select count(*) from matches where tie_id = v_final) = 0, 'finale vidée');
  perform t_assert((select status from tournament_ties where id = v_final) = 'A_REJOUER',
                   'finale à rejouer : elle avait été jouée, son résultat est invalidé');
  raise notice 'OK 15 : correction avec annulation';
end $$;

-- ============ 16. Round robin terminé : nouveau vainqueur ============
do $$
declare v_t uuid; v_a uuid; v_b uuid; v_c uuid; v_m uuid;
begin
  v_t := t_make('RR corrigé', 'fifachamp');
  v_a := t_add_solo(v_t, 1); v_b := t_add_solo(v_t, 2); v_c := t_add_solo(v_t, 3);
  perform start_tournament(v_t, 'ROUND_ROBIN', '{"rencontres": 1}');
  perform t_win(t_tie_between(v_t, v_a, v_b), v_a, 2, 0);
  perform t_win(t_tie_between(v_t, v_a, v_c), v_a, 2, 0);
  perform t_win(t_tie_between(v_t, v_b, v_c), v_b, 2, 0);
  perform t_assert((select winner_entrant_id from tournaments where id = v_t) = v_a, 'A gagne');

  -- A contre B est corrigé en faveur de B : B finit premier.
  perform t_correct_win(t_tie_between(v_t, v_a, v_b), v_b, 2, 0);
  perform t_assert((select status from tournaments where id = v_t) = 'TERMINE', 'toujours terminé');
  perform t_assert((select winner_entrant_id from tournaments where id = v_t) = v_b,
                   'B devient vainqueur');
  raise notice 'OK 16 : correction d''un round robin terminé';
end $$;

-- ============ 17. Poules + finales : la correction d'une poule requalifie ============
do $$
declare
  v_t uuid; v_i int; v_e uuid[] := array[]::uuid[]; v_g uuid; v_x uuid; v_y uuid; v_z uuid;
  v_final uuid;
begin
  v_t := t_make('Requalif', 'fifachamp');
  for v_i in 1..6 loop perform t_add_solo(v_t, v_i); end loop;
  perform start_tournament(v_t, 'POULES_FINALES',
    '{"taille_poule": 3, "qualifies_par_poule": 1, "petite_finale": false}');

  -- Poule A : X bat Y et Z, Y bat Z. L'autre poule se joue normalement.
  select id into v_g from tournament_groups where tournament_id = v_t and position = 1;
  select array_agg(e order by e) into v_e from (
    select distinct unnest(array[entrant_a, entrant_b]) e from tournament_ties where group_id = v_g
  ) z;
  v_x := v_e[1]; v_y := v_e[2]; v_z := v_e[3];
  perform t_win(t_tie_between(v_t, v_x, v_y), v_x, 1, 0);
  perform t_win(t_tie_between(v_t, v_x, v_z), v_x, 1, 0);
  perform t_win(t_tie_between(v_t, v_y, v_z), v_y, 1, 0);
  perform t_play_all(v_t);

  select id into v_final from tournament_ties where tournament_id = v_t and phase = 'ARBRE';
  perform t_assert(v_x in ((select entrant_a from tournament_ties where id = v_final),
                           (select entrant_b from tournament_ties where id = v_final)),
                   'X qualifié en finale');
  perform t_assert((select status from tournaments where id = v_t) = 'TERMINE', 'terminé');

  -- X contre Y corrigé : Y termine premier de la poule A et prend la place de X.
  perform t_correct_win(t_tie_between(v_t, v_x, v_y), v_y, 1, 0);

  perform t_assert(v_y in ((select entrant_a from tournament_ties where id = v_final),
                           (select entrant_b from tournament_ties where id = v_final)),
                   'Y requalifié à la place de X');
  perform t_assert(v_x not in ((select entrant_a from tournament_ties where id = v_final),
                               (select entrant_b from tournament_ties where id = v_final)),
                   'X sorti de la finale');
  perform t_assert((select status from tournament_ties where id = v_final) = 'A_REJOUER',
                   'finale à rejouer');
  perform t_assert((select status from tournaments where id = v_t) = 'EN_COURS', 'tournoi rouvert');
  raise notice 'OK 17 : requalification après correction d''une poule';
end $$;

-- ============ 18. Composition vivante : remplacement, départ, 2v1 ============
do $$
declare
  v_t uuid; v_e1 uuid; v_e2 uuid; v_tie uuid; v_m1 uuid; v_m2 uuid; v_out uuid; v_err text;
begin
  perform set_config('polyrank.uid', t_player(1)::text, true);
  insert into tournaments (game_id, name, created_by, team_size)
  values (t_game('fifachamp'), 'Effectifs', t_player(1), 2) returning id into v_t;
  insert into tournament_entrants (tournament_id, label) values (v_t, 'Duo 1') returning id into v_e1;
  insert into tournament_entrant_players (entrant_id, tournament_id, profile_id)
  values (v_e1, v_t, t_player(1)), (v_e1, v_t, t_player(2));
  insert into tournament_entrants (tournament_id, label) values (v_t, 'Duo 2') returning id into v_e2;
  insert into tournament_entrant_players (entrant_id, tournament_id, profile_id)
  values (v_e2, v_t, t_player(3)), (v_e2, v_t, t_player(4));
  perform start_tournament(v_t, 'ELIM_SIMPLE', '{"petite_finale": false, "best_of_par_tour": {"0": 3}}');
  select id into v_tie from tournament_ties where tournament_id = v_t;

  -- J2 remplacé par J5 dans le duo 1.
  select id into v_out from tournament_entrant_players where entrant_id = v_e1 and profile_id = t_player(2);
  perform change_entrant_lineup(v_e1, v_out, t_player(5), null);
  v_m1 := report_tie_result(v_tie,
    case when (select entrant_a from tournament_ties where id = v_tie) = v_e1 then 'A' else 'B' end,
    case when (select entrant_a from tournament_ties where id = v_tie) = v_e1 then 2 else 0 end,
    case when (select entrant_a from tournament_ties where id = v_tie) = v_e1 then 0 else 2 end);
  perform t_assert(exists (select 1 from match_participants where match_id = v_m1 and profile_id = t_player(5)),
                   'le remplaçant joue la manche suivante');
  perform t_assert(not exists (select 1 from match_participants where match_id = v_m1 and profile_id = t_player(2)),
                   'le joueur sorti ne joue plus');

  -- J4 quitte le duo 2 sans remplaçant : la manche suivante est un 2v1.
  select id into v_out from tournament_entrant_players where entrant_id = v_e2 and profile_id = t_player(4);
  perform change_entrant_lineup(v_e2, v_out, null, null);
  -- Le duo 2 gagne cette manche : 1-1, la série continue.
  v_m2 := report_tie_result(v_tie,
    case when (select entrant_a from tournament_ties where id = v_tie) = v_e2 then 'A' else 'B' end,
    case when (select entrant_a from tournament_ties where id = v_tie) = v_e2 then 1 else 0 end,
    case when (select entrant_a from tournament_ties where id = v_tie) = v_e2 then 0 else 1 end);
  perform t_assert((select status from tournament_ties where id = v_tie) = 'EN_COURS', '1-1 en BO3');
  perform t_assert((select format from matches where id = v_m2) in ('2V1', '1V2'),
                   'manche en 2v1, vu ' || (select format from matches where id = v_m2));
  perform t_assert((select count(*) from match_participants where match_id = v_m1) = 4,
                   'la manche déjà jouée garde ses 4 joueurs');

  -- Garde-fous : pas plus que la taille d'équipe, jamais zéro joueur.
  begin
    perform change_entrant_lineup(v_e1, null, t_player(6), null);
    raise exception 'ASSERT: 3 joueurs acceptés dans un duo';
  exception when others then
    v_err := sqlerrm;
    perform t_assert(v_err like '%au plus%', 'mauvaise erreur : ' || v_err);
  end;
  begin
    select id into v_out from tournament_entrant_players
     where entrant_id = v_e2 and left_at is null;
    perform change_entrant_lineup(v_e2, v_out, null, null);
    raise exception 'ASSERT: équipe vidée';
  exception when others then
    v_err := sqlerrm;
    perform t_assert(v_err like '%au moins un joueur%', 'mauvaise erreur : ' || v_err);
  end;
  raise notice 'OK 18 : remplacement, départ et 2v1';
end $$;

-- ============ 19. Abandon d'une équipe ============
do $$
declare v_t uuid; v_a uuid; v_b uuid; v_c uuid; v_d uuid; v_first uuid;
begin
  v_t := t_make('Abandon', 'coincoin');
  v_a := t_add_solo(v_t, 1); v_b := t_add_solo(v_t, 2);
  v_c := t_add_solo(v_t, 3); v_d := t_add_solo(v_t, 4);
  perform start_tournament(v_t, 'ROUND_ROBIN', '{"rencontres": 1}');

  -- A joue et gagne une rencontre, puis abandonne.
  perform t_win(t_tie_between(v_t, v_a, v_b), v_a, 0, 0);
  perform abandon_entrant(v_a, 'Parti plus tôt');

  perform t_assert((select status from tournament_ties where id = t_tie_between(v_t, v_a, v_b)) = 'TERMINE',
                   'la rencontre déjà jouée reste acquise');
  perform t_assert((select status from tournament_ties where id = t_tie_between(v_t, v_a, v_c)) = 'FORFAIT',
                   'rencontre à venir : forfait');
  perform t_assert((select winner_entrant_id from tournament_ties where id = t_tie_between(v_t, v_a, v_c)) = v_c,
                   'l''adversaire gagne par forfait');
  perform t_assert((select count(*) from matches where tie_id = t_tie_between(v_t, v_a, v_d)) = 0,
                   'un forfait ne crée pas de match');

  perform t_play_all(v_t);
  perform t_assert((select status from tournaments where id = v_t) = 'TERMINE', 'tournoi fini');
  perform t_assert((
    select s.status from tournament_groups g, tournament_group_standings(g.id) s
     where g.tournament_id = v_t and s.entrant_id = v_a) = 'ABANDON',
    'l''équipe reste au classement, marquée abandon');
  raise notice 'OK 19 : abandon d''une équipe';
end $$;

-- ============ 20. Noms uniques dans un tournoi ============
do $$
declare v_t uuid; v_e uuid;
begin
  v_t := t_make('Noms', 'coincoin');
  insert into tournament_entrants (tournament_id, label) values (v_t, 'Les Canards');
  begin
    insert into tournament_entrants (tournament_id, label) values (v_t, '  les canards ');
    raise exception 'ASSERT: nom d''équipe en double accepté';
  exception when unique_violation then null;
  end;

  insert into tournament_entrants (tournament_id) values (v_t) returning id into v_e;
  insert into tournament_entrant_players (entrant_id, tournament_id, guest_name) values (v_e, v_t, 'Bob');
  insert into tournament_entrants (tournament_id) values (v_t) returning id into v_e;
  begin
    insert into tournament_entrant_players (entrant_id, tournament_id, guest_name) values (v_e, v_t, 'BOB');
    raise exception 'ASSERT: invité en double accepté';
  exception when unique_violation then null;
  end;
  raise notice 'OK 20 : noms d''équipe et d''invité uniques';
end $$;

-- ============ 21. Poules de 5 et de 6, qualifiés jusqu'à n - 1 ============
do $$
declare v_t uuid; v_i int; v_sizes int[]; v_q int;
begin
  -- 12 équipes en poules de 6, 5 qualifiés par poule : arbre à 10 (6 exemptés).
  v_t := t_make('Poules de 6', 'coincoin');
  for v_i in 1..12 loop perform t_add_solo(v_t, v_i); end loop;
  perform start_tournament(v_t, 'POULES_FINALES',
    '{"taille_poule": 6, "qualifies_par_poule": 5, "petite_finale": false}');

  select array_agg(n order by n) into v_sizes from (
    select count(distinct e) as n
      from tournament_ties t, unnest(array[t.entrant_a, t.entrant_b]) e
     where t.tournament_id = v_t and t.phase = 'POULE'
     group by t.group_id) z;
  perform t_assert(v_sizes = array[6, 6], '2 poules de 6, vu ' || v_sizes::text);
  perform t_assert((select count(*) from tournament_ties
                     where tournament_id = v_t and phase = 'POULE') = 30,
                   '2 x 15 rencontres de poule');

  perform t_play_all(v_t);
  select count(distinct e) into v_q
    from tournament_ties t, unnest(array[t.entrant_a, t.entrant_b]) e
   where t.tournament_id = v_t and t.phase = 'ARBRE' and t.round = 1;
  perform t_assert(v_q = 10, '10 qualifiés dans l''arbre, vu ' || v_q);
  perform t_assert((select status from tournaments where id = v_t) = 'TERMINE', 'terminé');

  -- 10 équipes en poules de 5, 4 qualifiés par poule : arbre à 8.
  v_t := t_make('Poules de 5', 'coincoin');
  for v_i in 1..10 loop perform t_add_solo(v_t, v_i); end loop;
  perform start_tournament(v_t, 'POULES_FINALES',
    '{"taille_poule": 5, "qualifies_par_poule": 4, "petite_finale": true}');
  perform t_play_all(v_t);
  perform t_assert((select count(*) from tournament_ties
                     where tournament_id = v_t and phase = 'ARBRE') = 8,
                   'arbre à 8 : 7 cases + petite finale');
  perform t_assert((select status from tournaments where id = v_t) = 'TERMINE', 'terminé');
  raise notice 'OK 21 : poules de 5 et de 6, qualifiés jusqu''à n - 1';
end $$;

-- ============ 22. Pas plus de n - 1 qualifiés dans la plus petite poule ============
do $$
declare v_t uuid; v_i int; v_err text;
begin
  -- 10 équipes en poules de 3 : 3 poules (4, 3, 3), donc 2 qualifiés au plus.
  v_t := t_make('Trop de qualifiés', 'coincoin');
  for v_i in 1..10 loop perform t_add_solo(v_t, v_i); end loop;
  begin
    perform start_tournament(v_t, 'POULES_FINALES',
      '{"taille_poule": 3, "qualifies_par_poule": 3}');
    raise exception 'ASSERT: 3 qualifiés acceptés dans une poule de 3';
  exception when others then
    v_err := sqlerrm;
    perform t_assert(v_err like 'Au plus 2 qualifié%', 'mauvaise erreur : ' || v_err);
  end;
  perform start_tournament(v_t, 'POULES_FINALES', '{"taille_poule": 3, "qualifies_par_poule": 2}');
  raise notice 'OK 22 : limite de qualifiés par poule';
end $$;

-- ============ 23. Aucun format refusé parce que trop long ============
do $$
declare v_t uuid; v_i int;
begin
  -- 16 équipes toutes contre toutes : 120 rencontres, autrefois refusé.
  v_t := t_make('Marathon', 'coincoin');
  for v_i in 1..16 loop perform t_add_solo(v_t, v_i); end loop;
  perform start_tournament(v_t, 'ROUND_ROBIN', '{"rencontres": 1}');
  perform t_assert((select count(*) from tournament_ties where tournament_id = v_t) = 120,
                   '120 rencontres générées');
  raise notice 'OK 23 : un tournoi long est accepté (120 rencontres)';
end $$;

-- ============ 24. Barrage, tous jouent : 3 poules de 5, 2 qualifiés ============
-- 6 qualifiés pour un arbre à 8 : les trois 3e et un 4e jouent deux barrages.
-- Les trois 4e sont à égalité parfaite entre poules : match d'appui.
do $$
declare
  v_t uuid; v_i int; v_appui uuid; v_thirds uuid[]; v_fourth uuid; v_barragists uuid[];
begin
  v_t := t_make('Barrage', 'coincoin');
  for v_i in 1..15 loop perform t_add_solo(v_t, v_i); end loop;
  perform start_tournament(v_t, 'POULES_FINALES',
    '{"taille_poule": 5, "qualifies_par_poule": 2, "petite_finale": false, "barrage": true}');
  perform t_play_phase(v_t, 'POULE');

  select id into v_appui from tournament_groups
   where tournament_id = v_t and kind = 'APPUI' and parent_group_id is null;
  perform t_assert(v_appui is not null, 'appui entre poules pour la place de 4e');
  perform t_assert((select array_length(members, 1) from tournament_groups where id = v_appui) = 3,
                   'les trois 4e en mini-poule d''appui');
  perform t_assert(not exists (select 1 from tournament_ties where tournament_id = v_t and phase = 'ARBRE'),
                   'l''arbre attend le match d''appui');

  perform t_play_phase(v_t, 'APPUI');
  select entrant_id into v_fourth from tournament_group_standings(v_appui) where rank = 1;

  select array_agg(r.entrant_id) into v_thirds
    from tournament_groups g, tournament_group_ranking(g.id) r
   where g.tournament_id = v_t and g.kind = 'POULE' and r.rank = 3;
  select array_agg(e) into v_barragists
    from tournament_ties t, unnest(array[t.entrant_a, t.entrant_b]) e
   where t.tournament_id = v_t and t.phase = 'ARBRE' and t.round = 1
     and t.entrant_a is not null and t.entrant_b is not null;

  perform t_assert((select array_agg(label order by label) from tournament_ties
                     where tournament_id = v_t and phase = 'ARBRE' and round = 1
                       and entrant_a is not null and entrant_b is not null)
                   = array['Barrage 1', 'Barrage 2'], 'deux barrages');
  perform t_assert(v_barragists @> v_thirds, 'aucun 3e qualifié d''office : tous jouent');
  perform t_assert(v_fourth = any(v_barragists), 'le vainqueur de l''appui des 4e joue le barrage');
  perform t_assert(not exists (
    select 1 from tournament_ties t
     where t.tournament_id = v_t and t.phase = 'ARBRE' and t.round = 1
       and t.entrant_a is not null and t.entrant_b is not null
       and t_poule_of(t.entrant_a) = t_poule_of(t.entrant_b)
  ), 'aucun barrage ne rejoue un match de poule');
  perform t_assert((select count(*) from tournament_ties where tournament_id = v_t
                     and phase = 'ARBRE' and round = 2) = 4, '4 quarts de finale');

  perform t_play_all(v_t);
  perform t_assert((select status from tournaments where id = v_t) = 'TERMINE', 'terminé');
  raise notice 'OK 24 : barrage, tous jouent (3e + meilleur 4e après appui)';
end $$;

-- ============ 25. Barrage : 5 poules, 1 qualifié, trois barrages ============
do $$
declare v_t uuid; v_i int; v_labels text[];
begin
  -- 5 qualifiés pour un arbre à 8 : les cinq 2e et un 3e jouent trois barrages.
  v_t := t_make('Trois barrages', 'coincoin');
  for v_i in 1..15 loop perform t_add_solo(v_t, v_i); end loop;
  perform start_tournament(v_t, 'POULES_FINALES',
    '{"taille_poule": 3, "qualifies_par_poule": 1, "petite_finale": false, "barrage": true}');
  perform t_play_phase(v_t, 'POULE');
  perform t_play_phase(v_t, 'APPUI');   -- les cinq 3e, à égalité parfaite

  select array_agg(label order by label) into v_labels from tournament_ties
   where tournament_id = v_t and phase = 'ARBRE' and round = 1
     and entrant_a is not null and entrant_b is not null;
  perform t_assert(v_labels = array['Barrage 1', 'Barrage 2', 'Barrage 3'],
                   '3 barrages, vu ' || coalesce(v_labels::text, 'aucun'));
  perform t_play_all(v_t);
  perform t_assert((select status from tournaments where id = v_t) = 'TERMINE', 'terminé');
  raise notice 'OK 25 : trois barrages (5 poules, 1 qualifié)';
end $$;

-- ============ 26. Barrage impossible : exemptés classiques ============
do $$
declare v_t uuid; v_i int;
begin
  -- 5 poules de 3, 2 qualifiés = 10 : il manquerait 6 places pour seulement 5 3e.
  v_t := t_make('Barrage impossible', 'coincoin');
  for v_i in 1..15 loop perform t_add_solo(v_t, v_i); end loop;
  perform start_tournament(v_t, 'POULES_FINALES',
    '{"taille_poule": 3, "qualifies_par_poule": 2, "petite_finale": false, "barrage": true}');
  perform t_play_phase(v_t, 'POULE');
  perform t_assert(not exists (select 1 from tournament_ties where tournament_id = v_t
                                and label like 'Barrage%'), 'pas de barrage');
  perform t_assert((select count(distinct e) from tournament_ties t,
                      unnest(array[t.entrant_a, t.entrant_b]) e
                     where t.tournament_id = v_t and t.phase = 'ARBRE') = 10,
                   'les 10 qualifiés directs, avec exemptés');
  raise notice 'OK 26 : barrage impossible, exemptés classiques';
end $$;

-- ============ 27. Barrage : une correction de poule garde la structure ============
do $$
declare v_t uuid; v_i int; v_a uuid; v_b uuid; v_ties_before int;
begin
  v_t := t_make('Barrage corrigé', 'coincoin');
  for v_i in 1..15 loop perform t_add_solo(v_t, v_i); end loop;
  perform start_tournament(v_t, 'POULES_FINALES',
    '{"taille_poule": 5, "qualifies_par_poule": 2, "petite_finale": false, "barrage": true}');
  perform t_play_phase(v_t, 'POULE');
  perform t_play_phase(v_t, 'APPUI');
  select count(*) into v_ties_before from tournament_ties where tournament_id = v_t and phase = 'ARBRE';

  -- On inverse la rencontre entre le 3e et le 4e de la poule A.
  select s3.entrant_id, s4.entrant_id into v_a, v_b
    from tournament_groups g
    join lateral tournament_group_ranking(g.id) s3 on s3.rank = 3
    join lateral tournament_group_ranking(g.id) s4 on s4.rank = 4
   where g.tournament_id = v_t and g.kind = 'POULE' and g.position = 1;
  perform t_correct_win(t_tie_between(v_t, v_a, v_b), v_b, 0, 0);

  perform t_assert((select count(*) from tournament_ties where tournament_id = v_t and phase = 'ARBRE')
                   = v_ties_before, 'même arbre');
  perform t_assert((select count(*) from tournament_ties where tournament_id = v_t and phase = 'ARBRE'
                     and round = 1 and entrant_a is not null and entrant_b is not null) = 2,
                   'toujours deux barrages');
  raise notice 'OK 27 : barrage stable après correction de poule';
end $$;

-- ============ 28. Découpage : des poules proches de la taille visée ============
do $$
declare v_t uuid; v_i int; v_sizes int[];
begin
  -- 15 équipes en « poules de 6 » : 3 poules de 5, et non 2 poules de 8 et 7.
  v_t := t_make('Découpage', 'coincoin');
  for v_i in 1..15 loop perform t_add_solo(v_t, v_i); end loop;
  perform start_tournament(v_t, 'POULES_FINALES', '{"taille_poule": 6, "qualifies_par_poule": 2}');
  select array_agg(n order by n) into v_sizes from (
    select count(distinct e) as n
      from tournament_ties t, unnest(array[t.entrant_a, t.entrant_b]) e
     where t.tournament_id = v_t and t.phase = 'POULE' group by t.group_id) z;
  perform t_assert(v_sizes = array[5, 5, 5], '3 poules de 5, vu ' || v_sizes::text);
  raise notice 'OK 28 : découpage au plus près de la taille visée';
end $$;

-- ============ 29. Autant de 3e que de places : les 4e contre les 5e ============
do $$
declare v_t uuid; v_i int;
begin
  -- 12 équipes, 2 poules de 6, 3 qualifiés = 6 pour un arbre à 8. Il manque
  -- 2 places : les deux 4e et les deux 5e jouent deux barrages croisés.
  v_t := t_make('Barrage 4e-5e', 'coincoin');
  for v_i in 1..12 loop perform t_add_solo(v_t, v_i); end loop;
  perform start_tournament(v_t, 'POULES_FINALES',
    '{"taille_poule": 6, "qualifies_par_poule": 3, "petite_finale": false, "barrage": true}');
  perform t_play_phase(v_t, 'POULE');

  perform t_assert(not exists (select 1 from tournament_groups where tournament_id = v_t and kind = 'APPUI'),
                   'aucun appui : les quatre barragistes sont tous pris');
  perform t_assert((select count(*) from tournament_ties where tournament_id = v_t and phase = 'ARBRE'
                     and round = 1 and entrant_a is not null and entrant_b is not null) = 2,
                   'deux barrages');
  perform t_assert(not exists (
    select 1 from tournament_ties t
     where t.tournament_id = v_t and t.phase = 'ARBRE' and t.round = 1
       and t.entrant_a is not null and t.entrant_b is not null
       and t_poule_of(t.entrant_a) = t_poule_of(t.entrant_b)
  ), 'barrages croisés entre les deux poules');
  raise notice 'OK 29 : 4e contre 5e, barrages croisés';
end $$;

-- ============ 30. Égalité en cercle dans une poule de 5 ============
-- A gagne tout, E perd tout, B bat C, C bat D, D bat B : B, C et D ont 2V 2D
-- et 1 victoire chacun en confrontation directe. La différence de buts
-- départage en FifaChamp ; en CoinCoin (sans score), l'Elo au lancement.
do $$
declare v_t uuid; v_e uuid[]; v_i int; v_game text; v_order text;
begin
  foreach v_game in array array['coincoin', 'fifachamp'] loop
    v_e := array[]::uuid[];
    v_t := t_make('Cercle ' || v_game, v_game);
    for v_i in 1..5 loop v_e := v_e || t_add_solo(v_t, v_i); end loop;
    perform start_tournament(v_t, 'ROUND_ROBIN', '{}');
    -- Elo au lancement : C > D > B.
    update tournament_entrants set seed_rating = case id
      when v_e[2] then 1000 when v_e[3] then 1100 when v_e[4] then 1050 else seed_rating end
     where tournament_id = v_t;
    for v_i in 2..5 loop perform t_win(t_tie_between(v_t, v_e[1], v_e[v_i]), v_e[1], 2, 0); end loop;
    for v_i in 2..4 loop perform t_win(t_tie_between(v_t, v_e[v_i], v_e[5]), v_e[v_i], 2, 0); end loop;
    -- Différences de buts en FifaChamp : C +2, B 0, D -2.
    perform t_win(t_tie_between(v_t, v_e[2], v_e[3]), v_e[2], 1, 0);
    perform t_win(t_tie_between(v_t, v_e[3], v_e[4]), v_e[3], 3, 0);
    perform t_win(t_tie_between(v_t, v_e[4], v_e[2]), v_e[4], 2, 1);

    select string_agg(case s.entrant_id when v_e[1] then 'A' when v_e[2] then 'B'
                        when v_e[3] then 'C' when v_e[4] then 'D' else 'E' end, '' order by s.rank)
      into v_order
      from tournament_groups g, tournament_group_standings(g.id) s where g.tournament_id = v_t;
    perform t_assert(v_order = case v_game when 'coincoin' then 'ACDBE' else 'ACBDE' end,
                     v_game || ' : ordre attendu ' ||
                     case v_game when 'coincoin' then 'ACDBE' else 'ACBDE' end || ', vu ' || v_order);
  end loop;
  raise notice 'OK 30 : égalité en cercle (Elo en CoinCoin, différence de buts en FifaChamp)';
end $$;

-- ============ 31. Égalité parfaite à la frontière des qualifiés : match d'appui ============
-- Poule de 5 : A gagne tout, E perd tout, B > C > D > B. Avec 2 qualifiés,
-- B, C et D se disputent la 2e place : mini-poule d'appui, la phase finale
-- attend. D gagne l'appui : D est 2e, puis B, puis C.
do $$
declare
  v_t uuid; v_i int; v_g uuid; v_m uuid[]; v_a uuid; v_b uuid; v_c uuid; v_d uuid; v_e uuid;
  v_appui uuid; v_order uuid[];
begin
  v_t := t_make('Appui qualification', 'coincoin');
  for v_i in 1..10 loop perform t_add_solo(v_t, v_i); end loop;
  perform start_tournament(v_t, 'POULES_FINALES',
    '{"taille_poule": 5, "qualifies_par_poule": 2, "petite_finale": false}');

  select id into v_g from tournament_groups where tournament_id = v_t and position = 1;
  select array_agg(e order by e) into v_m from (
    select distinct unnest(array[entrant_a, entrant_b]) e from tournament_ties where group_id = v_g) z;
  v_a := v_m[1]; v_b := v_m[2]; v_c := v_m[3]; v_d := v_m[4]; v_e := v_m[5];

  perform t_win(t_tie_between(v_t, v_a, v_b), v_a, 0, 0);
  perform t_win(t_tie_between(v_t, v_a, v_c), v_a, 0, 0);
  perform t_win(t_tie_between(v_t, v_a, v_d), v_a, 0, 0);
  perform t_win(t_tie_between(v_t, v_a, v_e), v_a, 0, 0);
  perform t_win(t_tie_between(v_t, v_b, v_e), v_b, 0, 0);
  perform t_win(t_tie_between(v_t, v_c, v_e), v_c, 0, 0);
  perform t_win(t_tie_between(v_t, v_d, v_e), v_d, 0, 0);
  perform t_win(t_tie_between(v_t, v_b, v_c), v_b, 0, 0);
  perform t_win(t_tie_between(v_t, v_c, v_d), v_c, 0, 0);
  perform t_win(t_tie_between(v_t, v_d, v_b), v_d, 0, 0);
  perform t_play_phase(v_t, 'POULE');   -- l'autre poule

  select id into v_appui from tournament_groups
   where tournament_id = v_t and kind = 'APPUI' and parent_group_id = v_g;
  perform t_assert(v_appui is not null, 'mini-poule d''appui créée');
  perform t_assert((select members from tournament_groups where id = v_appui)
                   = (select array_agg(x order by x) from unnest(array[v_b, v_c, v_d]) x),
                   'B, C et D en appui');
  perform t_assert((select count(*) from tournament_ties where group_id = v_appui) = 3, '3 matchs d''appui');
  perform t_assert(not exists (select 1 from tournament_ties where tournament_id = v_t and phase = 'ARBRE'),
                   'la phase finale attend l''appui');

  perform t_appui_win(v_t, v_d, v_b);
  perform t_appui_win(v_t, v_d, v_c);
  perform t_appui_win(v_t, v_b, v_c);

  select array_agg(entrant_id order by rank) into v_order from tournament_group_ranking(v_g);
  perform t_assert(v_order = array[v_a, v_d, v_b, v_c, v_e], 'classement A, D, B, C, E après appui');
  perform t_assert(exists (select 1 from tournament_ties where tournament_id = v_t and phase = 'ARBRE'
                            and v_d in (entrant_a, entrant_b)), 'D qualifié');
  perform t_assert(not exists (select 1 from tournament_ties where tournament_id = v_t and phase = 'ARBRE'
                                and (v_b in (entrant_a, entrant_b) or v_c in (entrant_a, entrant_b))),
                   'B et C éliminés');
  raise notice 'OK 31 : match d''appui pour une qualification';
end $$;

-- ============ 32. L'appui finit lui-même en cercle : l'Elo tranche ============
do $$
declare
  v_t uuid; v_i int; v_g uuid; v_m uuid[]; v_a uuid; v_b uuid; v_c uuid; v_d uuid; v_e uuid;
begin
  v_t := t_make('Appui en cercle', 'coincoin');
  for v_i in 1..10 loop perform t_add_solo(v_t, v_i); end loop;
  perform start_tournament(v_t, 'POULES_FINALES',
    '{"taille_poule": 5, "qualifies_par_poule": 2, "petite_finale": false}');
  select id into v_g from tournament_groups where tournament_id = v_t and position = 1;
  select array_agg(e order by e) into v_m from (
    select distinct unnest(array[entrant_a, entrant_b]) e from tournament_ties where group_id = v_g) z;
  v_a := v_m[1]; v_b := v_m[2]; v_c := v_m[3]; v_d := v_m[4]; v_e := v_m[5];
  update tournament_entrants set seed_rating = case id
    when v_b then 1000 when v_c then 1100 when v_d then 1050 else seed_rating end
   where tournament_id = v_t;

  perform t_win(t_tie_between(v_t, v_a, v_b), v_a, 0, 0);
  perform t_win(t_tie_between(v_t, v_a, v_c), v_a, 0, 0);
  perform t_win(t_tie_between(v_t, v_a, v_d), v_a, 0, 0);
  perform t_win(t_tie_between(v_t, v_a, v_e), v_a, 0, 0);
  perform t_win(t_tie_between(v_t, v_b, v_e), v_b, 0, 0);
  perform t_win(t_tie_between(v_t, v_c, v_e), v_c, 0, 0);
  perform t_win(t_tie_between(v_t, v_d, v_e), v_d, 0, 0);
  perform t_win(t_tie_between(v_t, v_b, v_c), v_b, 0, 0);
  perform t_win(t_tie_between(v_t, v_c, v_d), v_c, 0, 0);
  perform t_win(t_tie_between(v_t, v_d, v_b), v_d, 0, 0);
  perform t_play_phase(v_t, 'POULE');

  -- Le même cercle en appui.
  perform t_appui_win(v_t, v_b, v_c);
  perform t_appui_win(v_t, v_c, v_d);
  perform t_appui_win(v_t, v_d, v_b);

  perform t_assert((select count(*) from tournament_groups where tournament_id = v_t and kind = 'APPUI') = 1,
                   'pas d''appui d''appui');
  perform t_assert((select entrant_id from tournament_group_ranking(v_g) where rank = 2) = v_c,
                   'C, meilleur Elo au lancement, prend la 2e place');
  perform t_assert(exists (select 1 from tournament_ties where tournament_id = v_t and phase = 'ARBRE'),
                   'la phase finale démarre');
  raise notice 'OK 32 : appui en cercle, l''Elo tranche';
end $$;

-- ============ 33. Toutes contre toutes : égalité parfaite pour le titre ============
do $$
declare v_t uuid; v_a uuid; v_b uuid; v_c uuid;
begin
  v_t := t_make('Titre en cercle', 'coincoin');
  v_a := t_add_solo(v_t, 1); v_b := t_add_solo(v_t, 2); v_c := t_add_solo(v_t, 3);
  perform start_tournament(v_t, 'ROUND_ROBIN', '{}');
  perform t_win(t_tie_between(v_t, v_a, v_b), v_a, 0, 0);
  perform t_win(t_tie_between(v_t, v_b, v_c), v_b, 0, 0);
  perform t_win(t_tie_between(v_t, v_c, v_a), v_c, 0, 0);

  perform t_assert((select status from tournaments where id = v_t) = 'EN_COURS',
                   'pas de vainqueur tant que l''appui n''est pas joué');
  perform t_assert((select stake from tournament_groups where tournament_id = v_t and kind = 'APPUI') = 'Titre',
                   'appui pour le titre');

  perform t_appui_win(v_t, v_b, v_a);
  perform t_appui_win(v_t, v_b, v_c);
  perform t_appui_win(v_t, v_a, v_c);
  perform t_assert((select status from tournaments where id = v_t) = 'TERMINE', 'terminé');
  perform t_assert((select winner_entrant_id from tournaments where id = v_t) = v_b,
                   'B remporte l''appui et le titre');
  raise notice 'OK 33 : appui pour le titre';
end $$;

-- ============ 34. Exemptés : les meilleurs au bilan, pas à la lettre de poule ============
-- 3 poules de 4, 2 qualifiés : 6 équipes, 2 exemptés. Le 1er de la poule A
-- a perdu un match (2V 1D), ceux des poules B et C n'ont rien perdu : ce
-- sont eux qui sont exemptés, pas le 1er de A.
do $$
declare
  v_t uuid; v_i int; v_g uuid; v_m uuid[]; v_w uuid; v_x uuid; v_y uuid; v_z uuid; v_firsts uuid[];
begin
  v_t := t_make('Exemptés au bilan', 'coincoin');
  for v_i in 1..12 loop perform t_add_solo(v_t, v_i); end loop;
  perform start_tournament(v_t, 'POULES_FINALES',
    '{"taille_poule": 4, "qualifies_par_poule": 2, "petite_finale": false}');

  select id into v_g from tournament_groups where tournament_id = v_t and position = 1;
  select array_agg(e order by e) into v_m from (
    select distinct unnest(array[entrant_a, entrant_b]) e from tournament_ties where group_id = v_g) z;
  v_w := v_m[1]; v_x := v_m[2]; v_y := v_m[3]; v_z := v_m[4];
  perform t_win(t_tie_between(v_t, v_w, v_x), v_w, 0, 0);
  perform t_win(t_tie_between(v_t, v_w, v_y), v_w, 0, 0);
  perform t_win(t_tie_between(v_t, v_z, v_w), v_z, 0, 0);
  perform t_win(t_tie_between(v_t, v_x, v_y), v_x, 0, 0);
  perform t_win(t_tie_between(v_t, v_x, v_z), v_x, 0, 0);
  perform t_win(t_tie_between(v_t, v_y, v_z), v_y, 0, 0);
  perform t_play_phase(v_t, 'POULE');

  perform t_assert((select entrant_id from tournament_group_ranking(v_g) where rank = 1) = v_w,
                   'W est 1er de la poule A');
  select array_agg(r.entrant_id) into v_firsts
    from tournament_groups g, tournament_group_ranking(g.id) r
   where g.tournament_id = v_t and g.kind = 'POULE' and g.position > 1 and r.rank = 1;

  -- Les exemptés : une case de premier tour avec une seule équipe.
  perform t_assert((select array_agg(coalesce(entrant_a, entrant_b) order by coalesce(entrant_a, entrant_b))
                      from tournament_ties
                     where tournament_id = v_t and phase = 'ARBRE' and round = 1
                       and (entrant_a is null) <> (entrant_b is null))
                   = (select array_agg(x order by x) from unnest(v_firsts) x),
                   'exemptés : les 1ers des poules B et C, invaincus');
  perform t_assert(exists (select 1 from tournament_ties
                            where tournament_id = v_t and phase = 'ARBRE' and round = 1
                              and entrant_a is not null and entrant_b is not null
                              and v_w in (entrant_a, entrant_b)),
                   'le 1er de A, moins bon bilan, joue le premier tour');
  perform t_assert(not exists (
    select 1 from tournament_ties t
     where t.tournament_id = v_t and t.phase = 'ARBRE' and t.round = 1
       and t.entrant_a is not null and t.entrant_b is not null
       and t_poule_of(t.entrant_a) = t_poule_of(t.entrant_b)
  ), 'aucun match de poule rejoué au premier tour');
  raise notice 'OK 34 : exemptés donnés au meilleur bilan entre poules';
end $$;

-- ============ 35. Le choix « exemptés » est respecté ============
do $$
declare v_t uuid; v_i int; v_thirds uuid[];
begin
  -- 3 poules de 5, 2 qualifiés : un barrage serait possible, l'organisateur
  -- choisit les exemptés. Aucun 3e dans l'arbre, et pas de « Barrage ».
  v_t := t_make('Choix exemptés', 'coincoin');
  for v_i in 1..15 loop perform t_add_solo(v_t, v_i); end loop;
  perform start_tournament(v_t, 'POULES_FINALES',
    '{"taille_poule": 5, "qualifies_par_poule": 2, "petite_finale": false, "barrage": false}');
  perform t_assert(not (select (params ->> 'barrage')::boolean from tournaments where id = v_t),
                   'le choix « exemptés » est enregistré tel quel');
  perform t_play_phase(v_t, 'POULE');

  select array_agg(r.entrant_id) into v_thirds
    from tournament_groups g, tournament_group_ranking(g.id) r
   where g.tournament_id = v_t and g.kind = 'POULE' and r.rank = 3;
  perform t_assert(not exists (select 1 from tournament_ties t, unnest(array[t.entrant_a, t.entrant_b]) e
                                where t.tournament_id = v_t and t.phase = 'ARBRE' and e = any(v_thirds)),
                   'aucun 3e dans l''arbre');
  perform t_assert(not exists (select 1 from tournament_ties where tournament_id = v_t and label like 'Barrage%'),
                   'pas de libellé Barrage');
  perform t_assert((select count(*) from tournament_ties where tournament_id = v_t and phase = 'ARBRE'
                     and round = 1 and (entrant_a is null) <> (entrant_b is null)) = 2, '2 exemptés');

  -- Élimination directe à 6 : un premier tour avec exemptés, pas un barrage.
  v_t := t_make('Élim exemptés', 'coincoin');
  for v_i in 1..6 loop perform t_add_solo(v_t, v_i); end loop;
  perform start_tournament(v_t, 'ELIM_SIMPLE', '{"petite_finale": false}');
  perform t_assert(not exists (select 1 from tournament_ties where tournament_id = v_t and label like 'Barrage%'),
                   'élimination directe : pas de libellé Barrage');
  raise notice 'OK 35 : le choix « exemptés » est respecté';
end $$;

select 'TOUS LES TESTS PASSENT' as resultat;
