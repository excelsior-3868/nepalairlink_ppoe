# Golden HA (Local primary + VPS secondary) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Run Golden from the Local server (`172.16.17.17`) with the VPS (`169.58.174.21`) as a read-only
secondary that takes over automatically when the MikroTik confirms the Local server is down, then
move production from the VPS to the Local server in one lossless night.

**Architecture:** One writable MariaDB (GTID async replication to the other server through an SSH
tunnel the Local server opens). The MikroTik's `/radius` order is the record of who is primary: a
watcher on the VPS promotes it after 3 confirmed minutes, and a role guard on each server
starts or fences its stack based on that order. Cross-server commands travel as rows in a small
non-replicated `golden_ha` schema. The UI only writes request files; a root host agent does every
switch.

**Tech Stack:** Bash (deploy scripts, tested with `deploy/tests/run.sh`), systemd units, MariaDB 11
GTID replication, FreeRADIUS 3 (shared image built from `/home/airlink_mera/docker/freeradius`),
RouterOS v7 REST API, Laravel 11 (PHPUnit feature tests), React + TypeScript (Vite), Docker Compose.

**Spec:** `docs/superpowers/specs/2026-12-21-golden-ha-infrastructure-design.md` (read it first; this
plan cites its sections as §N).

## Decisions this plan adds to the spec (review these)

The spec leaves these to the builder, or gets a detail wrong. The tasks below build these versions.

1. **Tunnel bind addresses.** The replica MariaDB and the shared FreeRADIUS are containers, so they
   can't reach the VPS loopback. The reverse forward binds on the `airlink_golden_link` bridge gateway
   **`172.30.0.1:3307`** (both containers are on that network), through `GatewayPorts clientspecified` for
   user `golden-link` only. SSH stays on `127.0.0.1:2223`. A local forward **`172.21.0.1:3308` →
   VPS `172.30.0.2:3306`** lets the Local server reach the VPS database (re-sync, peer requests,
   monitoring).
2. **FreeRADIUS mode switch at runtime.** FreeRADIUS 3 reloads modules on HUP but not virtual servers,
   so "relink + HUP" would need a restart of the shared container. Instead the generated `golden` site
   checks an `always` module, `golden_buffered`. `radmin -e "set module status golden_buffered fail"`
   gives direct mode and `... alive` gives buffered mode. Buffered is the default after any restart (the
   safe one for a secondary), and the role guard re-applies the right mode every minute.
3. **Replay pause.** `radmin -e "set module status sql_golden_primary dead"` holds the buffered
   accounting in the detail file. The migration needs this between T+5 and T+42, so nothing replays into
   the Local test database before the restore.
4. **Fencing defaults.** Every Golden MariaDB boots with `read_only=ON`. Only the role guard turns it
   off, when its role is `primary`. The guarded services (`app web queue scheduler nms freeradius
   golden-jobs`) get `restart: "no"`, and the guard (every minute) starts them, so a reboot never starts
   a fenced stack.
5. **`golden_ha` schema** on both servers, excluded from replication. It holds `node_state`,
   `peer_requests`, `takeovers` and `orphans`. The fail-back's "Local: stop replication,
   read_only=OFF" is a peer request that the Local agent executes. The guard promotes a standby
   only if `node_state.desired_role='primary'`, so moving the MikroTik entry by hand never promotes
   stale data. Orphaned-write files are stored in the VPS `golden_ha.orphans`, so the HA page on the
   VPS can list, download and mark them; a copy stays in `/data/backups/golden/`.
6. **MikroTik access** uses the RouterOS v7 REST API over HTTPS (`www-ssl` limited to the two servers)
   with a pinned public key, through `curl` only. RouterOS groups cannot restrict menus. The limits
   are the address list, credentials kept only in `/etc/golden-ha/ha.env` (mode 600), and a log of
   every write.
7. **Standby page.** The VPS host nginx for `golden.nepalairlink.com` keeps proxying to the Golden
   web container and adds `error_page 502 503 504 = @standby`, which serves a static page the state
   collector renders from `ha-state.json`. When the app runs, staff get the app; when it is stopped,
   they get the standby page. No config switching.
8. **Alerts:** append to `HA_DIR/ha-alerts.log` (shown on the HA page) plus an optional webhook
   `HA_ALERT_WEBHOOK` (JSON POST, VPS only; the Local server has no internet).
9. **`golden-jobs`** runs the two Python host jobs in a `python:3.12-slim` image with `supercronic`
   (pinned by sha256), with `network_mode: service:nms`.

## Global Constraints

- Planning artefact only until the user approves execution. Never restart or test-restart an OLT.
- This VPS's default route stays on `eth0`; the `goldenhub` VPN stays split-route.
- Mera and Annapurna behaviour must not change. The shared FreeRADIUS rebuild is approved only in the
  01:00–04:00 NPT window and accepts a 10–30 s RADIUS gap.
- Exactly one writable Golden database at any time. `airlink` (app user) never gets `SUPER` or
  `READ_ONLY ADMIN`.
- All Local-server state under `/data` (`/data/docker`, `/data/golden_billing`, `/data/backups/golden`).
- Local MariaDB is never published beyond `127.0.0.1` on the Local host; the VPS forwards bind only on
  `172.30.0.1` (3307) and `127.0.0.1` (2223).
- Watcher period 30 s; takeover after **3 consecutive minutes** of tunnel down + MikroTik confirming
  Local unreachable; MikroTik unreachable ⇒ never promote.
- MikroTik `/radius`: Local (`172.16.17.17`) first, VPS (`169.58.174.21`) second, `timeout=1500ms`.
- Request files older than **2 minutes** are ignored; one request at a time.
- Fail-back waits at most **5 minutes** for lag 0, then undoes.
- Confirmation texts exactly `SWITCH TO LOCAL` and `TAKE OVER`, plus a fresh TOTP code; permission
  `manage_high_availability` (admin only).
- Backups: Local nightly to `/data/backups/golden/`, 14 days; VPS keeps its Google Drive backup from
  the replica.
- Logs: FreeRADIUS `radius.log` and `detail` rotated daily, compressed, 30 days.
- Secrets (`.env`, `ha.env`, VPN credentials, MikroTik login) never go into git.

## Review Focus

1. **MikroTik slow or half-answering.** A REST call that times out (>5 s) or returns non-JSON counts as
   "MikroTik unreachable": the watcher never promotes, and the guard keeps the last role. Test it in
   Task 4 and Task 9.
2. **Docker or host restart on a fenced Local server.** After `systemctl restart docker` (or a reboot),
   the guarded containers stay down and MariaDB reports `read_only=ON` until the guard decides. Test it
   in Task 9 (`test_guard_fenced_does_not_start_stack`) and in Task 3's integration script.
3. **Flapping tunnel during the 3-minute count.** One successful probe resets the counter, so a tunnel
   that comes back at minute 2 and drops again starts from zero. Test it in Task 10.
4. **Duplicate replay.** Replaying the same detail file twice (a crash mid-drain) leaves one `radacct`
   row per `acctuniqueid`, with the latest counters. Test it in Task 8's integration test.
5. **Stale or replayed UI request.** A request file with a reused `nonce`, an unknown `action` or
   `requested_at` older than 2 minutes is rejected with a recorded reason and never executed. Test it in
   Task 13.

---

## File Structure

Golden repo (`/home/airlink_golden`):

