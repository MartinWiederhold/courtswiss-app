// ── LineUp password-reset email (LineUp-specific; no global config change) ──
// Sends a LineUp-branded reset email via SendGrid WITHOUT touching the shared
// project's global SMTP, Site URL, template, or any project-wide auth hook.
//
// Recovery handoff is PKCE-independent and cannot fall back to onewell.ch:
// we take the Admin generate_link `hashed_token` and build a pure app deep
// link `io.courtswiss://reset-password?token_hash=…&type=recovery`. The app
// calls verifyOTP(recovery, tokenHash) to obtain the recovery session — no
// GoTrue redirect, so the shared Site URL is never involved.
//
// Guards: only REGISTERED LineUp accounts, rate-limited per email AND per
// client IP (server-side RPC cs_pw_reset_allow). Same public {ok:true} reply
// for existing and unknown accounts. Never logs email, link, or token.
//
// Secrets (function secrets, never in repo): SUPABASE_URL and
// SUPABASE_SERVICE_ROLE_KEY are auto-injected. LINEUP_SENDGRID_API_KEY is
// LineUp-owned — never reuse a shared SENDGRID_API_KEY from another app in
// this project. Deploy with verify_jwt = false.

import "jsr:@supabase/functions-js/edge-runtime.d.ts";

// Verified Universal/App Link (HTTPS). iOS AASA + Android assetlinks at
// courtswiss.netlify.app/.well-known/ open this straight in the app; if the app
// is not installed, the passive /reset-password page is shown. A mail scanner's
// plain GET on this URL loads that page and NEVER consumes the token — only the
// app's verifyOTP(token_hash) does.
const RESET_URL = "https://courtswiss.netlify.app/reset-password";
const FROM_EMAIL = "wiederhold.martin@web.de";
const FROM_NAME = "LineUp";
const SUBJECT = "LineUp – Passwort zurücksetzen";
const emailRe = /^[^@\s]+@[^@\s]+\.[^@\s]+$/;
const ok = () =>
  new Response(JSON.stringify({ ok: true }), { status: 200, headers: { "content-type": "application/json" } });

Deno.serve(async (req: Request) => {
  if (req.method !== "POST") return new Response("Method not allowed", { status: 405 });

  let email = "";
  try { email = String((await req.json())?.email ?? "").trim().toLowerCase(); } catch { /* ignore */ }
  if (!emailRe.test(email)) {
    return new Response(JSON.stringify({ ok: false }), { status: 400, headers: { "content-type": "application/json" } });
  }
  const ip = (req.headers.get("x-forwarded-for") ?? "").split(",")[0].trim() || "unknown";

  // SUPABASE_URL + SUPABASE_SERVICE_ROLE_KEY are auto-injected into deployed
  // functions → only LINEUP_SENDGRID_API_KEY must be set as a function secret.
  const SUPABASE_URL = Deno.env.get("SUPABASE_URL")!;
  const SR = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
  const SENDGRID_API_KEY = Deno.env.get("LINEUP_SENDGRID_API_KEY")!;

  // 1) Registered-LineUp-account + rate-limit gate (per email AND per IP).
  //    Uniform public reply regardless of the result.
  try {
    const gate = await fetch(`${SUPABASE_URL}/rest/v1/rpc/cs_pw_reset_allow`, {
      method: "POST",
      headers: {
        apikey: SR, Authorization: `Bearer ${SR}`,
        "content-type": "application/json",
        "content-profile": "courtswiss", "accept-profile": "courtswiss",
      },
      body: JSON.stringify({ p_email: email, p_ip: ip }),
    });
    if (!gate.ok || (await gate.json()) !== true) return ok();
  } catch { return ok(); }

  // 2) Admin recovery link → take the hashed_token (no GoTrue redirect used).
  let tokenHash = "";
  try {
    const gen = await fetch(`${SUPABASE_URL}/auth/v1/admin/generate_link`, {
      method: "POST",
      headers: { apikey: SR, Authorization: `Bearer ${SR}`, "content-type": "application/json" },
      // No redirect_to: the app consumes token_hash via verifyOTP, so the
      // GoTrue redirect/Site-URL allow-list is never involved.
      body: JSON.stringify({ type: "recovery", email }),
    });
    if (!gen.ok) { console.error("generate_link", gen.status); return ok(); }
    const j = await gen.json();
    tokenHash = j?.hashed_token ?? j?.properties?.hashed_token ?? "";
  } catch { return ok(); }
  if (!tokenHash) return ok();

  // 3) Build the verified HTTPS link (no GoTrue redirect → no onewell fallback).
  const link = `${RESET_URL}?token_hash=${encodeURIComponent(tokenHash)}&type=recovery`;

  // 4) Send LineUp-branded mail via SendGrid; click/open tracking OFF so the
  //    link is never rewritten through a third party.
  const html = `<table width="100%" cellpadding="0" cellspacing="0" style="background:#f6f7f9;padding:24px"><tr><td align="center">
<table width="440" cellpadding="0" cellspacing="0" style="background:#fff;border-radius:16px;padding:32px;font-family:-apple-system,Segoe UI,Roboto,sans-serif;color:#111">
<tr><td style="font-size:20px;font-weight:700;padding-bottom:8px">LineUp</td></tr>
<tr><td style="font-size:18px;font-weight:600;padding:8px 0">Passwort zurücksetzen</td></tr>
<tr><td style="font-size:14px;line-height:1.6;color:#333;padding-bottom:20px">Du hast ein neues Passwort für dein LineUp-Konto angefordert. Tippe auf „Passwort zurücksetzen“, um ein neues Passwort festzulegen. Wenn du das nicht angefordert hast, kannst du diese E-Mail ignorieren.</td></tr>
<tr><td style="padding-bottom:24px"><a href="${link}" style="display:inline-block;background:#111;color:#fff;text-decoration:none;font-weight:600;font-size:15px;padding:12px 22px;border-radius:10px">Passwort zurücksetzen</a></td></tr>
<tr><td style="font-size:12px;color:#888;border-top:1px solid #eee;padding-top:16px">LineUp · Diese Nachricht wurde automatisch gesendet.</td></tr>
</table></td></tr></table>`;
  const text = `LineUp – Passwort zurücksetzen\n\nDu hast ein neues Passwort für dein LineUp-Konto angefordert.\nÖffne diesen Link, um ein neues Passwort festzulegen:\n${link}\n\nWenn du das nicht angefordert hast, kannst du diese E-Mail ignorieren.\nLineUp`;

  try {
    const sg = await fetch("https://api.sendgrid.com/v3/mail/send", {
      method: "POST",
      headers: { Authorization: `Bearer ${SENDGRID_API_KEY}`, "content-type": "application/json" },
      body: JSON.stringify({
        personalizations: [{ to: [{ email }] }],
        from: { email: FROM_EMAIL, name: FROM_NAME },
        subject: SUBJECT,
        content: [{ type: "text/plain", value: text }, { type: "text/html", value: html }],
        tracking_settings: { click_tracking: { enable: false, enable_text: false }, open_tracking: { enable: false } },
      }),
    });
    // Log the SendGrid outcome (status only; 202 = accepted) so a real send can
    // be verified from the function logs — an HTTP 200 to the caller alone does
    // NOT prove a mail was sent. On failure, log a short error body (e.g. an
    // unverified-sender 403) — contains no PII.
    console.log("reset-mail sendgrid_status", sg.status);
    if (!sg.ok) console.error("sendgrid_error", (await sg.text()).slice(0, 200));
  } catch (_e) { console.error("sendgrid_exception"); }

  return ok();
});
