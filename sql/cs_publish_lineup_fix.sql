-- ╔══════════════════════════════════════════════════════════════════╗
-- ║  Fix: publish_lineup creates notification event directly       ║
-- ║  instead of relying on a trigger (which may not fire in        ║
-- ║  SECURITY DEFINER context).                                    ║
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
  v_lineup    record;
  v_team_id   UUID;
  v_opponent  text;
  v_recipients int := 0;
  v_already   boolean := false;
BEGIN
  -- Find the lineup
  SELECT id, match_id, team_id, status, created_by
  INTO v_lineup
  FROM cs_match_lineups
  WHERE match_id = p_match_id
  LIMIT 1;

  IF v_lineup IS NULL THEN
    RAISE EXCEPTION 'No lineup found for this match'
      USING HINT = 'Generate a lineup first.';
  END IF;

  v_team_id := v_lineup.team_id;

  -- Guard: caller must be captain
  IF NOT EXISTS (
    SELECT 1 FROM cs_team_members
    WHERE team_id = v_team_id AND user_id = v_uid AND role = 'captain'
  ) THEN
    RAISE EXCEPTION 'Permission denied'
      USING HINT = 'Only the captain can publish the lineup.';
  END IF;

  -- Check if already published (idempotent — don't send duplicate notifications)
  IF v_lineup.status = 'published' THEN
    v_already := true;
  END IF;

  -- Set status to published
  UPDATE cs_match_lineups
  SET status = 'published',
      updated_at = now()
  WHERE id = v_lineup.id;

  -- Only create notification event on FIRST publish (not re-publish)
  IF NOT v_already THEN
    -- Resolve opponent name
    SELECT m.opponent INTO v_opponent
    FROM cs_matches m
    WHERE m.id = p_match_id;

    -- Create the notification event directly (not via trigger)
    INSERT INTO cs_events
      (team_id, match_id, event_type, title, body, payload, created_by)
    VALUES (
      v_team_id,
      p_match_id,
      'lineup_published',
      'Aufstellung veröffentlicht',
      'Die Aufstellung für ' || coalesce(v_opponent, '?') || ' ist online.',
      jsonb_build_object(
        'team_id',  v_team_id,
        'match_id', p_match_id,
        'lineup_id', v_lineup.id
      ),
      v_uid
    );

    -- Count recipients (team members, will be fanned out by fanout trigger)
    SELECT COUNT(*) INTO v_recipients
    FROM cs_team_members
    WHERE team_id = v_team_id
      AND user_id IS NOT NULL;
  END IF;

  RETURN jsonb_build_object(
    'published', true,
    'already_published', v_already,
    'recipients', v_recipients
  );
END;
$$;

GRANT EXECUTE ON FUNCTION public.publish_lineup(UUID) TO authenticated;

-- Disable the trigger-based approach (no longer needed, event is created in RPC)
DROP TRIGGER IF EXISTS trg_emit_lineup_published_event ON public.cs_match_lineups;

NOTIFY pgrst, 'reload schema';
