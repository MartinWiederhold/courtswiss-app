-- ═══════════════════════════════════════════════════════════════════
--  Remove a player from the team. Only the team captain may call.
--  Also sets the member's is_playing = false if they had claimed the slot.
-- ═══════════════════════════════════════════════════════════════════
--
--  Usage from Flutter:
--    await supabase.rpc('remove_team_player', params: {
--      'p_player_id': playerId,
--    });

CREATE OR REPLACE FUNCTION public.remove_team_player(
  p_player_id UUID
)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_uid        UUID := auth.uid();
  v_team_id    UUID;
  v_claimed_by UUID;
BEGIN
  -- Resolve team_id and claimed_by from the player
  SELECT team_id, claimed_by INTO v_team_id, v_claimed_by
  FROM cs_team_players
  WHERE id = p_player_id;

  IF v_team_id IS NULL THEN
    RAISE EXCEPTION 'Player not found'
      USING HINT = 'No player with this ID exists.';
  END IF;

  -- Guard: caller must be captain of this team
  IF NOT EXISTS (
    SELECT 1 FROM cs_team_members
    WHERE team_id = v_team_id AND user_id = v_uid AND role = 'captain'
  ) THEN
    RAISE EXCEPTION 'Permission denied'
      USING HINT = 'Only the team captain can remove players.';
  END IF;

  -- If the slot was claimed, set the member's is_playing to false
  IF v_claimed_by IS NOT NULL THEN
    UPDATE cs_team_members
    SET is_playing = FALSE
    WHERE team_id = v_team_id AND user_id = v_claimed_by;
  END IF;

  -- Delete the player slot
  DELETE FROM cs_team_players WHERE id = p_player_id;
END;
$$;

GRANT EXECUTE ON FUNCTION public.remove_team_player(UUID) TO authenticated;
