# Freeze VPS action (Settings → High Availability)

Date: 2026-12-22. Status: approved by the user (option 1, RADIUS buffering separate, admin only).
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
  - Disable the role-guard timer, so it cannot restart anything.
  - Stop `queue`, `scheduler`, `nms` (which ends the OLT VPN) and `golden-jobs`.
  - Comment out the root-crontab lines for ovpn-health, CPE correlate and ONT optical sync, each
    with a `#FREEZE ` marker.
- Unfreeze reverses all of it. It restores the commented lines and removes the flag. It then
  re-enables the role-guard timer; with the marker still `primary`, the guard brings the stopped
  services back.
- RADIUS is untouched. Connected subscribers stay up, new logins work, and accounting keeps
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
  hand commands.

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
- The frontend reads `frozen` from `GET /api/ha/state`. When it is true, every route except
  Settings → High Availability (and login) shows a "VPS frozen for migration" screen.
- `ha-state.sh` reports `frozen: true|false` and `frozen_at`. Freeze and unfreeze appear in
  History.

## Checks the action makes

- **Freeze succeeds** only if afterwards:
  - no queue, scheduler, nms or golden-jobs container is running;
  - the guard timer is disabled;
  - `#FREEZE` lines are present;
  - the flag exists.
- **Unfreeze succeeds** only if afterwards:
  - no `#FREEZE` lines are left;
  - the guard timer is enabled;
  - the flag is gone.
- The guard's start of services is reported, not awaited.
- A failure is reported in status/history with the step that failed. The script never leaves the
  crontab half-edited: it writes the crontab atomically from one sed pass.

## Left to the builder

- The exact nginx expression for the allow-list.
- The frontend component layout, following the existing HA page.
- Test names.
