# FlipTap (KOReader plugin)

**Version:** 0.1.0 (see `CHANGELOG.md`)

FlipTap starts a small HTTP server in KOReader so you can turn pages remotely (ESP8266 button, phone, PC, etc.).

## Install

1. Copy the whole `fliptap.koplugin/` folder to your KOReader plugins directory:
   - Kindle: `koreader/plugins/`
   - Kobo: `.adds/koreader/plugins/`
2. Restart KOReader.

## Accessing the plugin interface (in KOReader)

- Open **KOReader**
- Open the **Main menu**
- Go to **Tools / More tools** (location may vary slightly by KOReader version)
- Tap **FlipTap**

Main submenu:

- **Start / Stop**
- **One-Tap Test** (checks if the server is reachable locally from KOReader)
- **Show Controller QR** (opens a QR screen if your KOReader build supports it; otherwise shows the URL)
- **Info** (read-only info + endpoint hit counters)
- **Settings** (port, bind address, allowed IPs, token, custom logs)
- **Logs** (only enabled when Custom Logs are enabled)

## Controller homepage (recommended for phones)

Open in a browser:

- `GET http://<DEVICE_IP>:<PORT>/?token=<TOKEN>`

This page has **Prev/Next** buttons and a **Status** button.

## API (for ESP8266 / scripts)

All requests must include the token:

- Query string: `?token=<TOKEN>`
- Or header: `Authorization: Bearer <TOKEN>`

Endpoints:

- `GET  /status?token=...` → returns `running`
- `POST /status?token=...` → returns `running`
- `POST /next?token=...` → next page
- `POST /prev?token=...` → previous page
- `GET  /?token=...` → controller homepage

Example:

```bash
curl -X POST "http://192.168.1.20:9078/next?token=YOUR_TOKEN"
```

## PC helper script

Run:

```bash
py .\check_fliptap.py
```

It has an interactive menu to:
- Check Status
- Send Next / Prev

## Known issues / troubleshooting

- **Different subnets (most common)**: if your PC is `192.168.2.x` but the Kindle is `192.168.5.x`, they may not be able to reach each other. Put both on the same network/subnet.
- **Guest Wi‑Fi / AP isolation**: some routers block device-to-device traffic. Use the main Wi‑Fi (not guest/IoT).
- **Firewall / blocked port**: try a different port in **Settings → Set Port** (e.g. 8080). On Kindle, FlipTap also manages iptables rules, but upstream network rules can still block you.
- **QR display availability**: some KOReader builds may not include a QR widget; FlipTap will show the controller URL instead.



