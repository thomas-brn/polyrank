-- =====================================================================
-- PolyRank — nettoyage des faux joueurs et de leurs traces
--
-- Supprime, dans cet ordre :
--   1. les matchs des tournois de test et tous les matchs impliquant un faux
--      joueur (les participants et les événements suivent en cascade) ;
--   2. les tournois de test (équipes, rencontres, journal en cascade) ;
--   3. les classements, recalculés à partir des matchs restants ;
--   4. les profils de test (historique de pseudos en cascade).
--
-- Deux garde-fous :
--   - seuls les profils dont le pseudo commence par « Test- » ET qui n'ont
--     AUCUN compte auth sont touchés : un vrai compte ne peut pas être
--     supprimé par ce script, même s'il s'appelait « Test-quelquechose » ;
--   - le drapeau `polyrank.engine` est posé pour la transaction, sinon le
--     trigger de la migration 0025 refuse de supprimer un match de tournoi
--     (dans l'éditeur SQL, `auth.uid()` est nul, donc `is_admin()` est faux).
--
-- Tout tient dans un seul bloc = une seule transaction : en cas d'erreur,
-- rien n'est supprimé.
--
-- Un tournoi de test composé uniquement de vrais comptes n'est pas détecté
-- ici : supprime-le depuis l'app (bouton « Supprimer le brouillon ») ou
-- ajoute son id à la main.
-- =====================================================================

do $$
declare
  c_prefix constant text := 'Test-';

  v_profiles    uuid[];
  v_tournaments uuid[];
  v_matches     int;
  v_tournois    int;
  v_profils     int;
begin
  perform set_config('polyrank.engine', 'on', true);

  select coalesce(array_agg(p.id), array[]::uuid[]) into v_profiles
    from public.profiles p
   where p.pseudo like c_prefix || '%'
     and not exists (select 1 from auth.users u where u.id = p.id);

  if coalesce(array_length(v_profiles, 1), 0) = 0 then
    raise notice 'Aucun faux joueur à supprimer.';
    return;
  end if;

  -- Tournois touchés : ceux où un faux joueur est inscrit, ou créés par l'un d'eux.
  select coalesce(array_agg(distinct t.id), array[]::uuid[]) into v_tournaments
    from public.tournaments t
   where t.created_by = any(v_profiles)
      or exists (
        select 1 from public.tournament_entrant_players ep
         where ep.tournament_id = t.id and ep.profile_id = any(v_profiles)
      );

  -- 1. Matchs : ceux des tournois de test, et tous ceux où un faux joueur figure.
  with gone as (
    delete from public.matches m
     where m.tournament_id = any(v_tournaments)
        or m.created_by = any(v_profiles)
        or exists (
          select 1 from public.match_participants mp
           where mp.match_id = m.id and mp.profile_id = any(v_profiles)
        )
    returning 1
  )
  select count(*) into v_matches from gone;

  -- 2. Tournois de test.
  with gone as (
    delete from public.tournaments where id = any(v_tournaments) returning 1
  )
  select count(*) into v_tournois from gone;

  -- 3. Classements reconstruits sans ces matchs.
  perform public.recompute_ratings();

  -- 4. Profils.
  with gone as (
    delete from public.profiles where id = any(v_profiles) returning 1
  )
  select count(*) into v_profils from gone;

  raise notice 'Supprimés : % matchs, % tournois, % profils de test.',
    v_matches, v_tournois, v_profils;
end $$;

-- Contrôle : plus rien ne doit sortir.
select 'profils' as reste, count(*) from public.profiles where pseudo like 'Test-%'
union all
select 'équipes orphelines', count(*) from public.tournament_entrant_players
 where profile_id is null and guest_name is null
union all
select 'classements', count(*) from public.player_ratings r
 where not exists (select 1 from public.profiles p where p.id = r.profile_id);
