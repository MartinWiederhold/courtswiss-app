#!/usr/bin/env bash
# ──────────────────────────────────────────────────────────────────────────
# preflight.sh — READ-ONLY live-schema + auth-aggregate preflight for the
# LineUp migration out of the shared kahdb project (schema courtswiss, cs_*).
#
# Uses the least-privilege role created by setup_readonly_role.sql:
#   - SELECT on courtswiss.cs_* only
#   - EXECUTE on courtswiss.lineup_auth_preflight() (aggregates only)
# The connection URI is kept OUT of process args via lib_conn.sh (PGPASSFILE).
# Emits NO secrets, NO password hashes, NO personal rows — structure + counts.
#
#   SRC_URL_FILE=~/.config/lineup-migration/kahdb_ro.url ./migration/preflight.sh
# ──────────────────────────────────────────────────────────────────────────
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
SRC_URL_FILE="${SRC_URL_FILE:-$HOME/.config/lineup-migration/kahdb_ro.url}"
OUT="$HERE/out"; mkdir -p "$OUT"; chmod 700 "$OUT"
: > "$OUT/preflight.err"; : > "$OUT/cs_tables.pgdump.err"   # fresh error logs each run
# shellcheck source=lib_conn.sh
source "$HERE/lib_conn.sh"
pg_connect_from_file "$SRC_URL_FILE"      # sets PG* env + PGPASSFILE (no argv URI)

echo "# identity (expect lineup_preflight_ro)"; psql -Atc "select current_user, current_database();"

echo "# 1) cs_* table DDL"
if pg_dump --schema-only --no-owner --no-privileges -t 'courtswiss.cs_*' > "$OUT/cs_tables.sql" 2>"$OUT/cs_tables.pgdump.err"; then
  echo "   -> $OUT/cs_tables.sql ($(grep -c 'CREATE TABLE' "$OUT/cs_tables.sql") tables)"
else
  echo "   !! pg_dump failed — see $OUT/cs_tables.pgdump.err (likely a privilege gap; record it)"
fi
[ -s "$OUT/cs_tables.pgdump.err" ] && echo "   (pg_dump warnings captured in cs_tables.pgdump.err)"
# Dependency-ordered sections for a clean rebuild (pre-data=tables, post-data=
# indexes/constraints/triggers/RLS/policies). Functions load between them.
pg_dump --schema-only --no-owner --no-privileges --section=pre-data  -t 'courtswiss.cs_*' > "$OUT/cs_predata.sql"  2>>"$OUT/cs_tables.pgdump.err" || true
pg_dump --schema-only --no-owner --no-privileges --section=post-data -t 'courtswiss.cs_*' > "$OUT/cs_postdata.sql" 2>>"$OUT/cs_tables.pgdump.err" || true
echo "   -> pre-data ($(grep -c 'CREATE TABLE' "$OUT/cs_predata.sql") tables) + post-data ($(grep -c 'CREATE POLICY' "$OUT/cs_postdata.sql") policies, $(grep -c 'CREATE TRIGGER' "$OUT/cs_postdata.sql") triggers)"

echo "# 2) cs_ function dependency CLOSURE (cs_* + trigger fns + policy-referenced helpers + body-called fns)"
psql -Atc "
with recursive
funcs as (select p.oid, p.proname, p.prosrc from pg_proc p
          join pg_namespace n on n.oid=p.pronamespace where n.nspname='courtswiss'),
seed as (
  select oid from funcs where proname like 'cs\_%'
  union
  select p.oid from pg_trigger t join pg_class c on c.oid=t.tgrelid
    join pg_namespace n on n.oid=c.relnamespace join pg_proc p on p.oid=t.tgfoid
    where n.nspname='courtswiss' and c.relname like 'cs\_%' and not t.tgisinternal
  union
  select d.refobjid from pg_depend d
    join pg_policy pol on pol.oid=d.objid and d.classid='pg_policy'::regclass
    join pg_class c on c.oid=pol.polrelid
    join pg_namespace cn on cn.oid=c.relnamespace and cn.nspname='courtswiss' and c.relname like 'cs\_%'
    join funcs f on f.oid=d.refobjid where d.refclassid='pg_proc'::regclass),
