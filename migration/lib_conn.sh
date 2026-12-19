#!/usr/bin/env bash
# lib_conn.sh — source this to connect psql/pg_dump WITHOUT the URI on argv.
# Python reads the connection file ITSELF (only the PATH is passed as argv, not
# the URI) and writes: (a) a protected PGPASSFILE (0600) with the password
# properly escaped for .pgpass, and (b) a tab-separated env file with the
# non-secret params. Bash imports the env file WITHOUT eval. Both temp files
# are shredded on shell EXIT / on the next connection switch.
#
#   source "$(dirname "$0")/lib_conn.sh"
#   pg_connect_from_file ~/.config/lineup-migration/kahdb_ro.url
#   psql -Atc "select 1"     # uses PG* env + PGPASSFILE, no connstring on argv
_PG_PASSFILE=""; _PG_ENVFILE=""
_pg_cleanup(){
  [ -n "$_PG_PASSFILE" ] && { shred -u "$_PG_PASSFILE" 2>/dev/null || rm -f "$_PG_PASSFILE"; }
  [ -n "$_PG_ENVFILE" ]  && { shred -u "$_PG_ENVFILE"  2>/dev/null || rm -f "$_PG_ENVFILE"; }
  return 0   # never let set -e abort on an empty-var test above
}
trap _pg_cleanup EXIT INT TERM

pg_connect_from_file() {
  local f="$1"
  [ -f "$f" ] || { echo "connection file missing: $f" >&2; return 1; }
  umask 077
  # shred previous temp files before switching connection (no leaks on switch)
  _pg_cleanup
  _PG_PASSFILE="$(mktemp "${TMPDIR:-/tmp}/.pgpass.XXXXXX")"; chmod 600 "$_PG_PASSFILE"
  _PG_ENVFILE="$(mktemp  "${TMPDIR:-/tmp}/.pgenv.XXXXXX")";  chmod 600 "$_PG_ENVFILE"

  # Only the FILE PATH is passed to python (argv). Python opens the file and
  # never echoes the URI. pgpass special chars ( \  and  : ) are escaped.
  PGPASS_OUT="$_PG_PASSFILE" ENV_OUT="$_PG_ENVFILE" python3 - "$f" <<'PY' || { echo "failed to parse connection URI" >&2; return 1; }
import os, sys, urllib.parse as u
raw = open(sys.argv[1]).read().strip()
p = u.urlparse(raw)
host = p.hostname or ""
port = p.port or 5432
user = u.unquote(p.username or "")
pw   = u.unquote(p.password or "")
db   = (p.path or "/postgres").lstrip("/") or "postgres"
ssl  = dict(u.parse_qsl(p.query)).get("sslmode", "require")
# .pgpass escaping: backslash and colon must be backslash-escaped in field values
def esc(s): return s.replace("\\", "\\\\").replace(":", "\\:")
with open(os.environ["PGPASS_OUT"], "w") as fpw:
    fpw.write("%s:%s:%s:%s:%s\n" % (esc(host), port, esc(db), esc(user), esc(pw)))
    fpw.write("%s:%s:*:%s:%s\n"  % (esc(host), port, esc(user), esc(pw)))
with open(os.environ["ENV_OUT"], "w") as fe:
    for k, v in (("PGHOST", host), ("PGPORT", port), ("PGUSER", user),
                 ("PGDATABASE", db), ("PGSSLMODE", ssl)):
        fe.write("%s\t%s\n" % (k, v))
PY

  # Import non-secret env WITHOUT eval (export assigns the value literally).
  local k v
  while IFS=$'\t' read -r k v; do
    [ -n "$k" ] && export "$k=$v"
  done < "$_PG_ENVFILE"
  export PGPASSFILE="$_PG_PASSFILE"
}
