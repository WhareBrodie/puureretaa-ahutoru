# Pūreretā Ahutoru — Agent Guide

Filament inventory and print tracking for a Bambu Lab P1S with full AMS, inspired by SpoolStock but with cloud-first Bambu auto-sync (cloud API + cloud MQTT, optional local MQTT/FTPS fallback).

## Stack & deployment

| Layer | Tech |
|-------|------|
| Frontend | Vite + React + react-router-dom |
| Backend | Python 3.12 (`server/purereta_server.py`) — static SPA + `/api/*` |
| Database | SQLite at `data/purereta.db` on server volume |
| Bambu sync | Background worker (`server/bambu/sync_worker.py`) — cloud API poll, cloud/local MQTT, optional FTPS |
| Runtime | Python Alpine behind Traefik on home network |
| Delivery | Private GitHub repo → GitOps → Portainer auto-deploy |

### URLs

| Context | URL |
|---------|-----|
| Production (browser) | `http://pūreretā-ahutoru.internal` (human-friendly DNS name) |
| Traefik Host rule | `xn--preret-ahutoru-qub40o.internal` only — **macrons must be punycode in compose labels**; Traefik rejects non-ASCII in `Host()` matchers |
| Container | `http://purereta-ahutoru:80` |
| Native Mac dev | `http://localhost:5173` (Vite; proxies `/api` → `:8080`) |

### Data vs code

| What | Where it lives | Updated how |
|------|----------------|-------------|
| App (React, Python) | GitHub → Docker image | Push to `main` → GitOps redeploy |
| SQLite DB, photos, labels | Server volume (`/c/containers/vibes/purereta-ahutoru/data/`) | In-app CRUD + Bambu sync |
| Seed empty-spool weights | Git repo (`data/seed_empty_spool_weights.json`) | Seeded once on first DB init; manage profiles in Settings → Inventory |

