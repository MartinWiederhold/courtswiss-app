-- ╔══════════════════════════════════════════════════════════════════╗
-- ║  CourtSwiss – Push Notification Fixes v2                       ║
-- ║  Run in Supabase SQL Editor (replaces cs_push_fixes.sql)       ║
-- ║                                                                ║
-- ║  1. RESTORE original cs_process_pending_deliveries             ║
-- ║     (the v1 rewrite broke the push pipeline)                   ║
-- ║  2. Add cs_cleanup_invalid_tokens (separate function)          ║
-- ║  3. Add player_joined trigger for captain notification         ║
-- ║  4. Update leave_team with carpool cleanup + notifications     ║
-- ║  5. Update remove_team_player with carpool cleanup + notifs    ║
-- ╚══════════════════════════════════════════════════════════════════╝


-- ═══════════════════════════════════════════════════════════════════
--  1. RESTORE: cs_process_pending_deliveries (original CTE version)
--     The v1 rewrite used a FOR LOOP which broke atomicity and
--     caused deliveries to stay stuck in 'pending' state.
--     This restores the proven CTE-based approach from
--     cs_business_notifications_patch.sql.
-- ═══════════════════════════════════════════════════════════════════

CREATE OR REPLACE FUNCTION public.cs_process_pending_deliveries(
  p_batch_size int DEFAULT 100
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_deliveries jsonb;
BEGIN
  -- Select + lock pending deliveries and return with event + token info
  WITH batch AS (
    SELECT
      d.id           AS delivery_id,
      d.event_id,
      d.user_id,
      d.attempts,
      e.event_type,
      e.title,
      e.body,
      e.payload,
      e.team_id,
      e.match_id
    FROM public.cs_event_deliveries d
    JOIN public.cs_events e ON e.id = d.event_id
    WHERE d.status = 'pending'
    ORDER BY d.created_at ASC
    LIMIT p_batch_size
    FOR UPDATE OF d SKIP LOCKED
  ),
  tokens AS (
    SELECT
      b.*,
      jsonb_agg(
        jsonb_build_object(
          'token',    dt.token,
          'platform', dt.platform
        )
      ) AS device_tokens
    FROM batch b
    JOIN public.cs_device_tokens dt
      ON dt.user_id = b.user_id
     AND dt.enabled = true
     AND dt.token <> ''
     AND dt.token IS NOT NULL
    GROUP BY b.delivery_id, b.event_id, b.user_id, b.attempts,
             b.event_type, b.title, b.body, b.payload,
             b.team_id, b.match_id
  ),
  -- Mark as processing (increment attempts)
  updated AS (
    UPDATE public.cs_event_deliveries d
    SET attempts = d.attempts + 1
    FROM tokens t
    WHERE d.id = t.delivery_id
    RETURNING d.id
  )
  SELECT coalesce(jsonb_agg(
    jsonb_build_object(
      'delivery_id',   t.delivery_id,
      'event_id',      t.event_id,
      'user_id',       t.user_id,
      'event_type',    t.event_type,
      'title',         t.title,
      'body',          t.body,
      'payload',       t.payload,
      'team_id',       t.team_id,
      'match_id',      t.match_id,
      'device_tokens', t.device_tokens,
      'attempts',      t.attempts + 1
    )
  ), '[]'::jsonb) INTO v_deliveries
  FROM tokens t;

  -- Skip deliveries with no valid device tokens
  UPDATE public.cs_event_deliveries d
  SET status = 'skipped',
      last_error = 'no_device_tokens',
      processed_at = now()
  WHERE d.status = 'pending'
    AND NOT EXISTS (
      SELECT 1 FROM public.cs_device_tokens dt
      WHERE dt.user_id = d.user_id
        AND dt.enabled = true
        AND dt.token <> ''
        AND dt.token IS NOT NULL
    )
    AND d.id IN (
      SELECT d2.id FROM public.cs_event_deliveries d2
      WHERE d2.status = 'pending'
      ORDER BY d2.created_at ASC
      LIMIT p_batch_size
    );

  RETURN v_deliveries;
END;
$$;

GRANT EXECUTE ON FUNCTION public.cs_process_pending_deliveries(int) TO service_role;


-- ═══════════════════════════════════════════════════════════════════
--  2. cs_cleanup_invalid_tokens (unchanged from v1)
--     Auto-disables tokens with repeated FCM 404/400 errors.
--     Called by send-push Edge Function after each batch.
-- ═══════════════════════════════════════════════════════════════════

CREATE OR REPLACE FUNCTION public.cs_cleanup_invalid_tokens()
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_count integer;
BEGIN
  WITH bad_tokens AS (
    SELECT DISTINCT dt.id AS token_id
    FROM cs_device_tokens dt
    JOIN cs_event_deliveries ed ON ed.user_id = dt.user_id
    WHERE dt.enabled = true
      AND ed.status = 'failed'
      AND ed.last_error LIKE 'fcm_4%'
      AND ed.processed_at > now() - INTERVAL '24 hours'
      AND ed.attempts >= 2
  )
  UPDATE cs_device_tokens
  SET enabled = false
  WHERE id IN (SELECT token_id FROM bad_tokens);

  GET DIAGNOSTICS v_count = ROW_COUNT;
  RETURN v_count;
END;
$$;

GRANT EXECUTE ON FUNCTION public.cs_cleanup_invalid_tokens() TO service_role;


-- ═══════════════════════════════════════════════════════════════════
--  3. TRIGGER: Player Joined Team → captain push notification
--     (unchanged from v1)
-- ═══════════════════════════════════════════════════════════════════

CREATE OR REPLACE FUNCTION fn_emit_player_joined_event()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_team_id     uuid;
  v_player_name text;
  v_team_name   text;
BEGIN
  -- Only fire when claimed_by transitions from NULL to non-NULL
  IF TG_OP = 'UPDATE' THEN
    IF OLD.claimed_by IS NOT NULL OR NEW.claimed_by IS NULL THEN
      RETURN NEW;
    END IF;
  ELSIF TG_OP = 'INSERT' THEN
    IF NEW.claimed_by IS NULL THEN
      RETURN NEW;
    END IF;
  END IF;

  v_team_id := NEW.team_id;

  -- Don't notify if the claimer is the captain
  IF EXISTS (
    SELECT 1 FROM cs_team_members
    WHERE team_id = v_team_id
      AND user_id = NEW.claimed_by
      AND role = 'captain'
  ) THEN
    RETURN NEW;
  END IF;

  v_player_name := TRIM(CONCAT_WS(' ', NEW.first_name, NEW.last_name));
  IF v_player_name = '' THEN
    v_player_name := '?';
  END IF;

  SELECT name INTO v_team_name FROM cs_teams WHERE id = v_team_id;

  INSERT INTO public.cs_events
    (team_id, event_type, title, body,
     payload, created_by, recipient_filter, dedupe_key)
  VALUES (
    v_team_id,
    'player_joined',
    'Neuer Spieler',
    v_player_name || ' ist dem Team beigetreten',
    jsonb_build_object(
      'team_id',     v_team_id,
      'user_id',     NEW.claimed_by,
      'player_name', v_player_name,
      'team_name',   coalesce(v_team_name, '?')
    ),
    NEW.claimed_by,
    'captain',
    'player_joined_' || v_team_id || '_' || NEW.claimed_by
  );

  RETURN NEW;
EXCEPTION WHEN OTHERS THEN
  RAISE WARNING 'fn_emit_player_joined_event failed: % (SQLSTATE %)', SQLERRM, SQLSTATE;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_emit_player_joined ON public.cs_team_players;
CREATE TRIGGER trg_emit_player_joined
  AFTER INSERT OR UPDATE ON public.cs_team_players
  FOR EACH ROW
  EXECUTE FUNCTION fn_emit_player_joined_event();


-- ═══════════════════════════════════════════════════════════════════
--  4. Helper: cleanup future carpools for a leaving/removed user
--     Deletes future carpool offers (driver) and passenger entries.
--     Notifies affected passengers when a driver's offer is removed.
-- ═══════════════════════════════════════════════════════════════════

CREATE OR REPLACE FUNCTION fn_cleanup_carpools_for_user(
  p_team_id  uuid,
  p_user_id  uuid,
  p_user_name text
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_offer        record;
  v_passenger    record;
  v_match_date   timestamptz;
BEGIN
  -- 1. Find future carpool offers where this user is the DRIVER
  FOR v_offer IN
    SELECT o.id AS offer_id, o.match_id, o.team_id
    FROM cs_carpool_offers o
    JOIN cs_matches m ON m.id = o.match_id
    WHERE o.driver_user_id = p_user_id
      AND o.team_id = p_team_id
      AND m.match_at > now()
  LOOP
    -- Notify each passenger that the ride was removed
    FOR v_passenger IN
      SELECT cp.passenger_user_id
      FROM cs_carpool_passengers cp
      WHERE cp.offer_id = v_offer.offer_id
        AND cp.passenger_user_id <> p_user_id
    LOOP
      BEGIN
        INSERT INTO public.cs_events
          (team_id, match_id, event_type, title, body,
           payload, created_by, recipient_user_id, recipient_filter)
        VALUES (
          v_offer.team_id,
          v_offer.match_id,
          'carpool_cancelled',
          'Fahrgemeinschaft entfernt',
          'Die Fahrgemeinschaft von ' || p_user_name || ' wurde entfernt',
          jsonb_build_object(
            'team_id',     v_offer.team_id,
            'match_id',    v_offer.match_id,
            'offer_id',    v_offer.offer_id,
            'driver_name', p_user_name
          ),
          p_user_id,
          v_passenger.passenger_user_id,
          'team'
        );
      EXCEPTION WHEN OTHERS THEN
        RAISE WARNING 'carpool cancel notification failed: %', SQLERRM;
      END;
    END LOOP;

    -- Delete passengers for this offer
    DELETE FROM cs_carpool_passengers WHERE offer_id = v_offer.offer_id;
    -- Delete the offer itself
    DELETE FROM cs_carpool_offers WHERE id = v_offer.offer_id;
  END LOOP;

  -- 2. Remove this user as PASSENGER from future rides
  DELETE FROM cs_carpool_passengers cp
  USING cs_carpool_offers o, cs_matches m
  WHERE cp.offer_id = o.id
    AND o.match_id = m.id
    AND o.team_id = p_team_id
    AND cp.passenger_user_id = p_user_id
    AND m.match_at > now();
END;
$$;


-- ═══════════════════════════════════════════════════════════════════
--  5. UPDATE: leave_team with carpool cleanup
-- ═══════════════════════════════════════════════════════════════════

CREATE OR REPLACE FUNCTION public.leave_team(
  p_team_id UUID
)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_uid       UUID := auth.uid();
  v_role      TEXT;
  v_user_name TEXT;
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Not authenticated'
      USING HINT = 'User must be logged in.';
  END IF;

  SELECT role INTO v_role
  FROM cs_team_members
  WHERE team_id = p_team_id AND user_id = v_uid;

  IF v_role IS NULL THEN
    RAISE EXCEPTION 'Not a team member'
      USING HINT = 'You are not a member of this team.';
  END IF;

  IF v_role = 'captain' THEN
    RAISE EXCEPTION 'Captain cannot leave'
      USING HINT = 'As captain you cannot leave the team. Transfer captaincy first.';
  END IF;

  -- Resolve user name for notifications
  SELECT TRIM(CONCAT_WS(' ', first_name, last_name)) INTO v_user_name
  FROM cs_team_players
  WHERE team_id = p_team_id AND claimed_by = v_uid
  LIMIT 1;

  IF v_user_name IS NULL OR v_user_name = '' THEN
    v_user_name := '?';
  END IF;

  -- Cleanup future carpools (notify passengers)
  PERFORM fn_cleanup_carpools_for_user(p_team_id, v_uid, v_user_name);

  -- Delete player slot
  DELETE FROM cs_team_players
  WHERE team_id = p_team_id AND claimed_by = v_uid;

  -- Delete membership
  DELETE FROM cs_team_members
  WHERE team_id = p_team_id AND user_id = v_uid;
END;
$$;

GRANT EXECUTE ON FUNCTION public.leave_team(UUID) TO authenticated;


-- ═══════════════════════════════════════════════════════════════════
--  6. UPDATE: remove_team_player with carpool cleanup
-- ═══════════════════════════════════════════════════════════════════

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
  v_user_name  TEXT;
BEGIN
  -- Resolve team_id and claimed_by from the player
  SELECT team_id, claimed_by,
         TRIM(CONCAT_WS(' ', first_name, last_name))
  INTO v_team_id, v_claimed_by, v_user_name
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

  IF v_user_name IS NULL OR v_user_name = '' THEN
    v_user_name := '?';
  END IF;

  -- If the slot was claimed, cleanup carpools and set is_playing to false
  IF v_claimed_by IS NOT NULL THEN
    -- Cleanup future carpools (notify passengers)
    PERFORM fn_cleanup_carpools_for_user(v_team_id, v_claimed_by, v_user_name);

    UPDATE cs_team_members
    SET is_playing = FALSE
    WHERE team_id = v_team_id AND user_id = v_claimed_by;
  END IF;

  -- Delete the player slot
  DELETE FROM cs_team_players WHERE id = p_player_id;
END;
$$;

GRANT EXECUTE ON FUNCTION public.remove_team_player(UUID) TO authenticated;


-- ═══════════════════════════════════════════════════════════════════
--  7. Unstick any stuck pending deliveries from the broken v1
--     Reset deliveries that got stuck (attempts > 0 but still pending)
-- ═══════════════════════════════════════════════════════════════════

UPDATE cs_event_deliveries
SET attempts = 0
WHERE status = 'pending'
  AND attempts > 0
  AND created_at > now() - INTERVAL '48 hours';


-- ═══════════════════════════════════════════════════════════════════
--  8. PostgREST reload
-- ═══════════════════════════════════════════════════════════════════

NOTIFY pgrst, 'reload schema';
NOTIFY pgrst, 'reload config';
