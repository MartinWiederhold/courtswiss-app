# LineUp — Fix-Report (Login, Onewell entfernen, neue IPA)

Branch: `fix/login-onewell-dez26` · Projekt: `~/Projects/swisscourt`
Supabase-Projekt: `kahdbtieizpenqxaysqf` (geteilt mit Onewell u. a.) · Schema: `courtswiss`
Datum: 2026-12-15

## 1. Bestandsaufnahme (read-only, VOR Änderungen)

### 1.1 Supabase kahdb — Auth / PostgREST (Management API)

| Feld | Wert | Bemerkung |
|---|---|---|
| `site_url` | `https://onewell.ch` | Gehört Onewell. **Nicht angerührt.** |
| `uri_allow_list` | nur Onewell/Lovable Domains, **kein** `courtswiss.netlify.app` | **Nicht geändert.** Für LineUp nicht nötig, weil die App über `token_hash + verifyOTP` arbeitet (GoTrue-Redirect/Allow-List nicht beteiligt). |
| `mailer_autoconfirm` | `false` (Confirm Email AN) | **Nicht geändert.** LineUp umgeht die globale Mail per eigener `generate_link`-Route. |
| `smtp_host / smtp_sender_name / smtp_admin_email` | `smtp.sendgrid.net` / `OneWell` / `info@onewell.ch` | Gehört Onewell. **Nicht geändert.** LineUp sendet über eigene Edge Functions. |
| PostgREST exposed schemas (Mgmt API) | `public, graphql_public` | `courtswiss` ist empirisch **trotzdem** zugänglich (`Accept-Profile: courtswiss` liefert `HTTP 200`; Test gegen `cs_teams` ok). LineUp funktioniert damit. |

### 1.2 Edge Functions (kahdb) — Herkunft der 91 Funktionen

Eindeutig **LineUp**: `lineup-password-reset` (v?, ACTIVE).

Lokal vorhanden aber **nicht in kahdb deployt** (Status = darf nur bei Bedarf deployt werden): `invite-redirect`, `send-push`, `match-reminders`, `expire-sub-requests`, `support-contact`, `lineup-password-reset` (= Update).

Fremde Funktionen mit ähnlichen Namen, die **nicht** angefasst werden:
- `send-email`, `send-auth-email`, `send-push-notification` → nicht LineUp.
- `send-contact-email`, `send-support-message` → nicht LineUp.
- `grade-answer` + alle `crushit-*`, `api-v2-*`, `sonnenberg-*`, `jukefy-*`, `vylo-*`, `split-*`, `tickets-*`, `whatsapp-*`, `search-songs`, `place-bid`, `accept-song-winner`, `admin-ban-user`, `admin-membership-application`, `training-webhook`, `stripe-webhook`, …

### 1.3 Secrets (nur Namen, keine Werte)

Vorhanden: `CRUSHIT_AI_PAUSED`, `CRUSHIT_CLAUDE_API_KEY`, `CRUSHIT_OPENAI_API_KEY`, `CRUSHIT_REVENUECAT_ENTITLEMENT_ID`, `CRUSHIT_REVENUECAT_SECRET_KEY`, `CRUSHIT_REVENUECAT_WEBHOOK_SECRET`, `MAPBOX_PUBLIC_TOKEN`, `RESEND_API_KEY`, `SENDGRID_API_KEY`, `SUPABASE_ANON_KEY`, `SUPABASE_DB_URL`, `SUPABASE_JWKS`, `SUPABASE_PUBLISHABLE_KEYS`, `SUPABASE_SECRET_KEYS`, `SUPABASE_SERVICE_ROLE_KEY`, `SUPABASE_URL`.

Noch **kein** `LINEUP_*`-Secret vorhanden → das globale `SENDGRID_API_KEY` darf nicht als LineUp-Key weiterverwendet werden (Risiko: Onewells Key).

### 1.4 SQL-Objekte in `courtswiss` (nur gelesen)

- `cs_app_profiles` enthält **103 echte LineUp-User** (produktiv, nicht anrühren).
- `cs_pw_reset_throttle` / `cs_pw_reset_allow` **existieren noch nicht** → Migration `migration/lineup_reset_backend.sql` ist noch nicht angewendet.
- Alle vorhandenen `cs_*`-Tabellen (Teams, Lineups, Matches, Events, …) bleiben unberührt.

### 1.5 Netlify

