# LineUp dedicated target — apply runbook (gated)

Everything here is **prepared, not executed**. Creating the project, importing
data, and publishing wait for separate approval.

## Artifacts in this folder
- `auth_config.toml` — [auth] section for the target (Site URL, redirects
  `io.courtswiss://reset-password` + `io.courtswiss://login`, SendGrid SMTP,
  recovery subject/template). Secret SMTP key via `env(SENDGRID_SMTP_PASSWORD)`.
- `email/reset_password.html` + `email/reset_password.txt` — branded reset mail
  (sender **LineUp <wiederhold.martin@web.de>**, subject **LineUp – Passwort
  zurücksetzen**, button **Passwort zurücksetzen**, uses `{{ .ConfirmationURL }}`,
  no Onewell anywhere).
- `hardening.sql` — removes the anon/authenticated fold hole; adds service-only
  `admin_relink_anon` + audit for cross-account claims.
- `../switch_to_target.sh` — guarded `.env` switch once the target exists.

## Order of operations (when approved)
1. **Create project** in org `ujemcspqztiyrxsduuvs`, region **Zürich** (matches
   kahdb). → new cost, needs approval.
2. **Schema**: apply `../out/cs_predata.sql` → `cs_functions.sql` →
   `cs_postdata.sql` → `cs_grants.sql` **minus** the EXECUTE grants on
   `migrate_anon_user_data` to anon/authenticated. Validated: builds clean on
   supabase/postgres:17 (26 tables, 40 functions, 38 policies, 11 triggers, 26
   RLS). Then `hardening.sql`.
3. **Data** (gated): id-preserving import of the 103 auth accounts (+ supported
   bcrypt hashes, Apple identity) and the LineUp rows via `../migrate.sh`
   against a **consistent baseline** taken at cutover; then `../reconcile.sh`
   (PK+hash diff). Preserve the 3 teams without a registered successor. No
   owner transfer / deletion. Requires a privileged, LineUp-scoped export of
   `auth.users`/`auth.identities` (the preflight RO role cannot read these).
4. **Auth config**: `supabase link --project-ref <TARGET>` then `supabase config
   push` with `auth_config.toml` merged in. Set a real LineUp Site URL (never
   onewell.ch).
5. **SendGrid**: verify sender `wiederhold.martin@web.de`, set
   `SENDGRID_SMTP_PASSWORD`, and **turn OFF click tracking** for this stream —
   otherwise SendGrid rewrites `{{ .ConfirmationURL }}` and the recovery link
   breaks. (Needs SendGrid dashboard/API access.)
6. **Edge functions / storage / secrets / cron**: deploy the needed functions
   to the target, repoint project-bound URLs/secrets, and ensure push isn't
   double-sent from both kahdb and target (disable the kahdb cron for LineUp or
   gate by project). Keep bundle id `ch.onewell.lineup`.
7. **Switch clients**: `migration/switch_to_target.sh`, then rebuild iOS/Android
   and the web bundle; verify the embedded ref in each artifact.

## 37 anonymous accounts — authorized claim path
No automatic cross-account fold in the target. The app client (already hardened,
`lib/services/identity_link_service.dart`) parks an abandoned anon uid as a
"pending claim" instead of retrying a privileged RPC. Resolution:
captain-approved claim → a trusted Edge Function verifies the claim and calls
`admin_relink_anon(old,new,approved_by,reason)` (service_role) which audits and
folds the data. A name alone never authorizes a claim.

## Single combined acceptance test (device + mailbox + test account)
Run once, in the dedicated target, after steps 1–7:
1. Existing LineUp test account signs in with its **existing password**; Apple
   sign-in works; invite/claim paths work.
2. Request a new reset mail in LineUp. Delivered mail is from **LineUp
   <wiederhold.martin@web.de>**, subject **LineUp – Passwort zurücksetzen**;
   sender name, preheader, HTML, plain text, footer, and all link targets are
   free of Onewell; the link is not rewritten by SendGrid tracking.
3. Open the link on the requesting device — cold start and warm start both show
   "Neues Passwort"; save, sign out, sign back in with the new password.
4. Data/RLS/push/build-ref verified. A build or a generated link alone is NOT a
   passed reset.
