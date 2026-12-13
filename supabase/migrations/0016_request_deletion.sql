-- Demande de suppression d'un match par l'équipe adverse, arbitrée par un admin.
-- Réutilise le statut EN_APPEL et la colonne proposed_changes :
--   proposed_changes = { "action": "DELETE", "reason": "..." }

-- Nouveau type d'événement d'audit
ALTER TABLE match_events DROP CONSTRAINT IF EXISTS match_events_type_check;
ALTER TABLE match_events ADD CONSTRAINT match_events_type_check CHECK (type IN (
  'SOUMISSION', 'VALIDATION', 'MODIFICATION', 'CONTESTATION',
  'REVALIDATION', 'ARBITRAGE_ADMIN', 'DEMANDE_SUPPRESSION'
));

-- RPC : demander la suppression (joueur tagué côté adverse)
CREATE OR REPLACE FUNCTION public.request_deletion(p_match_id UUID, p_reason TEXT)
RETURNS VOID
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
  v_creator_side TEXT;
  v_actor UUID := auth.uid();
BEGIN
  IF v_actor IS NULL THEN
    RAISE EXCEPTION 'Non authentifié';
  END IF;

  IF coalesce(trim(p_reason), '') = '' THEN
    RAISE EXCEPTION 'Un motif est requis';
  END IF;

  -- Le match doit exister et être VALIDE
  IF NOT EXISTS (SELECT 1 FROM matches WHERE id = p_match_id AND status = 'VALIDE') THEN
    RAISE EXCEPTION 'Ce match ne peut pas faire l''objet d''une demande de suppression';
  END IF;

  SELECT side INTO v_creator_side
  FROM match_participants
  WHERE match_id = p_match_id AND is_creator = true
  LIMIT 1;

  -- L'acteur doit être un participant tagué côté adverse
  IF NOT EXISTS (
    SELECT 1 FROM match_participants
    WHERE match_id = p_match_id
      AND profile_id = v_actor
      AND side != v_creator_side
  ) THEN
    RAISE EXCEPTION 'Tu n''es pas autorisé à demander la suppression de ce match';
  END IF;

  UPDATE matches
  SET status = 'EN_APPEL',
      proposed_changes = jsonb_build_object('action', 'DELETE', 'reason', trim(p_reason))
  WHERE id = p_match_id;

  INSERT INTO match_events (match_id, actor_id, type, note)
  VALUES (p_match_id, v_actor, 'DEMANDE_SUPPRESSION', trim(p_reason));
END;
$$;

GRANT EXECUTE ON FUNCTION public.request_deletion(UUID, TEXT) TO authenticated;

-- RPC : un admin approuve la suppression -> supprime le match (cascade)
CREATE OR REPLACE FUNCTION public.approve_deletion(p_match_id UUID)
RETURNS VOID
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
  v_actor UUID := auth.uid();
BEGIN
  IF v_actor IS NULL THEN
    RAISE EXCEPTION 'Non authentifié';
  END IF;
  IF NOT is_admin() THEN
    RAISE EXCEPTION 'Réservé aux admins';
  END IF;

  -- Trace l'arbitrage avant la suppression (cascade effacera l'event, mais
  -- on garde la cohérence du flux ; la suppression est l'action finale).
  DELETE FROM matches WHERE id = p_match_id;
END;
$$;

GRANT EXECUTE ON FUNCTION public.approve_deletion(UUID) TO authenticated;

-- RPC : un admin rejette la demande / l'appel -> rétablit le match en VALIDE
CREATE OR REPLACE FUNCTION public.reject_deletion(p_match_id UUID)
RETURNS VOID
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
  v_actor UUID := auth.uid();
BEGIN
  IF v_actor IS NULL THEN
    RAISE EXCEPTION 'Non authentifié';
  END IF;
  IF NOT is_admin() THEN
    RAISE EXCEPTION 'Réservé aux admins';
  END IF;

  IF NOT EXISTS (SELECT 1 FROM matches WHERE id = p_match_id AND status = 'EN_APPEL') THEN
    RAISE EXCEPTION 'Ce match n''est pas en appel';
  END IF;

  UPDATE matches
  SET status = 'VALIDE', proposed_changes = NULL
  WHERE id = p_match_id;

  INSERT INTO match_events (match_id, actor_id, type, note)
  VALUES (p_match_id, v_actor, 'ARBITRAGE_ADMIN', 'Demande rejetée, match maintenu');
END;
$$;

GRANT EXECUTE ON FUNCTION public.reject_deletion(UUID) TO authenticated;
