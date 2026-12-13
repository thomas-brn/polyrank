-- =====================================================================
-- 0036 : un élève ne peut modifier que les colonnes éditables de son profil
--
-- La policy `profiles_update_self` autorise un utilisateur à modifier SA
-- ligne, mais toutes ses colonnes : avec les droits par défaut de Supabase
-- (UPDATE sur toute la table pour `authenticated`), un élève pouvait passer
-- son propre `is_admin` à true depuis le navigateur, ou modifier `email`,
-- `is_legacy` et `created_at`.
--
-- La RLS filtre des lignes, pas des colonnes : on restreint donc le droit
-- UPDATE colonne par colonne (même technique que 0007 pour la lecture de
-- `email`). Colonnes gardées : celles que l'app écrit (inscription,
-- profil/modifier). `is_admin` se règle toujours à la main dans l'éditeur
-- SQL, qui tourne en `postgres`.
-- =====================================================================

revoke update on public.profiles from anon, authenticated;

grant update (pseudo, pseudo_changed_at, school_id, annee, avatar_url)
  on public.profiles to authenticated;
