-- =====================================================================
-- PolyRank — réclamation legacy : pseudo/année corrigés à la réclamation
-- =====================================================================
-- Le sheet Champish n'imposait pas de limite de longueur sur les pseudos et
-- ne renseignait jamais l'année (voir scripts/import_champish.py). On exige
-- donc, au moment de la réclamation :
--   - un nouveau pseudo (<=15 caractères) si l'ancien dépassait la limite ;
--   - une année si le joueur n'est pas rattaché à l'école Exté.
-- Ces valeurs ne sont acceptées et écrites qu'après vérification de l'OTP
-- (claim_legacy_profile n'est appelée que depuis handleCodeSubmit, une fois
-- l'email confirmé) : la validation ci-dessous est donc bien gatée par la
-- confirmation d'email côté flux, en plus d'être revalidée ici côté serveur.
-- =====================================================================

drop function if exists public.claim_legacy_profile(uuid);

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
