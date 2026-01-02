-- FlipTap controller page (served at GET /).
-- Kept in a separate file to keep `main.lua` readable.

local M = {}

function M.html()
    return [[<!doctype html>
<html>
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>FlipTap</title>
  <style>
    :root {
      --bg: #0b0f14;
      --panel: #111827;
      --panel2: #0f172a;
      --text: #e5e7eb;
      --muted: #9ca3af;
      --accent: #38bdf8;
      --btn: #1f2937;
      --btn2: #111827;
      --border: rgba(255,255,255,0.10);
      --shadow: 0 10px 30px rgba(0,0,0,0.45);
      color-scheme: dark;
    }
    * { box-sizing: border-box; }
    html, body { height: 100%; }
    body {
      margin: 0;
      font-family: system-ui, -apple-system, Segoe UI, Roboto, sans-serif;
      background: radial-gradient(1200px 600px at 20% -10%, rgba(56,189,248,0.20), transparent 60%),
                  radial-gradient(900px 500px at 90% 0%, rgba(99,102,241,0.18), transparent 55%),
                  var(--bg);
      background-repeat: no-repeat;
      background-attachment: fixed;
      background-size: cover;
      color: var(--text);
    }
    .wrap {
      max-width: 520px;
      margin: 0 auto;
      padding: 18px 14px 22px;
    }
    .card {
      background: linear-gradient(180deg, rgba(17,24,39,0.92), rgba(15,23,42,0.92));
      border: 1px solid var(--border);
      border-radius: 16px;
      padding: 16px;
      box-shadow: var(--shadow);
      backdrop-filter: blur(8px);
    }
    h1 {
      margin: 0 0 6px;
      font-size: 20px;
      font-weight: 650;
      letter-spacing: 0.2px;
    }
    .sub {
      margin: 0 0 14px;
      font-size: 13px;
      color: var(--muted);
    }
    .grid {
      display: grid;
      grid-template-columns: 1fr 1fr;
      gap: 10px;
      margin: 10px 0 12px;
    }
    button {
      appearance: none;
      border: 1px solid var(--border);
      background: linear-gradient(180deg, rgba(31,41,55,0.95), rgba(17,24,39,0.95));
      color: var(--text);
      border-radius: 14px;
      padding: 14px 12px;
      font-size: 18px;
      font-weight: 650;
      letter-spacing: 0.2px;
      width: 100%;
      cursor: pointer;
      transition: transform 0.05s ease, border-color 0.2s ease;
      user-select: none;
      -webkit-tap-highlight-color: transparent;
    }
    button:active { transform: scale(0.99); }
    button.primary {
      border-color: rgba(56,189,248,0.40);
      background: linear-gradient(180deg, rgba(56,189,248,0.22), rgba(17,24,39,0.95));
    }
    button.secondary {
      background: linear-gradient(180deg, rgba(17,24,39,0.95), rgba(15,23,42,0.95));
    }
    .status {
      margin-top: 10px;
      padding: 12px;
      border-radius: 12px;
      border: 1px solid var(--border);
      background: rgba(0,0,0,0.22);
      font-family: ui-monospace, SFMono-Regular, Menlo, Consolas, monospace;
      color: var(--text);
      min-height: 44px;
      white-space: pre-wrap;
    }
    .hint {
      margin-top: 10px;
      font-size: 12px;
      color: var(--muted);
      line-height: 1.35;
    }
    @media (max-width: 360px) {
      .grid { grid-template-columns: 1fr; }
      button { font-size: 18px; }
    }
  </style>
  <script>
    function getToken() {
      const qs = new URLSearchParams(location.search || "");
      let t = qs.get("token");
      if (!t) {
        try { t = localStorage.getItem("fliptap_token") || ""; } catch (e) { t = ""; }
      }
      return (t || "").trim();
    }

    function setToken(t) {
      t = (t || "").trim();
      try { localStorage.setItem("fliptap_token", t); } catch (e) {}
      document.getElementById("token").value = t;
      updateUi();
    }

    function authHeaders() {
      const t = getToken();
      if (!t) return {};
      return { "Authorization": "Bearer " + t };
    }

    function updateUi() {
      const t = getToken();
      const ok = !!t;
      document.getElementById("out").textContent = ok ? "(ready)" : "(enter token above)";
      for (const id of ["btnPrev","btnNext","btnStatus"]) {
        const el = document.getElementById(id);
        if (el) el.disabled = !ok;
      }
    }

    async function post(path) {
      try {
        const res = await fetch(path, { method: "POST", headers: authHeaders() });
        const txt = await res.text();
        document.getElementById("out").textContent = res.status + " " + txt.trim();
      } catch (e) {
        document.getElementById("out").textContent = "ERR " + e;
      }
    }
    async function status() {
      try {
        const res = await fetch("/status", { method: "GET", headers: authHeaders() });
        const txt = await res.text();
        document.getElementById("out").textContent = res.status + " " + txt.trim();
      } catch (e) {
        document.getElementById("out").textContent = "ERR " + e;
      }
    }
  </script>
</head>
<body onload="updateUi()">
  <div class="wrap">
    <div class="card">
      <h1>FlipTap Controller</h1>
      <p class="sub">Use this page from your phone/PC to control page turns.</p>

      <div class="status" style="margin-top:0">
        <div style="margin-bottom:8px; font-family: system-ui, -apple-system, Segoe UI, Roboto, sans-serif; font-size: 12px; color: var(--muted);">
          Token (stored locally in your browser)
        </div>
        <div style="display:flex; gap:8px;">
          <input id="token" type="password" placeholder="Enter token…" style="flex:1; padding:10px 12px; border-radius:12px; border:1px solid var(--border); background:rgba(0,0,0,0.20); color:var(--text);" />
          <button class="secondary" style="width:auto; padding:10px 12px; font-size:14px;" onclick="setToken(document.getElementById('token').value)">Save</button>
        </div>
      </div>

      <div class="grid">
        <button id="btnPrev" class="secondary" onclick="post('/prev')">Prev</button>
        <button id="btnNext" class="primary" onclick="post('/next')">Next</button>
      </div>

      <button id="btnStatus" class="secondary" onclick="status()">Status</button>

      <div id="out" class="status">(loading)</div>

      <div class="hint">
        Tip: If button presses fail, confirm token validation is enabled on the device, and the token is correct.
      </div>
    </div>
  </div>
</body>
</html>]]
end

return M


