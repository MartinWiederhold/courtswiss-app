# LineUp bleibt in kahdb — In-Place-Reset über verifizierten HTTPS-Link

Entscheidung: kein eigenes Projekt, keine Migration, kein projektweiter
Mail-Hook. Versandweg = Edge Function `lineup-password-reset`.

## Recovery-Flow (verifizierter HTTPS-Link, PKCE-unabhängig, scanner-sicher)
1. Edge Function nimmt aus Admin-`generate_link` (**ohne** `redirect_to`) den
   `hashed_token` und baut den **verifizierten Universal/App-Link**
   `https://courtswiss.netlify.app/reset-password?token_hash=…&type=recovery`.
2. iOS (AASA) / Android (assetlinks) öffnen diesen Link **direkt in der App**;
   ist die App nicht installiert, erscheint die passive Seite
   `public/reset-password.html` (Onewell-frei).
3. `DeepLinkService` erkennt den Link (HTTPS **und** Custom-Scheme-Fallback),
   legt `token_hash` ab und meldet ihn über `onRecoveryTokenHash`.
4. `AuthGate` ruft **erst wenn es lauscht** `verifyOTP(type: recovery,
   tokenHash:)` → gotrue feuert `passwordRecovery` → „Neues Passwort"
   (einmalig, `navigatorKey`, Kalt-/Warmstart) → `updateUser` → Login neu.

**Scanner-Sicherheit:** Der Recovery-Token wird **ausschließlich** durch
`verifyOTP` (POST /auth/v1/verify) in der App eingelöst. Ein Mail-Scanner, der
den HTTPS-Link bloß per GET abruft, lädt nur die passive Seite — **kein**
`verifyOTP`, also **keine** Einlösung. (Deshalb kein GoTrue-`/verify`-Link.)

## Braucht der Flow eine neue Redirect-Allowlist-Regel? → NEIN
`verifyOTP(token_hash)` nutzt **kein** `redirect_to`; `generate_link` wird
**ohne** `redirect_to` aufgerufen. Damit ist die Supabase-Redirect-Allowlist
nicht involviert → **unverändert lassen** (Site-URL/global ebenfalls).

## Verifizierungsdateien (gehostet unter courtswiss.netlify.app/.well-known/)
- `public/.well-known/apple-app-site-association` — `appID`
  `A6P8UG6P5N.ch.onewell.lineup`, Pfade `/reset-password*`, `/join*`.
- `public/.well-known/assetlinks.json` — Paket `ch.onewell.lineup`, SHA-256 des
  Release/Upload-Keystores (= Signatur von `public/lineup.apk`).
  **Falls Play App Signing aktiv:** zusätzlich den App-Signing-Fingerprint aus
  der Play Console ergänzen (sonst verifiziert der Play-Build den Link nicht).
- iOS-Entitlement `applinks:courtswiss.netlify.app` ist bereits gesetzt;
  Android-Manifest hat jetzt `autoVerify`-Intent-Filter für `/reset-password`.
- Netlify: `/reset-password` → passive Seite; `.well-known`-Dateien mit
  `application/json` ausgeliefert.

## Deploy (braucht autorisierten Dashboard-/PAT-Zugang — nicht per service_role)
```
# additive Objekte (Tabelle + RPC in courtswiss) im SQL-Editor:
migration/lineup_reset_backend.sql
# Function:
supabase functions deploy lineup-password-reset --no-verify-jwt --project-ref kahdbtieizpenqxaysqf
supabase secrets set SERVICE_ROLE_KEY=… SENDGRID_API_KEY=… --project-ref kahdbtieizpenqxaysqf
# Netlify: public/ neu deployen (AASA, assetlinks, reset-password.html, netlify.toml)
```

## Endpunkt-Absicherung (gebaut, validiert)
Nur registrierte LineUp-Konten; Rate-Limit pro Adresse (3) und pro Client-IP
(20)/15 min; einheitliche `{ok:true}`-Antwort; Secrets nur serverseitig; keine
Mail/Links/Token in Logs; Click-/Open-Tracking aus.

## Gemeinsame Abnahme (Gerät mit kahdb-Build, autorisiertes Testkonto)
Login mit Altpasswort → „Passwort vergessen" → Mail von
`LineUp <wiederhold.martin@web.de>`, Betreff „LineUp – Passwort zurücksetzen",
Onewell-frei (Vorschau/HTML/Text/Footer/Linkziele) → Link öffnet LineUp (kalt &
warm) → neues Passwort speichern → abmelden → erneuter Login. Build/Link allein
zählt nicht.
