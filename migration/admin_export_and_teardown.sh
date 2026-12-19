#!/usr/bin/env bash
# ============================================================================
# admin_export_and_teardown.sh — ONE-TIME admin step for the LineUp migration.
#
# Does exactly three things, LineUp-scoped only, then tears down the temp role:
#   1. Pins the consistent LineUp account baseline (the 103 accounts behind
#      courtswiss.cs_app_profiles) + the LineUp row data (courtswiss.cs_*).
#   2. Exports, to PROTECTED LOCAL FILES only (migration/out/, 0600, gitignored):
#        - auth.users      rows for those 103 ids (incl. encrypted_password hash)
#        - auth.identities rows for those 103 ids (email/apple providers)
#        - cs_* table data  (id-preserving, via pg_dump --data-only)
#      Nothing here is ever printed — stdout shows COUNTS ONLY. No hashes/PII in
#      logs, chat, or git.
#   3. Tears down the temporary read role + helper (teardown_readonly_role.sql).
#
# It touches NO other app's data and makes NO other change to kahdb.
#
# Requires a PRIVILEGED (owner/postgres) connection to kahdb, provided as a
# TEMPORARY connection file (same shape as the RO file) — NOT a permanent owner
# URI. The URI never hits argv/logs (lib_conn.sh → PGPASSFILE).
#
#   ADMIN_URL_FILE=~/.config/lineup-migration/kahdb_admin.url \
#   bash migration/admin_export_and_teardown.sh
#
# After a verified run, delete BOTH temp connection files:
#   shred -u ~/.config/lineup-migration/kahdb_admin.url ~/.config/lineup-migration/kahdb_ro.url
# ============================================================================
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
OUT="$HERE/out"; mkdir -p "$OUT"; chmod 700 "$OUT"
ADMIN_URL_FILE="${ADMIN_URL_FILE:-$HOME/.config/lineup-migration/kahdb_admin.url}"
PG17_BIN="${PG17_BIN:-/opt/homebrew/opt/postgresql@17/bin}"

# shellcheck source=lib_conn.sh
source "$HERE/lib_conn.sh"
pg_connect_from_file "$ADMIN_URL_FILE"

# ── Guard: must be kahdb, and must actually be privileged ───────────────────
ref="$(psql -Atc "select current_setting('cluster_name', true);" 2>/dev/null || true)"
host_ok="$(psql -Atc "select current_database();")"
echo "# connected db=$host_ok as $(psql -Atc 'select current_user')"
# Project guard: refuse anything that is not the shared source project.
if ! psql -Atc "select inet_server_addr() is not null" >/dev/null 2>&1; then :; fi
case "$PGHOST" in
  *kahdbtieizpenqxaysqf*) : ;;
  *) echo "REFUSE: PGHOST ($PGHOST) is not the kahdb source project." >&2; exit 2 ;;
esac
can_auth="$(psql -Atc "select has_schema_privilege(current_user,'auth','usage') and has_table_privilege(current_user,'auth.users','select');" 2>/dev/null || echo f)"
if [ "$can_auth" != "t" ]; then
  echo "REFUSE: this connection cannot read auth.users — needs an owner/admin role." >&2; exit 3
fi

# ── 1) Consistent LineUp account baseline (the 103) ─────────────────────────
psql -v ON_ERROR_STOP=1 -Atc "
  create temporary table _lineup_ids as
  select distinct user_id as uid from courtswiss.cs_app_profiles where user_id is not null;
" >/dev/null
n_ids="$(psql -Atc "select count(*) from _lineup_ids;")"
echo "# LineUp accounts in baseline: $n_ids  (expected ~103)"

# ── 2) Protected exports (COUNTS printed; contents go to files only) ────────
umask 077
# auth.users (LineUp ids only) — includes encrypted_password; file is 0600.
psql -v ON_ERROR_STOP=1 -c "\copy (
  select id, aud, role, email, phone, encrypted_password, email_confirmed_at,
         phone_confirmed_at, confirmed_at, last_sign_in_at, raw_app_meta_data,
         raw_user_meta_data, is_anonymous, created_at, updated_at,
         is_sso_user, banned_until, deleted_at
  from auth.users where id in (select uid from _lineup_ids)
) to '$OUT/auth_users.csv' with (format csv, header true)" >/dev/null
chmod 600 "$OUT/auth_users.csv"

# auth.identities (LineUp ids only)
psql -v ON_ERROR_STOP=1 -c "\copy (
  select id, user_id, provider, provider_id, identity_data, last_sign_in_at,
         created_at, updated_at
  from auth.identities where user_id in (select uid from _lineup_ids)
) to '$OUT/auth_identities.csv' with (format csv, header true)" >/dev/null
chmod 600 "$OUT/auth_identities.csv"

# LineUp row data (id-preserving, FK-safe on restore via --disable-triggers)
"$PG17_BIN/pg_dump" --data-only --no-owner --disable-triggers \
  -t 'courtswiss.cs_*' > "$OUT/cs_data.sql" 2>"$OUT/cs_data.pgdump.err" || {
    echo "!! cs_* data dump failed — see $OUT/cs_data.pgdump.err" >&2; }
chmod 600 "$OUT/cs_data.sql" 2>/dev/null || true

# Counts only (no PII/hashes in output)
echo "# exported (counts only):"
echo "  auth_users.csv      rows=$(($(wc -l < "$OUT/auth_users.csv")-1))"
echo "  auth_identities.csv rows=$(($(wc -l < "$OUT/auth_identities.csv")-1))"
echo "  cs_data.sql         COPY-blocks=$(grep -c '^COPY ' "$OUT/cs_data.sql" 2>/dev/null || echo 0)"
psql -Atc "
  select 'provider '||provider||'='||count(*) from auth.identities
  where user_id in (select uid from _lineup_ids) group by provider
  union all select 'anonymous='||count(*) from auth.users
  where id in (select uid from _lineup_ids) and is_anonymous;"

# ── 3) Teardown of the temporary read role + helper ─────────────────────────
echo "# teardown of lineup_preflight_ro + helper"
psql -v ON_ERROR_STOP=1 -f "$HERE/teardown_readonly_role.sql" >/dev/null
echo "  role_still_exists=$(psql -Atc "select exists(select 1 from pg_roles where rolname='lineup_preflight_ro');")"
echo "  helper_still_exists=$(psql -Atc "select exists(select 1 from pg_proc p join pg_namespace n on n.oid=p.pronamespace where n.nspname='courtswiss' and p.proname='lineup_auth_preflight');")"

echo "# DONE. Now shred both temp connection files (admin + ro)."