closure as (
  select oid from seed
  union
  select f2.oid from closure cl join funcs f1 on f1.oid=cl.oid
    join funcs f2 on f1.prosrc ~ ('\m'||f2.proname||'\M'))
select pg_get_functiondef(c.oid)||E';\n\n' from closure c
  join pg_proc p on p.oid=c.oid order by p.proname;
" > "$OUT/cs_functions.sql" 2>>"$OUT/preflight.err" || echo "   !! function dump gap (see preflight.err)"
echo "   -> $OUT/cs_functions.sql ($(grep -ciE 'CREATE (OR REPLACE )?FUNCTION' "$OUT/cs_functions.sql") functions)"

echo "# 3) RLS policies on cs_ tables"
psql -Atc "select tablename||' | '||policyname||' | '||cmd||' | '||array_to_string(roles,',')
from pg_policies where schemaname='courtswiss' and tablename like 'cs_%' order by 1;" \
  > "$OUT/cs_policies.txt" 2>>"$OUT/preflight.err" || true
echo "   -> $OUT/cs_policies.txt ($(wc -l < "$OUT/cs_policies.txt" | tr -d ' ') policies)"

echo "# 4) sequences owned by cs_ tables"
psql -Atc "select s.relname from pg_class s join pg_depend d on d.objid=s.oid
join pg_class t on t.oid=d.refobjid join pg_namespace n on n.oid=t.relnamespace
where s.relkind='S' and n.nspname='courtswiss' and t.relname like 'cs_%';" \
  > "$OUT/cs_sequences.txt" 2>>"$OUT/preflight.err" || true
echo "   -> $(wc -l < "$OUT/cs_sequences.txt" | tr -d ' ') sequences"

echo "# 5) extensions present"
psql -Atc "select extname from pg_extension order by 1;" > "$OUT/extensions.txt" 2>>"$OUT/preflight.err" || true

echo "# 6) EXACT row counts per cs_ table (reconciliation baseline)"
: > "$OUT/baseline_counts.txt"
while read -r t; do
  [ -z "$t" ] && continue
  c=$(psql -Atc "select count(*) from courtswiss.$t;" 2>>"$OUT/preflight.err" || echo "ERR")
  echo "count $t $c" >> "$OUT/baseline_counts.txt"
done < <(psql -Atc "select tablename from pg_tables where schemaname='courtswiss' and tablename like 'cs\_%' order by 1;")
echo "   -> $OUT/baseline_counts.txt"

echo "# 7) AUTH aggregates (LineUp accounts only, via SECURITY DEFINER fn — no hashes/PII)"
psql -Atc "select courtswiss.lineup_auth_preflight();" | tee "$OUT/auth_summary.json" || \
  echo "   !! lineup_auth_preflight() not callable — is the role granted EXECUTE? (record gap)"

echo "# 8) migrate_anon_user_data — installed definition + EXECUTE privileges (audit)"
psql -Atc "
select p.oid::regprocedure::text || ' | security_definer=' || p.prosecdef
     || ' | acl=' || coalesce(array_to_string(p.proacl,','),'(default: PUBLIC)')
from pg_proc p join pg_namespace n on n.oid=p.pronamespace
where p.proname='migrate_anon_user_data';" | tee "$OUT/anon_rpc_acl.txt" || true
psql -Atc "select pg_get_functiondef(p.oid) from pg_proc p where p.proname='migrate_anon_user_data';" \
  > "$OUT/migrate_anon_user_data.installed.sql" 2>>"$OUT/preflight.err" || true
echo "   -> definition saved to $OUT/migrate_anon_user_data.installed.sql (review old-side authorization)"

echo "DONE. Review $OUT/ (schema-only DDL + aggregates; no secrets/PII). Note any *.err gaps."
