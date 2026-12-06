# Golden: on-prem install

`deploy/install.sh` takes a clean Ubuntu 22.04 / 24.04 server to a working, self-contained Golden system
(web, API, NMS, FreeRADIUS, MariaDB with your restored data) using `docker-compose.local.yml`.
It does not touch GitHub: clone the repo yourself first. Replication / active-standby is phase 2.

## 1. On the current (live) server: export the state (read-only)

```bash
sudo deploy/export-golden-state.sh /root/export
```

This writes a bundle with the DB dump, `clients-golden.conf` (the NAS/router list — it lives in a Docker
volume, not in the database), the effective FreeRADIUS config for comparison, and a checksum manifest.
Copy it to the Local server (the script prints the `scp` command).

## 2. Prepare on the Local server

1. Clone the repo and `cd` into it.
2. `cp deploy/secrets.example.env /root/golden-secrets.env` and fill it in. `APP_KEY`, `NMS_SECRET_KEY`
   and `RADIUS_DOCKER_NETWORKS_SECRET` must be the live server's values, or encrypted data won't decrypt
   and the app can't talk to FreeRADIUS.
3. Have your `olt.ovpn` and (for Drive backups) an `rclone.conf` ready.

## 3. Install

```bash
# preview, changes nothing
sudo deploy/install.sh --dry-run --secrets /root/golden-secrets.env \
  --db-dump /root/export/golden-state-*/airlink_golden.sql.gz \
  --radius-clients /root/export/golden-state-*/clients-golden.conf \
  --vpn-file /root/olt.ovpn --rclone-conf /root/rclone.conf

# for real: same command without --dry-run
```

Other inputs: `--db-from-drive` (newest backup from Google Drive instead of `--db-dump`),
`--force-restore` (overwrite an existing database / clients file), `--only STEP[,STEP]`.

Re-running is safe: an existing `.env` keeps its `APP_KEY` and `NMS_SECRET_KEY`, and a database that already
has tables is never overwritten without `--force-restore`.

## Jobs are off by default

While the old server is still live, the Local copy must not act on real routers, OLTs and billing.
Without `--enable-jobs` the installer does not start `queue` / `scheduler`, does not configure the NMS
OpenVPN tunnel (one session per certificate: it would drop the live server's), and leaves the CPE/optical
cron entries commented out. At cutover re-run with `--enable-jobs` (same other flags).

## What gets configured

| Area | What |
| --- | --- |
| Packages | Docker CE + compose plugin, git, ufw, fail2ban, rclone, python3 (pymysql, cryptography), cron; timezone Asia/Kathmandu |
| RADIUS | Own FreeRADIUS container built from `docker/freeradius` (policy, SQL modules, patched queries, `reject_delay = 0`, counters, dictionary); NAS list from `--radius-clients` with the `golden_docker` secret synced to `.env`; every client must carry `virtual_server = golden` |
| Database | MariaDB 11, restored before the app first boots; schema brought up to date by `artisan migrate` |
| Firewall | ufw: 22 (rate-limited), 80, 443, 1812/udp, 1813/udp; fail2ban sshd. 3306 never opened |
| Schedule | `/etc/cron.d/airlink-golden`: 23:00 DB backup (always); CPE correlate every 5 min and optical sync hourly (`--enable-jobs` only) |
| Backups | `deploy/backup-golden-db.sh`: `/var/backups/airlink-golden`, 7-day retention, Drive via rclone remote `gdrive` |

After the install, `verify_stack` prints PASS/FAIL per check (containers, web, NMS proxy, UDP 1812,
`freeradius -Cx`, effective RADIUS settings, a RADIUS probe, row counts, jobs state).

## After install: NAS devices

Point routers' RADIUS server at the Local server's IP (auth 1812, acct 1813) with the existing secrets.
For cutover or standby, list both servers on the router (primary + secondary).

## Tests

`bash deploy/tests/run.sh` (no root or Docker daemon needed; uses fakes).
