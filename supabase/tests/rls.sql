-- =====================================================================
-- Tests des droits d'accès : policies RLS et GRANT/REVOKE
--
-- Avec Supabase, le navigateur parle directement à la base (clé `anon`) :
-- ces règles sont la vraie barrière de sécurité. Les autres suites tournent
-- en `postgres`, qui ignore la RLS ; celle-ci rejoue des requêtes sous les
-- rôles de l'API (`anon`, `authenticated`), comme le ferait un client.
--
-- Chaque « interdit » est vérifié à côté d'un « autorisé » sur la même
-- table : sans ce témoin, une requête refusée pour une autre raison (droit
-- manquant dans le bouchon, faute de frappe) ferait passer le test à tort.
--
-- Prérequis : base neuve, auth_stub.sql puis toutes les migrations.
-- Le cycle de vie des matchs (contestation, appel) n'est pas couvert ici.
-- =====================================================================

\set ON_ERROR_STOP on
set client_min_messages = warning;
-- Résultats des select muets : seuls les échecs (stderr) et \echo s'affichent.
\o /dev/null

-- ============ helpers ============
-- Schéma dédié : les fonctions doivent rester appelables après `set role`.
create schema rls_t;
grant usage on schema rls_t to public;

create function rls_t.ok(p_ok boolean, p_msg text) returns void
language plpgsql as $$
begin
  if p_ok is not true then raise exception 'ASSERT: %', p_msg; end if;
end $$;

-- Vrai si la requête est refusée : erreur de droit (42501, y compris
-- « new row violates row-level security policy ») ou aucune ligne touchée
-- (la RLS masque la ligne visée). Une autre erreur remonte telle quelle.
create function rls_t.blocked(p_sql text) returns boolean
language plpgsql as $$
declare v_n int;
begin
  execute p_sql;
  get diagnostics v_n = row_count;
  return v_n = 0;
exception when insufficient_privilege then
  return true;
end $$;

-- Nombre de lignes touchées (doit être > 0 pour un « autorisé »).
create function rls_t.affected(p_sql text) returns int
language plpgsql as $$
declare v_n int;
begin
  execute p_sql;
  get diagnostics v_n = row_count;
  return v_n;
end $$;

-- Vrai si la requête lève une exception, quelle qu'elle soit (garde-fous
-- dans le corps d'une RPC : « Non authentifié », « Réservé aux admins »…).
create function rls_t.raises(p_sql text) returns boolean
language plpgsql as $$
begin
  execute p_sql;
  return false;
exception when others then
  return true;
end $$;

grant execute on all functions in schema rls_t to public;

-- ============ données (en postgres) ============
-- Les comptes passent par auth.users : le trigger handle_new_user crée le
-- profil, comme à une vraie inscription.
insert into auth.users (id, email) values
  ('00000000-0000-0000-0000-00000000000a', 'alice@test.local'),
  ('00000000-0000-0000-0000-00000000000b', 'bob@test.local'),
  ('00000000-0000-0000-0000-00000000000c', 'carol@test.local'),
  ('00000000-0000-0000-0000-00000000000d', 'dave@test.local');

update profiles set pseudo = 'alice' where id = '00000000-0000-0000-0000-00000000000a';
update profiles set pseudo = 'bob'   where id = '00000000-0000-0000-0000-00000000000b';
update profiles set pseudo = 'carol' where id = '00000000-0000-0000-0000-00000000000c';
update profiles set pseudo = 'dave', is_admin = true where id = '00000000-0000-0000-0000-00000000000d';

-- Un match d'alice contre bob, et un tournoi brouillon d'alice.
insert into matches (id, game_id, created_by, format, played_at, winner_side)
select '00000000-0000-0000-0000-0000000000a1', id,
       '00000000-0000-0000-0000-00000000000a', '1V1', now() - interval '1 day', 'A'
  from games where slug = 'fifachamp';
insert into match_participants (match_id, side, profile_id, is_creator) values
  ('00000000-0000-0000-0000-0000000000a1', 'A', '00000000-0000-0000-0000-00000000000a', true),
  ('00000000-0000-0000-0000-0000000000a1', 'B', '00000000-0000-0000-0000-00000000000b', false);

insert into tournaments (id, game_id, name, created_by)
select '00000000-0000-0000-0000-0000000000f1', id, 'Tournoi alice',
       '00000000-0000-0000-0000-00000000000a'
  from games where slug = 'fifachamp';

-- ============ 1. visiteur anonyme ============
set role anon;
select set_config('polyrank.uid', '', false);

