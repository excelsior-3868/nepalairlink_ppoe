# Golden Local Server Deploy Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** One command (`deploy/install.sh`) takes a clean Ubuntu host to a working, self-contained Golden system with real data restored from a DB backup.

**Architecture:** A Bash installer split into sourced step libraries (`deploy/lib/*.sh`), driving a new standalone `docker-compose.local.yml` that adds its own FreeRADIUS and local networks/volumes in place of the Mera-owned externals. Every side-effecting command goes through one `run` helper so `--dry-run` prints the plan and tests can assert on it.

**Tech Stack:** Bash, Docker Compose v2, MariaDB 11, FreeRADIUS 3.2.10 (existing `docker/freeradius`), ufw, fail2ban, rclone, cron. Tests: plain-Bash harness (`deploy/tests/run.sh`) plus `shellcheck` and `docker compose config`.

**Spec:** `docs/superpowers/specs/2026-12-06-golden-local-deploy-design.md`

## Global Constraints

- Target OS Ubuntu 22.04 or 24.04 only; installer runs as root.
- Idempotent: re-running updates, never wipes the DB volume. Restore only when DB is empty or `--force-restore`.
- `DB_PASSWORD` must stay `airlink_pass` (hardcoded in `docker/freeradius/mods-enabled/sql_golden`).
- Local stack must not reference any Mera-owned network, volume or container (`airlink_golden_link`, `airlink3-prod_radius_shared`, `airlink3-prod_radius_logs`, `airlink-prod-freeradius`).
- `golden_link` network subnet is `172.30.0.0/16` (the `golden_docker` RADIUS client in `clients-golden.conf.seed` matches it).
- Jobs off by default: `queue` and `scheduler` are compose profile `jobs`; started only with `--enable-jobs`. NMS always runs but gets `OPENVPN_CONFIG` only with `--enable-jobs` (empty disables the tunnel; one OpenVPN session per certificate).
- Firewall: 22/tcp limit, 80/tcp, 443/tcp, 1812/udp, 1813/udp allowed; 3306 never opened. ufw: allow/limit 22 before enabling.
- Cron (timezone Asia/Kathmandu): `0 23 * * *` DB backup, `*/5 * * * *` `correlate_cpe_serials.py`, `0 * * * *` `scripts/sync_ont_optical.py`. Backup retention 7 days, local dir plus rclone to Drive.
- Secrets (`.env`, `vpn/olt.ovpn`, rclone config, DB dump) never committed and never echoed to logs.
- GitHub setup (auth, clone, pull) is done by the operator. The installer runs from inside the already-cloned repo and never touches git; `INSTALL_DIR` is the repo root, derived from the script's own location.
- Nothing is committed or pushed to GitHub by the installer, and nothing on the current VPS is changed.
- RADIUS: the baked image config (`docker/freeradius`: sites, `sql_golden`, patched `queries.conf`, `reject_delay = 0`, sqlcounters, dictionary, detail perms) is the source of truth and must be proven valid on Local. The `golden_docker` client secret in `clients-golden.conf` must equal `RADIUS_DOCKER_NETWORKS_SECRET` from `.env`. Every client block must carry `virtual_server = golden`.
- Phase 2 (replication, failover, `promote`, `--role`) is out of scope.

## Review Focus

1. Re-run against a populated DB: restore must be skipped (data preserved) unless `--force-restore`.
2. Empty, truncated or non-gzip dump: abort before any DB change, non-zero exit, clear message.
3. Existing `.env` with `APP_KEY`/`NMS_SECRET_KEY`: never regenerated on re-run (it would invalidate sessions and stored OLT passwords).
4. Not root, wrong OS, or port 80/1812/1813 already taken: fail in preflight with the reason, before changing anything.
5. `ufw enable` over SSH: 22 rule must exist first, or the operator is locked out.
6. Installer run from a path other than the repo root (symlink, `bash deploy/install.sh` from another cwd): must resolve the repo root correctly or fail clearly.

