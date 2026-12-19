# Support Contact Setup

> **⚠️ Veraltet (Dez 2026) — gilt nicht mehr für LineUp.**
> Die Funktion heisst jetzt `lineup-support-contact` und sendet an
> `wiederhold.martin@web.de` über SendGrid. Alle Secrets tragen das Präfix
> `LINEUP_` (geteiltes kahdb-Projekt, siehe `FIX-REPORT.md`).

## Purpose (aktuell)

Adds a Supabase Edge Function `lineup-support-contact` that sends support emails
via SendGrid to `wiederhold.martin@web.de` (or `LINEUP_SUPPORT_TO_EMAIL` override).

## Required Secrets (aktuell)

Set LineUp-owned secrets in the shared Supabase project (`kahdbtieizpenqxaysqf`).
Never set a generic `SENDGRID_API_KEY` — that name is used by Onewell in the same
project.

```bash
supabase secrets set LINEUP_SENDGRID_API_KEY=YOUR_SENDGRID_API_KEY \
  --project-ref kahdbtieizpenqxaysqf
# optional overrides (defaults = wiederhold.martin@web.de):
# supabase secrets set LINEUP_SENDGRID_FROM_EMAIL=... --project-ref kahdbtieizpenqxaysqf
# supabase secrets set LINEUP_SUPPORT_TO_EMAIL=...    --project-ref kahdbtieizpenqxaysqf
```

Notes:
- The `From` address must be verified in SendGrid.

## Deploy

```bash
supabase functions deploy lineup-support-contact \
  --project-ref kahdbtieizpenqxaysqf
```

## Local Run (manual)

```bash
supabase start
supabase functions serve support-contact --no-verify-jwt
```

Example request:

```bash
curl -i --location --request POST "http://127.0.0.1:54321/functions/v1/support-contact" \
  --header "Content-Type: application/json" \
  --data '{
    "category": "TECHNICAL",
    "subject": "Login Problem",
    "message": "Ich kann mich seit heute nicht mehr anmelden. Bitte prüfen.",
    "email": "spieler@example.com",
    "userId": "00000000-0000-0000-0000-000000000000",
    "userEmail": "user@example.com",
    "platform": "ios",
    "appVersion": "unknown"
  }'
```

Expected responses:
- `200` → `{ "ok": true }`
- `400` → `{ "ok": false, "error": "validation_error" }`
- `429` → `{ "ok": false, "error": "rate_limited" }`
- `500` → `{ "ok": false, "error": "send_failed" }`

## Security Notes

- No SendGrid secret is used in Flutter client code.
- Client only calls Supabase function `support-contact`.
- SendGrid API key is read server-side via `Deno.env`.
