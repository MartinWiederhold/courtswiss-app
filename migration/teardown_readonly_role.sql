-- ============================================================================
-- Teardown of the TEMPORARY LineUp preflight read-only role + helper function.
-- Run ONCE in the kahdb SQL editor AFTER the preflight is complete.
-- Order matters: revoke grants (they are dependencies) before DROP ROLE.
-- ============================================================================
REVOKE EXECUTE ON FUNCTION courtswiss.lineup_auth_preflight() FROM lineup_preflight_ro;
DROP FUNCTION IF EXISTS courtswiss.lineup_auth_preflight();
REVOKE SELECT ON ALL TABLES IN SCHEMA courtswiss FROM lineup_preflight_ro;
REVOKE USAGE ON SCHEMA courtswiss FROM lineup_preflight_ro;
REVOKE CONNECT ON DATABASE postgres FROM lineup_preflight_ro;   -- adjust db name if different
DROP ROLE IF EXISTS lineup_preflight_ro;
