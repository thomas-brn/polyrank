-- =====================================================================
-- Jeu de données fictif pour elo_incremental.sql
--
-- Remplace le seed champish (vrais noms, hors de Git) là où il n'est pas
-- disponible, notamment dans le CI. Entièrement déterministe : aucun
-- random(), les tirages viennent de hashtext(), et les id de md5(). Deux
-- exécutions donnent exactement la même base.
--
-- Couvre ce que le recalcul doit savoir traiter :
--   - deux jeux (FifaChamp avec score, CoinCoin sans) ;
--   - formats 1V1, 2V2 et déséquilibrés (1V2, 2V1) ;
--   - matchs nuls, matchs amicaux ;
--   - invités sans compte (un 1V1 avec un invité ne compte pas en 1V1) ;
--   - plusieurs matchs à la même date (l'ordre se fait alors par id).
--
-- Prérequis : base neuve, auth_stub.sql puis toutes les migrations.
-- =====================================================================

\set ON_ERROR_STOP on

begin;

-- 32 joueurs, répartis sur 5 écoles.
insert into public.profiles (id, pseudo, school_id, annee)
select md5('elo-joueur-' || i)::uuid,
       'Elo-' || lpad(i::text, 2, '0'),
       (select id from public.schools order by name offset (i % 5) limit 1),
       '3A'
  from generate_series(1, 32) i;

-- 800 matchs. Par tranches de 10 : cinq 1V1, trois 2V2, un 1V2, un 2V1.
-- Les dates avancent de 7 h tous les 3 matchs : trois matchs partagent
-- chaque date.
create temp table _seed_matchs as
select i,
       md5('elo-match-' || i)::uuid                                   as id,
       case when i % 7 = 0 then 'coincoin' else 'fifachamp' end       as game_slug,
       case i % 10 when 0 then '2V2' when 1 then '2V2' when 2 then '2V2'
                   when 3 then '1V2' when 4 then '2V1' else '1V1' end as format,
       timestamptz '2025-09-01 18:00+00' + (i / 3) * interval '7 hours' as played_at,
       case when i % 23 = 0 then 'NUL'
            when abs(hashtext('gagnant-' || i)) % 2 = 0 then 'A'
            else 'B' end                                              as winner_side,
       i % 11 = 0                                                     as is_friendly,
       abs(hashtext('base-' || i)) % 32                               as base
  from generate_series(1, 800) i;

insert into public.matches
  (id, game_id, created_by, format, played_at, created_at, status,
   winner_side, score_a, score_b, is_friendly)
select m.id, g.id,
       md5('elo-joueur-' || (m.base + 1))::uuid,  -- 1er joueur du camp A
       m.format, m.played_at, m.played_at, 'VALIDE', m.winner_side,
       case when not g.has_score then null
            when m.winner_side = 'A' then 2 + m.i % 3
            when m.winner_side = 'B' then m.i % 2
            else 1 end,
       case when not g.has_score then null
            when m.winner_side = 'A' then m.i % 2
            when m.winner_side = 'B' then 2 + m.i % 3
            else 1 end,
       m.is_friendly
  from _seed_matchs m
  join public.games g on g.slug = m.game_slug;

-- Participants : la place j du match prend le joueur (base + 5j) mod 32,
-- donc 4 joueurs distincts au plus par match. Un match sur 13 met un
-- invité à la première place du camp B.
insert into public.match_participants (match_id, side, profile_id, guest_name, is_creator)
select m.id,
       case when j < left(m.format, 1)::int then 'A' else 'B' end,
       case when m.i % 13 = 0 and j = left(m.format, 1)::int then null
            else md5('elo-joueur-' || ((m.base + 5 * j) % 32 + 1))::uuid end,
       case when m.i % 13 = 0 and j = left(m.format, 1)::int then 'Invité ' || m.i end,
       j = 0
  from _seed_matchs m
 cross join lateral generate_series(
         0, left(m.format, 1)::int + right(m.format, 1)::int - 1) j;

drop table _seed_matchs;

commit;
