# Golden Local Server Deploy: Design

## Intent
Stand up a fully operational copy of the Golden system on a new on-prem Ubuntu server ("Local") with one command, using real data restored from a DB backup. Later (phase 2, out of scope here) Local becomes the active node and the current VPS its standby.

## Goals
- `deploy/install.sh` takes a clean Ubuntu 22.04/24.04 host to a working Golden: web UI, API, queue, scheduler, NMS, FreeRADIUS, MariaDB with restored data.
- Re-runnable safely (idempotent): re-running updates, never wipes the DB volume.
- Covers: apt dependencies, Docker, `.env`, FreeRADIUS, compose stack, DB restore, firewall (ufw + fail2ban), cron (nightly DB backup, CPE correlate, ONT optical sync), rclone/Drive backup, OpenVPN file for NMS, final verification.

## Non-goals
- Replication, failover, `promote` (phase 2). No `--role` flag yet.
- Mera/Annapurna tenants. Local runs Golden only.
- Changing anything on the current VPS; committing or pushing anything.

## Anti-goals
- Secrets in git (`.env`, `.ovpn`, rclone config, DB dump).
- Local depending on any Mera-owned container, network or volume.
- Local running its schedulers while the VPS is still the live system without the operator knowing: see Constraints.

## Constraints
- Current `docker-compose.golden.yml` depends on external networks/volumes owned by the Mera stack and the shared `airlink-prod-freeradius`. The Local stack must be self-contained.
- `DB_PASSWORD` must stay `airlink_pass` (hardcoded in the FreeRADIUS `sql_golden` module).
- NMS OpenVPN to the OLT subnet (172.16.16.0/24) allows one session per certificate. Running Local and the VPS NMS together can drop the VPS session.
- The scheduler/queue/NMS pollers write to the DB. Running them on a copy while the VPS is live duplicates billing work. The installer starts `queue`, `scheduler`, the NMS OpenVPN tunnel and the two OLT/CPE cron scripts only when `--enable-jobs` is passed. NMS itself always runs (the web proxy needs it) but without the tunnel. The default brings up web/API/DB/RADIUS/NMS-without-tunnel for validation.
- GitHub setup, clone and pull are done by the operator; the installer runs from inside the already-cloned repo and never touches git. Uncommitted changes in this repo only reach Local once pushed.

## Approaches considered
- **A. Bash installer + standalone compose file in repo (chosen).** Matches how Golden runs today, no extra tooling.
- B. Ansible: idempotent and scalable, but heavier than needed for two servers.
- C. Host-native (no Docker): diverges from the compose, entrypoints and System Monitor assumptions. Rejected.

## Design
Files added to the repo:
- `deploy/install.sh`: main installer, step functions, `--db-dump FILE|--db-from-drive`, `--enable-jobs`, `--dry-run`.
- `docker-compose.local.yml`: Golden services (mariadb, app, queue, scheduler, nms, web, docker-proxy) plus a new `freeradius` service built from `docker/freeradius`, with local named networks/volumes replacing the externals.
- `deploy/backup-golden-db.sh`: adapted from the Mera backup script, Golden only, local dir + rclone, 7-day retention.
- `deploy/secrets.example.env` and README with the manual steps.

Installer order: preflight (root, OS, disk, ports 80/1812/1813 free) → apt packages + Docker → `.env` from secrets file or prompts (generates APP_KEY if absent) → place `vpn/olt.ovpn` → `docker compose up` → wait for DB healthy → restore dump (only if DB empty or `--force-restore`) → ufw (22 limit, 80, 443, 1812/1813 udp, 3306 closed) + fail2ban → cron entries (23:00 backup, */5 correlate, hourly optical) → rclone check → verification (containers healthy, HTTP 200 on web, RADIUS test with `radtest` if a test user is given, DB row counts).

## Left to the builder
- Exact package list and Docker install method (official repo).
- FreeRADIUS seed handling for `clients-golden.conf` and the restart-trigger path.
- Log paths and cron timezone (Asia/Kathmandu).

## My calls (not yours yet)
- Ubuntu 22.04/24.04 only.
- Jobs off by default (`--enable-jobs` to start them).
- ufw is set to allow 80/443; TLS/certbot is not configured by the script.
