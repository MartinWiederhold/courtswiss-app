-- ============================================================================
-- LineUp TARGET project — anon-linking hardening (apply in the dedicated
-- project ONLY, never in kahdb). Addresses the authorization hole found in the
-- source: courtswiss.migrate_anon_user_data is SECURITY DEFINER and the source
-- granted `authenticated` EXECUTE, yet it only checks auth.uid()=p_new_uid and
-- never verifies the caller is entitled to p_old_uid.
--
-- Apply AFTER the schema artifacts (cs_predata/cs_functions/cs_postdata) but
-- BEFORE cs_grants — and DROP the broad grant from the grant set (see note).
-- ============================================================================

-- 1) Do NOT let anon/authenticated call the broad fold directly in the target.
--    (cs_grants.sql must be applied WITHOUT the EXECUTE grants on
--     courtswiss.migrate_anon_user_data to anon/authenticated. Belt-and-braces:)
REVOKE EXECUTE ON FUNCTION courtswiss.migrate_anon_user_data(uuid, uuid) FROM anon, authenticated;

-- 2) Audit table for any cross-account relink.
CREATE TABLE IF NOT EXISTS courtswiss.cs_anon_relink_audit (
  id          bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  old_uid     uuid NOT NULL,
  new_uid     uuid NOT NULL,
  approved_by uuid,                 -- captain/admin who approved the claim
  reason      text,
  created_at  timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE courtswiss.cs_anon_relink_audit ENABLE ROW LEVEL SECURITY;
-- no anon/authenticated policies: only service_role (which bypasses RLS) writes/reads.

-- 3) Hardened, service-only relink. The automatic same-device anon→registered
--    upgrade keeps working client-side via Supabase updateUser() (same uid, no
--    RPC). This RPC is ONLY for an authorized, captain-approved cross-account
--    claim and MUST be called with the service_role key from a trusted server
--    context (an Edge Function that first verifies the claim), never from the app.
CREATE OR REPLACE FUNCTION courtswiss.admin_relink_anon(
  p_old_uid uuid, p_new_uid uuid, p_approved_by uuid, p_reason text DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'courtswiss', 'auth'
AS $$
DECLARE v_is_anon boolean;
BEGIN
  -- Only a trusted service context may run this.
  IF current_setting('request.jwt.claims', true) IS NOT NULL
     AND (current_setting('request.jwt.claims', true)::jsonb ->> 'role') <> 'service_role' THEN
    RAISE EXCEPTION 'admin_relink_anon is service-role only';
  END IF;

  -- The source account must actually be anonymous.
  SELECT is_anonymous INTO v_is_anon FROM auth.users WHERE id = p_old_uid;
  IF v_is_anon IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'old uid % is not an anonymous account', p_old_uid;
  END IF;

  -- Record the approval, then reuse the existing data-fold logic.
  INSERT INTO courtswiss.cs_anon_relink_audit(old_uid, new_uid, approved_by, reason)
  VALUES (p_old_uid, p_new_uid, p_approved_by, p_reason);

  PERFORM courtswiss._cs_relink_anon_data(p_old_uid, p_new_uid);  -- see note
  RETURN jsonb_build_object('migrated', true, 'approved_by', p_approved_by);
END;
$$;
REVOKE ALL ON FUNCTION courtswiss.admin_relink_anon(uuid,uuid,uuid,text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION courtswiss.admin_relink_anon(uuid,uuid,uuid,text) TO service_role;

-- NOTE on _cs_relink_anon_data: extract the pure data-moving body of the
-- existing migrate_anon_user_data (the UPDATE/DELETE block, see
-- out/migrate_anon_user_data.installed.sql) into an internal helper that takes
-- (old,new) WITHOUT the auth.uid() self-check, callable only by the two
-- SECURITY DEFINER wrappers above. This keeps one copy of the fold logic.