| Path | Responsibility |
|---|---|
| `deploy/ha/lib/ha.sh` | env loading, logging, alerts, role file, lock, DB/compose/radmin helpers |
| `deploy/ha/lib/mikrotik.sh` | RouterOS REST client (radius order, move, DNS, netwatch) |
| `deploy/ha/sql/golden_ha.sql` | `golden_ha` schema + HA DB users (idempotent) |
| `docker/mariadb/conf.d/golden-primary.cnf`, `golden-replica.cnf` | binlog/GTID/read_only settings |
| `deploy/ha/systemd/*` | `golden-link`, `golden-role-guard`, `golden-ha-watch`, `golden-ha-agent`, `golden-ha-state`, `golden-repl-monitor` units |
| `deploy/ha/vps/sshd-golden-link.conf`, `deploy/ha/vps/nginx-golden-standby.conf` | VPS host config |
| `deploy/ha/repl-seed.sh` | seed a replica from the primary through the tunnel, start GTID replication |
| `deploy/ha/repl-monitor.sh` | lag/thread monitor |
| `deploy/ha/role-guard.sh` | role decision + enforcement (both servers) |
| `deploy/ha/ha-watch.sh` | takeover decision (VPS) |
| `deploy/ha/promote-vps.sh` | takeover (idempotent) |
| `deploy/ha/resync-local.sh` | orphan rescue + re-seed + replicate VPS→Local |
| `deploy/ha/failback-to-local.sh`, `deploy/ha/takeover-planned.sh` | planned switches with undo |
| `deploy/ha/ha-agent.sh`, `deploy/ha/ha-state.sh` | request executor; state collector + standby page |
| `deploy/ha/ovpn-health.sh` | OLT VPN watchdog (moved from `/usr/local/sbin`, parameterised) |
| `deploy/ha/install-ha.sh` | installs units/config on a server (`--site local|vps`) |
| `deploy/ha/RUNBOOK.md` | migration night + drills, exact commands |
| `deploy/ha/it/*.sh` | integration scripts (throwaway containers, `ha-itest-*` names, no host ports) |
| `deploy/tests/t_ha_*.sh`, `deploy/tests/stubs/` | unit tests with PATH shims for `docker curl ssh radmin` |
| `docker/jobs/Dockerfile`, `docker/jobs/crontab` | `golden-jobs` image |
| `docker/web/templates/default.conf.template` | replaces `docker/web/nginx.conf`; adds expired-page server + maintenance switch |
| `backend/app/Http/Controllers/Api/HighAvailabilityController.php`, `backend/app/Services/HaStateService.php` | HA API |
| `backend/database/migrations/2026_12_22_000001_add_manage_high_availability_permission.php` | permission row |
| `backend/tests/Feature/HighAvailabilityTest.php` | API tests |
| `frontend/src/pages/HighAvailability.tsx` | HA page |

Mera repo (`/home/airlink_mera`), shared FreeRADIUS only:

| Path | Responsibility |
|---|---|
| `docker/freeradius/mods-enabled/sql_golden_primary` | SQL instance → `172.30.0.1:3307` |
| `docker/freeradius/mods-enabled/golden_buffered` | `always` module, the runtime mode flag |
| `docker/freeradius/sites-enabled/golden-replay` | `detail` listener draining `golden-buffer` |
| `docker/freeradius/gen-tenant-site.sh` | new optional `--buffered-guard` transformation |
| `docker/freeradius/tests/test_gen_tenant_site.sh`, `docker/freeradius/it/golden_modes.sh` | tests |

---

### Task 1: HA shell library and test stubs

**Files:**
- Create: `deploy/ha/lib/ha.sh`, `deploy/tests/stubs/{docker,curl,ssh}`, `deploy/tests/t_ha_lib.sh`
- Modify: `deploy/tests/run.sh` (prepend `$TESTS_DIR/stubs` to `PATH` only when a test sets `USE_STUBS=1`)

**Interfaces:**
- Produces (all in `ha.sh`, sourced by every later script):
  - `ha_load_env [file]`: reads `/etc/golden-ha/ha.env` (default) and exports `HA_SITE` (`local|vps`),
    `HA_DIR`, `COMPOSE_DIR`, `DB_CONTAINER`, `RADIUS_CONTAINER`, `MT_URL`, `MT_USER`, `MT_PASS`,
    `MT_PINNED_KEY`, `LOCAL_IP=172.16.17.17`, `VPS_IP=169.58.174.21`, `HA_ALERT_WEBHOOK`. Fails naming
    the first missing key.
  - `ha_log <msg>` → stderr + `HA_DIR/ha-history.log` line `YYYY-MM-DD HH:MM:SS <script> <msg>`.
  - `ha_alert <warn|crit> <msg>` → `ha_log` + `HA_DIR/ha-alerts.log` + webhook POST
    `{"site","severity","message","at"}` when `HA_ALERT_WEBHOOK` is set (curl `-m 10`, failure ignored).
  - `ha_role_get` → prints the content of `HA_DIR/role` or `unknown`; `ha_role_set <role>` where
    role ∈ `primary secondary fenced resyncing standby` (anything else fails); atomic write via temp+mv.
  - `ha_lock <name>`: `flock -n` on `HA_DIR/<name>.lock`, returns 1 if held.
  - `ha_sql <sql>` → `docker exec -i $DB_CONTAINER mariadb -uroot -p"$DB_ROOT_PASSWORD" -N -B -e`;
    `ha_peer_sql <sql>`: same client against the peer (Local: `-h 172.21.0.1 -P 3308`, VPS:
    `-h 172.30.0.1 -P 3307`) as user `ha_admin`, with `--connect-timeout=5`.
  - `ha_compose <args…>` → `docker compose --project-directory $COMPOSE_DIR <args…>`.
  - `ha_radmin <cmd>` → `docker exec $RADIUS_CONTAINER radmin -e "<cmd>"`.
  - `ha_json_get <file> <key>`: reads a top-level key with `python3 -c` (no `jq` on the Local server).

- [ ] **Step 1: Write failing tests** in `t_ha_lib.sh`: `test_ha_load_env_missing_key_names_it`,
  `test_ha_role_set_rejects_unknown_role` (`assert_fails ha_role_set leader`),
  `test_ha_role_roundtrip` (`ha_role_set fenced; assert_eq "$(ha_role_get)" fenced`),
  `test_ha_role_get_unknown_when_absent`, `test_ha_alert_writes_alert_log_and_posts_webhook` (stub curl
  records args to `$TMP/curl.args`; assert it contains `"severity":"crit"`),
  `test_ha_alert_webhook_failure_is_ignored` (stub curl exits 7; `ha_alert` returns 0),
  `test_ha_lock_second_holder_fails`.
- [ ] **Step 2: Run** `bash deploy/tests/run.sh ha_` → all FAIL (`ha.sh` missing).
- [ ] **Step 3: Implement** `deploy/ha/lib/ha.sh` and the stubs. Each stub appends `"$0 $*"` to
  `$TMP/calls.log` and returns the exit code/output from `$TMP/stub.<name>.out` / `.rc` when present.
- [ ] **Step 4: Run** `bash deploy/tests/run.sh` → all PASS, existing tests too.
- [ ] **Step 5: Commit** `feat(ha): shared shell library and test stubs`.

### Task 2: MikroTik REST client

**Files:** Create `deploy/ha/lib/mikrotik.sh`, `deploy/tests/t_ha_mikrotik.sh`

**Interfaces:**
- Consumes: `ha_log`, `MT_*` from Task 1.
- Produces:
  - `mt_call <GET|POST|PATCH> <path> [json]` → `curl -sS -m 5 -k --pinnedpubkey "$MT_PINNED_KEY"
    -u "$MT_USER:$MT_PASS" "$MT_URL/rest/<path>"`; returns 2 on timeout, transport error or non-JSON
    body (this is "unreachable").
  - `mt_radius_first` → prints `local`, `vps` or `other` (by `address` of the first `service=ppp` entry in
    list order); exit 2 when unreachable.
  - `mt_radius_make_first <local|vps>` → `POST /rest/radius/move {"numbers":<id>,"destination":<first id>}`,
    then re-reads and checks; idempotent; every write goes through `ha_log "mikrotik write: …"`.
  - `mt_dns_set <name> <ip>` → PATCH the `/ip/dns/static` entry with that `name` (fails if absent).
  - `mt_local_seen` → 0 when the netwatch entry `comment=golden-local` has `status=up`, 1 when `down`, 2
    when unreachable.
