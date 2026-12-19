# netrec-web static frontend (Packages C1 + C2)

Production static assets served from `--root` (installed to `/usr/share/netrec-web/`
on device). Multi-page, dependency-free, fully same-origin.

## Files

| File | Purpose |
|---|---|
| `login.html` | 6-digit connection-code sign-in page |
| `index.html` | Overview (connection info, operation status, tiles, recent operations, reboot) |
| `network.html` | Network & transfer (current connection, Wi-Fi scan/connect/disconnect, SSH/Web, PC transfer) |
| `settings.html` | Web theme/language, about, session, diagnostics links, reboot |
| `assets/base.css` | Shared tokens (dark/light), shell layout, controls, dialogs, responsive rules |
| `assets/pages.css` | Page layouts (login, overview, network, settings, flash, backup, logs) |
| `assets/i18n.js` | zh/en dictionary + `t()` + DOM binding, language persisted in `localStorage` |
| `assets/api.js` | Same-origin fetch wrapper, 401 redirect to `/login`, error-token mapping |
| `assets/common.js` | Shell chrome, theme, 1s status polling (slower when hidden), lock state helpers, modal/confirm/toast, wait overlay, reboot dialog, long-press danger confirm |
| `assets/login.js` | PIN box input, `POST /api/session`, remaining attempts, 429 cooldown, help modal |
| `assets/dashboard.js` | Overview rendering |
| `assets/network.js` | Wi-Fi scan / connect / disconnect flows and transfer modal |
| `assets/settings.js` | Preferences, about/version, lock-aware reboot, SSH copy |
| `flash.html` | Images & flash (C2): upload (device / temporary memory), image list, target + review, dry run / real write, progress, cancel, result, device-busy view |
| `backup.html` | Backup & restore (C2): new backup to device or direct to computer, device backup offer banner, backup list, restore + stock recovery entry, progress/cancel/result |
| `logs.html` | Logs & diagnostics (C2): categorized log viewer with auto refresh, source list/download, dmesg summary, help modal |
| `assets/flash.js` | Flash page logic (`/api/images*`, `/api/flash/check|start|status|cancel`) |
| `assets/backup.js` | Backup/restore page logic (`/api/backups*`, `/api/backup/status|cancel`, `/api/restore/status|cancel`, `/api/backups/stream*`) |
| `assets/logs.js` | Logs page logic (`/api/logs/sources`, `/api/logs`, `/api/logs/download`, `/api/dmesg`) |

## Conventions

- All URLs are same-origin roots: `/assets/...`, `/api/...`, page links `/`, `/network`,
  `/settings`, `/login`. No external URLs, CDN, fonts, or image files; icons are inline SVG.
- Web theme (`netrec.theme`) and language (`netrec.lang`) live in browser `localStorage`;
  they are independent of device-side preferences. `?theme=light|dark` is a debug override at load.
- The API never returns the connection code. Pages do not show or invent the PIN; they point
  the user to the device screen. SSH command / Web address / SSID / IP are shown from `/api/status`.
- Global polling calls `/api/status` every 1 s (`document.hidden` throttles to 3 s). Any 401 from
  an API call redirects to `/login`. Lock state (`state !== "idle"`) disables conflicting actions
  and shows wait text; the web side does not claim device-side success on its own.
- Destructive actions use `Common.confirmDialog` / `Common.dangerConfirm`; the latter implements
  checkbox + 2 s press-and-hold and is ready for the system-partition flows in C2.

## C2 pages (flash / backup / logs)

`common.js` `NAV` no longer marks `/flash`, `/backup`, `/logs` as planned; the navigation entries
and existing C1 buttons (`Common.go('/flash' | '/backup' | '/logs')`) now open the real pages.

- `flash.html`: drag/drop or pick a `.img` file, choose destination `cache` (`/cache/images`,
  kept after restart) or `ram` (`/images`, cleared after restart), upload with XHR progress/cancel
  (`POST /api/images/upload?name=&overwrite=0|1&dest=`), handle `exists` overwrite confirmation and
  `no-space`/`no-memory` hints; image list with persistent/temporary tag, full md5, download and
  delete confirmation; target cards boot/recovery/system with medium/low/high risk labels; review
  and pre-check (`POST /api/flash/check`); dry-run/real confirmation, extra `Common.dangerConfirm`
  for real `system`; progress via `/api/flash/status` polling with phases, recent lines, cancel
  (`POST /api/flash/cancel`, only owner=web in progress); result for success / failure /
  `verify-failed` / cancelled; locked view when another endpoint owns the device.
- `backup.html`: destination segment "save to device" (`dest:"cache"`) or "save directly to
  computer" (`dest:"stream"`, executed through a hidden iframe download with `download_url`);
  system is restricted to `stream` (`stream-only`); device-side offers (`state:"offer"`, owner=gui)
  show a banner with countdown and accept/cancel (`/api/backups/stream-cancel`); backup list
  (`GET /api/backups`) with download/restore/delete; restore confirmation dialog (partition defaults
  to the backup's partition, whitelist boot/recovery/system, `system` adds `Common.dangerConfirm`
  and `danger_ack:true`); progress via `/api/backup/status` or `/api/restore/status`, cancel
  (web owner only; device offer cancellable), results and follow-up actions; stock recovery backup
  card (`stock_backup`) with restore entry and preparation help.
- `logs.html`: category tabs (all/network/flash/backup/service/web) mapped to `/api/logs`
  sources (`netrec` filtered client-side for network/flash/backup, `ctl` for service, `web` for
  web); safe text-only line rendering (control chars stripped, lines classified by severity);
  auto refresh every 1.5 s with pause/switch; copy visible log; source rows from
  `/api/logs/sources` with per-source download and click-to-view; download all
  (`/api/logs/download?source=all`); dmesg summary (`GET /api/dmesg?lines=40`); help modal.

All pages keep the 1 s `/api/status` shell polling, lock-aware disabled states, theme/language
controls, 401 handling and modal patterns from C1.

## Server integration

`netrec-web` serves extensionless paths (`/` → `index.html`, `/network` → `network.html`,
`/flash` → `flash.html`, `/backup` → `backup.html`, `/logs` → `logs.html`,
`/settings` → `settings.html`, `/login` → `login.html`) and `/assets/*` publicly. All page
scripts expect the API endpoints implemented by Package B (`/api/session`, `/api/status`,
`/api/version`, `/api/reboot`, `/api/wifi/*`, `/api/images*`, `/api/flash/*`, `/api/backups*`,
`/api/backup/*`, `/api/restore/*`, `/api/logs*`, `/api/dmesg`).
