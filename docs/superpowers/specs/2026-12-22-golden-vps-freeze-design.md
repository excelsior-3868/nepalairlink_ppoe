# Freeze VPS action (Settings → High Availability)

Date: 2026-12-22. Status: approved by the user (option 1, RADIUS buffering separate, admin only).
Revised 2026-12-22 (final review): the role-guard timer is no longer disabled by a freeze; a restricted
host agent runs on the VPS before the cut-over; `freeze-vps.sh --clear`. Changed text is marked
"(revised 2026-12-22)".
Extends: `2026-12-21-golden-ha-infrastructure-design.md` §6e and §9 (runbook T+0).

## Intent

The migration to the Local server happens later, at a time the user picks. The first step on
migration day is to **freeze the VPS**: the data stops changing, OLT provisioning and OLT
communication stop, and connected subscribers keep working. Today that is a list of shell commands
(runbook T+0). The user wants it as an admin action in Settings, with a matching Unfreeze in case
the migration is called off.

## Goals

- Add **Freeze VPS** and **Unfreeze VPS** on Settings → High Availability. They are visible and
  usable only on the VPS.
- Freeze does exactly runbook T+0 and nothing more:
  - Turn the staff UI read-only (see "Maintenance" below).
  - Stop `queue`, `scheduler`, `nms` (which ends the OLT VPN) and `golden-jobs`.
  - (revised 2026-12-22) The role-guard timer is **not** disabled. The guard honours the flag: it keeps
    the database open and app/web up, never starts the four stopped services, and on a frozen primary
    leaves the RADIUS mode as the runbook set it (T+5 buffered). A VPS reboot during the freeze
    therefore brings back the read-only UI with the Unfreeze button, and RADIUS direct-mode
    accounting never meets a read-only DB.
  - Comment out the root-crontab lines for ovpn-health, CPE correlate and ONT optical sync, each
    with a `#FREEZE ` marker.
- Unfreeze reverses all of it. It restores the commented lines and removes the flag; with the
  marker still `primary`, the guard brings the stopped services back within a minute (revised
  2026-12-22: no timer change; a timer that is not enabled is reported as a warning).
  `golden-jobs` comes back only when the guard owns it (`HA_GUARD_JOBS=1`, after the cut-over).
- RADIUS is untouched by the action. Connected subscribers stay up, new logins work, and accounting keeps
  landing in the VPS DB. Switching to buffered accounting (T+5) stays a separate manual runbook
  step.

## Non-goals

- No MikroTik change, no OLT restart, no RADIUS mode change, and no database `read_only` change.
- Freeze is not available on Local.

## Who and how

- Admin role plus the `manage_high_availability` permission, the same gate as the other HA
  actions.
- The confirm phrases are `FREEZE VPS` and `UNFREEZE VPS`, each with a fresh 6-digit 2FA code.
  The admin's name is logged in HA history.
- Requests go through the existing path: the app writes to the `requests/` drop dir and the root
  `ha-agent.sh` carries them out. Actions `freeze` and `unfreeze` are added. Preflight:
  - site is `vps`;
  - marker is `primary`;
  - no switch is running;
  - freeze requires "not frozen";
  - unfreeze requires "frozen".
- The work is done by a new `deploy/ha/freeze-vps.sh --freeze|--unfreeze [--dry-run]`. It is
  idempotent and takes the `switch` lock. Runbook T+0 and its rollbacks call it instead of the
  hand commands. At the end of every run it starts `golden-ha-state.service` (no wait), so a CLI
  run shows on the HA page at once (revised 2026-12-22).
- (revised 2026-12-22) **Restricted agent before the cut-over.** `ha.env` key `HA_AGENT_ACTIONS`
  (comma list or `all`): the default install writes `freeze,unfreeze`, `install-ha.sh --enable`
  (T+80) writes `all`. The agent refuses other actions ("available after cut-over") and, unless
  `all`, `--peer-requests` does nothing (logged once). `ha-state.json` lists `actions_allowed`;
  the page blocks Switch to Local / Take over with "Available after cut-over". The VPS state timer
  and agent path are enabled right after the install (runbook 1.6), so Freeze VPS works at T+0;
  Local is unchanged (off until T+80).
- (revised 2026-12-22) **`freeze-vps.sh --clear [--dry-run]`** (CLI/runbook only, never an agent
  action): any role, the flag must exist; removes only the flag, keeps the `#FREEZE ` cron lines
  (those jobs belong to Local after the cut-over), records history. Runbook T+60 runs it on the
  fenced VPS (T+55 sets the marker `fenced`, so the guard stops everything and keeps RADIUS
  buffered toward Local). `install-ha.sh --enable` on a frozen non-primary node points to it;
  `promote-vps.sh` raises a crit alert when it finds the flag and continues (a takeover is never
  blocked). Switch to Local is refused while the VPS is frozen (agent and page).

## Maintenance: option 1 (HA page stays reachable)

- A new flag, `HA_DIR/frozen`, is separate from `HA_DIR/maintenance`. The planned switches still
  use full maintenance.
- When `/ha/frozen` exists, nginx (main server block only) handles requests like this:
  - **Staff API:** returns 503 for `/api/*` and `/api/nms`.
  - **Exceptions:** `/api/ha/*` and the authentication endpoints the login and 2FA flow needs stay
    open. Read the real paths from the routes; do not guess them.
  - **Static SPA assets:** still served.
- The expired-subscriber portal server block is not affected, because subscribers must keep
  working.
- (revised 2026-12-22) nginx resolves the `nms` upstream per request (Docker DNS resolver, variable
  `proxy_pass`), so the web container starts while `nms` is stopped; `/api/nms` then answers 502.
- The frontend reads `frozen` from `GET /api/ha/state`. When it is true, every route except
  Settings → High Availability (and login) shows a "VPS frozen for migration" screen.
- `ha-state.sh` reports `frozen: true|false` and `frozen_at`. Freeze and unfreeze appear in
  History.

## Checks the action makes

- **Freeze succeeds** only if afterwards:
  - no queue, scheduler, nms or golden-jobs container is running;
  - no matching cron line is left active (`#FREEZE` lines present);
  - the flag exists.
- **Unfreeze succeeds** only if afterwards:
  - no `#FREEZE` lines are left;
  - the flag is gone.
  (revised 2026-12-22: the guard timer is only checked; not enabled = a warning in the status.) A
  failed check after the flag was removed puts the flag back and says the guard may already have
  started services in between.
- The guard's start of services is reported, not awaited.
- A failure is reported in status/history with the step that failed. The script never leaves the
  crontab half-edited: it writes the crontab atomically from one sed pass.

## Left to the builder

- The exact nginx expression for the allow-list.
- The frontend component layout, following the existing HA page.
- Test names.