- [ ] **Step 1: Failing tests:** `test_mt_radius_first_local` (stub curl returns the JSON list
  `[{".id":"*1","address":"172.16.17.17","service":"ppp"},{".id":"*2","address":"169.58.174.21","service":"ppp"}]`
  → `local`), `test_mt_radius_first_vps`, `test_mt_timeout_is_unreachable` (stub rc 28 → exit 2),
  `test_mt_html_body_is_unreachable` (`<html>` → exit 2), `test_mt_make_first_noop_when_already_first`
  (no POST in `calls.log`), `test_mt_make_first_posts_move_and_logs`, `test_mt_local_seen_states`
  (up→0, down→1, rc 28→2), `test_mt_dns_set_missing_entry_fails`.
- [ ] **Step 2: Run** `bash deploy/tests/run.sh mt_` → FAIL.
- [ ] **Step 3: Implement** `mikrotik.sh` (JSON parsing via `python3 -c`).
- [ ] **Step 4: Run** `bash deploy/tests/run.sh` → PASS.
- [ ] **Step 5: Commit** `feat(ha): RouterOS REST client`.

### Task 3: MariaDB roles, `golden_ha` schema and HA users

**Files:**
- Create: `docker/mariadb/conf.d/golden-primary.cnf`, `docker/mariadb/conf.d/golden-replica.cnf`,
  `deploy/ha/sql/golden_ha.sql`, `deploy/ha/it/replication.sh`
- Modify: `docker-compose.local.yml` and `docker-compose.golden.yml` (service `golden-mariadb`: mount
  `./docker/mariadb/conf.d/${GOLDEN_DB_CNF:-golden-primary.cnf}:/etc/mysql/conf.d/zz-golden-ha.cnf:ro`),
  `deploy/tests/t_compose.sh`, `deploy/ship-images.sh` (also rsync `docker/mariadb/conf.d/`).

**Interfaces:**
- Produces:
  - Both cnf files: `read_only=ON`, `log_bin=golden-bin`, `binlog_format=ROW`, `gtid_strict_mode=ON`,
    `sync_binlog=1`, `binlog_expire_logs_seconds=604800`, `log_slave_updates=ON`,
    `replicate_do_db=airlink_golden`, `slave_compressed_protocol=1`. Primary `server_id=10`, replica
    `server_id=20`. The same file pair serves both directions (after a takeover the VPS keeps 20).
  - `golden_ha` tables:
    - `node_state(id TINYINT PK=1, role, desired_role NULL, updated_at)`
    - `peer_requests(id PK AI, action, payload JSON, created_at, done_at NULL, result NULL)`
    - `takeovers(id, gtid_slave_pos, gtid_binlog_pos, reason, taken_over_at)`
    - `orphans(id, name UNIQUE, content LONGTEXT, created_at, reviewed_by NULL, reviewed_at NULL)`
  - Users (passwords from `ha.env`), all `REQUIRE SSL` except over the bridge:
    - `repl_golden` (`REPLICATION SLAVE`)
    - `ha_admin@'172.%'` (`SLAVE MONITOR, REPLICATION SLAVE ADMIN, READ_ONLY ADMIN`,
      `SELECT, INSERT, UPDATE` on `golden_ha.*`)
    - `resync_golden` (`SELECT, SHOW VIEW, TRIGGER, EVENT, LOCK TABLES, RELOAD, BINLOG MONITOR` on
      `*.*`)
    - grants for `airlink`: `SELECT` on `golden_ha.*`, and `UPDATE (reviewed_by, reviewed_at)` on
      `golden_ha.orphans`.
  - `golden_ha.sql` is idempotent (`IF NOT EXISTS`, `CREATE USER IF NOT EXISTS`).
- [ ] **Step 1: Failing tests** in `t_compose.sh`: `test_compose_golden_mariadb_mounts_ha_cnf` (render
  `docker compose -f docker-compose.local.yml config` with `GOLDEN_DB_CNF=golden-replica.cnf`, assert
  the mount source ends in `golden-replica.cnf`), the same for `docker-compose.golden.yml`, and
  `test_ship_images_syncs_conf_d` (dry-run output contains `docker/mariadb/conf.d`).
- [ ] **Step 2: Run** `bash deploy/tests/run.sh compose` → FAIL.
- [ ] **Step 3: Implement** the cnf files, `golden_ha.sql` and the compose/ship changes.
- [ ] **Step 4: Write `deploy/ha/it/replication.sh`.** It runs two `mariadb:11` containers
  (`ha-itest-primary`, `ha-itest-replica`) on network `ha-itest`, applies the cnfs and
  `golden_ha.sql`, seeds with `repl-seed.sh` (Task 5, so mark this step to re-run then), and asserts:
  - an insert on the primary appears on the replica within 5 s;
  - `airlink` gets error 1290 (read-only) on the replica;
  - `golden_ha` rows do **not** replicate;
  - after `docker restart ha-itest-primary`, `SELECT @@read_only` is `1`.

  It removes everything at the end with `trap`.
- [ ] **Step 5: Run** `bash deploy/tests/run.sh` → PASS. Run `bash deploy/ha/it/replication.sh` on the
  VPS after Task 5 → `ALL OK`.
- [ ] **Step 6: Commit** `feat(ha): MariaDB role configs, golden_ha schema and HA users`.

### Task 4: Server link (autossh) and VPS sshd/firewall

**Files:** Create `deploy/ha/systemd/golden-link.service`, `deploy/ha/vps/sshd-golden-link.conf`,
`deploy/ha/vps/authorized_keys.golden-link`, `deploy/ha/install-ha.sh` (functions `install_link_local`,
`install_link_vps`), `deploy/tests/t_ha_link.sh`

**Interfaces:**
- Produces:
  - `golden-link.service` (Local, `User=golden`, `Restart=always`, `RestartSec=10`) running
    `autossh -M 0 -N -o ServerAliveInterval=15 -o ServerAliveCountMax=3 -o ExitOnForwardFailure=yes
    -R 172.30.0.1:3307:172.21.0.2:3306 -R 127.0.0.1:2223:127.0.0.1:22
    -L 172.21.0.1:3308:172.30.0.2:3306 golden-link@169.58.174.21`.
  - sshd `Match User golden-link`: `GatewayPorts clientspecified`, `AllowTcpForwarding yes`,
    `PermitListen 172.30.0.1:3307 127.0.0.1:2223`, `PermitOpen 172.30.0.2:3306`, `ForceCommand /bin/false`,
    `PasswordAuthentication no`.
  - The authorized_keys line is prefixed with
    `from="<site egress IP>",restrict,port-forwarding,permitlisten="172.30.0.1:3307",permitlisten="127.0.0.1:2223",permitopen="172.30.0.2:3306"`.
  - VPS firewall: allow `172.30.0.0/16 → 172.30.0.1:3307/tcp`. The ufw rule goes into the
    `install_link_vps` output. Local firewall: allow `172.21.0.0/16 → 172.21.0.1:3308/tcp`
    (`install_link_local`).
  - `install-ha.sh --site local|vps --dry-run` prints every command. The existing `common.sh` dry-run
    pattern is reused.