## File Structure

- `docker-compose.local.yml`: standalone Golden stack (mariadb, freeradius, app, queue, scheduler, nms, web, docker-proxy).
- `docker/mariadb/initdb.local/01-create-schemas.sql`: first-boot schemas (`airlink_golden_legacy`, empty `airlink_mera` so the stock `sql` module can connect).
- `deploy/install.sh`: arg parsing, step order, `--dry-run`.
- `deploy/lib/common.sh`: `log`, `die`, `run`, `parse_args`, `preflight`.
- `deploy/lib/host.sh`: `install_packages`, `write_env`.
- `deploy/lib/stack.sh`: `place_vpn`, `place_radius_clients`, `stack_up`.
- `deploy/lib/restore.sh`: `validate_dump`, `fetch_dump_from_drive`, `restore_db`.
- `deploy/lib/firewall.sh`: `setup_firewall`.
- `deploy/lib/cron.sh`: `install_cron`.
- `deploy/lib/verify.sh`: `verify_stack`.
- `deploy/backup-golden-db.sh`: nightly dump.
- `deploy/secrets.example.env`, `deploy/README.md`.
- `deploy/tests/run.sh`: harness (`assert_eq`, `assert_contains`, `assert_fails`), one `test_*` function per behavior.

---

### Task 1: Standalone compose stack

**Files:**
- Create: `docker-compose.local.yml`, `docker/mariadb/initdb.local/01-create-schemas.sql`
- Test: `deploy/tests/run.sh` (created here with the harness and `test_compose_*`)

**Interfaces:**
- Produces: compose project `airlink3-golden-local`; services `golden-mariadb`, `freeradius`, `app`, `queue`, `scheduler`, `nms`, `web`, `docker-proxy`; profile `jobs` on `queue` and `scheduler`; env vars read from `.env`: `APP_KEY`, `DB_ROOT_PASSWORD`, `DB_PASSWORD`, `NMS_SECRET_KEY`, `NMS_VPN_CONFIG` (default empty), `GOLDEN_WEB_PORT` (default 80), reCAPTCHA and OpenVPN vars as in `docker-compose.golden.yml`.

- [ ] **Step 1: Write the harness and failing tests** in `deploy/tests/run.sh`: `test_compose_valid` (`docker compose -f docker-compose.local.yml config -q` exits 0 with a dummy env file), `test_compose_no_mera_refs` (grep for the four Mera names in Global Constraints returns nothing), `test_compose_jobs_profile` (`config --profiles` lists `jobs`; default `config --services` excludes `queue` and `scheduler`), `test_compose_subnet` (rendered config contains `172.30.0.0/16`).
- [ ] **Step 2: Run `bash deploy/tests/run.sh`**; expect FAIL (file missing).
- [ ] **Step 3: Create `docker-compose.local.yml`** from `docker-compose.golden.yml`. Changes: `name: airlink3-golden-local`; `golden_link` defined locally with `ipam.config.subnet 172.30.0.0/16`; `radius_shared` and `radius_logs` become plain local volumes; add `freeradius` service built from `docker/freeradius` (ports `1812-1813/udp`, volumes `radius_shared` and `radius_logs`, on `golden_link` where `golden-mariadb` also carries network alias `mariadb`, `depends_on` mariadb healthy); `queue`/`scheduler` get `profiles: ["jobs"]`; `web` depends on `nms` with `required: false` is not needed because NMS always runs; `nms` env `OPENVPN_CONFIG: ${NMS_VPN_CONFIG:-}`; web port `${GOLDEN_WEB_PORT:-80}:80`; point `RADIUS_HOST` at `freeradius`; remove `MONITOR_SHARED_CONTAINERS`.
- [ ] **Step 4: Create `docker/mariadb/initdb.local/01-create-schemas.sql`**: as `initdb.golden` plus `CREATE DATABASE IF NOT EXISTS airlink_mera` and `GRANT ALL ON airlink_mera.* TO 'airlink'@'%'` (stock `sql` module connects there at FreeRADIUS startup). Mount it in the `golden-mariadb` service.
- [ ] **Step 5: Run harness**; expect all PASS.
- [ ] **Step 6: Commit** `git add docker-compose.local.yml docker/mariadb/initdb.local deploy/tests/run.sh && git commit -m "feat: standalone Golden compose stack for local deploy"`

