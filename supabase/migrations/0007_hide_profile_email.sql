-- =====================================================================
-- PolyRank — masquer la colonne email aux clients
-- =====================================================================
-- Problème : la policy RLS `profiles_select_all` (using true) rend toute la
-- table profiles lisible avec la clé anon — colonne `email` comprise — ce qui
-- expose les emails de tous les utilisateurs (fuite de PII).
--
-- La RLS agit au niveau LIGNE, pas colonne : une policy ne peut pas masquer
-- une seule colonne. On utilise donc les privilèges au niveau COLONNE.
--
-- On retire le SELECT sur toute la table pour anon/authenticated, puis on le
-- ré-accorde sur toutes les colonnes SAUF `email`. La policy RLS reste
-- publique au niveau ligne pour que les champs publics (pseudo, école, année)
-- restent lisibles — indispensable aux classements, profils publics, recherche
-- de joueurs et aux jointures imbriquées profiles(pseudo) des matchs.
--
-- `email` reste présent dans la table et accessible côté serveur via la clé
-- service_role (qui ignore ces privilèges) pour les futurs besoins admin.
-- L'application ne lit jamais profiles.email : l'email provient de auth.users
-- via supabase.auth.getUser().
-- =====================================================================

revoke select on public.profiles from anon, authenticated;

grant select (
  id,
  pseudo,
  pseudo_changed_at,
  school_id,
  is_external,
  annee,
  avatar_url,
  is_admin,
  created_at
) on public.profiles to anon, authenticated;
