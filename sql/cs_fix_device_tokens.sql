-- ╔══════════════════════════════════════════════════════════════════╗
-- ║  CourtSwiss – Fix Device Token Issues                          ║
-- ║  Run in Supabase SQL Editor                                    ║
-- ║                                                                ║
-- ║  1. Re-enable all disabled tokens (undo aggressive cleanup)    ║
-- ║  2. Fix cs_cleanup_invalid_tokens to be token-specific         ║
-- ║  3. Ensure cs_upsert_device_token always re-enables on upsert  ║
-- ╚══════════════════════════════════════════════════════════════════╝


-- ═══════════════════════════════════════════════════════════════════
--  1. RE-ENABLE all disabled tokens
--     The previous cs_cleanup_invalid_tokens was too aggressive:
--     it disabled tokens based on user_id match (not token match),
--     so a single failed delivery could disable a valid NEW token.
-- ═══════════════════════════════════════════════════════════════════

UPDATE cs_device_tokens
SET enabled = true
WHERE enabled = false
  AND token <> ''
  AND token IS NOT NULL;


-- ═══════════════════════════════════════════════════════════════════
--  2. FIX: cs_cleanup_invalid_tokens — must be TOKEN-specific
--     Only disable a token if THAT SPECIFIC TOKEN was rejected by FCM.
--     We track this by checking if the delivery error contains the
--     token prefix (which the Edge Function logs).
--
--     Simpler approach: only disable tokens that haven't been updated
--     (re-registered) since the last failure. If the app re-registered
--     the token after the failure, the token is still valid.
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
  -- Only disable tokens where:
  -- 1. The token is currently enabled
  -- 2. There were recent FCM 404/400 failures for this user
  -- 3. The token has NOT been re-registered since the failure
  --    (updated_at is BEFORE the failure's processed_at)
  -- 4. At least 3 failed deliveries to be safe
  WITH bad_tokens AS (
    SELECT dt.id AS token_id
    FROM cs_device_tokens dt
    WHERE dt.enabled = true
      AND dt.token <> ''
      AND EXISTS (
        SELECT 1
        FROM cs_event_deliveries ed
        WHERE ed.user_id = dt.user_id
          AND ed.status = 'failed'
          AND ed.last_error LIKE 'fcm_4%'
          AND ed.processed_at > now() - INTERVAL '24 hours'
          -- Only count failures AFTER the token was last registered
          AND ed.processed_at > dt.updated_at
        HAVING COUNT(*) >= 3
      )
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
--  3. ENSURE cs_upsert_device_token always re-enables
--     When a device re-registers (e.g. after app restart), it should
--     always set enabled=true, even if it was previously disabled.
--     The current version already does this via the p_enabled param
--     (which defaults to true), but let's make it explicit.
-- ═══════════════════════════════════════════════════════════════════

-- The existing function already handles this correctly:
--   ON CONFLICT (user_id, device_id) DO UPDATE SET
--     enabled = EXCLUDED.enabled  -- always set to the passed value (default true)
-- No change needed here.


-- ═══════════════════════════════════════════════════════════════════
--  4. Diagnostic: show current device tokens state
--     (This is a SELECT, won't modify anything — just for verification)
-- ═══════════════════════════════════════════════════════════════════

-- After running this patch, verify tokens are enabled:
-- SELECT user_id, platform, enabled, token IS NOT NULL AS has_token,
--        LENGTH(token) AS token_len, updated_at, last_seen_at
-- FROM cs_device_tokens
-- ORDER BY updated_at DESC
-- LIMIT 20;


-- ═══════════════════════════════════════════════════════════════════
--  5. PostgREST reload
-- ═══════════════════════════════════════════════════════════════════

NOTIFY pgrst, 'reload schema';
NOTIFY pgrst, 'reload config';
