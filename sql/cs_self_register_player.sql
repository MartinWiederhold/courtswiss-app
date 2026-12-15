-- ═══════════════════════════════════════════════════════════════════
--  Self-Registration: player creates their own slot after joining
--  via invite link. The slot is auto-claimed to the calling user.
-- ═══════════════════════════════════════════════════════════════════
--
--  Usage from Flutter:
--    final result = await supabase.rpc('self_register_team_player', params: {
--      'p_team_id':    teamId,
--      'p_first_name': 'Max',
--      'p_last_name':  'Muster',
--      'p_ranking':    7,          -- nullable
--    });
--    // result => { "id": "uuid", "full_name": "Max Muster" }
--
--  Guards:
--    • Caller must be an authenticated user.
--    • Caller must be a member of the team (cs_team_members).
--    • Caller must not already have a claimed player slot in this team.
--
--  Side effects:
--    • Inserts a new row into cs_team_players (claimed_by = auth.uid()).
--    • Sets cs_team_members.is_playing = true for this user.
-- ═══════════════════════════════════════════════════════════════════

CREATE OR REPLACE FUNCTION public.self_register_team_player(
  p_team_id   UUID,
  p_first_name TEXT,
  p_last_name  TEXT,
  p_ranking    INT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_uid        UUID := auth.uid();
  v_player_id  UUID;
  v_full_name  TEXT;
BEGIN
  -- Guard: user must be authenticated
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Not authenticated'
      USING HINT = 'User must be logged in to register as a player.';
  END IF;

  -- Guard: user must be a team member
  IF NOT EXISTS (
    SELECT 1 FROM cs_team_members
    WHERE team_id = p_team_id AND user_id = v_uid
  ) THEN
    RAISE EXCEPTION 'Not a team member'
      USING HINT = 'You must be a member of this team to register.';
  END IF;

  -- Guard: user must not already have a claimed slot
  IF EXISTS (
    SELECT 1 FROM cs_team_players
    WHERE team_id = p_team_id AND claimed_by = v_uid
  ) THEN
    RAISE EXCEPTION 'Already registered'
      USING HINT = 'You already have a player slot in this team.';
  END IF;

  -- Create the player slot, auto-claimed by the caller
  INSERT INTO cs_team_players (team_id, first_name, last_name, ranking, claimed_by, user_id)
  VALUES (p_team_id, p_first_name, p_last_name, p_ranking, v_uid, v_uid)
  RETURNING id INTO v_player_id;

  -- Mark the member as playing
  UPDATE cs_team_members
  SET is_playing = TRUE
  WHERE team_id = p_team_id AND user_id = v_uid;

  v_full_name := TRIM(CONCAT(p_first_name, ' ', p_last_name));

  RETURN jsonb_build_object(
    'id',        v_player_id,
    'full_name', v_full_name
  );
END;
$$;

-- Grant execute to authenticated users
GRANT EXECUTE ON FUNCTION public.self_register_team_player(UUID, TEXT, TEXT, INT) TO authenticated;
