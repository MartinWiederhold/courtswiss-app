// ╔══════════════════════════════════════════════════════════════════╗
// ║  CourtSwiss – send-push Edge Function (v3 — fixed JWT auth)    ║
// ║                                                                ║
// ║  Uses FCM_CLIENT_EMAIL, FCM_PRIVATE_KEY, FCM_PROJECT_ID        ║
// ║  secrets for Google OAuth2 → FCM v1 HTTP API.                  ║
// ║                                                                ║
// ║  Invoke: POST /functions/v1/send-push                          ║
// ║  Body: { "batch_size": 100 }                                   ║
// ╚══════════════════════════════════════════════════════════════════╝

import "@supabase/functions-js/edge-runtime.d.ts";

// ─── Base64URL ───────────────────────────────────────────────────

function b64url(buf: ArrayBuffer): string {
  const bytes = new Uint8Array(buf);
  let s = "";
  for (let i = 0; i < bytes.length; i++) s += String.fromCharCode(bytes[i]);
  return btoa(s).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}

function b64urlStr(str: string): string {
  return b64url(new TextEncoder().encode(str));
}

// ─── PEM → CryptoKey (robust, handles literal \n and real newlines) ──

async function pemToKey(pem: string): Promise<CryptoKey> {
  // Normalize: handle both literal \n strings and real newlines
  const normalized = pem.replace(/\\n/g, "\n");
  const lines = normalized.split("\n");
  // Extract only base64 content lines (skip BEGIN/END and empty lines)
  const b64 = lines
    .filter(l => l.trim() !== "" && !l.includes("-----"))
    .map(l => l.trim())
    .join("");
  // Decode base64 to binary
  const raw = atob(b64);
  const buf = new Uint8Array(raw.length);
  for (let i = 0; i < raw.length; i++) buf[i] = raw.charCodeAt(i);
  return crypto.subtle.importKey(
    "pkcs8",
    buf.buffer,
    { name: "RSASSA-PKCS1-v1_5", hash: { name: "SHA-256" } },
    false,
    ["sign"],
  );
}

// ─── Google OAuth2 via Service Account JWT ───────────────────────

async function getAccessToken(email: string, privateKey: string): Promise<string> {
  const now = Math.floor(Date.now() / 1000);
  const header = b64urlStr(JSON.stringify({ alg: "RS256", typ: "JWT" }));
  const claims = b64urlStr(JSON.stringify({
    iss: email,
    sub: email,
    aud: "https://oauth2.googleapis.com/token",
    scope: "https://www.googleapis.com/auth/firebase.messaging",
    iat: now,
    exp: now + 3600,
  }));
  const unsigned = `${header}.${claims}`;

  const key = await pemToKey(privateKey);
  const sig = await crypto.subtle.sign(
    "RSASSA-PKCS1-v1_5",
    key,
    new TextEncoder().encode(unsigned),
  );
  const jwt = `${unsigned}.${b64url(sig)}`;

  const resp = await fetch("https://oauth2.googleapis.com/token", {
    method: "POST",
    headers: { "Content-Type": "application/x-www-form-urlencoded" },
    body: `grant_type=urn%3Aietf%3Aparams%3Aoauth%3Agrant-type%3Ajwt-bearer&assertion=${jwt}`,
  });

  const text = await resp.text();
  let data: Record<string, unknown>;
  try { data = JSON.parse(text); } catch {
    throw new Error(`OAuth response not JSON (status ${resp.status}): ${text.substring(0, 200)}`);
  }
  if (!data.access_token) {
    throw new Error(`OAuth failed (status ${resp.status}): ${text.substring(0, 300)}`);
  }
  return data.access_token as string;
}

// ─── Send one FCM message ────────────────────────────────────────

async function sendFcm(
  token: string, projectId: string, deviceToken: string, platform: string,
  title: string, body: string, data: Record<string, string>,
): Promise<{ ok: boolean; error?: string }> {
  const message: Record<string, unknown> = {
    token: deviceToken,
    notification: { title, body },
    data,
  };
  if (platform === "android") {
    message.android = { priority: "high", notification: { sound: "default", channel_id: "lineup_default" } };
  } else if (platform === "ios") {
    message.apns = { headers: { "apns-priority": "10" }, payload: { aps: { sound: "default", badge: 1, "content-available": 1 } } };
  }

  const url = `https://fcm.googleapis.com/v1/projects/${projectId}/messages:send`;
  try {
    const h = new Headers();
    h.set("Authorization", `Bearer ${token}`);
    h.set("Content-Type", "application/json");
    const resp = await fetch(url, {
      method: "POST",
      headers: h,
      body: JSON.stringify({ message }),
    });
    if (resp.ok) return { ok: true };
    const errBody = await resp.text();
    // Log full error for first failure
    console.error(`FCM ${resp.status} for token=${deviceToken.substring(0,20)}...: ${errBody}`);
    return { ok: false, error: `fcm_${resp.status}: ${errBody.substring(0, 500)}` };
  } catch (e) {
    return { ok: false, error: `fetch_error: ${String(e)}` };
  }
}

// ─── Main ────────────────────────────────────────────────────────

