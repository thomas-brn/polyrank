-- =====================================================================
-- Valeurs exactes de l'Elo (spec : docs/ELO.md)
--
-- elo_incremental.sql vérifie que le recalcul incrémental égale le rejeu
-- complet : si la FORMULE casse, les deux cassent pareil et ce test reste
-- vert. Ici, au contraire, les valeurs attendues ont été calculées à la main
-- à partir de la spec (départ 1000, K = 40, diviseur 400), sans le moteur :
-- c'est un oracle indépendant.
--
-- Scénario (FifaChamp, matchs dans cet ordre) :
--   M1  1V1   P1 bat P2 (1-0)                    égalité : +20 / -20
--   M2  1V1   P2 bat P1                          1020 contre 980
--   M3  1V1   P3 bat P4 (5-0)                    le score ne compte pas : +20
--   M4  2V2   P1+P2 battent P5+P6                moyenne des Elos globaux ;
--                                                delta entier à chacun ; duos
--   M5  1V2   P3 bat P5+P6                       asymétrique : global seul
--   M6  1V1   P4 bat P3, AMICAL                  ignoré
--   M7  1V1   P4 bat un invité                   camp sans compte : ignoré
--   M8  2V1   P4 + invité battent P3             force du camp = P4 seul
--   M9  1V1   P1 et P2 font NUL                  ignoré
--
-- Prérequis : base neuve, auth_stub.sql puis toutes les migrations.
-- =====================================================================

\set ON_ERROR_STOP on
set client_min_messages = warning;
\o /dev/null

create function pg_temp.ok(p_ok boolean, p_msg text) returns void
language plpgsql as $$
begin
  if p_ok is not true then raise exception 'ASSERT: %', p_msg; end if;
end $$;

-- Joueurs P1 à P6 : id 00000000-0000-0000-0000-00000000000N.
insert into profiles (id, pseudo)
select ('00000000-0000-0000-0000-00000000000' || i)::uuid, 'P' || i
  from generate_series(1, 6) i;

create function pg_temp.p(n int) returns uuid language sql immutable as $$
  select ('00000000-0000-0000-0000-00000000000' || n)::uuid
$$;

-- Crée un match : camps donnés par numéros de joueur (0 = invité).
create function pg_temp.m(
  p_n int, p_format text, p_a int[], p_b int[], p_winner text,
  p_score_a int default null, p_score_b int default null, p_friendly boolean default false
) returns void language plpgsql as $$
declare v_id uuid := ('00000000-0000-0000-0000-0000000001' || lpad(p_n::text, 2, '0'))::uuid;
begin
  insert into matches (id, game_id, created_by, format, played_at, winner_side,
                       score_a, score_b, is_friendly)
  select v_id, g.id, pg_temp.p(p_a[1]), p_format,
         timestamptz '2026-01-01 12:00+00' + p_n * interval '1 hour',
         p_winner, p_score_a, p_score_b, p_friendly
    from games g where g.slug = 'fifachamp';
  insert into match_participants (match_id, side, profile_id, guest_name, is_creator)
  select v_id, s.side,
         case when s.n = 0 then null else pg_temp.p(s.n) end,
         case when s.n = 0 then 'Invité' end,
         s.side = 'A' and s.ord = 1
    from (select 'A' side, n, ord from unnest(p_a) with ordinality u(n, ord)
          union all
          select 'B', n, ord from unnest(p_b) with ordinality u(n, ord)) s;
end $$;

select pg_temp.m(1, '1V1', array[1], array[2], 'A', 1, 0);
select pg_temp.m(2, '1V1', array[2], array[1], 'A', 1, 0);
select pg_temp.m(3, '1V1', array[3], array[4], 'A', 5, 0);
select pg_temp.m(4, '2V2', array[1, 2], array[5, 6], 'A', 2, 1);
select pg_temp.m(5, '1V2', array[3], array[5, 6], 'A', 3, 2);
select pg_temp.m(6, '1V1', array[4], array[3], 'A', 1, 0, true);
select pg_temp.m(7, '1V1', array[4], array[0], 'A', 1, 0);
select pg_temp.m(8, '2V1', array[4, 0], array[3], 'A', 2, 0);
select pg_temp.m(9, '1V1', array[1], array[2], 'NUL', 1, 1);

select recompute_ratings(true);

-- Note d'un joueur dans un périmètre (null si aucune ligne).
create function pg_temp.r(p_n int, p_scope text) returns numeric language sql as $$
  select rating from player_ratings where profile_id = pg_temp.p(p_n) and scope = p_scope
$$;

