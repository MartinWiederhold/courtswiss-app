// ── Invite Redirect Edge Function ─────────────────────────────────
// Serves a tiny HTML page that:
//   1. Immediately tries to open the app via lineup://join?token=XYZ
//   2. After a short delay, shows a fallback with App Store / APK links
//
// Usage: https://<project-ref>.supabase.co/functions/v1/invite-redirect?token=XYZ
// ──────────────────────────────────────────────────────────────────

import "jsr:@supabase/functions-js/edge-runtime.d.ts";

Deno.serve((req: Request) => {
  const url = new URL(req.url);
  const token = url.searchParams.get("token") ?? "";

  if (!token) {
    return new Response("Missing token parameter.", { status: 400 });
  }

  const deepLink = `lineup://join?token=${encodeURIComponent(token)}`;
  const apkUrl = `https://courtswiss.netlify.app/lineup.apk`;
  const appStoreUrl = `https://apps.apple.com/ch/app/lineup/id6759263599`;

  const html = `<!DOCTYPE html>
<html lang="de">
<head>
  <meta charset="utf-8" />
  <meta name="viewport" content="width=device-width, initial-scale=1" />
  <title>Lineup \u2013 Einladung</title>
  <style>
    * { margin: 0; padding: 0; box-sizing: border-box; }
    body {
      font-family: -apple-system, BlinkMacSystemFont, 'Segoe UI', Roboto, sans-serif;
      background: #0a0a0a;
      color: #fff;
      display: flex;
      align-items: center;
      justify-content: center;
      min-height: 100dvh;
      padding: 24px;
      -webkit-font-smoothing: antialiased;
    }
    .card {
      background: #1a1a1a;
      border-radius: 20px;
      padding: 36px 24px 28px;
      max-width: 380px;
      width: 100%;
      text-align: center;
      box-shadow: 0 8px 32px rgba(0,0,0,0.5);
    }
    .icon {
      font-size: 52px;
      margin-bottom: 20px;
      line-height: 1;
    }
    h1 {
      font-size: 24px;
      font-weight: 700;
      margin-bottom: 8px;
      letter-spacing: -0.02em;
    }
    .subtitle {
      font-size: 15px;
      color: #999;
      margin-bottom: 28px;
      line-height: 1.5;
    }
    .btn {
      display: block;
      width: 100%;
      padding: 15px 20px;
      border-radius: 12px;
      font-size: 16px;
      font-weight: 600;
      text-decoration: none;
      text-align: center;
      border: none;
      cursor: pointer;
      transition: background 0.2s, transform 0.1s;
      -webkit-tap-highlight-color: transparent;
    }
    .btn:active { transform: scale(0.98); }
    .btn-primary {
      background: #10b981;
      color: #fff;
      margin-bottom: 12px;
    }
    .btn-primary:hover { background: #059669; }
    .btn-outline {
      background: transparent;
      color: #fff;
      border: 1.5px solid #333;
      margin-bottom: 8px;
    }
    .btn-outline:hover { background: #222; }
    .divider {
      display: flex;
      align-items: center;
      margin: 20px 0 16px;
      color: #555;
      font-size: 12px;
      letter-spacing: 0.02em;
    }
    .divider::before,
    .divider::after {
      content: '';
      flex: 1;
      border-bottom: 1px solid #2a2a2a;
    }
    .divider span { padding: 0 14px; white-space: nowrap; }
    .hint {
      font-size: 12px;
      color: #555;
      margin-top: 12px;
      line-height: 1.5;
    }
    .fallback { display: none; }
    .fallback.show { display: block; }
  </style>
</head>
<body>
  <div class="card">
    <div class="icon">\ud83c\udfbe</div>
    <h1>Du wurdest eingeladen!</h1>
    <p class="subtitle">\u00d6ffne die Lineup App, um dem<br>Team beizutreten.</p>

    <a class="btn btn-primary" href="${deepLink}">App \u00f6ffnen</a>

    <div id="fallback" class="fallback">
      <div class="divider"><span>App noch nicht installiert?</span></div>

      <a class="btn btn-outline" id="iosBtn" href="${appStoreUrl}" style="display:none;">
        App Store \u00f6ffnen (iOS)
      </a>

      <a class="btn btn-outline" id="androidBtn" href="${apkUrl}" style="display:none;">
        APK herunterladen (Android)
      </a>

      <p class="hint" id="androidHint" style="display:none;">
        Nach dem Download die APK \u00f6ffnen und installieren.<br>
        Du musst ggf. \u00abInstallation aus unbekannten Quellen\u00bb erlauben.
      </p>
    </div>
  </div>

  <script>
    window.location.href = "${deepLink}";
    var ua = navigator.userAgent || '';
    var isIOS = /iPhone|iPad|iPod/i.test(ua);
    var isAndroid = /Android/i.test(ua);
    setTimeout(function() {
      document.getElementById('fallback').classList.add('show');
      if (isIOS) {
        document.getElementById('iosBtn').style.display = 'block';
      } else if (isAndroid) {
        document.getElementById('androidBtn').style.display = 'block';
        document.getElementById('androidHint').style.display = 'block';
      } else {
        document.getElementById('iosBtn').style.display = 'block';
        document.getElementById('androidBtn').style.display = 'block';
        document.getElementById('androidHint').style.display = 'block';
      }
    }, 2000);
  </script>
</body>
</html>`;

  return new Response(html, {
    status: 200,
    headers: {
      "Content-Type": "text/html; charset=utf-8",
      "Cache-Control": "no-cache",
    },
  });
});