### Task 2: Installer skeleton, arguments, preflight

**Files:**
- Create: `deploy/install.sh`, `deploy/lib/common.sh`
- Test: `deploy/tests/run.sh`

**Interfaces:**
- Produces in `common.sh`:
  - `log() { ... }` (timestamped, stderr), `die() { ... }` (log + `exit 1`), `run() { ... }` (executes `"$@"`; in dry-run prints `+ <cmd>` to stdout and returns 0).
  - `parse_args "$@"` sets globals `DRY_RUN`, `ENABLE_JOBS`, `FORCE_RESTORE`, `DB_DUMP`, `DB_FROM_DRIVE`, `SECRETS_FILE`, `INSTALL_DIR` (repo root: parent of the directory containing `install.sh`, not a flag), `VPN_FILE`, `RADIUS_CLIENTS_FILE`, `RCLONE_CONF`; unknown flag → `die`.
  - `preflight()`: checks root, `/etc/os-release` is Ubuntu 22.04/24.04, free disk ≥ 10 GB on `INSTALL_DIR`; `INSTALL_DIR` must contain `docker-compose.local.yml`, ports 80/tcp and 1812/1813/udp not listening (`ss -lntu`); override file for tests via `OS_RELEASE_FILE` and `SS_CMD` env vars.
- `install.sh` sources the libs and calls steps in this order: `preflight install_packages write_env place_vpn place_radius_clients stack_up restore_db setup_firewall install_cron verify_stack`.

- [ ] **Step 1: Failing tests:** `test_args_defaults`, `test_args_unknown_flag_fails`, `test_install_dir_resolved_from_other_cwd` (run via symlink from `/`; `INSTALL_DIR` equals the repo root), `test_preflight_rejects_non_root`, `test_preflight_rejects_wrong_os` (fixture os-release `ID=debian`), `test_preflight_rejects_busy_port` (fake `SS_CMD` reporting `:80`), `test_run_dry_run_prints_and_skips` (assert marker file not created). Each failure case asserts the message names the reason (Review Focus 4).
- [ ] **Step 2: Run; expect FAIL.**
- [ ] **Step 3: Implement** per Interfaces; `install.sh` does `set -euo pipefail`, resolves its own dir, and supports `--help`.
- [ ] **Step 4: Run harness and `shellcheck deploy/install.sh deploy/lib/*.sh`**; expect PASS and no findings.
- [ ] **Step 5: Commit** `feat: installer skeleton with preflight and dry-run`.

### Task 3: Host provisioning: packages and `.env`

**Files:**
- Create: `deploy/lib/host.sh`, `deploy/secrets.example.env`
- Test: `deploy/tests/run.sh`

**Interfaces:**
- Consumes: `run`, `log`, `die`, globals from Task 2.
- Produces:
  - `install_packages()`: apt-get installs `ca-certificates curl git ufw fail2ban rclone python3 python3-pymysql cron openssl gzip`, adds Docker's official apt repo and installs `docker-ce docker-ce-cli containerd.io docker-compose-plugin`, enables docker and cron, sets timezone `Asia/Kathmandu`. Skips Docker repo setup if `docker compose version` already works.
  - `write_env()`: builds `$INSTALL_DIR/.env` (mode 600) from `SECRETS_FILE` (or prompts for missing values when stdin is a tty, else `die` listing what is missing). Generates `APP_KEY` (`base64:` + 32 random bytes) and `DB_ROOT_PASSWORD` only if absent from both the secrets file and an existing `.env`; always keeps an existing `APP_KEY` and `NMS_SECRET_KEY`; forces `DB_PASSWORD=airlink_pass`; sets `NMS_VPN_CONFIG=/vpn/olt.ovpn` only when `ENABLE_JOBS=1`.

