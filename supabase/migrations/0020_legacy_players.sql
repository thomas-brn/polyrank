-- =====================================================================
-- PolyRank — joueurs legacy (import Google Sheet « Classement ELO Champish »)
-- =====================================================================
-- Les joueurs du Google Sheet n'ont pas d'adresse email. Pour préserver leur
-- Elo et leur historique de matchs, ils doivent exister comme lignes réelles
-- dans `profiles` (les matchs et les notes référencent `profiles`).
--
-- Or `profiles.id` était une FK vers `auth.users` et `email` était NOT NULL :
-- impossible de créer un profil sans compte auth. On assouplit donc `profiles`
-- pour autoriser des profils « legacy » sans compte, réclamables à l'inscription.
--
-- Invariant conservé : un compte réel garde toujours `profiles.id = auth.users.id`
-- (garanti par le trigger handle_new_user). Les profils legacy ont un id aléatoire
-- qui ne correspond à aucun auth.uid → les policies RLS `auth.uid() = id` ne leur
-- donnent aucun droit d'édition (seul un admin peut les toucher).
-- =====================================================================

-- 1. Découpler profiles de auth.users.
alter table public.profiles drop constraint if exists profiles_id_fkey;
alter table public.profiles alter column id set default gen_random_uuid();
alter table public.profiles alter column email drop not null;

-- 2. Drapeau : profil legacy réclamable (importé, sans compte auth).
alter table public.profiles
  add column if not exists is_legacy boolean not null default false;

comment on column public.profiles.is_legacy is
  'true = profil importé du Google Sheet Champish, sans compte auth, réclamable à l''inscription. La ligne legacy est fusionnée puis supprimée lors de la réclamation (claim_legacy_profile).';

-- Anon/authenticated doivent pouvoir lister les profils legacy à réclamer
-- (pseudo + école). `email` reste masqué (voir 0007).
grant select (is_legacy) on public.profiles to anon, authenticated;

-- =====================================================================
-- 3. claim_legacy_profile : fusionne un profil legacy dans le compte courant.
-- =====================================================================
-- Appelée par l'utilisateur juste après vérification de son OTP : le trigger a
-- déjà créé un profil vide (id = auth.uid). On y déverse l'identité et tout
-- l'historique du profil legacy choisi, puis on supprime la ligne legacy.
-- security definer : nécessaire pour repointer des matchs dont l'utilisateur
-- n'est pas (encore) le créateur au sens RLS.
create or replace function public.claim_legacy_profile(p_legacy_id uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_uid    uuid := auth.uid();
  v_legacy public.profiles%rowtype;
begin
  if v_uid is null then
    raise exception 'Non authentifié';
  end if;

  -- Verrouille le profil legacy ciblé (et vérifie qu'il est bien réclamable).
  select * into v_legacy
    from public.profiles
    where id = p_legacy_id and is_legacy = true
    for update;
  if not found then
    raise exception 'Profil introuvable ou déjà réclamé';
  end if;

  if v_uid = p_legacy_id then
    raise exception 'Profil invalide';
  end if;

  -- Le compte courant doit être « vierge » (onboarding non finalisé).
  if exists (
    select 1 from public.profiles
    where id = v_uid and pseudo is not null
  ) then
    raise exception 'Ce compte a déjà un profil complété';
  end if;

  -- 3a. Repointer matchs, participations, événements et historique de pseudo.
  update public.matches            set created_by = v_uid where created_by = p_legacy_id;
  update public.match_participants set profile_id = v_uid where profile_id = p_legacy_id;
  update public.match_events       set actor_id  = v_uid where actor_id  = p_legacy_id;
  update public.pseudo_history     set profile_id = v_uid where profile_id = p_legacy_id;

  -- 3b. Purger les notes du legacy (reconstruites ensuite par recompute_ratings).
  delete from public.player_ratings     where profile_id = p_legacy_id;
  delete from public.duo_ratings        where profile_lo = p_legacy_id or profile_hi = p_legacy_id;
  delete from public.rating_history     where profile_id = p_legacy_id;
  delete from public.duo_rating_history where profile_lo = p_legacy_id or profile_hi = p_legacy_id;

  -- 3c. Supprimer la ligne legacy AVANT de reprendre son pseudo
  -- (index unique sur lower(pseudo) : évite un doublon transitoire).
  delete from public.profiles where id = p_legacy_id;

  -- 3d. Déverser l'identité du legacy sur le compte courant.
  update public.profiles
    set pseudo            = v_legacy.pseudo,
        pseudo_changed_at = null,
        school_id         = coalesce(v_legacy.school_id, school_id),
        annee             = coalesce(v_legacy.annee, annee),
        avatar_url        = coalesce(v_legacy.avatar_url, avatar_url)
    where id = v_uid;

  -- 3e. Recalculer tout l'Elo (les matchs pointent désormais vers v_uid).
  perform public.recompute_ratings();
end;
$$;

revoke all on function public.claim_legacy_profile(uuid) from public;
grant execute on function public.claim_legacy_profile(uuid) to authenticated;
