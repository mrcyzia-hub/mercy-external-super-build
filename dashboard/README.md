# Mercy External — Admin Dashboard

Web dashboard + License Server for the Mercy External iOS app. Zero npm
dependencies: only Node.js 18+ is required.

## Run locally (Windows / macOS / Linux)

```bash
cd dashboard
node launch.js      # dashboard + public HTTPS tunnel + publish URL to the app
# or: node server.js  (local only, http://localhost:8787)
```

Open <http://localhost:8787>. Default admin password: `mercy-admin`
(change it in **Settings**). On Windows just double-click
`start-dashboard.bat` — it uses the bundled `runtime\node.exe` and
`cloudflared.exe`.

### How the app finds the dashboard

`launch.js` opens a free Cloudflare quick tunnel
(`https://<random>.trycloudflare.com`) and writes that URL to the public
lookup file `server.json` in `mansoka3rd-cloud/mercy-external-connect`.
The app (when `MercyLicenseServerURL` in `Info.plist` is empty) reads that
lookup file on each activation/verify, caches the last working URL, and
talks to the tunnel. When the PC restarts, the tunnel URL changes, the
lookup file is updated automatically, and apps follow it — no rebuild needed.

`launch.js` needs `data/config.json` (not committed):

```json
{
  "github_token": "ghp_...",
  "github_repo": "mansoka3rd-cloud/mercy-external-connect",
  "github_path": "server.json",
  "github_branch": "main",
  "cloudflared": "cloudflared.exe"
}
```

Keep the PC (and the dashboard window) running while users are activating or
verifying. The app has a 7-day signed offline grace window, and the master
key `TABIPAPA` works fully offline.

Environment variables:

| Variable | Default | Purpose |
|---|---|---|
| `PORT` | `8787` | HTTP port |
| `ADMIN_PASSWORD` | `mercy-admin` | Initial admin password (first boot only) |
| `LICENSE_HMAC_SECRET` | app's embedded placeholder | HMAC secret shared with the iOS app |
| `PUBLIC_URL` | auto-detected | Public base URL used in update links |
| `DATA_DIR` | `./data` | Where `db.json` and uploaded update files live |
| `GITHUB_BACKUP_TOKEN` | — | Optional GitHub PAT used to commit `db.json` to a repo (persistence on ephemeral hosts) |
| `GITHUB_BACKUP_REPO` | — | e.g. `mansoka3rd-cloud/mercy-external-3106` |
| `GITHUB_BACKUP_PATH` | `mercy-dashboard-db.json` | File path inside the backup repo |

## MRCY IPA MANAGEMENT (Games & Features)

The dashboard opens on **Game Selection** with two games:

| Game | App category |
|---|---|
| Free Fire Normal | `free_fire_india` |
| Free Fire MAX | `pubg_mobile` |

Clicking a game opens its own separate feature management page with five
sections: **MDRAG**, **MBODY**, **MLOG**, **New Features**, **Feature Updates**.
Each section holds feature cards (name, version, description, enabled toggle,
download URL or uploaded patch file) with add / edit / delete.

Enabled features are served to the iOS app at
`GET /api/public/v1/patch/options?category=<category>` (the app's Functions →
Free Fire / Free Fire MAX list reads this from the dashboard), and attached
files are served from `/files/<name>`. A public overview is available at
`GET /api/v1/games`.

## What it does

- **License Keys** — generate single or bulk keys, set duration (1–365 days,
  lifetime, custom date), device limit, customer, note. Copy, edit, extend,
  reset devices, revoke/restore. Keys use `MERCY-XXXX-XXXX-XXXX-XXXX`.
- **Public License API** (called by the app's `MercyLicenseAPI`):
  - `POST /api/v1/licenses/activate`
  - `POST /api/v1/licenses/verify`
  - `POST /api/v1/licenses/deactivate`
  - `GET  /api/v1/app/update?version=3.2.10`
  - `GET  /updates/<file>`
  - `GET  /api/v1/health`

  Responses are signed with HMAC-SHA256 over
  `mercy_external|<key>|<masked_key>|<status>|<expires_at>|<device_fingerprint>|<session_token>|<issued_at>|<nonce>`
  and echo the request `nonce`, matching `LICENSE_SYSTEM.md`.
- **Update Manager** — enable/disable update delivery, set the new version
  (e.g. `3.2.11`), required or optional, and either paste a download URL or
  upload the IPA (served from `/updates/…`). On every `/verify` and
  `/activate`, apps older than the target version receive
  `update_required` + `update_url`; required shows the app's "UPDATE REQUIRED"
  screen with a **Download & Install Update** button.
- **Activity** — every activation, verification, failure, revocation and
  dashboard change with time, key, device fingerprint and IP.
- **Settings** — server URL, HMAC secret, admin password, endpoints.

## Connect the iOS app

1. Put the dashboard on an HTTPS URL (required by the app — it rejects
   non-HTTPS `MercyLicenseServerURL`).
2. Set `MercyLicenseServerURL` in `ThreeOneOSSix/Info.plist` to that URL
   (no trailing slash) and rebuild the IPA.
3. Keep the app's `MercyLicenseConfiguration.signingSecret` equal to the
   dashboard's HMAC secret (`LICENSE_HMAC_SECRET`). The current default on
   both sides is the placeholder `MERCY-LICENSE-SIGNING-SECRET-CHANGE-ME`.

### Deploying for free (Render)

A `render.yaml` blueprint is included at the repository root:

1. Push this repository to GitHub.
2. On <https://render.com> → **New** → **Blueprint** → pick the repo.
3. Set `ADMIN_PASSWORD`, `LICENSE_HMAC_SECRET`, and (recommended)
   `GITHUB_BACKUP_TOKEN` + `GITHUB_BACKUP_REPO` so keys survive restarts.
4. Copy the resulting `https://…onrender.com` URL into
   `MercyLicenseServerURL` in the app and rebuild.

Docker hosts work too: `docker build -t mercy-dashboard dashboard && docker run -p 8787:8787 -v mercydata:/app/data -e LICENSE_HMAC_SECRET=... mercy-dashboard`.
