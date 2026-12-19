-- ═══════════════════════════════════════════════════════════════════
--  Leave a team. Only non-captain members may call this.
--  Removes the player slot (cs_team_players) and membership (cs_team_members).
-- ═══════════════════════════════════════════════════════════════════
--
--  Usage from Flutter:
--    await supabase.rpc('leave_team', params: {
--      'p_team_id': teamId,
--    });

CREATE OR REPLACE FUNCTION public.leave_team(
  p_team_id UUID
)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_uid  UUID := auth.uid();
  v_role TEXT;
BEGIN
  -- Guard: user must be authenticated
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Not authenticated'
      USING HINT = 'User must be logged in.';
  END IF;

  -- Guard: user must be a member of this team
  SELECT role INTO v_role
  FROM cs_team_members
  WHERE team_id = p_team_id AND user_id = v_uid;

  IF v_role IS NULL THEN
    RAISE EXCEPTION 'Not a team member'
      USING HINT = 'You are not a member of this team.';
  END IF;

  -- Guard: captain cannot leave
  IF v_role = 'captain' THEN
    RAISE EXCEPTION 'Captain cannot leave'
      USING HINT = 'As captain you cannot leave the team. Transfer captaincy first.';
  END IF;

  -- Delete player slot (if exists)
  DELETE FROM cs_team_players
  WHERE team_id = p_team_id AND claimed_by = v_uid;

  -- Delete membership
  DELETE FROM cs_team_members
  WHERE team_id = p_team_id AND user_id = v_uid;
END;
$$;

GRANT EXECUTE ON FUNCTION public.leave_team(UUID) TO authenticated;