- [ ] **Step 1: Failing tests:** `test_link_unit_has_exact_forwards` (grep the three `-R/-L` strings),
  `test_link_unit_exits_on_forward_failure`, `test_sshd_snippet_limits_listen_and_open`,
  `test_install_link_vps_dry_run_opens_3307_only_on_bridge` (contains `172.30.0.1` and not `0.0.0.0`).
- [ ] **Step 2: Run** → FAIL. **Step 3: Implement.** **Step 4: Run** `bash deploy/tests/run.sh` → PASS.
- [ ] **Step 5: Manual check (needs the site egress IP and outbound 22 from the Local server opened):**
  install on both. From the VPS, check that
  `docker exec airlink-prod-freeradius sh -c 'nc -zv 172.30.0.1 3307'` succeeds; from the Local server,
  `nc -zv 172.21.0.1 3308`. After `systemctl restart golden-link`, the forwards come back within 30 s.
- [ ] **Step 6: Commit** `feat(ha): Local→VPS SSH link with bridge-bound forwards`.

### Task 5: Replica seeding and replication monitor

**Files:** Create `deploy/ha/repl-seed.sh`, `deploy/ha/repl-monitor.sh`,
`deploy/ha/systemd/golden-repl-monitor.{service,timer}`, `deploy/tests/t_ha_repl.sh`

**Interfaces:**
- Consumes: `ha_sql`, `ha_peer_sql`, `ha_alert`, the users from Task 3, and the forwards from Task 4.
- Produces:
  - `repl-seed.sh --from-peer [--dry-run]`, run on the server that becomes the replica:
    1. Dumps the peer's `airlink_golden` through the forward with `resync_golden`
       (`--single-transaction --gtid --master-data=1 --routines --triggers --events`) and pipes it into
       the local DB.
    2. Runs `CHANGE MASTER TO MASTER_HOST=<peer forward host>, MASTER_PORT=<3307|3308>,
       MASTER_USER='repl_golden', MASTER_USE_GTID=slave_pos, MASTER_SSL=1`, then `START SLAVE`.
    3. Waits until `Seconds_Behind_Master=0` (timeout 10 min).
    4. Writes `ha_role_set secondary` (VPS) or `standby` (Local).
  - `repl-monitor.sh` (every minute on whichever server is a replica): `ha_alert crit` when IO or SQL
    thread ≠ `Yes`, or lag > 300 s, for 5 consecutive runs (counter in `HA_DIR/repl-monitor.count`).
    It writes `{"lag_s","io","sql","checked_at"}` to `HA_DIR/repl.json`.
- [ ] **Step 1: Failing tests:** `test_seed_refuses_when_role_primary` (role `primary` → exit 1, message
  `refusing to overwrite a primary`), `test_seed_change_master_uses_gtid_and_ssl` (dry-run output),
  `test_monitor_alerts_after_five_bad_runs_only`, `test_monitor_resets_counter_on_good_run`,
  `test_monitor_writes_repl_json`.
- [ ] **Step 2: Run** → FAIL. **Step 3: Implement.** **Step 4: Run** unit tests → PASS, then run
  `deploy/ha/it/replication.sh` → `ALL OK`.
- [ ] **Step 5: Commit** `feat(ha): replica seeding and replication monitor`.

### Task 6: Web container: expired page and maintenance switch

**Files:**
- Create: `docker/web/templates/default.conf.template`, `docker/web/maintenance.html`,
  `deploy/ha/it/web.sh`
- Delete: `docker/web/nginx.conf`
- Modify: `docker/web/Dockerfile` (copy the template to `/etc/nginx/templates/`, `NGINX_ENVSUBST_FILTER=^PORTAL_`),
  `docker-compose.local.yml` and `docker-compose.golden.yml` (`web`: env `PORTAL_SECRET`; volume
  `${HA_DIR}:/ha:ro`), `deploy/portal/README.md` (vhost now lives in the container)

**Interfaces:**
- Produces:
  - Server block `server_name golden-disabled.nepalairlink.com` with the same `location = /expired` and
    `location /` behaviour as `deploy/portal/golden-disabled.nepalairlink.com.conf`, but
    `fastcgi_pass app:9000` with `REQUEST_URI /api/portal/expired` and the
    `HTTP_X_PORTAL_SECRET ${PORTAL_SECRET}`, `HTTP_X_PORTAL_PEER $remote_addr` and
    `HTTP_X_PORTAL_XFF $http_x_forwarded_for` params set.
  - The main server returns `503` with `maintenance.html` for every path, including `/api`, while
    `/ha/maintenance` exists.
  - Laravel's `PORTAL_TRUSTED_PEERS` must now include the MikroTik's address as seen by the container.
    Document this in the README.
- [ ] **Step 1: Write `deploy/ha/it/web.sh`** (failing first). It builds the web image and runs it
  with `PORTAL_SECRET=itest-secret` and no `app` upstream: the FastCGI wiring is checked with
  `nginx -T`, not by a request. It asserts:
  - `nginx -T` contains `fastcgi_param HTTP_X_PORTAL_SECRET itest-secret`;
  - `curl -H 'Host: golden-disabled.nepalairlink.com' /anything` returns 302 to `/expired`;
  - after `touch /ha/maintenance`, `curl /` and `curl /api/me` return 503 with the maintenance text;
  - after removing the file they return non-503.
- [ ] **Step 2: Run** → FAIL. **Step 3: Implement.** **Step 4: Run** `bash deploy/ha/it/web.sh` → `ALL OK`,
  and `php artisan test --filter=ExpiredPortal` in the app container → PASS.
- [ ] **Step 5: Commit** `feat(web): expired-page vhost and maintenance switch inside the web container`.

### Task 7: `golden-jobs` container, OLT watchdog, Local backups, log rotation

**Files:**
- Create: `docker/jobs/Dockerfile`, `docker/jobs/crontab`, `deploy/ha/ovpn-health.sh`,
  `deploy/ha/logrotate/golden-freeradius`, `deploy/tests/t_ha_jobs.sh`
- Modify: `correlate_cpe_serials.py`, `scripts/sync_ont_optical.py` (skip `check_and_nsenter()` when
  `GOLDEN_JOBS_IN_NMS_NETNS=1`; DB host from `GOLDEN_DB_HOST`, default `172.21.0.2`),
  `docker-compose.local.yml` and `docker-compose.golden.yml` (service `golden-jobs`, profile `jobs`,
  `network_mode: service:nms`, `restart: "no"`, env from `.env`), `deploy/ship-images.sh` (build and
  push `golden/jobs`), `docker-compose.nexus.yml` (image name), `deploy/backup-golden-db.sh`
  (`RCLONE_REMOTE=""` ⇒ skip upload and exit 0), `deploy/lib/cron.sh` (the Local cron file no longer
  runs the Python scripts on the host). For §8: create `backend/app/Console/Commands/PruneNmsMetrics.php`
  and `backend/tests/Feature/PruneNmsMetricsTest.php`, and schedule it in `backend/routes/console.php`.
  `radacct` archiving and `radpostauth` trimming already run daily via `radius:prune-accounting`, on
  whichever server runs the scheduler, so they need nothing new.

