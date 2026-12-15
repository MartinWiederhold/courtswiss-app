#!/usr/bin/env bash
# ──────────────────────────────────────────────────────────────────────────
# check_supabase_project.sh — release-build guard. Fail a LineUp build if the
# packed .env points at the wrong Supabase project. Run before every release
# build / archive (and inspect the asset packed inside a built artifact).
#
#   EXPECTED_REF=<target-ref> ./migration/check_supabase_project.sh            # checks ./.env
#   EXPECTED_REF=<target-ref> ./migration/check_supabase_project.sh path/to/.env
#   FORBIDDEN_REFS=kahdbtieizpenqxaysqf,weuqodbgsarywmhyafhg EXPECTED_REF=... ./…
#
# EXPECTED_REF is the dedicated LineUp target project's ref (known once the
# project is created). FORBIDDEN_REFS defaults to the shared Onewell project and
# the deleted project, which must never ship.
# ──────────────────────────────────────────────────────────────────────────
set -euo pipefail
ENV_FILE="${1:-.env}"
EXPECTED_REF="${EXPECTED_REF:-}"
FORBIDDEN_REFS="${FORBIDDEN_REFS:-kahdbtieizpenqxaysqf,weuqodbgsarywmhyafhg}"

fail(){ echo "❌ project check FAILED: $*" >&2; exit 1; }
[ -n "$EXPECTED_REF" ] || fail "set EXPECTED_REF to the confirmed LineUp target ref"
[ -f "$ENV_FILE" ] || fail "env file not found: $ENV_FILE"

url="$(grep -E '^SUPABASE_URL=' "$ENV_FILE" | head -1 | cut -d= -f2- | tr -d '[:space:]')"
key="$(grep -E '^SUPABASE_ANON_KEY=' "$ENV_FILE" | head -1 | cut -d= -f2- | tr -d '[:space:]')"
[ -n "$url" ] || fail "SUPABASE_URL missing in $ENV_FILE"
[ -n "$key" ] || fail "SUPABASE_ANON_KEY missing in $ENV_FILE"

url_ref="$(printf '%s' "$url" | sed -E 's#^https?://([a-z0-9]+)\.supabase\.co/?$#\1#')"

IFS=',' read -ra bad <<< "$FORBIDDEN_REFS"
for b in "${bad[@]}"; do
  [ -n "$b" ] && [ "$url_ref" = "$b" ] && fail "SUPABASE_URL points at forbidden project '$b'"
done
[ "$url_ref" = "$EXPECTED_REF" ] || fail "SUPABASE_URL ref is '$url_ref', expected '$EXPECTED_REF' (url=$url)"
# The project ref lives base64-encoded inside the anon JWT, so decode its
# payload and check the "ref" claim (no plaintext grep — that would never match).
payload="$(printf '%s' "$key" | cut -d. -f2 | tr '_-' '/+')"
case $(( ${#payload} % 4 )) in 2) payload="$payload==";; 3) payload="$payload=";; esac
key_ref="$(printf '%s' "$payload" | base64 -D 2>/dev/null || printf '%s' "$payload" | base64 -d 2>/dev/null || true)"
key_ref="$(printf '%s' "$key_ref" | sed -E 's/.*"ref":"([a-z0-9]+)".*/\1/')"
[ -n "$key_ref" ] && [ "$key_ref" != "$EXPECTED_REF" ] && fail "ANON_KEY belongs to project '$key_ref', expected '$EXPECTED_REF'"

echo "✅ project OK: $EXPECTED_REF ($ENV_FILE)"
