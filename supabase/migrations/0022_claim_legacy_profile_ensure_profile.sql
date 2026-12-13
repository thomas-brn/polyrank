-- =====================================================================
-- PolyRank — claim_legacy_profile : garantit que le profil du compte
-- courant existe avant de repointer les matchs vers lui.
-- =====================================================================
-- Symptôme observé : "insert or update on table matches violates foreign
-- key constraint matches_created_by_fkey" au moment de valider le code OTP
-- pendant une réclamation. Le message pointe vers l'UPDATE matches SET
-- created_by = v_uid : le profil de v_uid (le compte qui vient de vérifier
-- son OTP) n'existe pas encore dans public.profiles à cet instant, alors
-- qu'il devrait avoir été créé par le trigger handle_new_user() sur
-- auth.users.
--
-- Cause exacte non confirmée (trigger désactivé, migration non déployée,
-- ou cas limite du provider auth) — on rend la fonction robuste dans tous
-- les cas en s'assurant nous-mêmes que la ligne existe avant de continuer,
-- au lieu de dépendre uniquement du trigger.
-- =====================================================================

create or replace function public.claim_legacy_profile(
  p_legacy_id uuid,
  p_pseudo    text default null,
  p_annee     text default null
)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_uid     uuid := auth.uid();
  v_legacy  public.profiles%rowtype;
  v_pseudo  text;
  v_is_exte boolean;
  v_annee   text;
begin
  if v_uid is null then
    raise exception 'Non authentifié';
  end if;

  -- Filet de sécurité : le trigger handle_new_user() sur auth.users doit
  -- déjà avoir créé cette ligne, mais on ne veut pas planter avec une
  -- erreur de contrainte FK opaque si ce n'est pas le cas.
  insert into public.profiles (id, email)
  select v_uid, u.email from auth.users u where u.id = v_uid
  on conflict (id) do nothing;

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

  -- Pseudo final : celui fourni par le joueur si l'ancien dépassait 15
  -- caractères (ou s'il en a choisi un autre), sinon l'ancien tel quel.
  v_pseudo := coalesce(nullif(trim(p_pseudo), ''), v_legacy.pseudo);
  if length(v_pseudo) < 2 or length(v_pseudo) > 15 then
    raise exception 'Pseudo invalide (2 à 15 caractères).';
  end if;
  if v_pseudo !~ '^[a-zA-Z0-9À-ɏ_-]+$' then
    raise exception 'Le pseudo ne peut contenir que des lettres, chiffres, - et _.';
  end if;

  -- Année obligatoire si le joueur n'est pas Exté (jamais renseignée à l'import).
  select (s.slug = 'exte') into v_is_exte
    from public.schools s
    where s.id = v_legacy.school_id;

  if coalesce(v_is_exte, false) then
    v_annee := null;
  else
    v_annee := nullif(trim(p_annee), '');
    if v_annee is null then
      raise exception 'Choisis ton année.';
    end if;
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

  -- 3d. Déverser l'identité du legacy (corrigée) sur le compte courant.
  update public.profiles
    set pseudo            = v_pseudo,
        pseudo_changed_at = null,
        school_id         = coalesce(v_legacy.school_id, school_id),
        annee             = v_annee,
        avatar_url        = coalesce(v_legacy.avatar_url, avatar_url)
    where id = v_uid;

  -- 3e. Recalculer tout l'Elo (les matchs pointent désormais vers v_uid).
  perform public.recompute_ratings();
end;
$$;

revoke all on function public.claim_legacy_profile(uuid, text, text) from public;
grant execute on function public.claim_legacy_profile(uuid, text, text) to authenticated;