-- ============ Elo global ============
select pg_temp.ok(pg_temp.r(1, 'GLOBAL') = 1017.71, 'P1 global : 1017.71, vu ' || pg_temp.r(1, 'GLOBAL'));
select pg_temp.ok(pg_temp.r(2, 'GLOBAL') = 1022.29, 'P2 global : 1022.29, vu ' || pg_temp.r(2, 'GLOBAL'));
select pg_temp.ok(pg_temp.r(3, 'GLOBAL') = 1014.42, 'P3 global : 1014.42, vu ' || pg_temp.r(3, 'GLOBAL'));
select pg_temp.ok(pg_temp.r(4, 'GLOBAL') = 1003.29, 'P4 global : 1003.29 (invité transparent), vu ' || pg_temp.r(4, 'GLOBAL'));
select pg_temp.ok(pg_temp.r(5, 'GLOBAL') = 962.29, 'P5 global : 962.29, vu ' || pg_temp.r(5, 'GLOBAL'));
select pg_temp.ok(pg_temp.r(6, 'GLOBAL') = 962.29, 'P6 global : 962.29 (delta entier à chaque membre), vu ' || pg_temp.r(6, 'GLOBAL'));

-- Précision : la note exacte n'est pas arrondie en cours de route.
select pg_temp.ok(
  abs((select rating_raw from rating_history
        where profile_id = pg_temp.p(3) and scope = 'GLOBAL'
        order by id desc limit 1) - 1014.415837) < 0.000001,
  'P3 : note exacte 1014.415837 (pas d''arrondi intermédiaire)');

-- ============ Elo 1v1 : seuls les vrais 1V1, ni amical ni invité ============
select pg_temp.ok(pg_temp.r(1, '1V1') = 997.71, 'P1 1v1 : 997.71, vu ' || pg_temp.r(1, '1V1'));
select pg_temp.ok(pg_temp.r(2, '1V1') = 1002.29, 'P2 1v1 : 1002.29, vu ' || pg_temp.r(2, '1V1'));
select pg_temp.ok(pg_temp.r(3, '1V1') = 1020.00, 'P3 1v1 : 1020 (M5 asymétrique ignoré), vu ' || pg_temp.r(3, '1V1'));
select pg_temp.ok(pg_temp.r(4, '1V1') = 980.00, 'P4 1v1 : 980 (M7 contre un invité ignoré), vu ' || pg_temp.r(4, '1V1'));
select pg_temp.ok(pg_temp.r(5, '1V1') is null, 'P5 : aucun Elo 1v1 (jamais joué de 1V1)');

-- ============ Elo 2v2 : par duo, indépendant des Elos individuels ============
select pg_temp.ok(
  (select rating from duo_ratings where profile_lo = pg_temp.p(1) and profile_hi = pg_temp.p(2)) = 1020.00,
  'duo P1+P2 : 1020 (pas la moyenne des joueurs)');
select pg_temp.ok(
  (select rating from duo_ratings where profile_lo = pg_temp.p(5) and profile_hi = pg_temp.p(6)) = 980.00,
  'duo P5+P6 : 980');
select pg_temp.ok((select count(*) from duo_ratings) = 2, 'seuls les 2 duos du 2V2 sont notés');

-- ============ Compteurs (amical, invité et nul exclus) ============
select pg_temp.ok(
  (select (played, won, lost) = (3, 2, 1) from player_ratings where profile_id = pg_temp.p(3) and scope = 'GLOBAL'),
  'P3 global : 3 joués, 2 gagnés, 1 perdu (M6 amical exclu)');
select pg_temp.ok(
  (select (played, won, lost) = (2, 1, 1) from player_ratings where profile_id = pg_temp.p(4) and scope = 'GLOBAL'),
  'P4 global : 2 joués (M6 amical et M7 contre invité exclus)');
select pg_temp.ok(
  (select (played, won, lost) = (2, 0, 2) from player_ratings where profile_id = pg_temp.p(5) and scope = 'GLOBAL'),
  'P5 global : 2 joués, 2 perdus');

-- ============ Le score ne compte pas ============
-- M1 (1-0) et M3 (5-0) opposaient deux joueurs à 1000 : même delta, +20.
select pg_temp.ok(
  (select rating from rating_history
    where profile_id = pg_temp.p(3) and scope = 'GLOBAL'
      and match_id = '00000000-0000-0000-0000-000000000103') = 1020.00,
  'M3 gagné 5-0 rapporte +20, comme M1 gagné 1-0');

\o
\echo 'TOUS LES TESTS ELO (VALEURS) PASSENT'
