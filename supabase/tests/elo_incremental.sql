-- =====================================================================
-- Test du recalcul Elo incrémental (migration 0034)
--
-- Pour chaque type de changement, on compare l'état obtenu par
-- recompute_ratings() (incrémental) à celui d'un rejeu complet
-- recompute_ratings(true) : classements, duos et historiques doivent être
-- identiques, y compris l'ordre des id (les deltas de l'app en dépendent).
--
-- Prérequis : schéma complet (migrations 0001 à 0034) et des matchs : le
-- seed fictif seed_elo.sql (versionné, utilisé par le CI) ou le jeu de
-- données réel supabase/seed/champish (local). Voir README.md.
-- =====================================================================

\set ON_ERROR_STOP 1
set client_min_messages = notice;

-- Empreinte de l'état Elo. L'historique est lu par série (joueur, périmètre)
-- dans l'ordre des id : vérifie aussi l'ordre chronologique des lignes.
create or replace function pg_temp.elo_digest()
returns text language sql as $$
  select md5(concat_ws('#',
    (select string_agg(concat_ws('|', game_id, profile_id, scope, rating, played, won, lost), ','
                       order by game_id, profile_id, scope) from public.player_ratings),
    (select string_agg(concat_ws('|', game_id, profile_lo, profile_hi, rating, played, won, lost), ','
                       order by game_id, profile_lo, profile_hi) from public.duo_ratings),
    (select string_agg(concat_ws('|', game_id, profile_id, scope, match_id, rating, rating_raw,
                                 played, won, lost, played_at), ','
                       order by game_id, profile_id, scope, id) from public.rating_history),
    (select string_agg(concat_ws('|', game_id, profile_lo, profile_hi, match_id, rating, rating_raw,
                                 played, won, lost, played_at), ','
                       order by game_id, profile_lo, profile_hi, id) from public.duo_rating_history)
  ));
$$;

-- Lance l'incrémental, puis le complet, et compare.
create or replace function pg_temp.check_step(p_label text)
returns void language plpgsql as $$
declare
  v_dirty int;
  v_inc   text;
  v_full  text;
  t0      timestamptz;
  t_inc   interval;
  t_full  interval;
begin
  select count(*) into v_dirty from public.rating_dirty;
  t0 := clock_timestamp();
  perform public.recompute_ratings();
  t_inc := clock_timestamp() - t0;
  assert not exists (select 1 from public.rating_dirty),
    format('%s : rating_dirty non vidé', p_label);
  v_inc := pg_temp.elo_digest();

  t0 := clock_timestamp();
  perform public.recompute_ratings(true);
  t_full := clock_timestamp() - t0;
  v_full := pg_temp.elo_digest();

  assert v_inc = v_full, format('%s : incrémental différent du rejeu complet', p_label);
  raise notice 'OK  % (points de reprise : %, incrémental % / complet %)',
    rpad(p_label, 48), v_dirty, t_inc, t_full;
end;
$$;

-- Matchs de test, choisis dans le jeu de données (classés, 1v1 et 2v2).
create temp table t_pick as
with ranked as (
  select m.id, m.format, m.played_at,
         row_number() over (partition by m.format order by m.played_at) as rn,
         count(*)     over (partition by m.format)                      as n
    from public.matches m
   where not m.is_friendly and m.winner_side in ('A', 'B')
     and m.format in ('1V1', '2V2')
)
select format, id, played_at, rn, n from ranked
 where rn in (n / 4, n / 2, (3 * n) / 4);

do $$
begin
  assert (select count(*) from t_pick where format = '1V1') = 3, 'Pas assez de matchs 1V1 dans le jeu de données';
end $$;

-- Point de départ cohérent.
select public.recompute_ratings(true);
select pg_temp.check_step('état initial');

