-- =====================================================================
-- PolyRank — le refus d'une contestation ne supprime plus le match
--
-- Règle d'or : l'Elo ne bouge que si la contestation est confirmée
-- (accept_contest) ou si un admin tranche en supprimant le match
-- (approve_deletion). Un refus, à lui seul, ne doit rien recalculer.
--
-- Annule 0017_refuse_deletes.sql et rétablit le flux décrit dans
-- CLAUDE.md / docs/SCHEMA.md : refus → EN_APPEL → arbitrage admin.
-- La correction proposée est conservée dans proposed_changes pour que
-- l'admin voie ce qui est contesté (elle n'a pas de clé "action",
-- ce qui la distingue d'une demande de suppression).
-- =====================================================================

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

  -- Le match reste en base et continue de compter pour l'Elo tant qu'un
  -- admin n'a pas tranché.
  UPDATE matches
  SET status = 'EN_APPEL'
  WHERE id = p_match_id;

  INSERT INTO match_events (match_id, actor_id, type)
  VALUES (p_match_id, v_actor, 'ARBITRAGE_ADMIN');
END;
$$;

GRANT EXECUTE ON FUNCTION public.refuse_contest(UUID) TO authenticated;