**Interfaces:**
- Produces:
  - Image `${REGISTRY}/golden/jobs:${TAG}`: `python:3.12-slim`, `pymysql` and `cryptography` pinned in
    `docker/jobs/requirements.txt`, `supercronic` pinned by sha256, crontab
    `*/5 * * * * python /jobs/correlate_cpe_serials.py` and `0 * * * * python /jobs/sync_ont_optical.py`,
    `CRON_TZ=Asia/Kathmandu`.
  - `ovpn-health.sh`: env `NMS_CONTAINER` (default `airlink-nms-golden`) and `OLT_IPS` (default
    `172.16.16.3 172.16.16.4 172.16.16.5 172.16.16.7 172.16.16.8 172.16.16.11`); same behaviour as
    `/usr/local/sbin/ovpn-health.sh` (copy it into the repo first, unchanged, as its own commit): `tun0`
    check, ping, MSS clamp, NMS restart after 4 failures, 30-min cooldown. It exits 0 without action
    when `ha_role_get` is not `primary`.
  - `nms:prune-metrics {--days=90} {--batch=5000} {--apply}`: deletes NMS `metrics` rows older than
    `--days` in batches, dry run without `--apply`; scheduled `dailyAt('03:45')->withoutOverlapping()`.
  - Logrotate: `/var/log/freeradius/radius.log` and `/var/log/freeradius/radacct/*/detail*`
    (excluding `golden-buffer/`, which the replay listener deletes), daily, `compress`, `rotate 30`,
    `copytruncate`.
- [ ] **Step 1: Failing tests:** `test_ovpn_health_noop_when_not_primary` (no docker calls),
  `test_ovpn_health_pings_all_configured_olts` (6 ping calls), `test_backup_without_rclone_exits_zero`,
  `test_jobs_crontab_has_both_jobs_in_kathmandu`, `test_cron_local_has_no_host_python_jobs`. Update the
  existing `test_cron_entries_exact_with_jobs` to the new expectation. In `PruneNmsMetricsTest`:
  `test_dry_run_deletes_nothing`, `test_apply_deletes_only_rows_older_than_days`.
- [ ] **Step 2: Run** → FAIL. **Step 3: Implement.**
- [ ] **Step 4: Run** `bash deploy/tests/run.sh` → PASS and `php artisan test --filter=PruneNmsMetrics` → PASS. On the VPS run
  `docker compose -p ha-itest-jobs run --rm golden-jobs python -c "import pymysql, cryptography, telnetlib"`
  → exit 0.
- [ ] **Step 5: Commit** `feat(jobs): golden-jobs container, OLT watchdog in repo, local-only backups`.

### Task 8: Shared FreeRADIUS: buffered/direct runtime switch and replay (Mera repo)

**Files (in `/home/airlink_mera`):** Create `docker/freeradius/mods-enabled/sql_golden_primary`,
`docker/freeradius/mods-enabled/golden_buffered`, `docker/freeradius/sites-enabled/golden-replay`,
`docker/freeradius/tests/test_gen_tenant_site.sh`, `docker/freeradius/it/golden_modes.sh`. Modify
`docker/freeradius/gen-tenant-site.sh`, `docker/freeradius/Dockerfile` (call golden generation with
`--buffered-guard`, enable `sites-enabled/control-socket` with `mode = rw`, create
`/var/log/freeradius/radacct/golden-buffer`).

**Interfaces:**
- Produces:
  - `golden_buffered`: `always golden_buffered { rcode = ok }`. Status `alive` ⇒ buffered; `fail` ⇒ direct.
  - `sql_golden_primary`: a copy of `sql_golden` with `server = "172.30.0.1"`, `port = 3307`,
    `pool { start = 0  min = 0 }` (so the server starts while the tunnel is down).
  - `gen-tenant-site.sh <tenant> <sql> <src> <dst> [--buffered-guard]`. The flag adds a 4th
    transformation (without the flag the output is byte-identical to today, so Mera and Annapurna are
    unchanged):
    1. at the top of `authorize`, `post-auth` and `accounting`, insert
       `golden_buffered` + `if (ok) { update control { &Tmp-String-9 := "buffered" } }`;
    2. wrap every `UPDATE`/`INSERT` xlat assignment block and the bare `<sql>` call in `post-auth` in
       `if (&control:Tmp-String-9 != "buffered") { … }`;
    3. in `accounting`, replace the bare `<sql>` call with
       `if (&control:Tmp-String-9 == "buffered") { golden_buffer_detail } else { <sql> }`, where
       `golden_buffer_detail` is a `detail` instance writing
       `/var/log/freeradius/radacct/golden-buffer/detail-%Y%m%d%H`.
  - `golden-replay`: `listen { type = detail  filename = "/var/log/freeradius/radacct/golden-buffer/detail-*"
    load_factor = 10 }`. Its accounting section is: `golden_buffered`, then if `ok`,
    `sql_golden_primary`, else `sql_golden`. A failed SQL write means no response, so the reader retries
    and keeps the packet.
- [ ] **Step 1: Failing tests** in `test_gen_tenant_site.sh`:
  - `test_without_flag_output_unchanged`: generate `golden` from `sites-enabled/default` without the
    flag and compare it with a checked-in `tests/golden.expected`, produced from today's generator
    before any change;
  - `test_guard_wraps_mac_address_update`: the line with `UPDATE pppoe_customers SET mac_address`
    lies inside an `if (&control:Tmp-String-9 != "buffered")` block;
  - `test_guard_wraps_voucher_updates`;
  - `test_guard_wraps_postauth_sql`;
  - `test_accounting_branches_to_buffer_detail`;
  - `test_no_unguarded_writes_remain`: no `UPDATE`/`INSERT` outside a guard.
- [ ] **Step 2: Run** `bash docker/freeradius/tests/test_gen_tenant_site.sh` → FAIL.
- [ ] **Step 3: Implement** the generator flag, modules, replay site and Dockerfile changes. Check with
  `docker build` and `freeradius -XC` in the image → `Configuration appears to be OK`.
- [ ] **Step 4: Write and run `docker/freeradius/it/golden_modes.sh`** (throwaway containers: the
  built image, a `read_only` "replica" MariaDB and a writable "primary" MariaDB, both loaded with a test
  customer). It asserts:
  - (a) buffered mode: `radclient` auth → Access-Accept with the same reply as direct mode, and the
    replica's general log shows 0 `UPDATE`/`INSERT`;
  - (b) an Accounting-Start lands in the primary `radacct` via replay;
  - (c) with `set module status sql_golden_primary dead`, accounting stays in the detail file; after
    `alive` it drains;
  - (d) replaying the same detail file twice leaves one row per `acctuniqueid` (Review Focus 4);
  - (e) `set module status golden_buffered fail` → accounting goes straight to `sql_golden` with no
    restart;
  - (f) after a container restart the mode is buffered.

  Expected output: `ALL OK`.
- [ ] **Step 5: Commit in the Mera repo:**
  `feat(freeradius): runtime buffered/direct mode and replay for the golden site`.
