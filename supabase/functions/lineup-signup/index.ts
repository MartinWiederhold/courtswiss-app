// ── LineUp signup/confirmation email (LineUp-specific; no global config change) ──
// Replaces the default `auth.signUp(...)` path so the shared project's global
// SMTP/templates (Onewell-branded) never fire. Flow:
//   1) Rate-limit per email AND per client IP (DB RPC if present, else in-mem).
//   2) Admin generate_link(type:"signup") — creates the user if needed and
//      returns a hashed_token. Supabase does NOT send any email for admin-
//      generated links, so Onewell SMTP is bypassed entirely.
//   3) Build  https://courtswiss.netlify.app/confirm?token_hash=…&type=signup
//      and send a LineUp-branded mail via SendGrid with click/open tracking OFF.
//
// Anti-enumeration: always reply `{ok:true, status:"queued"}` to the client,
// regardless of whether the account is new, pending, or already confirmed.
// Already-confirmed accounts receive NO new link.
//
// Secrets (function secrets, never in repo):
//   SUPABASE_URL, SUPABASE_SERVICE_ROLE_KEY   (auto-injected)
//   LINEUP_SENDGRID_API_KEY                   (LineUp-owned; never share)
// Deploy with verify_jwt = false (the app has no session yet at signup).

import "jsr:@supabase/functions-js/edge-runtime.d.ts";

const CONFIRM_URL = "https://courtswiss.netlify.app/confirm";
const FROM_EMAIL = "wiederhold.martin@web.de";
const FROM_NAME = "LineUp";
const SUBJECT = "LineUp – E-Mail bestätigen";
const emailRe = /^[^@\s]+@[^@\s]+\.[^@\s]+$/;

const ok = () =>
  new Response(JSON.stringify({ ok: true }), {
    status: 200,
    headers: { "content-type": "application/json" },
  });

// Fallback per-instance rate limit (used only if the DB RPC is absent).
// Edge instances cycle; the authoritative limit is the DB RPC when deployed.
const MEM_WINDOW_MS = 15 * 60 * 1000;
const MEM_EMAIL_LIMIT = 3;
const MEM_IP_LIMIT = 20;
const memStore = new Map<string, number[]>();
function memAllow(key: string, limit: number): boolean {
  const now = Date.now();
  const hits = (memStore.get(key) ?? []).filter((t) => now - t < MEM_WINDOW_MS);
  hits.push(now);
  memStore.set(key, hits);
  return hits.length <= limit;
}