**Filament labels:** one printable file per filament type (brand + material + colour), usually a PNG from [Bambu LabelGen](https://bambu-labelgen.socuul.dev/). Stored under `data/labels/` on the server volume; upload / download / replace / delete from the filament detail page. **Edit filament** rekeys the label row (and renames the file) with the filament group.

Each spool links to an **empty spool profile** (tare weight). Weigh-in: `filament_g = scale_total_g − empty_spool_weight_g`. `last_weighed_at` is set on every scale update and whenever Edit spool changes `remaining_g` — use it to know when estimates were last anchored.

**Dashboard → Needs weigh-in:** active (non-archived) spools with `remaining_g < initial_weight_g` whose `last_weighed_at` is missing or older than `weigh_alert_days` (Settings → Alerts, default **30**). Sealed unused spools at full weight are skipped. Links to the spool detail page for a scale update.

**Archive spool:** from the spool detail page header (**Archive spool** / **Restore spool**, next to Edit). Manual only — reaching 0g never auto-archives (in case weigh/sync estimates are off). Already-archived spools show **Restore spool** and an “Archived” label in the subtitle. Archived spools are hidden from AMS mapping, review, and manual-print dropdowns, and from Filaments / Inventory / filament detail lists unless **Show archived** is on. Archiving clears any AMS slot mapped to that spool. SpoolStock CSV `depleted=true` imports as `archived=1`. Archived weight does not count toward stock totals; if every spool of a filament type is archived (no remaining active spools), Dashboard / Stats **Low / no stock** still lists that type as **No stock**. SPA `index.html` is served with `Cache-Control: no-store` so deploys are not stuck behind a cached old shell.

`color_hex` accepts a plain hex (`#RRGGBB`) or JSON for multi-colour: `{"mode":"rainbow"}`, or `{"mode":"multi","colors":["#A","#B",...]}` (2–9 colours; dual = 2).

Deploy host admin creates `/c/containers/vibes/purereta-ahutoru/data` once before first deploy.

**localhost vs production:** separate databases. Use production URL for day-to-day inventory.

## Bambu integration

**Do not enable LAN Only Mode** on the printer unless you intentionally want to leave the Bambu cloud account. LAN Only disconnects the printer from your account (Handy, cloud history, etc.) and is not required for this app.

Cloud-first sync (recommended setup):

1. **Cloud API** (`BAMBU_CLOUD_EMAIL` + `BAMBU_CLOUD_PASSWORD`, or `BAMBU_CLOUD_ACCESS_TOKEN`) — primary print import with slicer `used_g` / `used_m`; auto-discovers bound printer serial and access code
2. **Cloud MQTT** (same cloud credentials + serial) — live printer/AMS state via `us.mqtt.bambulab.com` (override with `BAMBU_MQTT_BROKER` for CN accounts)
3. **Optional local MQTT/FTPS** (`BAMBU_PRINTER_IP`, optionally `BAMBU_LAN_ACCESS_CODE`) — lower-latency live state and gcode fallback for SD/local prints; works while the printer stays cloud-connected

Print completion is imported primarily by **cloud task polling** (`SYNC_CLOUD_INTERVAL_S`, default 300s). MQTT finish events can import sooner when cloud task data is already available. Print titles prefer cloud `title` / `designTitle` / plate name over MQTT `subtask_name`/`gcode_file` (those are often missing on P1 deltas, which previously saved jobs as **Untitled**); a later cloud poll repairs placeholder titles on already-imported rows. Cloud `/my/tasks` status codes (what the API actually returns — not Studio’s internal TaskState enum): **2** = finished, **3** = aborted/failed, **4** (also 1) = still printing. Only **finished (2)** tasks are imported, and only when `endTime` is meaningfully after `startTime` (not the “still printing” placeholder where they are within ~60s). Status **3** aborted/failed jobs are skipped (Bambu leaves slice `weight` at the full estimate, so auto-deduct would be wrong). P1-series MQTT cancels (RUNNING → IDLE) are also skipped.

Sync baseline lives in `cloud_sync_baseline` (timestamp). Poll fetches the **50 most recent** cloud tasks each cycle (no broken timestamp cursor), merging the device-filtered list with account history for this printer serial — Bambu’s `deviceId` query sometimes omits jobs (e.g. a Benchy) that still carry the serial on the task payload. `GET /api/settings/cloud-tasks` shows device-filtered vs account-only for debugging.

**Prints → Delete** removes a print and restores any filament that print deducted back to linked spools. If the print has a `bambu_task_id` (cloud/MQTT/FTPS import), that task ID is added to `bambu_ignored_tasks` so the next sync poll cannot bring it back — use Delete when a cloud print should not count against your inventory (e.g. someone else’s filament).

Auto-import deducts filament **per mapped AMS slot**, even when other slots on the same print still need review. Cloud task history often **omits** `ams_mapping` / has empty `amsDetailMapping`. Slicer filament ids are **not** AMS trays — we never invent slot 1 from filament id `1`.

Instead, sync:

1. Captures `ams_mapping` from **MQTT when the print starts** (Studio’s real AMS tray mapping) and stores it by Bambu task id
2. Applies that stored mapping when the finished cloud task is imported
3. If mapping is still unknown, matches your **current AMS slot mappings** by material (including support) and colour
4. If still ambiguous → **review queue** (no silent wrong deduction)

**Mid-print spool runout / replacement:** Bambu only reports total `used_g` per filament for the finished job, so the app cannot know exact grams from the empty vs replacement spool. While a print is RUNNING/PAUSE, a pending swap is recorded when:

1. Live MQTT tray **diverges from the AMS mapping baseline** (RFID / type / colour mismatch), or
2. You **remap the AMS slot** to a different spool

On import, that slot becomes **two review usage rows** (old + new) with a suggested split of `min(inventory remaining at detect, total used)` on the emptying spool and the remainder on the replacement. The print stays in the **review queue** — nothing is auto-deducted for those rows. Confirm (and edit) the grams in Review before deducting; wrong inventory remaining must not silently over-charge the new spool. Relink / Deduct will not collapse a mid-print split back onto a single spool.

Each usage line tracks `filament_deducted` so restore/delete/review cannot double-deduct. **Prints → Deduct** re-fetches the cloud task, re-applies stored/cloud mapping, restores a wrongly deducted spool if the link changed, then deducts from the correct mapped spool (skips mid-print split rows while the print still needs review).

Print usage is always rounded **up** to one decimal place for display and spool deduction (e.g. 11.61 g → 11.7 g).

Fresh installs set a **sync baseline to now** (no history backfill). After a SpoolStock CSV import, use **Settings → Clear Bambu history and restore spool weights** once: it deletes auto-imported prints, **adds back filament those imports deducted**, blocks those Bambu task IDs permanently, and only syncs new prints going forward. Re-import your SpoolStock CSV if you need exact weights from the file rather than the calculated restore.

Set `BAMBU_SYNC_DEDUCT_FILAMENT=false` in Portainer to log auto-imported prints without changing spool weights (manual prints still deduct).

**Minimum for print auto-import:** cloud credentials (`BAMBU_CLOUD_ACCESS_TOKEN`, or email + password). The LAN vars alone (`BAMBU_PRINTER_IP`, `BAMBU_SERIAL`, `BAMBU_LAN_ACCESS_CODE`) enable local MQTT live AMS state and optional FTPS, but not cloud print history import.

When both cloud token and LAN vars are set, **cloud MQTT is preferred in auto mode** (the Portainer/deploy host usually cannot reach the printer LAN IP). Set `BAMBU_MQTT_MODE=local` only if the container can reach `BAMBU_PRINTER_IP:8883`.

### How to get `BAMBU_CLOUD_ACCESS_TOKEN`

Bambu does **not** show this in Bambu Studio anymore. Two practical methods:

#### Method A — MakerWorld browser cookie (easiest; NZ/global accounts)

1. In a browser, log in to [makerworld.com](https://makerworld.com/) with the **same Bambu account** as your printer.
2. Open Developer Tools:
   - **Chrome / Edge:** `Cmd+Option+I` → **Application** tab
   - **Safari:** enable Develop menu, then **Develop → Show Web Inspector** → **Storage** tab
   - **Firefox:** `Cmd+Option+I` → **Storage** tab
3. Open **Cookies** → select `https://makerworld.com` (or `makerworld.com`).
4. Find the cookie named **`token`** (not `refresh_token` or session IDs).
5. Copy the full **Value** — a long string, often starting with `eyJ` (JWT).
6. In Portainer, add env var `BAMBU_CLOUD_ACCESS_TOKEN` = paste that value (no `Bearer` prefix), **or** paste the same value in **Settings → Printer → Bambu cloud access token** (stored on the server volume; no Portainer needed). The app **validates the token with Bambu before saving** and refuses dead tokens.
7. Redeploy the stack only if you set the Portainer env var (app Settings save needs no redeploy).

Login tokens (`expiresIn` ≈ 90 days) last longer than MakerWorld **cookie** tokens, which Bambu often revokes in days/weeks with no refresh. Prefer Method C (or B) when 2FA allows; use Method A only as a quick unblock. Saving a token (or finishing email sign-in) **immediately runs a cloud sync** so prints that finished while auth was dead are caught up without waiting for the 5-minute poll. The app mitigates cookie death by:

- Showing **Cloud auth** health + days-until-expiry on **Settings → Printer**
- Raising a **Dashboard alert** when auth fails, the token is expired, or ≤14 days remain
- Recording `cloud_auth_error` / `cloud_poll_ok_at` in sync diagnostics (no more silent empty polls)
- Attempting token refresh + Portainer email/password re-login on 401 when those credentials work without 2FA
- Offering **Sign in with Bambu email** (with verification code) under Settings → Printer

Use **Sync cloud now** after fixing auth to import missed prints immediately.

#### Method B — Email + password in Portainer (no 2FA only)

Set `BAMBU_CLOUD_EMAIL` and `BAMBU_CLOUD_PASSWORD` in Portainer. Works if Bambu does not require email verification on login. On 401 the sync worker will re-login and persist a fresh token. If login requires 2FA, use Method A or the in-app sign-in form instead.

#### Method C — In-app email sign-in (2FA via email code)

**Settings → Printer → Sign in with Bambu email.** Enter account email/password; if Bambu emails a verification code, submit it there. Stores a validated access token on the server volume.

### Known limitations (read before relying on auto-sync)

| Issue | Impact |
|-------|--------|
| **2FA on Bambu account** | Portainer email/password cannot auto-relogin; use Method A or in-app sign-in (Method C) |
| **Token expiry** | Login tokens ~90 days; MakerWorld cookie tokens often die in days/weeks with `expires_at` unknown — Dashboard warns on 401; use email sign-in when possible |
| **Cloud status 3** | Aborted/failed cloud tasks are skipped (slice weight is not actual extruded grams) |
| **Cloud task detail 403** | Some jobs return only total weight, not per-filament breakdown → review queue or manual assignment |
| **SD / non-cloud-sliced prints** | Often lack cloud filament metadata; needs FTPS fallback (printer IP reachable from deploy host) or manual log |
| **Cloud MQTT reliability** | Bambu has changed cloud MQTT auth before; reconnect loop retries every 30s |
| **Polling delay** | Default 5-minute cloud poll — not instant unless MQTT + matching cloud task align |
| **Multiple printers** | Set `BAMBU_CLOUD_DEVICE_ID` or `BAMBU_SERIAL` when more than one device is bound |
| **Deploy host networking** | Container must reach `api.bambulab.com` and `us.mqtt.bambulab.com`; optional FTPS needs route to printer LAN IP |

Developer Mode on the printer is **not** required for cloud sync.

Bambu RFID identifies **filament product** by **`tray_info_idx`** (colour/SKU). Manual slot picks stay put until you change them. Swap detection compares live MQTT to a **baseline snapshot** taken when you mapped the slot (not spool inventory strings like PLA vs PLA-MATTE). The AMS page shows **Unmapped spool** or **Filament in slot changed — remap spool** when the live tray diverges from that baseline.

**AMS live state troubleshooting:** Settings → **Bambu sync diagnostics** shows `mqtt_last_ams_at`, `mqtt_last_pushall_has_ams`, etc. AMS tray arrays only arrive in full `pushall` snapshots (not print deltas). Use **AMS setup → Refresh from printer** (`POST /api/ams/refresh`) for a one-shot MQTT probe (tries local, then cloud). If refresh times out on the printer IP, the deploy host cannot reach local MQTT — use cloud mode or fix network routing. Manual slot dropdown mappings still work for print deduction even when MQTT tray fields are empty.

### Non-Bambu filament

- Non-RFID loads still need manual slot mapping when swapped
- Ambiguous prints land in **Review queue** (`/prints?review=1`) for manual spool assignment
- Review dropdowns match materials with the same rules as sync (PLA family ↔ PLA-MATTE / PLA-SILK; support types like `PLA-S` ↔ `SUPPORT` / `SUPPORT-FOR-PLA`), not exact string equality — so Matte/Basic and support spools stay selectable when cloud reports a generic type. Spools currently mapped to the AMS sort to the top (exact usage slot first, then other AMS slots), labelled `· AMS N`

## Environment variables

| Variable | Production default | Set in Portainer? |
|----------|-------------------|-------------------|
| `TZ` | `Pacific/Auckland` | Only if overriding |
| `PUBLIC_URL` | `http://xn--preret-ahutoru-qub40o.internal` | Only if hostname changes |
| `DEFAULT_LOW_STOCK_THRESHOLD_G` | `100` | Optional |
| `SYNC_CLOUD_INTERVAL_S` | `300` | Optional |
| `BAMBU_CLOUD_EMAIL` | — | **Yes (secret)** |
| `BAMBU_CLOUD_PASSWORD` | — | **Yes (secret)** |
| `BAMBU_CLOUD_ACCESS_TOKEN` | — | **Yes (secret, preferred with 2FA)** |
| `BAMBU_CLOUD_DEVICE_ID` | empty | Optional filter when multiple printers bound |
| `BAMBU_SERIAL` | empty | Optional; auto-discovered from cloud bind API |
| `BAMBU_MQTT_BROKER` | `us.mqtt.bambulab.com` | Optional (`cn.mqtt.bambulab.com` for CN accounts) |
| `BAMBU_MQTT_MODE` | `auto` | Optional: `auto`, `cloud`, or `local` |
| `BAMBU_PRINTER_IP` | empty | Optional — local MQTT/FTPS fallback |
| `BAMBU_LAN_ACCESS_CODE` | — | Optional secret — auto-fetched from bind API if omitted |
| `BAMBU_SYNC_DEDUCT_FILAMENT` | `true` | Optional — set `false` to import Bambu prints without changing spool weights |

Never commit secrets. Document only in this file and `.env.example` placeholders.

**Portainer:** set the four `BAMBU_*` vars above in the stack environment UI. `docker-compose.yml` declares `${...}` placeholders so those values reach the container at deploy time. Other optional vars in the table below are read from the process environment if you add matching compose entries later.

## Directory map

```
frontend/                 Vite + React SPA
  src/pages/
    FilamentsPage.jsx     One row per filament (brand+material+color); drill-down
    FilamentDetailPage.jsx  Aggregated view + individual spools for a filament
    InventoryPage.jsx     Spools grouped by storage location
    SpoolDetailPage.jsx   Single spool: photo, purchase cost, scale, drying, usage history
    PrintsPage.jsx        Print log + review queue
    ProjectsPage.jsx      Project list with print count and total cost
    ProjectDetailPage.jsx Project detail with assigned prints
server/
  purereta_server.py      Static files + /api/*
  db.py                   SQLite + migrations
  routes/                 spools, prints, projects, ams, dashboard, settings, csv_io
  bambu/                  mqtt_client, cloud_sync, ftps_gcode, print_processor, sync_worker, slot_swaps
  entrypoint.sh           Init DB + start sync worker + API
data/
  migrations/001_init.sql
  migrations/002_projects.sql
  migrations/003_bambu_filament_rfid.sql
  migrations/004_bambu_ignored_tasks.sql
  migrations/005_spool_weigh_profiles.sql
  migrations/006_bambu_rfid_tray_idx.sql
  migrations/010_filament_labels.sql
  migrations/011_print_slot_swaps.sql
  migrations/012_spool_archived.sql
  migrations/013_bambu_pla_empty_spool_profile.sql  One-shot: Bambu Lab PLA Basic/Matte → Plastic Spool w/Cardboard w/Clip
  migrations/014_bambu_pla_basic_empty_spool_profile.sql  One-shot: Bambu Lab material PLA (PLA Basic) → same cardboard-clip profile
  seed_empty_spool_weights.json
  labels/                   Uploaded filament label PNGs (server volume; gitignored)
Dockerfile                Multi-stage: npm build → Python Alpine
docker-compose.yml        Production — Traefik labels, host volume, no ports
docker-compose.local.yml
start-dev.sh              Native Mac dev (API + sync worker + Vite)
```

## Local development

```bash
chmod +x start-dev.sh
./start-dev.sh
# → http://localhost:5173
```

Optional Docker test:

```bash
docker compose -f docker-compose.yml -f docker-compose.local.yml up --build
# → http://localhost:8080
```

## API overview

- `GET /api/dashboard`, `/api/stats`, `/api/alerts`
- `GET/POST/PUT/DELETE /api/spools`, `/api/locations` — `POST` accepts optional `quantity` (1–50, default 1) to create identical spools in one go (unique QR each); `PUT` accepts `archived` (bool); archiving clears AMS mappings for that spool
- `PUT /api/filaments/:key` — bulk-update brand, material, colour name, and swatch for all spools in a filament group (key = URL-encoded `brand|material|color_name`); also updates matching `bambu_filament_rfid` learns and rekeys any stored filament label
- `GET/POST/DELETE /api/filaments/:key/label` — upload (multipart field `label`), metadata, or delete the printable label for that filament type (png/jpg/webp/pdf)
- `GET /api/labels/:filename` — serve a stored label (`?download=true` forces attachment)
- `GET/POST /api/prints`, `PUT /api/prints/:id`, `POST /api/prints/:id/review`, `POST /api/prints/:id/apply-deductions` — optional `project_id` on create/update
- `GET/POST/PUT/DELETE /api/projects` — grouped prints with aggregated filament cost
- `GET/PUT /api/ams/slots`, `GET /api/ams/live`
- `GET /api/export/csv`, `POST /api/import/csv` — native export or **SpoolStock export** import (auto-detected). SpoolStock re-import matches by `short_id` and preserves fields not in the CSV (e.g. `location_id`).
- `GET/PUT /api/settings`

## Deferred (Phase 4)

QR sticker sheets, Web NFC linking, Wi-Fi label PDFs, Bambu invoice PDF import — not implemented yet.

## Git conventions

- **Do not commit:** `.env`, `.env.local`, `data/purereta.db`, `data/photos/`, `data/labels/`
- **Do commit:** app code, Dockerfile, compose files, migrations, seed JSON
- No force-push to `main` without explicit user request