-- 1. Nouveau match 1v1 joué maintenant.
with p as (
  select array_agg(profile_id) ids from (
    select distinct profile_id from public.match_participants
     where profile_id is not null limit 2) s
), ins as (
  insert into public.matches (game_id, created_by, format, played_at, status, winner_side, is_friendly)
  select (select game_id from public.matches limit 1), ids[1], '1V1', now(), 'VALIDE', 'A', false from p
  returning id
)
insert into public.match_participants (match_id, side, profile_id, is_creator)
select ins.id, 'A', p.ids[1], true  from ins, p union all
select ins.id, 'B', p.ids[2], false from ins, p;
select pg_temp.check_step('nouveau match 1v1 récent');

-- 2. Statut seul (contestation) : pas de point de reprise.
update public.matches set status = 'CONTESTE'
 where id = (select id from t_pick where format = '1V1' and rn = n / 2);
do $$ begin
  assert not exists (select 1 from public.rating_dirty), 'un changement de statut ne doit pas marquer';
end $$;
update public.matches set status = 'VALIDE'
 where id = (select id from t_pick where format = '1V1' and rn = n / 2);

-- 3. Vainqueur inversé sur un match ancien.
update public.matches
   set winner_side = case winner_side when 'A' then 'B' else 'A' end
 where id = (select id from t_pick where format = '1V1' and rn = n / 4);
select pg_temp.check_step('vainqueur inversé (match ancien)');

-- 4. Date déplacée vers le passé, puis vers le présent.
update public.matches set played_at = played_at - interval '200 days'
 where id = (select id from t_pick where format = '1V1' and rn = (3 * n) / 4);
select pg_temp.check_step('date reculée');
update public.matches set played_at = now() - interval '1 minute'
 where id = (select id from t_pick where format = '1V1' and rn = n / 4);
select pg_temp.check_step('date avancée');

-- 5. Passage en amical, puis retour en classé.
update public.matches set is_friendly = true
 where id = (select id from t_pick where format = '1V1' and rn = n / 2);
select pg_temp.check_step('passage en amical');
update public.matches set is_friendly = false
 where id = (select id from t_pick where format = '1V1' and rn = n / 2);
select pg_temp.check_step('retour en classé');

-- 6. Participant repointé vers un autre profil.
update public.match_participants
   set profile_id = (select profile_id from public.match_participants
                      where profile_id is not null
                      group by profile_id order by count(*) asc, profile_id limit 1)
 where id = (select mp.id from public.match_participants mp
              join t_pick t on t.id = mp.match_id
             where t.format = '1V1' and t.rn = (3 * t.n) / 4 and mp.side = 'B');
select pg_temp.check_step('participant repointé');

-- 7. Match 2v2 modifié (s'il y en a) puis supprimé.
update public.matches
   set winner_side = case winner_side when 'A' then 'B' else 'A' end
 where id = (select id from t_pick where format = '2V2' and rn = n / 2);
select pg_temp.check_step('2v2 : vainqueur inversé');
delete from public.matches
 where id = (select id from t_pick where format = '2V2' and rn = n / 4);
select pg_temp.check_step('2v2 : suppression');

-- 8. Suppression d'un match 1v1 ancien.
delete from public.matches
 where id = (select id from t_pick where format = '1V1' and rn = n / 2);
select pg_temp.check_step('suppression (match ancien)');

-- 9. Un match amical créé ne marque rien.
insert into public.matches (game_id, created_by, format, played_at, status, winner_side, is_friendly)
select game_id, created_by, '1V1', now(), 'VALIDE', 'A', true
  from public.matches limit 1;
do $$ begin
  assert not exists (select 1 from public.rating_dirty), 'un match amical ne doit pas marquer';
end $$;

-- 10. Deux changements cumulés avant un seul recalcul (rattrapage).
update public.matches set winner_side = case winner_side when 'A' then 'B' else 'A' end
 where id = (select id from t_pick where format = '1V1' and rn = (3 * n) / 4);
update public.matches set winner_side = case winner_side when 'A' then 'B' else 'A' end
 where id = (select id from t_pick where format = '1V1' and rn = n / 4);
select pg_temp.check_step('deux changements, un recalcul');

\echo 'TOUS LES TESTS ELO PASSENT'
