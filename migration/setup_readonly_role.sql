-- ============================================================================
-- LineUp preflight — TEMPORARY, LEAST-PRIVILEGE read-only role in kahdb.
-- Run ONCE in the Supabase SQL editor (as the project admin/postgres).
-- Scope: SELECT on courtswiss.cs_* ONLY + EXECUTE on one aggregate function.
-- It grants NO access to auth.users rows, NO password hashes, NO other apps'
-- tables. Teardown section at the bottom removes everything again.
--
-- This is the ONLY authorized change (per approval: "ausschließlich Leserolle").
-- It does NOT touch migrate_anon_user_data or its privileges.
-- ============================================================================

-- 1) Role (set a STRONG password; put the full URI into the local file afterwards)
--    VALID UNTIL needs a quoted timestamp LITERAL (not an expression), so we
--    compute the expiry at run time and inject it via format(%L).
DO $$
DECLARE
  v_expires text := to_char((now() + interval '14 days')::timestamptz,
                            'YYYY-MM-DD"T"HH24:MI:SSOF');
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'lineup_preflight_ro') THEN
    EXECUTE format(
      'CREATE ROLE lineup_preflight_ro LOGIN PASSWORD %L '
      || 'NOSUPERUSER NOCREATEDB NOCREATEROLE NOINHERIT VALID UNTIL %L',
      'REPLACE_WITH_STRONG_PASSWORD', v_expires);   -- auto-expires in 14 days
  END IF;
END$$;

-- 2) Connect + schema usage (NO default privileges, NO other schemas)
GRANT CONNECT ON DATABASE postgres TO lineup_preflight_ro;   -- adjust db name if different
GRANT USAGE  ON SCHEMA courtswiss  TO lineup_preflight_ro;

-- 3) SELECT on LineUp tables ONLY (courtswiss.cs_*), explicitly — not ALL TABLES
DO $$
DECLARE r record;
BEGIN
  FOR r IN
    SELECT quote_ident(schemaname)||'.'||quote_ident(tablename) AS t
    FROM pg_tables WHERE schemaname='courtswiss' AND tablename LIKE 'cs\_%'
  LOOP
    EXECUTE format('GRANT SELECT ON %s TO lineup_preflight_ro', r.t);
  END LOOP;
END$$;

-- 4) LineUp-only AUTH AGGREGATES via SECURITY DEFINER (no rows/hashes/emails exposed).
--    Returns counts only, restricted to the 103 LineUp accounts.
CREATE OR REPLACE FUNCTION courtswiss.lineup_auth_preflight()
RETURNS jsonb
LANGUAGE sql
SECURITY DEFINER
SET search_path = courtswiss, auth, public
AS $$
  WITH ids AS (SELECT user_id FROM courtswiss.cs_app_profiles WHERE user_id IS NOT NULL),
  u AS (
    SELECT au.id, au.is_anonymous,
           (au.encrypted_password ~ '^\$2[aby]\$') AS bcrypt   -- hash shape only; value never returned
    FROM auth.users au WHERE au.id IN (SELECT user_id FROM ids)
  ),
  prov AS (
    SELECT provider, count(*) c FROM auth.identities
    WHERE user_id IN (SELECT user_id FROM ids) GROUP BY provider
  )
  SELECT jsonb_build_object(
    'accounts',    (SELECT count(*) FROM u),
    'anonymous',   (SELECT count(*) FROM u WHERE is_anonymous),
    'bcrypt_hash', (SELECT count(*) FROM u WHERE bcrypt),
    'no_password', (SELECT count(*) FROM u WHERE NOT coalesce(bcrypt,false)),
    'providers',   (SELECT coalesce(jsonb_object_agg(provider,c),'{}'::jsonb) FROM prov)
  );
$$;
REVOKE ALL ON FUNCTION courtswiss.lineup_auth_preflight() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION courtswiss.lineup_auth_preflight() TO lineup_preflight_ro;

-- NOTE: the role gets NO direct SELECT on auth.users / auth.identities.
-- TEARDOWN: run migration/teardown_readonly_role.sql after the preflight.
