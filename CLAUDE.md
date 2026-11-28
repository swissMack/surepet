# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Project Overview

SurePet Per-Cat Curfew — a Node.js/TypeScript application that manages independent curfew schedules for Sure Petcare DualScan cat flaps. Dual deployment: standalone service or Home Assistant addon with MQTT integration.

## Commands

Requires Node.js ≥22 (see `package.json` `engines`). Note: pve host runs Node 20 — standalone deploy uses the host's Node, so verify before upgrading `engines`.

```bash
npm run dev          # Live-reload dev server (tsx watch)
npm run build        # Compile TypeScript → dist/
npm start            # Run compiled server (node dist/index.js)
npm run lint         # ESLint check src/
npm run typecheck    # Type-check without emitting
```

No test framework is configured. For schedule/curfew logic, manually verify by creating a short-window schedule and watching `journalctl -u surepet` (or addon logs) for cron fire + tag-profile API calls.

### Deploy Standalone (pve)

```bash
npm run build
rsync -avz --exclude node_modules --exclude .env --exclude data . pve:/opt/surepet/
ssh pve "systemctl restart surepet"
```

### Deploy HA Addon

Commit and push, then bump `version` in `ha-addon/config.yaml` AND `APP_VERSION` in `ha-addon/build.yaml` + `ha-addon/Dockerfile` to the same value on every release. `APP_VERSION` is what busts the Docker cache of the GitHub source download — if it stays the same, the add-on updates to the new version number but keeps running the old code (hit with 1.0.15). Then update the addon in HA.

**Deploy with `scripts/deploy-ha.sh`** (after the version bump, commit and push). It runs every step below and stops on the first failure. `scripts/deploy-ha.sh --check` runs only the pre-flight checks. Credentials come from `/Users/mackmood/HA/.env` (override with `HA_ENV=`). It refuses to deploy with an unclean tree, unpushed main, or mismatched version / `APP_VERSION`. It skips the update when the version is already installed, so a re-run just re-verifies and refreshes HA.

What it does, in order — if done by hand, the last step is still mandatory:
1. `ha store reload` then `ha apps update fe036eec_surepet-curfew` (from the HA SSH add-on, with `SUPERVISOR_TOKEN` exported)
2. Check `ha apps info …` shows the new `version`, and the add-on log shows the new code running
3. **Refresh HA's update entity:** call `homeassistant.update_entity` with `entity_id: update.surepet_per_cat_curfew_update` via the HA REST API, then wait until it reads `off` with the new `installed_version` (~15 s). A CLI deploy does not tell HA core. Without this, Settings keeps offering the update you just installed, and clicking it fails with Supervisor "No update available" (it happened after every CLI deploy until 1.0.21). A deploy is not finished until this entity is `off`

## Architecture

**Stack**: Fastify 5 server, TypeScript (strict, ES2022 modules), SQLite (better-sqlite3, WAL mode), node-cron, MQTT (mqtt.js), Pino logging.

### Server Entry Point — `src/index.ts`

Startup sequence: load config → init DB & migrations → create repositories → create services (StateManager, CurfewService, Scheduler, MqttService) → register routes → serve static SPA from `public/` → initial API sync → start MQTT → initialize scheduler → begin polling.

All services are instantiated in index.ts and injected into routes via closures (no DI container).

### Config — `src/config.ts`

Two modes detected via `SUPERVISOR_TOKEN` env var:
- **HA mode**: reads `/data/options.json`, MQTT auto-discovered from Supervisor API in `run.sh`
- **Standalone**: reads `.env` file (see `.env.example`)

### Database — `src/db/`

- `connection.ts`: SQLite singleton (WAL mode, foreign keys on)
- `migrate.ts`: Sequential migrations in `migrations` array — add new migrations to end, never modify existing
- `repositories/`: Cat, Device, Event, Schedule, Cache — plain functions over better-sqlite3 prepared statements

Tables: `devices`, `cats`, `curfew_schedules`, `event_log`, `state_cache`, `_migrations`

### Sure Petcare API Client — `src/surepet-client/`

- `client.ts`: Auth (token cached in state_cache), dashboard polling, tag profile control, device lock control
- `constants.ts`: Lock modes (0–3), tag profiles (2=full access, 3=indoor only), product IDs for cat flaps (3, 6, 13)
- Auto-retries on 401 (re-authenticates once)

### Services — `src/services/`

- **StateManager**: Polls Sure Petcare API at configurable interval, syncs devices/cats to DB, filters by product_id (cat flaps only), calculates battery % from voltage
- **CurfewService**: Activates/deactivates per-cat curfew by setting tag profile (3=indoor, 2=full access) via API, updates DB, logs events
- **Scheduler**: Creates node-cron jobs from `curfew_schedules` table. Handles overnight schedules (lock day N → unlock day N+1). On startup, `applyCurrentState()` evaluates all schedules against current time
- **MqttService**: Publishes cat/device state, subscribes to command topics, sends HA MQTT auto-discovery configs. Topic prefix configurable (default `surepet`)

### Routes — `src/routes/`

REST API under `/api/`: status, cats (CRUD + curfew control), curfew (schedule CRUD + toggle), devices (list + lock mode), settings (config read/write). Optional API key auth (skips `/health` and HA ingress requests).

### Frontend — `public/index.html`

Single-file embedded SPA (vanilla HTML/CSS/JS, no build step). Server injects `X-Ingress-Path` header value as `__INGRESS_PATH__` token for HA ingress routing. Modify this file directly.

### Docker artifacts

- **Root `Dockerfile` + `docker-compose.yml`** — standalone containerised deploy (not used on pve; pve runs the compiled output directly via systemd).
- **`ha-addon/Dockerfile`** — HA addon build, invoked by HA Supervisor. This is the one that matters for the HA addon update flow documented in memory.

### HA Addon — `ha-addon/`

- `config.yaml`: Addon metadata, options schema, version (bump to force rebuild)
- `Dockerfile`: Downloads source tarball from GitHub, compiles TypeScript, prunes dev deps
- `run.sh`: Auto-discovers MQTT broker from HA Supervisor API, sets env vars, runs `node dist/index.js`
- Docker builds on Proxmox host fail (kernel blocks `spawn sh`) — use HA Supervisor to build

## Key Patterns

- **Overnight curfew logic**: Lock at 21:00 Friday creates cron for day 5; unlock at 07:00 shifts to day 6 (Saturday). This is in `scheduler.ts` — be careful with day-of-week arithmetic.
- **Battery calculation**: `((voltage - 4.0) / 2.4) * 100` clamped 0–100 (4xAA batteries: 4.0V dead, 6.4V full).
- **MQTT state publishing**: After any curfew change (manual or scheduled), call `mqtt.publishState()` to keep HA in sync.
- **HA ingress**: The server reads `X-Ingress-Path` header and string-replaces `__INGRESS_PATH__` in the HTML response. All frontend API calls must prepend this path.
- **Migrations are append-only**: Add new objects to the `migrations` array in `migrate.ts`. Never modify existing migration entries.
- **User-facing docs live in `README.md`**: addon install steps, config option table, and MQTT entity list. Cross-check before editing config options or MQTT topics — README examples may need updating too.
