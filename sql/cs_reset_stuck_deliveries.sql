-- Reset stuck/failed deliveries so send-push can retry them
-- Only reset recent ones (last 7 days) that failed with fcm_401 (auth issue, now fixed)
UPDATE cs_event_deliveries
SET status = 'pending',
    attempts = 0,
    last_error = NULL,
    processed_at = NULL
WHERE status = 'failed'
  AND last_error LIKE 'fcm_401%'
  AND created_at > now() - INTERVAL '7 days';
