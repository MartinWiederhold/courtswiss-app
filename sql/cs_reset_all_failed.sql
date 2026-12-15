-- Reset ALL failed deliveries from the last 14 days back to pending
-- so send-push retries them with the new working credentials
UPDATE cs_event_deliveries
SET status = 'pending',
    attempts = 0,
    last_error = NULL,
    processed_at = NULL
WHERE status = 'failed'
  AND created_at > now() - INTERVAL '14 days';

-- Re-enable any disabled device tokens
UPDATE cs_device_tokens
SET enabled = true
WHERE enabled = false
  AND token IS NOT NULL
  AND token <> '';

-- Show results
SELECT 'pending' AS status, COUNT(*) AS count FROM cs_event_deliveries WHERE status = 'pending'
UNION ALL
SELECT 'enabled_tokens', COUNT(*) FROM cs_device_tokens WHERE enabled = true;