Deno.serve(async (req: Request) => {
  if (req.method !== "POST") {
    return new Response("Method not allowed", { status: 405 });
  }

  let email = "";
  let password = "";
  try {
    const b = await req.json();
    email = String(b?.email ?? "").trim().toLowerCase();
    password = String(b?.password ?? "");
  } catch { /* ignore */ }

  if (!emailRe.test(email) || password.length < 8) {
    // Shape mismatch is a client bug — do NOT leak more detail.
    return new Response(JSON.stringify({ ok: false }), {
      status: 400,
      headers: { "content-type": "application/json" },
    });
  }

  const ip = (req.headers.get("x-forwarded-for") ?? "").split(",")[0].trim() ||
    "unknown";

  const SUPABASE_URL = Deno.env.get("SUPABASE_URL")!;
  const SR = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
  const SENDGRID_API_KEY = Deno.env.get("LINEUP_SENDGRID_API_KEY")!;

  // 1) Rate-limit: prefer the durable DB RPC; fall back to per-instance memory.
  let allowed = true;
  try {
    const gate = await fetch(`${SUPABASE_URL}/rest/v1/rpc/cs_signup_allow`, {
      method: "POST",
      headers: {
        apikey: SR,
        Authorization: `Bearer ${SR}`,
        "content-type": "application/json",
        "content-profile": "courtswiss",
        "accept-profile": "courtswiss",
      },
      body: JSON.stringify({ p_email: email, p_ip: ip }),
    });
    if (gate.ok) {
      allowed = (await gate.json()) === true;
    } else {
      // RPC not deployed (404) → fall through to in-memory limiter.
      allowed = memAllow(`e:${email}`, MEM_EMAIL_LIMIT) &&
        memAllow(`i:${ip}`, MEM_IP_LIMIT);
    }
  } catch {
    allowed = memAllow(`e:${email}`, MEM_EMAIL_LIMIT) &&
      memAllow(`i:${ip}`, MEM_IP_LIMIT);
  }
  if (!allowed) return ok(); // silent drop — anti-enumeration

  // 2) Admin generate_link(signup) — creates user if missing, returns hashed_token.
  //    No redirect_to: we rely on the app's verifyOTP(signup, tokenHash) path and
  //    never on GoTrue's redirect / Site-URL allow-list.
  let tokenHash = "";
  let userAlreadyConfirmed = false;
  try {
    const gen = await fetch(`${SUPABASE_URL}/auth/v1/admin/generate_link`, {
      method: "POST",
      headers: {
        apikey: SR,
        Authorization: `Bearer ${SR}`,
        "content-type": "application/json",
      },
      body: JSON.stringify({
        type: "signup",
        email,
        password,
      }),
    });

    if (gen.status === 422) {
      // GoTrue returns 422 when the email is already registered + confirmed,
      // or when password rules differ. In both cases we silently succeed — the
      // response to the client must not distinguish these states.
      userAlreadyConfirmed = true;
    } else if (!gen.ok) {
      console.error("generate_link_signup", gen.status);
      return ok();
    } else {
      const j = await gen.json();
      tokenHash = j?.hashed_token ?? j?.properties?.hashed_token ?? "";
    }
  } catch (_e) {
    console.error("generate_link_signup_exception");
    return ok();
  }

  if (userAlreadyConfirmed || !tokenHash) {
    // Confirmed accounts receive NO new mail. The client still sees ok:true.
    return ok();
  }

  // 3) Build the verified HTTPS confirm link.
  const link = `${CONFIRM_URL}?token_hash=${encodeURIComponent(tokenHash)}&type=signup`;

  // 4) Send LineUp-branded signup mail via SendGrid (no Onewell footer, no
  //    click/open tracking so the link is never rewritten).
  const html =
    `<table width="100%" cellpadding="0" cellspacing="0" style="background:#f6f7f9;padding:24px"><tr><td align="center">
<table width="440" cellpadding="0" cellspacing="0" style="background:#fff;border-radius:16px;padding:32px;font-family:-apple-system,Segoe UI,Roboto,sans-serif;color:#111">
<tr><td style="font-size:20px;font-weight:700;padding-bottom:8px">LineUp</td></tr>
<tr><td style="font-size:18px;font-weight:600;padding:8px 0">E-Mail bestätigen</td></tr>
<tr><td style="font-size:14px;line-height:1.6;color:#333;padding-bottom:20px">Willkommen bei LineUp! Tippe auf „E-Mail bestätigen", um dein Konto zu aktivieren. Wenn du dich nicht registriert hast, kannst du diese E-Mail ignorieren.</td></tr>
<tr><td style="padding-bottom:24px"><a href="${link}" style="display:inline-block;background:#111;color:#fff;text-decoration:none;font-weight:600;font-size:15px;padding:12px 22px;border-radius:10px">E-Mail bestätigen</a></td></tr>
<tr><td style="font-size:12px;color:#888;border-top:1px solid #eee;padding-top:16px">LineUp · Diese Nachricht wurde automatisch gesendet.</td></tr>
</table></td></tr></table>`;
  const text =
    `LineUp – E-Mail bestätigen\n\nWillkommen bei LineUp! Öffne diesen Link, um dein Konto zu aktivieren:\n${link}\n\nWenn du dich nicht registriert hast, kannst du diese E-Mail ignorieren.\nLineUp`;

  try {
    const sg = await fetch("https://api.sendgrid.com/v3/mail/send", {
      method: "POST",
      headers: {
        Authorization: `Bearer ${SENDGRID_API_KEY}`,
        "content-type": "application/json",
      },
      body: JSON.stringify({
        personalizations: [{ to: [{ email }] }],
        from: { email: FROM_EMAIL, name: FROM_NAME },
        subject: SUBJECT,
        content: [
          { type: "text/plain", value: text },
          { type: "text/html", value: html },
        ],
        tracking_settings: {
          click_tracking: { enable: false, enable_text: false },
          open_tracking: { enable: false },
        },
      }),
    });
    console.log("signup-mail sendgrid_status", sg.status);
    if (!sg.ok) {
      console.error("sendgrid_error", (await sg.text()).slice(0, 200));
    }
  } catch (_e) {
    console.error("sendgrid_exception");
  }

  return ok();
});
