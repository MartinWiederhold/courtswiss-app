#!/usr/bin/env bash
# ──────────────────────────────────────────────────────────────────────────
# reconcile.sh — compare SOURCE (kahdb) and TARGET (new LineUp project) for the
# cs_* tables. Detects INSERTS / UPDATES / DELETIONS via primary key + per-row
# content hash (no DB-side FKs exist, so reconciliation is logical).
#
# READ-ONLY on both sides. URIs kept off argv via lib_conn.sh. Two-pass:
# dump (pk,hash) per side to private temp files, then diff. Emits COUNTS only.
#
#   SRC_URL_FILE=~/.config/lineup-migration/kahdb_ro.url \
#   TGT_URL_FILE=~/.config/lineup-migration/target_ro.url \
#   ./migration/reconcile.sh
# ──────────────────────────────────────────────────────────────────────────
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
source "$HERE/lib_conn.sh"
: "${SRC_URL_FILE:?set SRC_URL_FILE}"; : "${TGT_URL_FILE:?set TGT_URL_FILE}"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/lineup-recon.XXXXXX")"; chmod 700 "$WORK"
trap 'rm -rf "$WORK"' EXIT INT TERM   # (pk,hash) pairs are not auth data, still kept out of repo

# Discover cs_ tables + PK columns from SOURCE.
pg_connect_from_file "$SRC_URL_FILE"
mapfile -t TABLES < <(psql -Atc "
select c.relname||'|'||string_agg(a.attname,',' order by k.n)
from pg_index i join pg_class c on c.oid=i.indrelid
join pg_namespace ns on ns.oid=c.relnamespace
join lateral unnest(i.indkey) with ordinality k(attnum,n) on true
join pg_attribute a on a.attrelid=c.oid and a.attnum=k.attnum
where i.indisprimary and ns.nspname='courtswiss' and c.relname like 'cs_%'
group by c.relname order by c.relname;")

dump_side() { # $1=label
  for row in "${TABLES[@]}"; do
    local t="${row%%|*}" pk="${row##*|}"
    psql -Atc "select md5(($pk)::text)||':'||md5(to_jsonb(x)::text) from courtswiss.$t x" \
      2>/dev/null | sort > "$WORK/$1.$t" || : > "$WORK/$1.$t"
  done
}
pg_connect_from_file "$SRC_URL_FILE"; dump_side src
pg_connect_from_file "$TGT_URL_FILE"; dump_side tgt

printf "%-26s %8s %8s | %8s %8s %8s\n" table src tgt missing extra changed
for row in "${TABLES[@]}"; do
  t="${row%%|*}"
  s="$WORK/src.$t"; g="$WORK/tgt.$t"; [ -f "$g" ] || : > "$g"
  sc=$(wc -l < "$s" | tr -d ' '); gc=$(wc -l < "$g" | tr -d ' ')
  skeys=$(cut -d: -f1 "$s" | sort); tkeys=$(cut -d: -f1 "$g" | sort)
  missing=$(comm -23 <(echo "$skeys") <(echo "$tkeys") | grep -c . || true)  # src-only (not imported / deleted in tgt)
  extra=$(comm -13 <(echo "$skeys") <(echo "$tkeys") | grep -c . || true)    # tgt-only (created since cutover)
  common=$(comm -12 <(echo "$skeys") <(echo "$tkeys"))
  changed=$(comm -3 <(sort "$s") <(sort "$g") | cut -d: -f1 | sort -u | grep -Fxf <(echo "$common") | grep -c . || true)
  printf "%-26s %8s %8s | %8s %8s %8s\n" "$t" "$sc" "$gc" "$missing" "$extra" "$changed"
done
echo "legend: missing=src-only  extra=tgt-only(new since cutover)  changed=same PK different content"