select rls_t.ok((select count(*) from profiles) = 4, 'anon : profils lisibles');
select rls_t.ok((select count(*) from matches) = 1, 'anon : matchs lisibles');
select rls_t.ok(rls_t.blocked('select email from profiles'), 'anon : email des profils masqué');
select rls_t.ok(rls_t.blocked($$update profiles set pseudo = 'pirate'$$), 'anon : aucun profil modifiable');
select rls_t.ok(rls_t.blocked($$
  insert into matches (game_id, created_by, format, played_at, winner_side)
  select id, '00000000-0000-0000-0000-00000000000a', '1V1', now(), 'A' from games limit 1
$$), 'anon : création de match interdite');
select rls_t.ok(rls_t.blocked('delete from matches'), 'anon : suppression de match interdite');
select rls_t.ok(rls_t.blocked('select * from rating_dirty'), 'anon : rating_dirty illisible');
select rls_t.ok(rls_t.blocked('select public.recompute_ratings(true)'), 'anon : recalcul Elo interdit');
select rls_t.ok(rls_t.raises($$select public.claim_legacy_profile(gen_random_uuid(), 'x', null)$$),
  'anon : réclamation de profil legacy refusée');
reset role;

-- ============ 2. profils ============
set role authenticated;
select set_config('polyrank.uid', '00000000-0000-0000-0000-00000000000a', false);  -- alice

select rls_t.ok(rls_t.affected($$
  update profiles set pseudo = 'alice2', avatar_url = 'https://x/a.png'
   where id = '00000000-0000-0000-0000-00000000000a'
$$) = 1, 'alice : modifie son pseudo et son avatar (témoin)');
select rls_t.ok(rls_t.blocked($$update profiles set pseudo = 'bobo' where id = '00000000-0000-0000-0000-00000000000b'$$),
  'alice : ne modifie pas le profil de bob');
select rls_t.ok(rls_t.blocked($$update profiles set is_admin = true where id = '00000000-0000-0000-0000-00000000000a'$$),
  'alice : ne se donne pas le rôle admin');
select rls_t.ok(rls_t.blocked($$update profiles set is_legacy = true where id = '00000000-0000-0000-0000-00000000000a'$$),
  'alice : ne change pas is_legacy');
select rls_t.ok(rls_t.blocked($$update profiles set email = 'x@y.z' where id = '00000000-0000-0000-0000-00000000000a'$$),
  'alice : ne change pas son email en base');
select rls_t.ok(rls_t.blocked('select email from profiles'), 'alice : email des profils masqué');
select rls_t.ok(rls_t.blocked($$delete from profiles where id = '00000000-0000-0000-0000-00000000000b'$$),
  'alice : ne supprime pas un profil');
select rls_t.ok(rls_t.blocked($$
  insert into pseudo_history (profile_id, pseudo) values ('00000000-0000-0000-0000-00000000000b', 'faux')
$$), 'alice : n''écrit pas l''historique de pseudo de bob');
select rls_t.ok(rls_t.affected($$
  insert into pseudo_history (profile_id, pseudo) values ('00000000-0000-0000-0000-00000000000a', 'alice')
$$) = 1, 'alice : écrit son propre historique de pseudo (témoin)');
reset role;

select rls_t.ok((select not is_admin from profiles where id = '00000000-0000-0000-0000-00000000000a'),
  'alice n''est toujours pas admin');

-- ============ 3. matchs ============
set role authenticated;
select set_config('polyrank.uid', '00000000-0000-0000-0000-00000000000b', false);  -- bob, l'adversaire

select rls_t.ok(rls_t.blocked($$update matches set winner_side = 'B' where id = '00000000-0000-0000-0000-0000000000a1'$$),
  'bob : ne modifie pas le match d''alice (doit passer par la contestation)');
select rls_t.ok(rls_t.blocked($$delete from matches where id = '00000000-0000-0000-0000-0000000000a1'$$),
  'bob : ne supprime pas le match d''alice');
select rls_t.ok(rls_t.blocked($$
  insert into matches (game_id, created_by, format, played_at, winner_side)
  select id, '00000000-0000-0000-0000-00000000000a', '1V1', now(), 'B' from games limit 1
$$), 'bob : ne crée pas un match au nom d''alice');
select rls_t.ok(rls_t.blocked($$
  update match_participants set side = 'A' where match_id = '00000000-0000-0000-0000-0000000000a1'
$$), 'bob : ne change pas les camps du match d''alice');
select rls_t.ok(rls_t.blocked($$
  insert into match_participants (match_id, side, guest_name) values ('00000000-0000-0000-0000-0000000000a1', 'B', 'renfort')
$$), 'bob : n''ajoute pas de participant au match d''alice');
select rls_t.ok(rls_t.blocked($$
  insert into match_events (match_id, actor_id, type)
  values ('00000000-0000-0000-0000-0000000000a1', '00000000-0000-0000-0000-00000000000a', 'MODIFICATION')
$$), 'bob : n''écrit pas d''événement au nom d''alice');
select rls_t.ok(rls_t.affected($$
  insert into matches (game_id, created_by, format, played_at, winner_side)
  select id, '00000000-0000-0000-0000-00000000000b', '1V1', now(), 'A' from games where slug = 'fifachamp'
$$) = 1, 'bob : crée son propre match (témoin)');

