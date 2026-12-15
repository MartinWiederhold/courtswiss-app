#!/usr/bin/env bash
# ──────────────────────────────────────────────────────────────────────────
# migrate.sh — build the dedicated LineUp TARGET from the validated artifacts
# and import the one-time LineUp-scoped export. WRITE operations on the TARGET
# only; it NEVER writes the source (kahdb). DO NOT RUN until the target project
# exists and the migration is approved.
#
# Inputs:
#   TGT_URL_FILE   admin connection to the NEW target project (write)
#   SRC_URL_FILE   source connection — used ONLY for the anti-footgun ref guard
#   EXPORT_DIR     dir produced by export_lineup.sh (users.copy, identities.copy,
#                  cs_data.sql, baseline_counts.txt). Data/auth come from here,
#                  because the temporary read role cannot see rows under RLS.
#
#   SRC_URL_FILE=~/.config/lineup-migration/kahdb_ro.url \
#   TGT_URL_FILE=~/.config/lineup-migration/target_admin.url \
#   EXPORT_DIR=~/.config/lineup-migration/export \
#   ./migration/migrate.sh
#
# Prereq: preflight.sh produced ./migration/out/{cs_predata,cs_functions,cs_postdata,cs_grants}.sql
# ──────────────────────────────────────────────────────────────────────────
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
source "$HERE/lib_conn.sh"
OUT="$HERE/out"
: "${SRC_URL_FILE:?}"; : "${TGT_URL_FILE:?}"; : "${EXPORT_DIR:?set EXPORT_DIR (run export_lineup.sh first)}"
for f in cs_predata.sql cs_functions.sql cs_postdata.sql cs_grants.sql; do
  [ -f "$OUT/$f" ] || { echo "missing $OUT/$f — run preflight.sh first" >&2; exit 1; }
done
for f in users.copy identities.copy cs_data.sql baseline_counts.txt; do
  [ -f "$EXPORT_DIR/$f" ] || { echo "missing $EXPORT_DIR/$f — run export_lineup.sh first" >&2; exit 1; }
done

# ── HARD SAFETY GUARD — never write the source project (kahdb) ───────────────
SRC_RAW="$(tr -d '[:space:]' < "$SRC_URL_FILE")"; TGT_RAW="$(tr -d '[:space:]' < "$TGT_URL_FILE")"
src_ref="$(printf '%s' "$SRC_RAW" | grep -oE '[a-z]{20}' | head -1)"
tgt_ref="$(printf '%s' "$TGT_RAW" | grep -oE '[a-z]{20}' | head -1)"
[ "$TGT_RAW" = "$SRC_RAW" ] && { echo "REFUSING: target equals source." >&2; exit 2; }
if [ -n "$src_ref" ] && [ "$tgt_ref" = "$src_ref" ]; then
  echo "REFUSING: target project ref equals the source project — migrate.sh never writes the source (kahdb)." >&2; exit 2
fi
unset SRC_RAW TGT_RAW
pg_connect_from_file "$TGT_URL_FILE"
existing="$(psql -Atc "select count(*) from information_schema.tables where table_schema='courtswiss' and table_name like 'cs\_%';" 2>/dev/null || echo ERR)"
[ "$existing" = "ERR" ] && { echo "REFUSING: cannot read target to confirm it is empty." >&2; exit 2; }
[ "$existing" != "0" ] && { echo "REFUSING: target already has $existing cs_ tables — not an empty new project." >&2; exit 2; }
echo "guard OK: target is a distinct, empty project."

echo "== 1. schema on TARGET (validated order: pre-data -> functions -> post-data -> grants) =="
pg_connect_from_file "$TGT_URL_FILE"
psql -v ON_ERROR_STOP=1 -c "create schema if not exists courtswiss;"
# A fresh Supabase project already provides schema auth + auth.uid(), the
# 'extensions' schema with pgcrypto (extensions.gen_random_uuid/bytes), and the
# anon/authenticated/service_role roles — no extra extensions needed for cs_*.
psql -v ON_ERROR_STOP=1 -c "set check_function_bodies=off;" -f "$OUT/cs_predata.sql"
psql -v ON_ERROR_STOP=1 -c "set check_function_bodies=off;" -f "$OUT/cs_functions.sql"
psql -v ON_ERROR_STOP=1 -f "$OUT/cs_postdata.sql"
psql -v ON_ERROR_STOP=1 -f "$OUT/cs_grants.sql"
echo "== 1b. hardened anon recovery (admin-only RPC + audit); vulnerable RPC intentionally NOT created =="
psql -v ON_ERROR_STOP=1 -f "$HERE/hardened_recovery.sql"

echo "== 2. AUTH subset (103 ids, id-preserving) from one-time export =="
psql -v ON_ERROR_STOP=1 -c "copy auth.users from stdin"      < "$EXPORT_DIR/users.copy"
psql -v ON_ERROR_STOP=1 -c "copy auth.identities from stdin" < "$EXPORT_DIR/identities.copy"

echo "== 3. cs_ data from one-time export =="
psql -v ON_ERROR_STOP=1 -f "$EXPORT_DIR/cs_data.sql"

echo "== 4. reset sequences owned by cs_ tables (none expected: cs_ use uuid PKs) =="
while read -r s; do [ -z "$s" ] && continue
  psql -c "select setval('courtswiss.$s', coalesce((select last_value from courtswiss.$s),1));" || true
done < "$OUT/cs_sequences.txt"

echo "== 5. verify counts vs authoritative export baseline =="
: > "$OUT/target_counts.txt"
while read -r t; do [ -z "$t" ] && continue
  echo "count $t $(psql -Atc "select count(*) from courtswiss.$t;")" >> "$OUT/target_counts.txt"
done < <(psql -Atc "select tablename from pg_tables where schemaname='courtswiss' and tablename like 'cs\_%' order by 1;")
if diff <(sort "$EXPORT_DIR/baseline_counts.txt") <(sort "$OUT/target_counts.txt") >/dev/null; then
  echo "COUNTS MATCH export baseline"
else
  echo "COUNTS DIFFER vs export baseline — investigate before cutover:"
  diff <(sort "$EXPORT_DIR/baseline_counts.txt") <(sort "$OUT/target_counts.txt") || true
fi
echo "DONE (target populated). Next: auth config + SMTP, functions/cron, app .env + build, password test."
