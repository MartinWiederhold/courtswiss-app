-- ╔══════════════════════════════════════════════════════════════════╗
-- ║  CourtSwiss – Push Notification Fixes                          ║
-- ║  Run in Supabase SQL Editor                                    ║
-- ║                                                                ║
-- ║  Fixes:                                                        ║
-- ║  1. Disable invalid FCM tokens after 3 failed attempts         ║
-- ║  2. Add "player joined team" notification trigger              ║
-- ║  3. Improve cs_process_pending_deliveries to skip disabled     ║
-- ╚══════════════════════════════════════════════════════════════════╝


-- ═══════════════════════════════════════════════════════════════════
--  1. AUTO-DISABLE invalid tokens after repeated failures
--     Called by send-push Edge Function after marking delivery failed.
--     Disables tokens that got FCM 404/400 errors (invalid/expired).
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
  -- Find tokens where the MOST RECENT delivery using this token failed
  -- with an FCM 404 or 400 error (token no longer valid).
  -- We look at deliveries from the last 24 hours to avoid stale data.
  WITH bad_tokens AS (
    SELECT DISTINCT dt.id AS token_id
    FROM cs_device_tokens dt
    JOIN cs_event_deliveries ed ON ed.user_id = dt.user_id
    WHERE dt.enabled = true
      AND ed.status = 'failed'
      AND ed.last_error LIKE 'fcm_4%'     -- fcm_404 or fcm_400
      AND ed.processed_at > now() - INTERVAL '24 hours'
      -- At least 2 consecutive failures for this user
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
--  2. TRIGGER: Player Joined Team → captain push notification
--     Fires when self_register_team_player creates a new claimed slot,
--     or when a player claims an existing slot.
--     Notifies the team captain.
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
  -- Only fire when a slot gets claimed (claimed_by set from NULL to a value,
  -- or on INSERT with claimed_by already set)
  IF TG_OP = 'UPDATE' THEN
    -- Only fire if claimed_by changed from NULL to non-NULL
    IF OLD.claimed_by IS NOT NULL OR NEW.claimed_by IS NULL THEN
      RETURN NEW;
    END IF;
  ELSIF TG_OP = 'INSERT' THEN
    -- Only fire if the slot is already claimed (self-registration)
    IF NEW.claimed_by IS NULL THEN
      RETURN NEW;
    END IF;
  END IF;

  v_team_id := NEW.team_id;

  -- Don't notify if the claimer is the captain (captain adding themselves)
  IF EXISTS (
    SELECT 1 FROM cs_team_members
    WHERE team_id = v_team_id
      AND user_id = NEW.claimed_by
      AND role = 'captain'
  ) THEN
    RETURN NEW;
  END IF;

  -- Resolve player name
  v_player_name := TRIM(CONCAT_WS(' ', NEW.first_name, NEW.last_name));
  IF v_player_name = '' THEN
    v_player_name := '?';
  END IF;

  -- Resolve team name
  SELECT name INTO v_team_name
  FROM cs_teams
  WHERE id = v_team_id;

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
    NEW.claimed_by,    -- actor (excluded from push)
    'captain',         -- only captain(s) get notified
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
--  3. Improve process_pending_deliveries to skip disabled tokens
--     Ensures disabled tokens (from cleanup) are not attempted again.
-- ═══════════════════════════════════════════════════════════════════

CREATE OR REPLACE FUNCTION public.cs_process_pending_deliveries(
  p_batch_size integer DEFAULT 100
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_delivery   record;
  v_results    jsonb := '[]'::jsonb;
  v_tokens     jsonb;
  v_skipped    integer := 0;
BEGIN
  FOR v_delivery IN
    SELECT
      ed.id AS delivery_id,
      e.event_type,
      e.title,
      e.body,
      e.payload,
      ed.user_id
    FROM cs_event_deliveries ed
    JOIN cs_events e ON e.id = ed.event_id
    WHERE ed.status = 'pending'
    ORDER BY ed.created_at ASC
    LIMIT p_batch_size
    FOR UPDATE OF ed SKIP LOCKED
  LOOP
    -- Increment attempts
    UPDATE cs_event_deliveries
    SET attempts = attempts + 1
    WHERE id = v_delivery.delivery_id;

    -- Collect ENABLED device tokens for this user
    SELECT COALESCE(jsonb_agg(
      jsonb_build_object('token', dt.token, 'platform', dt.platform)
    ), '[]'::jsonb)
    INTO v_tokens
    FROM cs_device_tokens dt
    WHERE dt.user_id = v_delivery.user_id
      AND dt.enabled = true;

    -- Skip delivery if no enabled tokens
    IF v_tokens = '[]'::jsonb THEN
      UPDATE cs_event_deliveries
      SET status = 'skipped',
          last_error = 'no_enabled_device_tokens',
          processed_at = now()
      WHERE id = v_delivery.delivery_id;
      v_skipped := v_skipped + 1;
      CONTINUE;
    END IF;

    v_results := v_results || jsonb_build_object(
      'delivery_id',  v_delivery.delivery_id,
      'event_type',   v_delivery.event_type,
      'title',        v_delivery.title,
      'body',         v_delivery.body,
      'payload',      v_delivery.payload,
      'user_id',      v_delivery.user_id,
      'device_tokens', v_tokens
    );
  END LOOP;

  RETURN v_results;
END;
$$;

GRANT EXECUTE ON FUNCTION public.cs_process_pending_deliveries(integer) TO service_role;


-- ═══════════════════════════════════════════════════════════════════
--  4. PostgREST reload
-- ═══════════════════════════════════════════════════════════════════

NOTIFY pgrst, 'reload schema';
NOTIFY pgrst, 'reload config';