- [ ] **Step 6: Rollout (in the 01:00–04:00 NPT window, at the migration's Phase 1):**
  1. Rebuild and recreate `airlink-prod-freeradius`.
  2. Immediately run `radmin -e "set module status golden_buffered fail"`, so the VPS stays in direct
     mode.
  3. Test logins for one Mera, one Annapurna and one Golden test account.

### Task 9: Role guard (both servers)

**Files:** Create `deploy/ha/role-guard.sh`, `deploy/ha/systemd/golden-role-guard.{service,timer}`
(`OnBootSec=20s`, `OnUnitActiveSec=60s`), `deploy/tests/t_ha_guard.sh`. Modify both compose files:
`restart: "no"` on `app web queue scheduler nms freeradius golden-jobs` (MariaDB, docker-proxy and
registry keep `unless-stopped`).

**Interfaces:**
- Consumes: Tasks 1–3, 7, 8.
- Produces: `role-guard.sh [--dry-run]`. It is the only place that starts or stops guarded services and
  sets `read_only`. Decision on `HA_SITE=local`:

  | `mt_radius_first` | marker role | `golden_ha.node_state.desired_role` | Result |
  |---|---|---|---|
  | `local` | `primary` | any | keep primary: `ha_compose --profile jobs up -d`, `SET GLOBAL read_only=OFF`, ovpn cron on |
  | `local` | `standby` / `fenced` | `primary` | become primary (fail-back finished): same, `ha_role_set primary`, clear `desired_role` |
  | `local` | `standby` / `fenced` | not `primary` | stay; `ha_alert crit "MikroTik lists Local first but no fail-back was requested"` |
  | `vps` | `primary` | any | fence: stop guarded services, `read_only=ON`, `ha_role_set fenced`, `ha_alert crit` |
  | `vps` | `fenced` / `resyncing` / `standby` | any | keep services stopped, `read_only=ON` |
  | unreachable (exit 2) | any | any | keep the current role; enforce it (never promote) |

  On `HA_SITE=vps`, the role comes from the marker only. `primary`: stack up, `read_only=OFF`,
  `ha_radmin "set module status golden_buffered fail"`. `secondary`: guarded services stopped,
  `read_only=ON`, `golden_buffered alive`. The guard always writes `golden_ha.node_state.role` and
  `updated_at`.
- [ ] **Step 1: Failing tests,** one per table row, plus:
  - `test_guard_unreachable_never_promotes` (marker `fenced`, `mt` exit 2 → no `up -d` in `calls.log`);
  - `test_guard_fenced_does_not_start_stack` (Review Focus 2);
  - `test_guard_vps_secondary_sets_buffered`;
  - `test_guard_vps_primary_sets_direct`;
  - `test_guard_holds_lock` (a second run while locked exits 0 without calls).
- [ ] **Step 2: Run** → FAIL. **Step 3: Implement.** **Step 4: Run** `bash deploy/tests/run.sh` → PASS.
- [ ] **Step 5: Commit** `feat(ha): role guard with MikroTik-referee fencing`.

### Task 10: Takeover watcher (VPS)

**Files:** Create `deploy/ha/ha-watch.sh`, `deploy/ha/systemd/golden-ha-watch.{service,timer}`
(`OnUnitActiveSec=30s`), `deploy/tests/t_ha_watch.sh`

**Interfaces:**
- Consumes: `mt_local_seen`, `ha_peer_sql`, `promote-vps.sh` (Task 11; invoked as
  `promote-vps.sh --reason auto`).
- Produces: `ha-watch.sh`, which runs only when the marker is `secondary`.
  - **Probe:** `ha_peer_sql "SELECT 1"` with a 5 s timeout. Healthy if it succeeds.
  - **Counter** in `HA_DIR/watch.count`, measured in seconds of confirmed-down:
    - probe OK → reset to 0;
    - probe fails and `mt_local_seen` = 0 (MikroTik sees Local) → reset, `ha_alert warn "link down, Local alive"` (at most once per 30 min);
    - `mt_local_seen` = 2 (MikroTik unreachable) → reset, `ha_alert warn` (same throttle);
    - `mt_local_seen` = 1 → add 30.
  - **Trigger:** when the counter reaches ≥ 180, run promote and reset the counter.
- [ ] **Step 1: Failing tests:**
  - `test_watch_noop_when_not_secondary`;
  - `test_watch_resets_on_healthy_probe`;
  - `test_watch_link_only_never_promotes`;
  - `test_watch_mikrotik_unreachable_never_promotes`;
  - `test_watch_promotes_after_six_confirmed_ticks` (5 ticks → no promote, 6th → promote with `--reason auto`);
  - `test_watch_flap_resets_counter` (down, down, up, down×5 → no promote; Review Focus 3);
  - `test_watch_alert_throttled`.
- [ ] **Step 2: Run** → FAIL. **Step 3: Implement.** **Step 4: Run** → PASS.
- [ ] **Step 5: Commit** `feat(ha): takeover watcher refereed by the MikroTik`.

### Task 11: `promote-vps.sh` (takeover)

**Files:** Create `deploy/ha/promote-vps.sh`, `deploy/tests/t_ha_promote.sh`

**Interfaces:**
- Consumes: Tasks 1–3, 8, 9.
- Produces: `promote-vps.sh --reason <auto|planned|manual> [--dry-run]`. It must run on the VPS
  (`HA_SITE=vps`), under lock `promote`, and is idempotent. Each step is skipped when already done:
  1. Export the MikroTik config: `mt_call POST /export` → `HA_DIR/mikrotik-export-<ts>.rsc`. On failure,
     log and continue: the router may be the reason we're here.
  2. Record the takeover: insert `golden_ha.takeovers` with `@@gtid_slave_pos` and `@@gtid_binlog_pos`,
     and the reason.
  3. Promote the database: `STOP SLAVE; RESET SLAVE ALL; SET GLOBAL read_only=OFF`.
  4. Mark the role: `ha_role_set primary`.
  5. Switch RADIUS to direct mode: `ha_radmin "set module status golden_buffered fail"`, then
     `ha_radmin "set module status sql_golden_primary dead"`. The replay then drains the buffer into
     the local `sql_golden`.
  6. Start the stack: `ha_compose --profile jobs up -d` (via `role-guard.sh`).
  7. Update the MikroTik: `mt_radius_make_first vps`, then
     `mt_dns_set golden-disabled.nepalairlink.com 169.58.174.21`. If the MikroTik is unreachable, retry
     every 30 s for 10 min, then `ha_alert crit`.
  8. Alert: `ha_alert crit "Golden is now running on the VPS: use https://golden.nepalairlink.com"`.
- [ ] **Step 1: Failing tests:** `test_promote_refuses_on_local`, `test_promote_order_of_operations`
  (`calls.log` order: export < takeover insert < `RESET SLAVE` < `read_only=OFF` < radmin < `up -d` <
  `radius/move`), `test_promote_second_run_is_noop_except_mikrotik_check`,
  `test_promote_mikrotik_down_still_promotes_db_and_alerts`, `test_promote_records_gtid_positions`.
- [ ] **Step 2: Run** → FAIL. **Step 3: Implement.** **Step 4: Run** → PASS.
- [ ] **Step 5: Commit** `feat(ha): idempotent VPS promotion`.

### Task 12: `resync-local.sh` (Local comes back)

**Files:** Create `deploy/ha/resync-local.sh`, `deploy/tests/t_ha_resync.sh`; extend
`deploy/ha/it/replication.sh` with the orphan scenario.

**Interfaces:**
- Consumes: Tasks 1, 3, 5, 9; `golden_ha.takeovers` on the VPS (through `ha_peer_sql`).
- Produces: `resync-local.sh [--dry-run]`. It is started by the role guard when the marker is `fenced` and
  the `3308` forward answers, and runs under lock `resync`:
  1. Rescue the orphans. Read the latest `takeovers.gtid_slave_pos` (domain-0 entry `0-10-N`) from the
     VPS and the local `@@gtid_binlog_pos` (`0-10-M`).
     - If `M > N`: run `mariadb-binlog --start-position=0-10-N --stop-position=0-10-M` over the local
       binlogs, restricted to `airlink_golden`, into `/data/backups/golden/orphaned-<YYYYmmdd-HHMM>.sql`.
       Insert it into the VPS `golden_ha.orphans`, then `ha_alert crit "orphaned writes saved: <name>"`.
     - If `M ≤ N`: no file, no row, no alert.
  2. `ha_role_set resyncing`; `repl-seed.sh --from-peer` (VPS via `172.21.0.1:3308`); the role ends at
     `standby`.
- [ ] **Step 1: Failing tests:** `test_resync_only_when_fenced`, `test_resync_no_orphans_no_file_no_alert`,
  `test_resync_orphan_range_uses_takeover_position` (dry-run prints `--start-position=0-10-120
  --stop-position=0-10-123`), `test_resync_orphan_row_inserted_on_vps`,
  `test_resync_failure_leaves_role_fenced_or_resyncing_and_alerts`.
- [ ] **Step 2: Run** → FAIL. **Step 3: Implement.**
- [ ] **Step 4: Run** unit tests → PASS. In the integration test, write 3 rows on the primary with
  replication stopped, promote the replica and run resync; assert that the orphan file holds exactly
  those 3 inserts and the old primary ends as a replica at lag 0.
- [ ] **Step 5: Commit** `feat(ha): automatic re-sync of a fenced Local server`.

### Task 13: Planned switches and the host agent

**Files:** Create `deploy/ha/failback-to-local.sh`, `deploy/ha/takeover-planned.sh`, `deploy/ha/ha-agent.sh`,
`deploy/ha/systemd/golden-ha-agent.{path,service}` (`PathChanged=HA_DIR/ha-request.json`),
`deploy/tests/t_ha_agent.sh`, `deploy/tests/t_ha_failback.sh`

**Interfaces:**
- Consumes: Tasks 1–12. `ha-request.json` = `{"action":"switch_to_local"|"take_over","requested_by":"<username>","requested_at":"<ISO8601>","nonce":"<uuid>"}`
  (written by Task 14).
- Produces:
  - **`ha-agent.sh` (each server):** rejects the request when any of these holds:
    - the age is over 120 s;
    - the `nonce` is already in `HA_DIR/nonces.log`;
    - the action is unknown;
    - the action is not valid on this site (`switch_to_local` only on the VPS while `primary`,
      `take_over` only on Local while `primary`);
    - the preflight fails.

    It records the nonce and writes `ha-status.json` `{"state":"running|done|failed","step","message","nonce","updated_at"}`
    after each step. It runs under lock `agent`. The same script also executes rows from its own
    `golden_ha.peer_requests` on every `golden-ha-state` tick. Peer actions:
    - `become_primary` (Local): `STOP SLAVE; RESET SLAVE ALL`, then
      `UPDATE node_state SET desired_role='primary'` (the guard does the rest);
    - `read_only_on` (Local, for a planned takeover).
  - **`failback-to-local.sh` (VPS):** steps 1–7 of §6c exactly.
    - Step 2 = `ha_radmin "set module status golden_buffered alive"` and
      `"set module status sql_golden_primary dead"`.
    - Step 4 polls Local `Seconds_Behind_Master=0` and GTID equality via `ha_peer_sql`, every 5 s,
      for up to 300 s.
    - Step 5 = insert the peer request `become_primary` on Local and wait for its `done_at` (60 s).
      Then the VPS starts replicating from Local (`CHANGE MASTER … MASTER_USE_GTID=slave_pos`,
      `START SLAVE`; no re-seed, because the histories are equal). Finally
      `mt_radius_make_first local` and `mt_dns_set golden-disabled.nepalairlink.com 172.16.17.17`.
    - Step 6 = `ha_role_set secondary` (the guard stops the VPS stack) and
      `"set module status sql_golden_primary alive"`.

    **Undo:** a failure in steps 1–5 runs the inverse of the steps done so far, in reverse order
    (MikroTik back, `read_only=OFF`, `golden_buffered fail`, stack up, maintenance off), leaves the VPS
    primary and alerts.
  - **`takeover-planned.sh` (Local):**
    1. `touch HA_DIR/maintenance` (web 503s);
    2. `SET GLOBAL read_only=ON`;
    3. wait until the VPS replica's GTID equals Local `@@gtid_binlog_pos` (max 300 s; undo on timeout);
    4. insert the VPS peer request `promote` (the VPS agent runs `promote-vps.sh --reason planned`);
    5. the guard then fences Local when the MikroTik shows the VPS first.
- [ ] **Step 1: Failing tests:**
  - `test_agent_rejects_old_request`, `test_agent_rejects_reused_nonce`,
    `test_agent_rejects_unknown_action` (each records the reason in `ha-status.json`; Review Focus 5);
  - `test_agent_rejects_switch_to_local_on_local_site`;
  - `test_agent_preflight_requires_reviewed_orphans`;
  - `test_failback_happy_path_order`;
  - `test_failback_undo_when_lag_never_reaches_zero` (VPS ends `primary`, `read_only=OFF`, direct
    mode, maintenance file removed);
  - `test_failback_undo_when_mikrotik_move_fails`;
  - `test_failback_vps_read_only_before_wait`;
  - `test_planned_takeover_sets_local_read_only_before_promote_request`;
  - `test_peer_request_become_primary_sets_desired_role`.
- [ ] **Step 2: Run** → FAIL. **Step 3: Implement.** **Step 4: Run** `bash deploy/tests/run.sh` → PASS.
- [ ] **Step 5: Commit** `feat(ha): host agent, planned fail-back and planned takeover with undo`.

### Task 14: State collector, standby page and installer

**Files:** Create `deploy/ha/ha-state.sh`, `deploy/ha/systemd/golden-ha-state.{service,timer}` (30 s),
`deploy/ha/vps/nginx-golden-standby.conf`, `deploy/ha/standby.html.tmpl`, `deploy/tests/t_ha_state.sh`;
complete `deploy/ha/install-ha.sh` (all units, `/etc/golden-ha/ha.env` from `ha.env.example` with mode
600, logrotate, cron for `ovpn-health.sh` every 2 min, `HA_DIR` creation with group `www-data`-readable
files for the app mount).

**Interfaces:**
- Produces:
  - `HA_DIR/ha-state.json`:

    ```json
    {"site":"local|vps","role":"…","peer_role":"…|unknown","primary":"local|vps|unknown",
     "since":"ISO8601|null","replication":{"lag_s":0,"io":"Yes","sql":"Yes"}|null,
     "tunnel_up":true,"mikrotik":{"reachable":true,"radius_order":["vps","local"]},
     "last_takeover":{"at":"…","reason":"auto"}|null,
     "orphans":[{"name":"…","reviewed_by":null}],"generated_at":"ISO8601"}
    ```

  - On the VPS, the collector renders `/var/www/golden-standby/index.html` from `standby.html.tmpl`
    (text from §0: "Golden is running on the Local server: open http://172.16.17.17 from the office
    network", plus lag and last sync).
  - The nginx snippet adds `proxy_intercept_errors on; error_page 502 503 504 = @standby;` to the
    existing `golden.nepalairlink.com` server, and a `location @standby` serving that file with
    status 200 and `Cache-Control: no-store`.
- [ ] **Step 1: Failing tests:** `test_state_json_has_all_keys` (validate with `python3 -c json.load`),
  `test_state_peer_unknown_when_tunnel_down`, `test_state_renders_standby_page_on_vps_only`,
  `test_install_dry_run_lists_all_units_for_site`.
- [ ] **Step 2: Run** → FAIL. **Step 3: Implement.** **Step 4: Run** → PASS.
- [ ] **Step 5: Commit** `feat(ha): state collector, VPS standby page and installer`.

### Task 15: Backend HA API

**Files:**
- Create: `backend/app/Services/HaStateService.php`,
  `backend/app/Http/Controllers/Api/HighAvailabilityController.php`,
  `backend/database/migrations/2026_12_22_000001_add_manage_high_availability_permission.php`,
  `backend/tests/Feature/HighAvailabilityTest.php`
- Modify: `backend/routes/api.php` (in the `role:admin` group, `permission:manage_high_availability`),
  `backend/database/seeders/DatabaseSeeder.php` (same permission row), `backend/config/database.php`
  (connection `golden_ha`: same host/user, database `golden_ha`), both compose files (`app`: volume
  `${HA_DIR}:/var/lib/golden-ha`, env `GOLDEN_HA_DIR=/var/lib/golden-ha`)

**Interfaces:**
- Consumes: `ha-state.json`, `ha-status.json`, `ha-history.log` (Task 14/13) and `golden_ha.orphans`.
- Produces:
  - `GET /api/ha/state` → `{state, status, history: last 50 lines}`. Missing files give
    `state: null` and the message `HA agent not installed on this server`.
  - `POST /api/ha/requests` with body `{action: "switch_to_local"|"take_over", confirm, code}`:
    - 422 unless `confirm` is exactly `SWITCH TO LOCAL` / `TAKE OVER` for that action;
    - 422 unless `Totp::verify` passes with a step greater than `totp_last_step` (same rule as
      `AuthController`, and it updates `totp_last_step`);
    - 409 when `ha-status.json` state is `running`;
    - otherwise writes `ha-request.json` (fields per Task 13, uuid nonce) atomically, logs
      `ha.request` to the existing audit/activity log with the username, and returns 202.
  - `GET /api/ha/orphans/{name}` → `text/plain` download (`name` must match
    `^orphaned-\d{8}-\d{4}\.sql$`).
  - `POST /api/ha/orphans/{name}/review` sets `reviewed_by` (username) and `reviewed_at` once; a second
    call returns 409.
  - Migration: `insertOrIgnore` the row `manage_high_availability`, display "High Availability",
    category "Settings", admin=1, reseller=0, seller=0.
- [ ] **Step 1: Failing tests** in `HighAvailabilityTest` (use a temp `GOLDEN_HA_DIR` and an in-memory
  `golden_ha` connection or a test table):
  - `test_non_admin_forbidden`;
  - `test_admin_without_permission_forbidden`;
  - `test_state_reports_missing_agent`;
  - `test_request_rejects_wrong_confirm_text`;
  - `test_request_rejects_bad_totp`;
  - `test_request_rejects_reused_totp_step`;
  - `test_request_conflict_while_running`;
  - `test_request_writes_file_with_nonce_and_user` (assert JSON keys and `requested_by`);
  - `test_orphan_name_must_match_pattern` (`../../etc/passwd` → 404);
  - `test_orphan_review_once`.
- [ ] **Step 2: Run** `docker exec airlink-app-golden php artisan test --filter=HighAvailability` → FAIL.
- [ ] **Step 3: Implement.** **Step 4: Run** the same → PASS; then the full suite `php artisan test` → PASS.
- [ ] **Step 5: Commit** `feat(ha): high-availability API (state, requests, orphan review)`.

### Task 16: Frontend: Settings → High Availability

**Files:** Create `frontend/src/pages/HighAvailability.tsx`. Modify `frontend/src/App.tsx` (route
`/settings/high-availability`, `Guard perm="manage_high_availability" roles={['admin']}`),
`frontend/src/layouts/AppShell.tsx` (menu item after Deployment Guide: label `High Availability`, icon
`ShieldCheck`, `roles: ['admin']`).

**Interfaces:**
- Consumes: Task 15 endpoints via `api` from `frontend/src/lib/api.ts`.
- Produces: a page laid out as in §6e. It refetches state every 10 s.
  - **Switch to Local server** is enabled only when `state.site==='vps' && state.role==='primary'
    && state.peer_role==='standby' && state.replication?.lag_s===0 && state.tunnel_up &&
    state.mikrotik.reachable && state.orphans.every(o => o.reviewed_by)`. Otherwise it is disabled and
    the first failing reason is shown as text.
  - **Take over now** is enabled only when `site==='local' && role==='primary' && peer_role==='secondary'
    && replication.lag_s===0`.
  - Each button opens a dialog with a text field (must equal the exact phrase) and a 6-digit code
    field.
  - On 202 the page shows "Switch started; the system moves to the other server in about 5 minutes".
  - Orphan rows have a Download link and a **Mark reviewed** button.
  - Lucide icons only, theme tokens only (no hex colours).
- [ ] **Step 1: Implement** the page, route and menu item.
- [ ] **Step 2: Run** `cd frontend && npm run build` → exit 0, no TypeScript errors.
- [ ] **Step 3: Manual check** against a local backend with hand-written `ha-state.json` fixtures:
  - VPS primary with an unreviewed orphan → Switch disabled with "Review saved writes first";
  - after Mark reviewed → enabled;
  - wrong phrase → the confirm button stays disabled;
  - Local primary → only Take over enabled.
- [ ] **Step 4: Commit** `feat(ha): Settings → High Availability page`.

### Task 17: Migration runbook, Deployment Guide, deploys over the tunnel

**Files:** Create `deploy/ha/RUNBOOK.md`. Modify `deploy/ship.env.example` (comment: from the VPS use
`LOCAL_HOST=127.0.0.1`, `LOCAL_PORT=2223`), `frontend/src/pages/DeploymentGuide.tsx` (tunnel path and
the HA section pointer), `docs/superpowers/specs/2026-12-21-golden-ha-infrastructure-design.{md,html}`
(mark the decisions above as adopted).

**Interfaces:** Consumes every script above. Produces the runbook, which must contain the following, each
with the exact command and the check:

- **Phase 1 (week before):**
  - MikroTik prerequisites for the network admin: `golden-ha` group and user, `www-ssl` limited to the
    two IPs, netwatch `golden-local` on `172.16.17.17:80`, LAN-side RADIUS client address.
  - A separate OLT VPN login for the Local server.
  - Outbound 22 from the Local server to the VPS.
  - Docker `data-root=/data/docker` move (stack stopped; `rsync -aHAX /var/lib/docker/ /data/docker/`)
    with the `local` log driver (`max-size 50m`, `max-file 5`).
  - `install-ha.sh` on both servers, with everything disabled.
  - Task 8 rollout.
  - Deploy the same image tag to both servers.
- **Phase 2 (rehearsal):** the timed dry run of T+10…T+35 against the Local server, then wipe it; check
  the OLT access lists read-only.
- **Phase 3:** the cutover table from §9 with the commands for each row. Additions:
  - T+5: `ha_radmin "set module status golden_buffered alive"` and `"… sql_golden_primary dead"`;
  - T+42: `"… sql_golden_primary alive"`;
  - T+50: OLT VPN keys into the Local `.env`, then `ha_role_set primary` and `role-guard.sh`;
  - T+60: `repl-seed.sh --from-peer` on the VPS, then `ha_role_set secondary`;
  - T+80: enable `golden-role-guard.timer` on Local and `golden-ha-watch.timer` on the VPS.
- **Rollback:** §9 text with commands.
- **Phase 4 drills (a)–(d)** from §9, each with its expected observation. Never restart an OLT.
- **Phase 5:** clean-up list from §9.

- [ ] **Step 1: Write** `RUNBOOK.md`. Every command must name a script or flag that exists (check with
  `grep -o 'deploy/ha/[a-z-]*\.sh' deploy/ha/RUNBOOK.md | sort -u | xargs ls`).
- [ ] **Step 2: Update** `DeploymentGuide.tsx` and `ship.env.example`; `cd frontend && npm run build`
  → exit 0.
- [ ] **Step 3: Run** `bash deploy/tests/run.sh` → PASS (final full run).
- [ ] **Step 4: Commit** `docs(ha): migration runbook and deployment guide for the tunnel`.

---

## Order and dependencies

```
1 → 2 → 3 → 4 → 5 ─┬→ 9 → 10 → 11 → 12 → 13 → 14 → 15 → 16 → 17
         6, 7 ─────┤
         8 (Mera) ─┘
```

Tasks 6, 7 and 8 are independent of each other and of 4–5. Task 3's integration script finishes after
Task 5. Nothing touches a live server until the runbook's Phase 1, apart from read-only checks.
