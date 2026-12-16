-- Contestation de matchs par l'équipe adverse
-- proposed_changes : résultat proposé par l'adversaire, en attente d'accord du créateur

ALTER TABLE matches ADD COLUMN IF NOT EXISTS proposed_changes JSONB;

-- RPC : contester un match (appelé par un joueur tagué côté adverse)
CREATE OR REPLACE FUNCTION public.contest_match(p_match_id UUID, p_proposed JSONB)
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

  -- Le match doit exister et être VALIDE
  IF NOT EXISTS (SELECT 1 FROM matches WHERE id = p_match_id AND status = 'VALIDE') THEN
    RAISE EXCEPTION 'Ce match ne peut pas être contesté';
  END IF;

  -- Côté du créateur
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
    RAISE EXCEPTION 'Tu n''es pas autorisé à contester ce match';
  END IF;

  UPDATE matches
  SET status = 'CONTESTE', proposed_changes = p_proposed
  WHERE id = p_match_id;

  INSERT INTO match_events (match_id, actor_id, type)
  VALUES (p_match_id, v_actor, 'CONTESTATION');
END;
$$;

GRANT EXECUTE ON FUNCTION public.contest_match(UUID, JSONB) TO authenticated;

-- RPC : accepter la contestation (créateur applique la correction proposée)
CREATE OR REPLACE FUNCTION public.accept_contest(p_match_id UUID)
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

  UPDATE matches SET
    winner_side = COALESCE((v_match.proposed_changes->>'winner_side'), winner_side),
    score_a = CASE
      WHEN v_match.proposed_changes ? 'score_a'
      THEN (v_match.proposed_changes->>'score_a')::INT
      ELSE score_a END,
    score_b = CASE
      WHEN v_match.proposed_changes ? 'score_b'
      THEN (v_match.proposed_changes->>'score_b')::INT
      ELSE score_b END,
    stats = CASE
      WHEN v_match.proposed_changes ? 'stats'
      THEN v_match.proposed_changes->'stats'
      ELSE stats END,
    status = 'VALIDE',
    proposed_changes = NULL
  WHERE id = p_match_id;

  INSERT INTO match_events (match_id, actor_id, type)
  VALUES (p_match_id, v_actor, 'REVALIDATION');
END;
$$;

GRANT EXECUTE ON FUNCTION public.accept_contest(UUID) TO authenticated;

-- RPC : refuser la contestation (créateur refuse → EN_APPEL pour arbitrage admin)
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

  UPDATE matches
  SET status = 'EN_APPEL', proposed_changes = NULL
  WHERE id = p_match_id;

  INSERT INTO match_events (match_id, actor_id, type)
  VALUES (p_match_id, v_actor, 'ARBITRAGE_ADMIN');
END;
$$;

GRANT EXECUTE ON FUNCTION public.refuse_contest(UUID) TO authenticated;
