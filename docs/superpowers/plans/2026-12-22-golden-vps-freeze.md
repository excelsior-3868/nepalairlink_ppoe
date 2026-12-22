# Freeze VPS Action Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Add admin-only Freeze VPS and Unfreeze VPS actions to Settings → High Availability. Freeze performs runbook T+0 on the VPS; Unfreeze reverses it.

**Architecture:**
- A new root script `deploy/ha/freeze-vps.sh` does the work, run by the existing `ha-agent.sh` as two new request actions.
- A new `HA_DIR/frozen` flag:
  - nginx answers it by blocking the staff API except an allow-list;
  - the SPA answers it with a frozen screen on every route except the HA page.

**Tech Stack:** bash and the systemd agent (existing deploy/ha libs), nginx template, Laravel 11, React + TS.

**Spec:** `docs/superpowers/specs/2026-12-22-golden-vps-freeze-design.md` (extends `2026-12-21-golden-ha-infrastructure-design.md`).

## Global Constraints

- **Not on the live host.** Never run anything against the live VPS (this host) or the Local server. Host tests use `deploy/tests/run.sh`, with stubs and a staging root. Backend tests run only on Local, via `deploy/ha/it/run-on-local.sh deploy/ha/it/backend-tests.sh`.
- **Untouched by freeze:** RADIUS, MikroTik, OLT (never restart one), and the database `read_only` flag.
- **Who can request:** admin role plus the `manage_high_availability` permission. Every request also needs the confirm phrase and a 6-digit TOTP code.
- **Confirm phrases:** `FREEZE VPS` and `UNFREEZE VPS`, exactly.
- **Crontab marker:** `#FREEZE ` (with the trailing space). It covers the lines that match `ovpn-health|correlate_cpe_serials|sync_ont_optical`. Restoring removes only `#FREEZE ` prefixes.
- **Services stopped by freeze:** `queue`, `scheduler`, `nms`, `golden-jobs`. Use the real compose service names; verify them in `docker-compose.golden.yml`.
- **Flag:** `HA_DIR/frozen`. It is separate from `HA_DIR/maintenance`, which the planned switches still use for full maintenance.
- **UI rules:** Lucide icons only, theme tokens only, no emojis.

## Review Focus

1. **Freeze pressed twice, or while a switch is running.** Expect a refusal with a reason, and no partial state.
2. **Unfreeze with the crontab already restored by hand.** It must be idempotent and succeed.
3. **Crontab with no matching lines** (for example after the installer moved them to /etc/cron.d). Freeze must also comment the matching lines in `/etc/cron.d/golden-ha`, or report clearly that there are none. It must not fail silently.
4. **Frozen flag present.** Login, 2FA, `/api/me` and `/api/ha/*` keep working; every other `/api` path returns 503. The expired-subscriber portal is unaffected.
5. **Any `/api` request from a non-admin or a missing-permission user.** It is still denied (403), never opened by the allow-list.

---

### Task 1: freeze-vps.sh, agent actions, state

**Files:**
- Create `deploy/ha/freeze-vps.sh` and `deploy/tests/t_ha_freeze.sh`.
- Modify `deploy/ha/ha-agent.sh` (actions `freeze`, `unfreeze`) and `deploy/ha/ha-state.sh` (report `frozen`, `frozen_at`).
- Modify `deploy/ha/install-ha.sh`, so the script is copied with the tree. This should be automatic; verify it.
- Register the new test file in `deploy/tests/run.sh` if registration is needed.

**Interfaces:**
- `freeze-vps.sh --freeze|--unfreeze [--dry-run]`.
  - Exit 0 on success, 1 on a refused preflight, 2 on a failed step.
  - It takes `ha_lock switch` and writes `sw_status` and ha-history entries like the other switch scripts.
- Preflight: `HA_SITE=vps`, marker `primary`, switch lock free, and the right frozen state for the direction.
- Freeze order:
  1. Touch the flag, so the UI goes read-only first.
  2. `systemctl disable --now golden-role-guard.timer`.
  3. Stop the services with `ha_compose stop`.
  4. Comment the cron lines in one atomic pass, in both the root crontab and `/etc/cron.d/golden-ha` if it exists.
  5. Verify the result.
