#!/usr/bin/env bash
# ──────────────────────────────────────────────────────────────────────────
# export_lineup.sh — ONE-TIME, LineUp-SCOPED read export from the source
# (kahdb). Produces the data + auth artifacts that migrate.sh imports.
#
# Why this exists: the temporary preflight read role is correct for schema/DDL
# but sees 0 rows under RLS. A faithful DATA/AUTH export needs a read that can
# see rows — i.e. a one-time AUTHORIZED owner/admin connection. This script
# does NOT create or require a permanent owner/BYPASSRLS role: it just uses an
# authorized connection you provide once, and limits EVERY query to LineUp
# (courtswiss.cs_* + the 103 accounts referenced by cs_app_profiles).
#
# Reads the connection from a file (URI kept off argv via lib_conn.sh).
#   EXPORT_URL_FILE=~/.config/lineup-migration/kahdb_admin.url \
#   EXPORT_DIR=~/.config/lineup-migration/export \
#   ./migration/export_lineup.sh
#
# Output (chmod 600, OUTSIDE git): users.copy, identities.copy, cs_data.sql,
# baseline_counts.txt. Contains auth rows/hashes → treat as secret; delete
# after import.
# ──────────────────────────────────────────────────────────────────────────
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
source "$HERE/lib_conn.sh"
: "${EXPORT_URL_FILE:?set EXPORT_URL_FILE (authorized one-time read connection)}"
EXPORT_DIR="${EXPORT_DIR:-$HOME/.config/lineup-migration/export}"
mkdir -p "$EXPORT_DIR"; chmod 700 "$EXPORT_DIR"
case "$EXPORT_DIR" in *"/swisscourt/"*) echo "REFUSING: export dir inside repo." >&2; exit 2;; esac
umask 077

PGDUMP="/opt/homebrew/opt/postgresql@17/bin/pg_dump"; command -v "$PGDUMP" >/dev/null || PGDUMP=pg_dump
pg_connect_from_file "$EXPORT_URL_FILE"

echo "== identity (authorized export connection) =="; psql -Atc "select current_user, current_database();"

echo "== authoritative baseline counts (LineUp cs_* only) =="
: > "$EXPORT_DIR/baseline_counts.txt"
while read -r t; do [ -z "$t" ] && continue
  echo "count $t $(psql -Atc "select count(*) from courtswiss.$t;")" >> "$EXPORT_DIR/baseline_counts.txt"
done < <(psql -Atc "select tablename from pg_tables where schemaname='courtswiss' and tablename like 'cs\_%' order by 1;")
echo "   -> $EXPORT_DIR/baseline_counts.txt"

echo "== auth subset: ONLY the accounts referenced by cs_app_profiles (the 103) =="
psql -Atc "copy (select * from auth.users where id in
  (select user_id from courtswiss.cs_app_profiles)) to stdout" > "$EXPORT_DIR/users.copy"
psql -Atc "copy (select * from auth.identities where user_id in
  (select user_id from courtswiss.cs_app_profiles)) to stdout" > "$EXPORT_DIR/identities.copy"
echo "   -> users.copy ($(wc -l < "$EXPORT_DIR/users.copy" | tr -d ' ') rows), identities.copy ($(wc -l < "$EXPORT_DIR/identities.copy" | tr -d ' ') rows)"

echo "== LineUp data: courtswiss.cs_* ONLY (no other-app data) =="
"$PGDUMP" --data-only --no-owner -t 'courtswiss.cs_*' > "$EXPORT_DIR/cs_data.sql"
echo "   -> cs_data.sql ($(grep -c '^COPY ' "$EXPORT_DIR/cs_data.sql") COPY blocks)"

chmod 600 "$EXPORT_DIR"/*
echo "DONE. Artifacts in $EXPORT_DIR (chmod 600, outside git). migrate.sh will import them; delete after cutover."