Deno.serve(async (req) => {
  const t0 = Date.now();

  let batchSize = 100;
  try {
    const body = await req.json();
    if (typeof body?.batch_size === "number") batchSize = Math.min(body.batch_size, 500);
  } catch { /* use default */ }

  // ── Load credentials ──
  const email = Deno.env.get("FCM_CLIENT_EMAIL");
  const pk = Deno.env.get("FCM_PRIVATE_KEY");
  const proj = Deno.env.get("FCM_PROJECT_ID");
  if (!email || !pk || !proj) {
    return new Response(JSON.stringify({ error: "Missing FCM_CLIENT_EMAIL / FCM_PRIVATE_KEY / FCM_PROJECT_ID" }), { status: 500, headers: { "Content-Type": "application/json" } });
  }

  // ── Get OAuth token ──
  let accessToken: string;
  try {
    accessToken = await getAccessToken(email, pk);
    console.log(`OAuth OK email=${email} project=${proj} token_len=${accessToken.length}`);
  } catch (e) {
    console.error(`OAuth FAILED: ${String(e)}`);
    return new Response(JSON.stringify({ error: `OAuth failed: ${String(e)}` }), { status: 500, headers: { "Content-Type": "application/json" } });
  }

  // ── Sanity check: does this token work with FCM? ──
  const sanityUrl = `https://fcm.googleapis.com/v1/projects/${proj}/messages:send`;
  const sanityHeaders = new Headers();
  sanityHeaders.set("Authorization", `Bearer ${accessToken}`);
  sanityHeaders.set("Content-Type", "application/json");
  const sanityResp = await fetch(sanityUrl, {
    method: "POST",
    headers: sanityHeaders,
    body: JSON.stringify({ message: { token: "_sanity_", notification: { title: "x" } } }),
  });
  if (sanityResp.status === 401) {
    const errText = await sanityResp.text();
    console.error(`FCM SANITY FAILED 401: ${errText.substring(0, 200)}`);
    return new Response(JSON.stringify({
      error: "FCM 401 even with fresh token",
      detail: errText.substring(0, 300),
      email, project: proj,
      token_start: accessToken.substring(0, 20),
    }), { status: 500, headers: { "Content-Type": "application/json" } });
  }
  // 400 = expected (invalid device token), means auth works
  const sanityStatus = sanityResp.status;
  const sanityBody = await sanityResp.text();
  console.log(`FCM sanity: ${sanityStatus} (expected 400)`);

  // ── Fetch pending deliveries ──
  const supabaseUrl = Deno.env.get("SUPABASE_URL")!;
  const supabaseKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;

  const batchResp = await fetch(`${supabaseUrl}/rest/v1/rpc/cs_process_pending_deliveries`, {
    method: "POST",
    headers: { apikey: supabaseKey, Authorization: `Bearer ${supabaseKey}`, "Content-Type": "application/json", Prefer: "return=representation" },
    body: JSON.stringify({ p_batch_size: batchSize }),
  });
  if (!batchResp.ok) {
    return new Response(JSON.stringify({ error: `RPC failed: ${await batchResp.text()}` }), { status: 500, headers: { "Content-Type": "application/json" } });
  }
  const deliveries = await batchResp.json();
  if (!Array.isArray(deliveries) || deliveries.length === 0) {
    return new Response(JSON.stringify({ sent: 0, failed: 0, skipped: 0, duration_ms: Date.now() - t0 }), { headers: { "Content-Type": "application/json" } });
  }

  // ── Send ──
  let sent = 0, failed = 0;
  const errors: string[] = [];

  for (const d of deliveries) {
    const { delivery_id, title, body, payload, device_tokens } = d;
    const data: Record<string, string> = {};
    if (payload?.team_id) data.team_id = String(payload.team_id);
    if (payload?.match_id) data.match_id = String(payload.match_id);
    if (d.event_type) data.event_type = d.event_type;

    let allOk = true, lastErr = "";
    for (const dt of device_tokens || []) {
      const r = await sendFcm(accessToken, proj, dt.token, dt.platform, title || "Lineup", body || "", data);
      if (!r.ok) { allOk = false; lastErr = r.error || "unknown"; }
    }

    const status = allOk ? "sent" : "failed";
    if (allOk) sent++; else { failed++; errors.push(`${delivery_id}: ${lastErr}`); }

    await fetch(`${supabaseUrl}/rest/v1/rpc/cs_mark_delivery_result`, {
      method: "POST",
      headers: { apikey: supabaseKey, Authorization: `Bearer ${supabaseKey}`, "Content-Type": "application/json" },
      body: JSON.stringify({ p_delivery_id: delivery_id, p_status: status, p_error: allOk ? null : lastErr.substring(0, 500) }),
    });
  }

  // ── Cleanup bad tokens ──
  let tokensDisabled = 0;
  if (failed > 0) {
    try {
      const cr = await fetch(`${supabaseUrl}/rest/v1/rpc/cs_cleanup_invalid_tokens`, {
        method: "POST", headers: { apikey: supabaseKey, Authorization: `Bearer ${supabaseKey}`, "Content-Type": "application/json" }, body: "{}",
      });
      if (cr.ok) tokensDisabled = await cr.json();
    } catch { /* ignore */ }
  }

  const result = { processed: deliveries.length, sent, failed, tokens_disabled: tokensDisabled, sanity_check: sanityStatus, errors: errors.slice(0, 10), duration_ms: Date.now() - t0 };
  console.log(`send-push done: ${JSON.stringify(result)}`);
  return new Response(JSON.stringify(result), { headers: { "Content-Type": "application/json" } });
});