- Unfreeze order: restore the cron lines, remove the flag, then `systemctl enable --now golden-role-guard.timer`.
- Agent: in its action table, `freeze` and `unfreeze` use `want_site=vps` and run `${HA_FREEZE_CMD:-$HA_HERE/freeze-vps.sh}`. Existing nonce, age and type checks apply unchanged.
- ha-state JSON gains `frozen` (bool) and `frozen_at` (the flag's mtime as ISO8601, or null).

- [ ] **Step 1: Write the failing tests** in `t_ha_freeze.sh`:
  - `test_freeze_runs_t0_in_order`: stub order.log shows touch, then guard disable, then compose stop of the four services, then the cron edit.
  - `test_freeze_refused_when_frozen`, `test_freeze_refused_on_local`, `test_freeze_refused_when_not_primary`, `test_freeze_refused_while_switch_lock_held`.
  - `test_unfreeze_restores_cron_and_enables_guard`.
  - `test_unfreeze_idempotent_when_cron_already_restored`.
  - `test_freeze_comments_cron_d_lines`.
  - `test_freeze_no_matching_lines_reports`.
  - `test_dry_run_changes_nothing`.
  - `test_agent_accepts_freeze_on_vps`, `test_agent_rejects_freeze_on_local`.
  - `test_state_reports_frozen`.
- [ ] **Step 2: Run** `bash deploy/tests/t_ha_freeze.sh`. Expected: FAIL.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** the focused files, then the full `bash deploy/tests/run.sh` in the background. Expected: PASS.
- [ ] **Step 5: Commit** with message `feat(ha): freeze-vps action for the agent`.

### Task 2: nginx frozen allow-list

**Files:**
- Modify `docker/web/templates/default.conf.template`, main server block only.
- Modify the existing web/nginx test, or add one in `deploy/tests`. If an existing itest renders the template, extend it through `deploy/ha/it/run-on-local.sh`.

**Interfaces:**
- While `/ha/frozen` exists:
  - `/api/nms` and every `/api` path return 503 JSON `{"message":"VPS frozen for migration"}`.
  - Allowed exceptions: `/api/ha/` (prefix), `/api/login`, `/api/login/2fa/*`, `/api/auth/recaptcha-config`, `/api/me` and `/api/logout`. Add any other endpoint the app shell needs to render; find these by reading `frontend/src/App.tsx`, `layouts/AppShell.tsx` and the auth/branding hooks, and list them in the report.
  - Static assets and `location /` are still served.
- The portal server block is unchanged.

- [ ] **Step 1: Write the failing test.** It renders the template and runs nginx against it, the same way the T6 portal test did. Assert that with the flag `/api/pppoe/customers` returns 503 and `/api/ha/state` reaches upstream; without the flag both reach upstream.
- [ ] **Step 2: Implement.** Use a `map` or a nested `location` with the flag check. Do not use `if` inside `location` beyond `return`.
- [ ] **Step 3: Run** the test on Local through run-on-local. Expected: PASS.
- [ ] **Step 4: Commit** with message `feat(ha): nginx blocks the staff API while the VPS is frozen`.

### Task 3: backend actions + frontend

**Files:**
- Modify `backend/app/Http/Controllers/HighAvailabilityController.php` (the actual path may be under `Api/`; check), `HaStateService.php`, and `HighAvailabilityTest`.
- Modify `frontend/src/pages/HighAvailability.tsx`, `frontend/src/lib/haGating.ts`, `frontend/src/App.tsx` (frozen screen) and `frontend/src/layouts/AppShell.tsx` if needed.

**Interfaces:**
- **POST /api/ha/requests** accepts `action` in {`switch_to_local`, `take_over`, `freeze`, `unfreeze`}.
  - `freeze` requires `confirm === 'FREEZE VPS'`; `unfreeze` requires `confirm === 'UNFREEZE VPS'`. TOTP, throttling and the 409 on a running switch are unchanged.
  - 422 if the site is not `vps`, or if the frozen state does not suit the action.
- **The `state` payload** passes through `frozen` and `frozen_at`.
- **Gating** (`haGating.ts`):
  - `freezeBlocker(state)` returns null only when the site is `vps`, the role is `primary` and the VPS is not frozen.
  - `unfreezeBlocker(state)` returns null only when the site is `vps` and the VPS is frozen.
- **Page:**
  - A "Migration freeze" card, shown only on the VPS. It holds the button matching the current state, the same confirm dialog, and a frozen badge with the time.
  - Text under the card: "Stops staff changes, jobs and OLT access on the VPS. RADIUS keeps serving subscribers."
- **App:** when the state says frozen, every route except `/settings/high-availability` and `/login` renders a frozen screen with a link to the HA page. The state query is the same one the HA page uses; reuse it.

- [ ] **Step 1: Write the failing backend tests:**
  - `test_freeze_request_written_with_phrase`, `test_freeze_wrong_phrase_422`;
  - `test_freeze_refused_on_local_422`, `test_unfreeze_refused_when_not_frozen_422`;
  - `test_state_includes_frozen`, `test_non_admin_cannot_freeze`.
- [ ] **Step 2: Implement** the backend. Run the HA test file on Local: `deploy/ha/it/run-on-local.sh deploy/ha/it/backend-tests.sh` (see the script for its args). Expected: PASS.
- [ ] **Step 3: Implement** the frontend. Extend the scratch gating script with the freeze and unfreeze blocker cases. Run `npm run build` (exit 0), and restore any tracked build output it changes.
- [ ] **Step 4: Commit** with message `feat(ha): Freeze VPS / Unfreeze VPS in Settings`.

### Task 4: runbook

**Files:**
- Modify `deploy/ha/RUNBOOK.md`.
- Modify `frontend/src/pages/DeploymentGuide.tsx`, one line in its HA section.

**Interfaces:**
- **T+0** becomes: press **Freeze VPS** (or `freeze-vps.sh --freeze` as the CLI fallback). The checks are unchanged.
- **Both rollbacks** call **Unfreeze VPS** or `freeze-vps.sh --unfreeze`, in place of the hand-written crontab, guard and maintenance commands.
- T+5 (RADIUS buffering) stays a separate manual step.
- The brief's script-existence check must pass.

- [ ] **Step 1: Edit** the runbook.
- [ ] **Step 2: Run** `grep -o 'deploy/ha/[a-z-]*\.sh' deploy/ha/RUNBOOK.md | sort -u | xargs ls`. Expected: no error.
- [ ] **Step 3: Commit** with message `docs(ha): runbook freeze step uses the Freeze VPS action`.
