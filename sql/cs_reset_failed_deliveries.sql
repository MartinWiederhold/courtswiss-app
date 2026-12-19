-- Reset all recently failed deliveries (fcm_401 errors from bad credentials)
-- so they get retried with the new working credentials
UPDATE cs_event_deliveries
SET status = 'pending',
    attempts = 0,
    last_error = NULL,
    processed_at = NULL
WHERE status = 'failed'
  AND last_error LIKE 'fcm_401%'
  AND created_at > now() - INTERVAL '14 days';

-- Also re-enable any tokens that were wrongly disabled
UPDATE cs_device_tokens
SET enabled = true
WHERE enabled = false
  AND token <> ''
  AND token IS NOT NULL;

-- Show count of reset deliveries
SELECT
  (SELECT COUNT(*) FROM cs_event_deliveries WHERE status = 'pending') AS pending_count,
  (SELECT COUNT(*) FROM cs_device_tokens WHERE enabled = true) AS enabled_tokens;
