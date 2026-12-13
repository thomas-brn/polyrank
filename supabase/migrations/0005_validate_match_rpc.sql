-- RPC : valider un match (appelé par un joueur tagué côté adverse)
-- SECURITY DEFINER pour contourner la RLS qui limite l'update au créateur.
create or replace function public.validate_match(p_match_id uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_status      text;
  v_creator_side text;
  v_user_side    text;
  v_new_status  text;
begin
  -- Vérifie que l'utilisateur est connecté
  if auth.uid() is null then
    raise exception 'Non authentifié';
  end if;

  -- Récupère le statut actuel et le côté du créateur
  select m.status,
         mp.side
    into v_status, v_creator_side
    from public.matches m
    join public.match_participants mp
      on mp.match_id = m.id and mp.is_creator = true
   where m.id = p_match_id;

  if not found then
    raise exception 'Match introuvable';
  end if;

  -- Seuls les statuts SOUMIS et MODIFIE sont validables
  if v_status not in ('SOUMIS', 'MODIFIE') then
    raise exception 'Ce match ne peut pas être validé (statut : %)', v_status;
  end if;

  -- Récupère le côté du validateur (doit être tagué, pas invité)
  select mp.side
    into v_user_side
    from public.match_participants mp
   where mp.match_id = p_match_id
     and mp.profile_id = auth.uid();

  if not found then
    raise exception 'Tu n''es pas participant de ce match';
  end if;

  -- Le validateur doit être côté adverse
  if v_user_side = v_creator_side then
    raise exception 'Tu ne peux pas valider ton propre match';
  end if;

  -- Détermine le nouveau statut
  v_new_status := case v_status
    when 'SOUMIS'  then 'VALIDE'
    when 'MODIFIE' then 'REVALIDE'
  end;

  -- Met à jour le statut
  update public.matches
     set status = v_new_status
   where id = p_match_id;

  -- Journalise
  insert into public.match_events (match_id, actor_id, type)
  values (p_match_id, auth.uid(),
    case v_new_status
      when 'VALIDE'   then 'VALIDATION'
      when 'REVALIDE' then 'REVALIDATION'
    end
  );
end;
$$;
