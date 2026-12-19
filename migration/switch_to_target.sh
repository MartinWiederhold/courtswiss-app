#!/usr/bin/env bash
# ============================================================================
# Step 5 — switch the app's embedded config from the shared source (kahdb) to
# the dedicated LineUp TARGET project. REVERSIBLE, GUARDED, and NOT auto-run:
# it requires the target URL + anon key to be passed explicitly, and refuses
# known-wrong references. Run only AFTER the target project exists and is
# approved. The iOS/Android/web artifacts must be rebuilt afterwards.
#
#   TARGET_URL=https://<ref>.supabase.co \
#   TARGET_ANON_KEY=<anon-key> \
#   bash migration/switch_to_target.sh
# ============================================================================
set -euo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd)"
ENV_FILE="$REPO/.env"

: "${TARGET_URL:?Set TARGET_URL=https://<ref>.supabase.co}"
: "${TARGET_ANON_KEY:?Set TARGET_ANON_KEY=<anon key>}"

# ── Guards against the wrong project reference ──────────────────────────────
case "$TARGET_URL" in
  https://*.supabase.co) : ;;
  *) echo "REFUSE: TARGET_URL must be https://<ref>.supabase.co" >&2; exit 2 ;;
esac
if [[ "$TARGET_URL" == *"kahdbtieizpenqxaysqf"* ]]; then
  echo "REFUSE: that is the shared SOURCE project (kahdb), not the dedicated target." >&2; exit 2
fi
if [[ "$TARGET_URL" == *"weuqodbgsarywmhyafhg"* ]]; then
  echo "REFUSE: that is the deleted old project." >&2; exit 2
fi
# anon-key sanity: must be a JWT whose ref matches TARGET_URL
ref="$(printf '%s' "$TARGET_URL" | sed -E 's#https://([a-z0-9]+)\.supabase\.co#\1#')"
payload="$(printf '%s' "$TARGET_ANON_KEY" | cut -d. -f2)"; pad=$(( (4 - ${#payload} % 4) % 4 ))
payload="$payload$(printf '=%.0s' $(seq 1 $pad))"
key_ref="$(printf '%s' "$payload" | tr '_-' '/+' | base64 -d 2>/dev/null | python3 -c 'import sys,json;print(json.load(sys.stdin).get("ref",""))' 2>/dev/null || true)"
if [[ "$key_ref" != "$ref" ]]; then
  echo "REFUSE: anon-key ref ($key_ref) does not match TARGET_URL ref ($ref)." >&2; exit 2
fi

# ── Backup + write ──────────────────────────────────────────────────────────
ts="$(date +%Y%m%d-%H%M%S 2>/dev/null || echo backup)"
cp "$ENV_FILE" "$ENV_FILE.bak.$ts"
echo "Backed up .env -> .env.bak.$ts"

tmp="$(mktemp)"
awk -v url="$TARGET_URL" -v key="$TARGET_ANON_KEY" '
  /^SUPABASE_URL=/      { print "SUPABASE_URL=" url; next }
  /^SUPABASE_ANON_KEY=/ { print "SUPABASE_ANON_KEY=" key; next }
  { print }
' "$ENV_FILE" > "$tmp" && mv "$tmp" "$ENV_FILE"

echo "Updated .env:"
grep -E '^SUPABASE_URL=' "$ENV_FILE"

cat <<NOTE

Next (manual, after this switch):
  • Rebuild iOS:     flutter build ipa      (verify embedded .env in the archive/ipa)
  • Rebuild Android: flutter build appbundle (verify embedded .env)
  • Web: the Netlify bundle under public/assets/*.js hardcodes the old ref —
    rebuild the React landing/join app against TARGET_URL and redeploy.
  • Bundle id stays ch.onewell.lineup (unchanged).
  • Plan re-login: sessions from the old project are invalid against the target.
NOTE