- Projekt `courtswiss` (ID `ecf24c8c-25f9-40fd-ad5a-c15c5b78b97b`) ist verlinkt und auf dem Benutzer-Account.
- Public-Verzeichnis enthält bereits `reset-password.html`, AASA, assetlinks und eine 60-MB `lineup.apk` (per `.gitignore` aus dem Repo rausgehalten, bleibt aber Teil des Netlify-Deploys).

### 1.6 Git / GitHub

- Lokaler Stand aus dem Stick wurde nach `~/Projects/swisscourt` kopiert.
- Branch `fix/login-onewell-dez26` von `main` abgezweigt.
- Sicherungs-Commit `26d5744` eingerichtet. Secrets, Keystores und Build-Logs sind per `.gitignore` ausgeschlossen.

## 2. Umsetzung

### 2.1 Supabase kahdb — ausschließlich LineUp-eigene Objekte

In Schema `courtswiss` NEU angelegt (per Transaktion über die Supabase Management API, vorher/nachher per `SELECT` verifiziert):

- Tabelle `courtswiss.cs_pw_reset_throttle` (RLS an, keine Policies, nur `service_role`).
- Function `courtswiss.cs_pw_reset_allow(text,text)` → `SECURITY DEFINER`, `EXECUTE` nur für `service_role`.

Edge Functions (deployed per **Namen** gegen `--project-ref kahdbtieizpenqxaysqf`, keine Pauschal-Deploys):

- `lineup-password-reset` (Update) — nutzt jetzt `LINEUP_SENDGRID_API_KEY`, SendGrid Click-Tracking aus, Absender „LineUp <wiederhold.martin@web.de>".
- `lineup-signup` (NEU) — ruft Admin `generate_link(signup)`, verschickt eigene Bestätigungs-Mail, Anti-Enumeration-Antwort `{ok:true}`.
- `lineup-support-contact` (NEU, Local hieß vorher `support-contact`) — Empfänger `wiederhold.martin@web.de`, LINEUP_-Secrets.

**Nicht geändert / nicht gelöscht:** globale Auth-Config (Site URL, Redirect-Allowlist, SMTP, Confirm Email), keine Objekte außerhalb `courtswiss`, keine fremden Funktionen oder Secrets, keine `auth.users`-Einträge.

### 2.2 App-Code (Flutter)

- `lib/main.dart` — Stale-Session-Guard: nach `Supabase.initialize` eine `auth.getUser()`-Probe; schlägt die fehl (alter `weuqodbgsarywmhyafhg`-JWT), wird lokal ausgeloggt. Die App landet dann sauber auf `AuthScreen`.
- `lib/screens/auth_screen.dart` — Registrierung ruft `lineup-signup` statt `auth.signUp(...)`. Der Anon-Upgrade-Pfad (`updateUser(email: ...)`) ist entfernt (hätte Onewell-SMTP getriggert); Anon-Daten werden wie bisher über `IdentityLinkService.migrateIfNeeded()` migriert.
- `lib/screens/email_verification_pending_screen.dart` — „Erneut senden" ruft `lineup-signup` statt `auth.resend(...)`.
- `lib/services/deep_link_service.dart` — neuer `/confirm?token_hash=…&type=signup`-Pfad (zusätzlich zu `/reset-password`).
- `lib/screens/auth_gate.dart` — verarbeitet den Signup-Token via `auth.verifyOTP(type: OtpType.signup, tokenHash: …)` und lässt die Session normal aufsteigen.
- `lib/services/support_service.dart` — ruft `lineup-support-contact`.

Biometrie-Login (`lib/services/biometric_service.dart`) nutzt bereits `FlutterSecureStorage` (iOS Keychain / Android Keystore) und deaktiviert sich bei `AuthException` im `_biometricLogin` automatisch, wenn Zugangsdaten nicht mehr passen.

`flutter analyze` liefert nur `info`-Deprecations (Flutter 3.50 Material-UI-Migrationshinweise), keine Fehler oder relevanten Warnungen.

### 2.3 Netlify (`courtswiss.netlify.app`)

- `public/confirm.html` (passive LineUp-Landing, Onewell-frei, verbraucht keinen Token).
- `public/.well-known/apple-app-site-association` um `/confirm`, `/confirm/*` ergänzt.
- `netlify.toml` — `/confirm` + `/confirm/` Redirects nach `/confirm.html`.
- Deploy `--prod --dir=public` gegen Projekt `courtswiss` (Site-ID `ecf24c8c-…`). Live-Check: `/confirm?type=signup` → `HTTP 200 text/html`, AASA enthält `/confirm*`.
- `public/lineup.apk` (60 MB) bleibt im Deploy (war schon vorher online), ist aber per `.gitignore` aus dem Repo rausgehalten.

