# Changelog

## Unreleased

- UI polish:
  - Info: show `Server Uptime: (Not Running)` instead of a blank line when stopped.
  - Settings: add a top-level **Server Config** submenu; move Port/Bind address/Allowed IPs/Token controls into it.
  - Settings: move Auto Start under Custom Logs; remove bottom separators from Auto Start and Sleep Behavior.
  - Info → Endpoint Hits: reorder so Status Hits is above Controller Hits.
  - Info: move **Clients** out from Endpoint Hits, so it appears directly under **Endpoint Hits**.
  - Clients list: show “seen at” timestamps (instead of “time since last seen”).
- Server lifecycle/stability:
  - Fix UI showing “Stopped” while server is running by syncing menu state from shared `FLIPTAP_STATE`.
  - Persist endpoint hit counters and client lists across KOReader plugin instance reloads.
- One-Tap Test: remove the “Note: some devices cannot connect…” line from the self-test output.
- Server Config: add **Blocked IPs** editor (denylist) alongside Allowed IPs.
- QR: improve ASCII QR fallback module loading by adding both the plugin directory and `${DataStorage:getDataDir()}/plugins/fliptap.koplugin` to `package.path`.
- QR: make fallback more robust by also attempting to load `qrcode.lua` via `dofile()` when `require("qrcode")` fails.
- QR: fix `qrcode.lua` compatibility with KOReader (LuaJIT) by replacing Lua 5.3 bitwise operators with `bit.*`.
- Modules: add FlipTap’s plugin directory to `package.path` on startup (multi-file plugin pattern like `example/`).
- Main menu: add **Help** (under Logs, separated by a divider) with **Usage Guide** and **Report a Bug** (copy-friendly diagnostics).
- Help: expand the Usage Guide with more detailed explanations, definitions, examples, and troubleshooting.
- Autostart: add a best-effort poll-loop watchdog to prevent the server from becoming unresponsive after startup.
- Server Config: Port editor now uses a numeric input field (number pad on supported devices).
- Server Config: add **Token Validation** toggle (when Off, requests do not require a token).
- Main menu: reorder so **Settings** appears above **Info**.
- Clients: track and display per-client endpoint hit counts in the client submenu.
- Clients: show **First Seen** and **Last Seen** timestamps inside each client IP submenu.
- Main menu: combine Status + Listening On into a single display row.
- Main menu: swap **Help** and **Logs**.
- QR: render ASCII fallback in a compact mode to avoid wrapping on smaller screens.
- Server Config: move **Token Validation** to sit directly above **Set Custom Token**.
- Controller: allow loading the controller page without a token and enter/store the token in the browser (enables shorter QR and reduces wrapping).
- QR: add half-block ASCII renderer to reduce QR height.
- QR: further reduce ASCII QR size (shorter QR URL + minimal quiet zone) to avoid wrapping.
- UX: remove QR feature; **Show Controller Info** now displays the controller URL + token directly.
- Refactor: extract controller page HTML and help/bug-report text builders into `fliptap/` modules for readability.
- Stability: guard the poll loop so request handler errors don’t kill the server loop.

## 0.1.0

- Initial public release.
- Main menu with **Start/Stop**, **One-Tap Test**, and **Show Controller QR**.
- Built-in controller homepage: `GET /` (requires token) with Next/Prev buttons.
- Settings UI to configure port/bind address/allowed IPs/token/logging.
- Optional in-plugin custom log viewer and endpoint hit counters.


