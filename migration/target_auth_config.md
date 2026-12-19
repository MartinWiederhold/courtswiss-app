# Target project — Auth / SMTP / email template (apply in the NEW LineUp project only)

**Never change these in kahdb** (shared project). All values below are for the
dedicated LineUp target project.

## Authentication → URL Configuration
- **Site URL:** `https://courtswiss.netlify.app`
- **Redirect allow-list (exact):**
  - `io.courtswiss://reset-password`
  - `io.courtswiss://login`
- Keep existing invite flow working: invites use the `lineup://join?token=…`
  deep link (not a Supabase auth redirect) + the `invite-redirect` edge
  function — no allow-list entry needed, but keep the function deployed.

## Authentication → SMTP (Custom)
- Enable **Custom SMTP**:
  - Host `smtp.sendgrid.net`, Port `587`
  - Username `apikey`
  - Password = SendGrid **Mail Send** API key — server-side only, never in the
    repo/chat/build.
  - **Sender name:** `LineUp`
  - **Sender email:** `wiederhold.martin@web.de` (must be a verified Single
    Sender / authenticated domain in SendGrid)
- **SendGrid → Settings → Tracking → Click Tracking: OFF** (at least for these
  transactional auth mails). Click-tracking rewrites `{{ .ConfirmationURL }}`
  to an `sendgrid.net` redirect, which breaks the `io.courtswiss://…` deep link
  and leaks the one-time token through a third party. Verify the delivered
  link points straight at the LineUp project's `…supabase.co/auth/v1/verify…`.

## Authentication → Email Templates → Reset Password
- **Subject:** `LineUp – Passwort zurücksetzen`
- Use the Supabase-generated recovery link `{{ .ConfirmationURL }}` (do NOT
  hardcode any URL). No "Onewell" anywhere in subject, preview, body, footer or
  link targets.

**HTML:**
```html
<table width="100%" cellpadding="0" cellspacing="0" style="background:#f6f7f9;padding:24px">
  <tr><td align="center">
    <table width="440" cellpadding="0" cellspacing="0" style="background:#fff;border-radius:16px;padding:32px;font-family:-apple-system,Segoe UI,Roboto,sans-serif;color:#111">
      <tr><td style="font-size:20px;font-weight:700;padding-bottom:8px">LineUp</td></tr>
      <tr><td style="font-size:18px;font-weight:600;padding:8px 0">Passwort zurücksetzen</td></tr>
      <tr><td style="font-size:14px;line-height:1.6;color:#333;padding-bottom:20px">
        Du hast ein neues Passwort für dein LineUp-Konto angefordert. Tippe auf
        „Passwort zurücksetzen“, um ein neues Passwort festzulegen. Wenn du das
        nicht angefordert hast, kannst du diese E-Mail ignorieren.
      </td></tr>
      <tr><td style="padding-bottom:24px">
        <a href="{{ .ConfirmationURL }}" style="display:inline-block;background:#111;color:#fff;text-decoration:none;font-weight:600;font-size:15px;padding:12px 22px;border-radius:10px">Passwort zurücksetzen</a>
      </td></tr>
      <tr><td style="font-size:12px;color:#888;border-top:1px solid #eee;padding-top:16px">
        LineUp · Diese Nachricht wurde automatisch gesendet.
      </td></tr>
    </table>
  </td></tr>
</table>
```

**Plain-text alternative:**
```
LineUp – Passwort zurücksetzen

Du hast ein neues Passwort für dein LineUp-Konto angefordert.
Öffne diesen Link, um ein neues Passwort festzulegen:
{{ .ConfirmationURL }}

Wenn du das nicht angefordert hast, kannst du diese E-Mail ignorieren.
LineUp
```

## Note on the other templates
Confirm-signup / invite / magic-link templates in the target may keep Supabase
defaults but must also be Onewell-free; signup confirmation redirects to
`io.courtswiss://login` (already set in the app via `emailRedirectTo`).