- [ ] **Step 1: Failing tests:** `test_env_generates_app_key_once` (run `write_env` twice, `APP_KEY` identical, matches `^base64:`), `test_env_keeps_existing_nms_secret`, `test_env_mode_600`, `test_env_forces_db_password`, `test_env_vpn_only_with_jobs`, `test_env_missing_required_fails_noninteractive`, `test_dry_run_installs_nothing` (`install_packages` in dry-run prints `apt-get` and runs nothing).
- [ ] **Step 2: Run; expect FAIL.**
- [ ] **Step 3: Implement** per Interfaces. `secrets.example.env` lists every `.env` key from the live Golden `.env` with placeholder values and comments (no real values).
- [ ] **Step 4: Run harness + shellcheck**; expect PASS.
- [ ] **Step 5: Commit** `feat: host provisioning and env generation`.

### Task 4: State import and stack start

**Files:**
- Create: `deploy/lib/stack.sh`
- Test: `deploy/tests/run.sh`

**Interfaces:**
- Consumes: `run`, `die`, `INSTALL_DIR`, `VPN_FILE`, `RADIUS_CLIENTS_FILE`, `ENABLE_JOBS`.
- Produces:
  - `place_vpn()`: copies `VPN_FILE` to `$INSTALL_DIR/vpn/olt.ovpn` mode 600; if absent, logs a warning and continues (NMS just runs without the tunnel).
  - `place_radius_clients()` (after copying, rewrites the `golden_docker` client's `secret` to `RADIUS_DOCKER_NETWORKS_SECRET`, and `die`s if any `client` block lacks `virtual_server = golden`): the live NAS list lives in the RADIUS shared volume, not the DB. Copies `RADIUS_CLIENTS_FILE` into volume `airlink3-golden-local_radius_shared` as `clients-golden.conf` (via a throwaway `alpine` container, then chown `freerad:radiusweb`-compatible gid 5555, mode 660) before FreeRADIUS first starts; absent → warn that NAS clients must be re-added in the UI. Never overwrites an existing file in the volume unless `--force-restore`.
  - `stack_up()`: `docker compose -f docker-compose.local.yml --env-file .env up -d --build` for default services; adds `--profile jobs` when `ENABLE_JOBS=1`; then waits (timeout 300 s) for `golden-mariadb` healthy via `docker inspect`.

- [ ] **Step 1: Failing tests (dry-run based):** `test_stack_up_default_excludes_jobs` (output has no `--profile jobs`), `test_stack_up_with_jobs_adds_profile`, `test_vpn_missing_warns_not_fails`, `test_vpn_mode_600` (non-dry-run into temp dir), `test_clients_not_overwritten_without_force`.
- [ ] **Step 2: Run; expect FAIL.**
- [ ] **Step 3: Implement** per Interfaces.
- [ ] **Step 4: Run harness + shellcheck**; expect PASS.
- [ ] **Step 5: Commit** `feat: import VPN and RADIUS clients, start stack`.

### Task 5: Database restore

**Files:**
- Create: `deploy/lib/restore.sh`
- Test: `deploy/tests/run.sh`

**Interfaces:**
- Consumes: `run`, `die`, `DB_DUMP`, `DB_FROM_DRIVE`, `FORCE_RESTORE`, `RCLONE_CONF`; container `airlink-mariadb-golden`.
- Produces:
  - `validate_dump(file) -> exit 0|1`: file exists, `gzip -t` passes for `.gz`, size > 1024 bytes, and (decompressed head) contains `CREATE TABLE` or `INSERT INTO`.
  - `fetch_dump_from_drive() -> prints local path`: uses `rclone` remote `${RCLONE_REMOTE:-gdrive}` dir `${DRIVE_DIR:-airlink-backups/golden}`, downloads the newest `airlink_golden_*.sql.gz` to a temp dir.
  - `restore_db()`: no-op with a log line when neither `DB_DUMP` nor `DB_FROM_DRIVE`; validates first (`die` before touching the DB); skips when `airlink_golden` already has tables unless `FORCE_RESTORE=1`; otherwise pipes the dump into `mariadb -uroot -p"$MARIADB_ROOT_PASSWORD"` inside the container (password read from the container env, never on the command line), then runs `php artisan migrate --force` in `app` to bring the schema to the repo's version.

- [ ] **Step 1: Failing tests:** `test_validate_rejects_empty`, `test_validate_rejects_truncated_gz`, `test_validate_rejects_non_sql`, `test_validate_accepts_good_dump` (fixture from `printf 'CREATE TABLE t(a int);\n' ...` padded >1 KB), `test_restore_aborts_before_db_on_bad_dump` (fake `docker` records calls; none recorded), `test_restore_skipped_when_db_populated` (fake docker returns table count 5), `test_restore_runs_when_forced`, `test_restore_password_not_in_args`.
- [ ] **Step 2: Run; expect FAIL.**
- [ ] **Step 3: Implement** per Interfaces.
- [ ] **Step 4: Run harness + shellcheck**; expect PASS.
- [ ] **Step 5: Commit** `feat: safe DB restore from file or Drive`.

### Task 6: Firewall, cron, nightly backup

**Files:**
- Create: `deploy/lib/firewall.sh`, `deploy/lib/cron.sh`, `deploy/backup-golden-db.sh`
- Test: `deploy/tests/run.sh`

**Interfaces:**
- Produces:
  - `setup_firewall()`: in order: `ufw limit 22/tcp`, `ufw allow 80/tcp`, `443/tcp`, `1812/udp`, `1813/udp`, `ufw default deny incoming`, `ufw default allow outgoing`, then `ufw --force enable`; enables and starts `fail2ban` with an sshd jail. Never adds a 3306 rule.
  - `install_cron()`: writes `/etc/cron.d/airlink-golden` (root, 644) with `CRON_TZ=Asia/Kathmandu` and the three Global Constraints entries pointing at `$INSTALL_DIR/...`; installs `RCLONE_CONF` to `/root/.config/rclone/rclone.conf` (mode 600) when given.
  - `deploy/backup-golden-db.sh`: adapted from `/home/airlink_mera/scripts/backup/backup-tenant-db.sh` with the `golden` case only (container `airlink-mariadb-golden`, database `airlink_golden`, `/var/backups/airlink-golden`, 7-day retention, `gzip -t` and size check, rclone upload, local copy kept on rclone failure).

- [ ] **Step 1: Failing tests:** `test_firewall_order_ssh_before_enable` (dry-run lines: index of `limit 22/tcp` < index of `enable`), `test_firewall_no_3306`, `test_firewall_rules_exact`, `test_cron_entries_exact`, `test_cron_file_mode` (temp root), `test_backup_script_rejects_tiny_dump` (fake docker emits empty stream; script exits 1 and leaves no `.sql.gz`).
- [ ] **Step 2: Run; expect FAIL.**
- [ ] **Step 3: Implement** per Interfaces.
- [ ] **Step 4: Run harness + shellcheck**; expect PASS.
- [ ] **Step 5: Commit** `feat: firewall, cron schedule and nightly DB backup`.

### Task 7: Verification, docs, end-to-end dry run

**Files:**
- Create: `deploy/lib/verify.sh`, `deploy/README.md`
- Modify: `docs/superpowers/specs/2026-12-06-golden-local-deploy-design.md` (note: NMS always runs; only its OpenVPN tunnel is gated by `--enable-jobs`)
- Test: `deploy/tests/run.sh`

**Interfaces:**
- Produces: `verify_stack()` prints a PASS/FAIL line per check and exits non-zero if any fails: containers `airlink-mariadb-golden`, `freeradius`, `airlink-backend-golden`, `airlink-nms-golden`, `airlink-frontend-golden` running/healthy; `curl -fsS http://127.0.0.1:${GOLDEN_WEB_PORT}/` returns 200; `/api/nms/` responds through nginx (any non-502); UDP 1812 bound; `docker exec freeradius freeradius -Cx -lstdout` exits 0 (config check); effective settings present in the container (`reject_delay = 0`, `Expire-After` in dictionary, `sql_golden` module enabled, `golden` site enabled); `radtest` from the `app` container against `freeradius:1812` using the `golden_docker` secret returns a reply (Access-Reject for an unknown user counts as proof the server and DB path work); row counts for `users` and `radcheck`; reports `queue`/`scheduler` state as "off (expected)" or "running".
- README covers: prerequisites, what to prepare (the repo already cloned by you, secrets file, `.ovpn`, `clients-golden.conf` and DB dump copied from the VPS, rclone config), exact commands for a first run and a re-run, `--enable-jobs` cutover warning, how to repoint NAS devices, and a note that replication/standby is phase 2.

- [ ] **Step 1: Failing tests:** `test_verify_fails_when_container_down` (fake docker), `test_verify_reports_jobs_state`, `test_full_dry_run_order` (`install.sh --dry-run --secrets ... --db-dump fixture` prints step markers in the Task 2 order, exits 0, mutates nothing).
- [ ] **Step 2: Run; expect FAIL.**
- [ ] **Step 3: Implement** `verify.sh` and write the README.
- [ ] **Step 4: Run `bash deploy/tests/run.sh` and `shellcheck`**; expect all PASS.
- [ ] **Step 5: Commit** `feat: stack verification and deploy README`.

### Task 8: Export bundle from the live VPS (read-only)

**Files:**
- Create: `deploy/export-golden-state.sh`
- Test: `deploy/tests/run.sh`

**Interfaces:**
- Produces: `deploy/export-golden-state.sh [OUT_DIR]` (run on the current VPS; changes nothing there) writes `OUT_DIR/golden-state-<timestamp>/` containing `airlink_golden.sql.gz` (same dump flags as `backup-golden-db.sh`, validated), `clients-golden.conf` (copied from the RADIUS shared volume of `airlink-prod-freeradius`), `freeradius-etc.tar.gz` (the effective `/etc/freeradius` of that container, for diffing against Local), `MANIFEST.txt` (sha256 of each file); prints the `scp` command and the matching `install.sh` flags (`--db-dump`, `--radius-clients`). `.env` and `.ovpn` are deliberately excluded.

- [ ] **Step 1: Failing tests:** `test_export_creates_bundle_with_manifest` (fake `docker` emits dump bytes, clients file, tar), `test_export_excludes_secrets` (no `.env`/`.ovpn` in bundle), `test_export_rejects_tiny_dump`, `test_export_does_not_mutate` (fake docker asserts only `exec`/`cp`/`run --rm` read commands were issued).
- [ ] **Step 2: Run; expect FAIL.**
- [ ] **Step 3: Implement** per Interfaces.
- [ ] **Step 4: Run harness**; expect PASS.
- [ ] **Step 5: Commit** `feat: read-only export of Golden state from the live VPS`.

## Self-Review

- Spec coverage: deps and Docker (T3), `.env` and secrets (T3), RADIUS container, clients, VPN (T1, T4), DB restore (T5), firewall (T6), cron and backups (T6), verification and docs (T7), jobs-off default (T1, T4), idempotence (T3, T5).
- The one spec refinement (NMS stays up, only the tunnel is gated) is recorded in Task 7.
- RADIUS coverage: baked config (T1 build), clients and secret sync (T4), config check and radtest (T7), export of live RADIUS state for comparison (T8).
- Real-host validation is not possible on the live VPS (port and name clashes). The first full run happens on the Local server using `--dry-run` first, then for real.
