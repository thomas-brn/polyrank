-- Refus de contestation → suppression directe du match (plus d'appel admin).
-- Le créateur qui refuse assume que le match litigieux disparaît.
CREATE OR REPLACE FUNCTION public.refuse_contest(p_match_id UUID)
RETURNS VOID
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
  v_match matches%ROWTYPE;
  v_actor UUID := auth.uid();
BEGIN
  IF v_actor IS NULL THEN
    RAISE EXCEPTION 'Non authentifié';
  END IF;

  SELECT * INTO v_match FROM matches WHERE id = p_match_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'Match introuvable'; END IF;
  IF v_match.status != 'CONTESTE' THEN RAISE EXCEPTION 'Ce match n''est pas contesté'; END IF;
  IF v_match.created_by != v_actor AND NOT is_admin() THEN RAISE EXCEPTION 'Non autorisé'; END IF;

  -- Cascade supprime automatiquement match_participants et match_events.
  DELETE FROM matches WHERE id = p_match_id;
END;
$$;
