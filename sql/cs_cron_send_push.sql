-- ╔══════════════════════════════════════════════════════════════════╗
-- ║  Cron Job: Call send-push Edge Function every 2 minutes        ║
-- ║  Requires pg_cron and pg_net extensions                        ║
-- ║  Run in Supabase SQL Editor                                    ║
-- ╚══════════════════════════════════════════════════════════════════╝

-- Enable extensions (idempotent)
CREATE EXTENSION IF NOT EXISTS pg_cron WITH SCHEMA pg_catalog;
CREATE EXTENSION IF NOT EXISTS pg_net WITH SCHEMA extensions;

-- Remove old job if exists
SELECT cron.unschedule('send-push-notifications')
WHERE EXISTS (
  SELECT 1 FROM cron.job WHERE jobname = 'send-push-notifications'
);

-- Create cron job: every 2 minutes, call send-push Edge Function
SELECT cron.schedule(
  'send-push-notifications',
  '*/2 * * * *',
  $$
  SELECT extensions.http_post(
    url := 'https://kahdbtieizpenqxaysqf.supabase.co/functions/v1/send-push',
    headers := jsonb_build_object(
      'Content-Type', 'application/json',
      'Authorization', 'Bearer ' || current_setting('supabase.service_role_key', true)
    ),
    body := '{"batch_size": 100}'::jsonb
  );
  $$
);

-- Also schedule match-reminders every 5 minutes (if not already)
SELECT cron.unschedule('match-reminders')
WHERE EXISTS (
  SELECT 1 FROM cron.job WHERE jobname = 'match-reminders'
);

SELECT cron.schedule(
  'match-reminders',
  '*/5 * * * *',
  $$
  SELECT extensions.http_post(
    url := 'https://kahdbtieizpenqxaysqf.supabase.co/functions/v1/match-reminders',
    headers := jsonb_build_object(
      'Content-Type', 'application/json',
      'Authorization', 'Bearer ' || current_setting('supabase.service_role_key', true)
    ),
    body := '{}'::jsonb
  );
  $$
);

-- Verify jobs
SELECT jobid, jobname, schedule, command FROM cron.job ORDER BY jobname;
