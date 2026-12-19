-- ╔══════════════════════════════════════════════════════════════════╗
-- ║  RESTORE: publish_lineup to the original simple version        ║
-- ║  Just sets status to 'published' and returns recipients count  ║
-- ║  Notification event will be created from Flutter client-side   ║
-- ║  Run in Supabase SQL Editor                                    ║
-- ╚══════════════════════════════════════════════════════════════════╝

CREATE OR REPLACE FUNCTION public.publish_lineup(
  p_match_id UUID
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_uid       UUID := auth.uid();
  v_lineup_id UUID;
  v_team_id   UUID;
  v_recipients int;
BEGIN
  -- Find the lineup
  SELECT id, team_id INTO v_lineup_id, v_team_id
  FROM cs_match_lineups
  WHERE match_id = p_match_id
  LIMIT 1;

  IF v_lineup_id IS NULL THEN
    RAISE EXCEPTION 'No lineup found'
      USING HINT = 'Generate a lineup first.';
  END IF;

  -- Set status to published
  UPDATE cs_match_lineups
  SET status = 'published',
      updated_at = now()
  WHERE id = v_lineup_id;

  -- Count team members
  SELECT COUNT(*) INTO v_recipients
  FROM cs_team_members
  WHERE team_id = v_team_id
    AND user_id IS NOT NULL;

  RETURN jsonb_build_object(
    'published', true,
    'recipients', v_recipients,
    'team_id', v_team_id
  );
END;
$$;

GRANT EXECUTE ON FUNCTION public.publish_lineup(UUID) TO authenticated;

NOTIFY pgrst, 'reload schema';
