-- =====================================================================
-- PolyRank — faux joueurs pour tester les tournois à la main
--
-- Crée 24 profils sans compte auth (possible depuis la migration 0020 :
-- `profiles` n'a plus de FK vers `auth.users`). Ils sont donc taguables avec
-- @ dans les inscriptions d'un tournoi, mais personne ne peut s'y connecter.
--
-- À jouer dans l'éditeur SQL Supabase. Idempotent : relancer ne crée pas
-- de doublon. Nettoyage : `cleanup_fake_players.sql`.
--
-- Pourquoi 24 : c'est ce qu'il faut pour couvrir tous les formats.
--   1v1  : 3 à 5 (round robin), 6 (élimination avec 2 exemptés),
--          12 (4 poules de 3), 16 (4 poules de 4), 17+ (élimination seule)
--   2v2  : jusqu'à 12 duos (4 poules de 3 duos, puis quarts)
--
-- is_legacy reste false : ces profils ne doivent PAS apparaître comme
-- réclamables dans le flux d'inscription.
-- =====================================================================

do $$
declare
  -- Préfixe volontairement reconnaissable : c'est la clé du nettoyage.
  c_prefix constant text := 'Test-';
  c_names  constant text[] := array[
    'Ana', 'Bilal', 'Chloe', 'Dario', 'Elias', 'Fanny',
    'Gaspard', 'Hana', 'Ines', 'Jules', 'Kenza', 'Louis',
    'Maya', 'Nael', 'Oscar', 'Prune', 'Quentin', 'Rania',
    'Sacha', 'Tao', 'Uma', 'Victor', 'Wassim', 'Yasmine'
  ];
  c_annees constant text[] := array['PEIP1', 'PEIP2', '3A', '4A', '5A', 'VIEUX_CON'];

  v_schools uuid[];
  v_exte    uuid;
  v_pseudo  text;
  v_school  uuid;
  v_annee   text;
  i         int;
begin
  -- Quelques écoles réelles, en ignorant celles qui n'existeraient pas.
  select coalesce(array_agg(id order by slug), array[]::uuid[]) into v_schools
    from public.schools
   where slug in ('grenoble', 'lille', 'lyon', 'marseille', 'nantes', 'tours');

  select id into v_exte from public.schools where slug = 'exte';

  if coalesce(array_length(v_schools, 1), 0) = 0 then
    raise exception 'Aucune école trouvée : la base est-elle bien migrée ?';
  end if;

  for i in 1..array_length(c_names, 1) loop
    v_pseudo := c_prefix || c_names[i];

    -- Les deux derniers sont des « Exté » (pas d'année) : le cas est différent
    -- dans l'affichage et dans le classement Villes.
    if i > array_length(c_names, 1) - 2 and v_exte is not null then
      v_school := v_exte;
      v_annee  := null;
    else
      v_school := v_schools[1 + (i - 1) % array_length(v_schools, 1)];
      v_annee  := c_annees[1 + (i - 1) % array_length(c_annees, 1)];
    end if;

    insert into public.profiles (pseudo, school_id, annee, is_admin, is_legacy)
    select v_pseudo, v_school, v_annee, false, false
     where not exists (
       select 1 from public.profiles where lower(pseudo) = lower(v_pseudo)
     );
  end loop;

  raise notice 'Faux joueurs présents : % (préfixe %)',
    (select count(*) from public.profiles where pseudo like c_prefix || '%'),
    c_prefix;
end $$;

-- Récapitulatif : à taguer avec @ dans les inscriptions du tournoi.
select pseudo, s.name as ecole, p.annee
  from public.profiles p
  left join public.schools s on s.id = p.school_id
 where p.pseudo like 'Test-%'
 order by p.pseudo;