select set_config('polyrank.uid', '00000000-0000-0000-0000-00000000000a', false);  -- alice, la créatrice
select rls_t.ok(rls_t.affected($$
  update matches set location = 'Foyer' where id = '00000000-0000-0000-0000-0000000000a1'
$$) = 1, 'alice : modifie son match (témoin)');
select rls_t.ok(rls_t.affected($$
  insert into match_participants (match_id, side, guest_name) values ('00000000-0000-0000-0000-0000000000a1', 'A', 'invité')
$$) = 1, 'alice : ajoute un invité à son match (témoin)');
select rls_t.ok(rls_t.blocked($$
  update matches set created_by = '00000000-0000-0000-0000-00000000000b' where id = '00000000-0000-0000-0000-0000000000a1'
$$), 'alice : ne refile pas son match à bob');

select set_config('polyrank.uid', '00000000-0000-0000-0000-00000000000d', false);  -- dave, admin
select rls_t.ok(rls_t.affected($$
  update matches set location = 'Arbitré' where id = '00000000-0000-0000-0000-0000000000a1'
$$) = 1, 'admin : modifie n''importe quel match');
reset role;

-- ============ 4. tables écrites par le moteur seulement ============
set role authenticated;
select set_config('polyrank.uid', '00000000-0000-0000-0000-00000000000a', false);

select rls_t.ok(rls_t.blocked($$
  insert into player_ratings (game_id, profile_id, scope, rating)
  select id, '00000000-0000-0000-0000-00000000000a', 'GLOBAL', 3000 from games limit 1
$$), 'alice : ne s''attribue pas d''Elo');
select rls_t.ok(rls_t.blocked('update player_ratings set rating = 3000'), 'alice : ne modifie pas player_ratings');
select rls_t.ok(rls_t.blocked('update duo_ratings set rating = 3000'), 'alice : ne modifie pas duo_ratings');
select rls_t.ok(rls_t.blocked('delete from rating_history'), 'alice : ne vide pas rating_history');
select rls_t.ok(rls_t.blocked('delete from duo_rating_history'), 'alice : ne vide pas duo_rating_history');
select rls_t.ok(rls_t.blocked('select * from rating_dirty'), 'alice : rating_dirty illisible');
select rls_t.ok(rls_t.raises('select public.recompute_ratings(true)'), 'alice : recalcul complet réservé aux admins');
select rls_t.ok(rls_t.blocked($$update games set name = 'Piraté'$$), 'alice : ne modifie pas les jeux');
select rls_t.ok(rls_t.blocked($$update schools set name = 'Piraté'$$), 'alice : ne modifie pas les écoles');
reset role;

select rls_t.ok((select count(*) from player_ratings where rating = 3000) = 0, 'aucun Elo forgé');

-- ============ 5. tournois ============
set role authenticated;
select set_config('polyrank.uid', '00000000-0000-0000-0000-00000000000b', false);  -- bob

select rls_t.ok(rls_t.blocked($$update tournaments set name = 'Piraté' where id = '00000000-0000-0000-0000-0000000000f1'$$),
  'bob : ne modifie pas le tournoi d''alice');
select rls_t.ok(rls_t.blocked($$delete from tournaments where id = '00000000-0000-0000-0000-0000000000f1'$$),
  'bob : ne supprime pas le brouillon d''alice');
select rls_t.ok(rls_t.blocked($$
  insert into tournament_organizers (tournament_id, profile_id)
  values ('00000000-0000-0000-0000-0000000000f1', '00000000-0000-0000-0000-00000000000b')
$$), 'bob : ne se nomme pas organisateur');
select rls_t.ok(rls_t.blocked($$
  insert into tournament_entrants (tournament_id, label) values ('00000000-0000-0000-0000-0000000000f1', 'Intrus')
$$), 'bob : n''inscrit pas d''équipe dans le tournoi d''alice');
select rls_t.ok(rls_t.blocked($$
  insert into tournaments (game_id, name, created_by)
  select id, 'Faux', '00000000-0000-0000-0000-00000000000a' from games limit 1
$$), 'bob : ne crée pas de tournoi au nom d''alice');
select rls_t.ok(rls_t.blocked('update tournament_ties set status = $q$TERMINE$q$'), 'bob : n''écrit pas les rencontres');
select rls_t.ok(rls_t.blocked('delete from tournament_events'), 'bob : n''efface pas le journal des tournois');

select set_config('polyrank.uid', '00000000-0000-0000-0000-00000000000a', false);  -- alice, organisatrice
select rls_t.ok(rls_t.affected($$
  insert into tournament_entrants (tournament_id, label) values ('00000000-0000-0000-0000-0000000000f1', 'Équipe 1')
$$) = 1, 'alice : inscrit une équipe dans son tournoi (témoin)');
select rls_t.ok(rls_t.affected($$
  update tournaments set name = 'Tournoi alice v2' where id = '00000000-0000-0000-0000-0000000000f1'
$$) = 1, 'alice : modifie son tournoi (témoin)');
select rls_t.ok(rls_t.affected($$
  delete from tournaments where id = '00000000-0000-0000-0000-0000000000f1'
$$) = 1, 'alice : supprime son brouillon (témoin)');
reset role;

\echo 'TOUS LES TESTS RLS PASSENT'