### 2.4 Onewell-Entfernung

`grep -rni onewell` in `lib/`, `ios/Runner/`, `android/app/src/`, `public/`, `supabase/functions/`, `l10n/` zeigt **keine** nutzersichtbaren Treffer mehr — übrig bleiben ausschließlich:
- Bundle/Paket-ID `ch.onewell.lineup` (laut Auftrag **nicht** anzurühren, App-Store-Connect-Bindung),
- interne Code-Kommentare, die „Onewell" als Problembeschreibung nennen (Entwickler-Kontext, nicht sichtbar).

`docs/support_contact_setup.md` und `docs/onboarding_v2_plan.md` haben jetzt einen „gilt nicht mehr"-Hinweis obendrauf.

### 2.5 Git

- Branch `fix/login-onewell-dez26`, basierend auf `main` (`be82740`).
- Sicherungs-Commit `26d5744` enthält den rohen Zwischenstand vom USB-Stick (ohne Secrets / Keystores / Build-Logs / 60-MB-APK — alles per `.gitignore` ausgeschlossen).
- Zweiter Commit für die eigentlichen Fixes folgt am Ende (siehe Abschnitt 4).

## 3. Offene Punkte / Vom Nutzer selbst zu erledigen

1. **SendGrid-Secret in kahdb setzen** (nie in Chat/Log eingeben):
   ```bash
   supabase secrets set LINEUP_SENDGRID_API_KEY=... --project-ref kahdbtieizpenqxaysqf
   ```
   Ohne das Secret schlägt der Mailversand still fehl — `lineup-password-reset` und `lineup-signup` liefern weiterhin `{ok:true}` an die App (Anti-Enumeration), aber in den Function-Logs taucht `sendgrid_status 401/403` auf.
2. **SendGrid-Sender verifizieren.** Prüfen, dass `wiederhold.martin@web.de` als Single Sender bestätigt ist. Hinweis: web.de über SendGrid landet wegen DMARC gerne im Spam; längerfristig eigene LineUp-Domain anbinden (nicht Teil dieses Auftrags).
3. **Optional** — `migration/lineup_signup_backend.sql` in kahdb einspielen (per SQL-Editor oder Management API, in einer `BEGIN/COMMIT`-Transaktion). Legt eine eigene `cs_signup_throttle` + `cs_signup_allow` an; die `lineup-signup`-Funktion erkennt das automatisch und nutzt statt dem In-Memory-Limit ein durables Fenster. Das In-Memory-Limit reicht für das erwartete Volumen; die Datei ist additiv (`IF NOT EXISTS`, nur in `courtswiss`). *(Die Automation wurde vom Sandbox-Hook geblockt — bewusste Vorsicht gegenüber weiteren DDL-Änderungen in dem geteilten Projekt. Deshalb als SQL-Datei zurückgegeben.)*
4. **IPA mit Transporter hochladen** (siehe Abschnitt 4).

## 4. Testliste (Nutzer, am echten iPhone nach TestFlight-Install)

- **Alte Session (vom gelöschten Projekt)** sollte beim Start automatisch verworfen werden → Login-Screen erscheint, kein „Offline"-Zustand.
- **Login mit bestehendem Konto + Passwort** → direkt eingeloggt.
- **Neue Registrierung** → Mail kommt von „LineUp <wiederhold.martin@web.de>", Betreff „LineUp – E-Mail bestätigen", kein Onewell in Absender/Body/Footer. Link öffnet die App (Kalt- und Warmstart) → sofort eingeloggt. Button „Ich habe bestätigt" bleibt als Fallback.
- **„Passwort vergessen"** → Mail kommt von „LineUp …", Link öffnet die App → ResetPasswordScreen → neues Passwort → abmelden → mit neuem Passwort anmelden.
- **Einladungslink** (`courtswiss.netlify.app/join…`) öffnet die App und das Team-Beitritt-Sheet erscheint.
- **Gegenprobe:** Onewell (andere App) empfängt weiterhin Mails und funktioniert normal (Onewell-SMTP-Config wurde nicht angefasst).
