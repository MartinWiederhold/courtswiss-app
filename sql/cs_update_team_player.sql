-- ═══════════════════════════════════════════════════════════════════
--  Update a player's name and ranking. Only the team captain may call.
-- ═══════════════════════════════════════════════════════════════════
--
--  Usage from Flutter:
--    await supabase.rpc('update_team_player', params: {
--      'p_player_id':  playerId,
--      'p_first_name': 'Max',
--      'p_last_name':  'Muster',
--      'p_ranking':    7,
--    });

CREATE OR REPLACE FUNCTION public.update_team_player(
  p_player_id  UUID,
  p_first_name TEXT,
  p_last_name  TEXT,
  p_ranking    INT DEFAULT NULL
)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_uid     UUID := auth.uid();
  v_team_id UUID;
BEGIN
  -- Resolve team_id from the player
  SELECT team_id INTO v_team_id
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
      USING HINT = 'Only the team captain can edit players.';
  END IF;

  UPDATE cs_team_players
  SET first_name = p_first_name,
      last_name  = p_last_name,
      ranking    = p_ranking
  WHERE id = p_player_id;
END;
$$;

GRANT EXECUTE ON FUNCTION public.update_team_player(UUID, TEXT, TEXT, INT) TO authenticated;
