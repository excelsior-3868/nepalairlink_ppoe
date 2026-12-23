# Golden HA migration runbook: VPS to Local server (primary), VPS as secondary

Spec: `docs/superpowers/specs/2026-12-21-golden-ha-infrastructure-design.md`, sections 9 and 9a.
Staff view: **Settings → High Availability** in the Golden app; deploys: **Deployment Guide**.

Conventions. `LOCAL` = 172.16.17.17 (`ssh golden-local`), `VPS` = 169.58.174.21. Scripts run from the
installed copy `/opt/golden-ha/deploy/ha` as root. Settings and secrets live in `/etc/golden-ha/ha.env`
(mode 600), never in git; this runbook only names the keys. State directory (`HA_DIR`): Local
`/data/golden_billing/ha`, VPS `/var/lib/golden-ha`. Cron entries: `/etc/cron.d/golden-ha`.

Library helpers (`ha_radmin`, `ha_role_set`) are shell functions. Use them like this on either server:

```bash
. /opt/golden-ha/deploy/ha/lib/ha.sh
ha_load_env                      # reads /etc/golden-ha/ha.env, exports HA_DIR, RADIUS_CONTAINER, ...
ha_role_set primary              # writes $HA_DIR/role (primary|secondary|fenced|resyncing|standby)
ha_role_get                      # prints it
ha_radmin "show module status golden_buffered"
```

Never restart an OLT, in any phase or drill. OLT checks are read-only.

---

## HARD GATE (read before anything)

```
+--------------------------------------------------------------------------------------------+
| Branch feat/golden-ha must NOT be merged into /home/airlink_golden (the live VPS checkout,   |
| compose project airlink3-golden), and must NOT be deployed to Local, until on THAT server:   |
|   1. install-ha.sh is installed (default mode: files only, nothing enabled),                 |
|   2. /etc/golden-ha/ha.env is filled (secrets, container names),                             |
|   3. apply-golden-ha-sql.sh has run (golden_ha schema),                                      |
|   4. the role marker is set.                                                                 |
| The new MariaDB config boots read_only=ON; only the role guard turns writes on.              |
| Order per server:  install-ha.sh --site X  ->  fill ha.env  ->  apply-golden-ha-sql.sh       |
|                    ->  set role marker  ->  only then deploy the new compose/images.         |
+--------------------------------------------------------------------------------------------+
```

Check on each server before any deploy (read-only; `DB_CONTAINER` comes from ha.env):

```bash
. /opt/golden-ha/deploy/ha/lib/ha.sh; ha_load_env
test -x /opt/golden-ha/deploy/ha/role-guard.sh && echo installed
cat "$HA_DIR/role"
ha_sql "SHOW DATABASES LIKE 'golden_ha'"
```

All three must succeed, else stop. After **every** VPS deploy, and after every restart of
`airlink-prod-freeradius`, also check the VPS is still writable and serving:

```bash
ha_sql "SELECT @@read_only"                                    # 0 on the VPS while it is primary
docker ps --format '{{.Names}}' | grep -c golden               # Golden containers up
ha_radmin "show module status golden_buffered"                 # direct mode while primary (status: fail)
```

If `@@read_only` is 1 or the mode is buffered while the VPS is primary, run `/opt/golden-ha/deploy/ha/role-guard.sh` once and re-check.

---

## Phase 1: prepare (the week before, no customer impact)

### 1.1 MikroTik prerequisites (done by the network admin; this project changes nothing on the router until the user approves)

Ask the network admin for:

- RouterOS group `golden-ha` and user (name in `MT_USER`, password in `MT_PASS`).
- `www-ssl` service enabled and limited to the two server IPs: `address=172.16.17.17,169.58.174.21`.
  Record the certificate public-key pin as `MT_PINNED_KEY` (`sha256//base64`).
- Netwatch entry `golden-local` probing `172.16.17.17:80` (type tcp-conn). This is the referee for takeover.
- A RADIUS client address for the router's LAN side (`172.16.17.1` or whatever `src-address` it uses) so Local
  can see RADIUS from it; the matching client entry goes into Local RADIUS at T+20.

Check (read-only, from each server, once the values are in ha.env):

```bash
. /opt/golden-ha/deploy/ha/lib/ha.sh; ha_load_env
curl -sk --pinnedpubkey "$MT_PINNED_KEY" -u "$MT_USER:$MT_PASS" "$MT_URL/rest/system/identity"
curl -sk --pinnedpubkey "$MT_PINNED_KEY" -u "$MT_USER:$MT_PASS" "$MT_URL/rest/tool/netwatch" | grep -c golden-local
```

Identity must print and the netwatch count must be 1.

Verify the router export works (read-only, needs the network admin's approval because it reads the full config):
`promote-vps.sh` backs the router up with `/rest/export` (plain text). Test it once before relying on it:

```bash
curl -sk --pinnedpubkey "$MT_PINNED_KEY" -u "$MT_USER:$MT_PASS" -X POST \
  -H 'content-type: application/json' -d '{"show-sensitive":"no"}' "$MT_URL/rest/export" | head -20
```

Check: plain RouterOS text (`# ... by RouterOS`), not JSON or an error. Keep a full export before T-30.

### 1.2 OLT VPN login for Local

Local reaches only Golden-HUB-Fedi (172.16.16.11) directly; the other OLTs (172.16.16.3/.4/.5/.7/.8/.9, telnet 23)
need the OLT VPN, `olt.ovpn` to the Golden MikroTik `182.93.80.178:1194/tcp` (reachable from Local). Staged on
2026-12-22 with the **same login as the VPS NMS**:

- `/data/golden_billing/vpn/olt.ovpn` (mode 600, same checksum as the VPS copy) and `OPENVPN_USER`, `OPENVPN_PASS`,
  `OPENVPN_KEY_PASS` in Local `.env`. Never in git.
- `NMS_VPN_CONFIG` stays empty until T+50: one login, so the two servers must never be connected at once. The VPS
  side is down from T+0 (Freeze stops its NMS and comments `ovpn-health`).
- The OLT telnet logins are in the database (`olts.login_pass_enc`); `NMS_SECRET_KEY` is the same on both servers.

### 1.3 Outbound SSH from Local to the VPS

```bash
ssh golden-local 'nc -zv -w 5 169.58.174.21 22'
```

Check: `succeeded`. If not, the network admin opens outbound 22 from 172.16.17.17.

### 1.4 Docker data-root and log driver on Local (stack stopped)

Maintenance window on Local only (it holds no live data yet).

```bash
ssh golden-local
cd /data/golden_billing && docker compose down
systemctl stop docker docker.socket
mkdir -p /data/docker
rsync -aHAX /var/lib/docker/ /data/docker/
cat > /etc/docker/daemon.json <<'JSON'
{
  "data-root": "/data/docker",
  "log-driver": "local",
  "log-opts": { "max-size": "50m", "max-file": "5" }
}
JSON
systemctl start docker
docker info --format '{{.DockerRootDir}} {{.LoggingDriver}}'
docker images | head
```

Check: prints `/data/docker local`, and the images are still listed. Keep `/var/lib/docker` until Phase 5, then remove it.

### 1.5 Install the HA tooling on both servers (files only; nothing enabled)

Default `install-ha.sh` copies the tree to `/opt/golden-ha`, units, `ha.env`, logrotate and the HA dir. It does **not**
enable or start any unit, does **not** write `/etc/cron.d/golden-ha` and does **not** touch the root crontab
(the old `ovpn-health.sh` line stays). Only `--enable` does those, at cut-over. Preview first (changes nothing):

```bash
bash deploy/ha/install-ha.sh --site local --dry-run                                         # Local
bash deploy/ha/install-ha.sh --site vps --egress-ip <ip> --pubkey-file <file> --dry-run     # VPS
```

Real install, from a checkout of branch feat/golden-ha (optional on Local: `--key-file FILE --known-hosts-file FILE`):

```bash
sudo bash deploy/ha/install-ha.sh --site local                                              # Local
sudo bash deploy/ha/install-ha.sh --site vps --egress-ip <Local-egress-ip> --pubkey-file <golden-link.pub>   # VPS
```

Then fill `/etc/golden-ha/ha.env` (mode 600, never committed). `COMPOSE_DIR` is rendered as the checkout you ran from,
so correct it now:

| Key | Local | VPS |
|---|---|---|
| `HA_SITE` / `HA_DIR` | `local` / `/data/golden_billing/ha` | `vps` / `/var/lib/golden-ha` (set by the installer) |
| `COMPOSE_DIR` | `/data/golden_billing` | `/home/airlink_golden` |
| `COMPOSE_FILE` | not needed (`docker-compose.yml` + override) | `docker-compose.golden.yml` (rendered by the installer; **required**: every HA script refuses to load ha.env without it on the VPS) |
| `DB_CONTAINER` | `airlink-mariadb-golden` | `airlink-mariadb-golden` |
| `RADIUS_CONTAINER` | `airlink-golden-freeradius` | `airlink-prod-freeradius` |
| `HA_GUARD_JOBS` | `0` (the cut-over `--enable` writes `1`) | `0` (the cut-over `--enable` writes `1`) |
| `HA_AGENT_ACTIONS` | `freeze,unfreeze` (written by the installer; the cut-over `--enable` writes `all`) | `freeze,unfreeze` (same) |
| compose `.env` (not ha.env): `GOLDEN_DB_CNF`, written by the installer | `golden-primary.cnf` (`server_id=10`) | `golden-replica.cnf` (`server_id=20`) |

`ha_compose` (role guard, switches, deploys) drives only compose project `airlink3-golden` (VPS) or `airlink3-golden-local`
(Local) and refuses anything else, so a wrong `COMPOSE_DIR`/`COMPOSE_FILE` fails loudly instead of touching the VPS's
other stack. `ha_load_env` also refuses any secret still holding its `@...@` placeholder. `GOLDEN_DB_CNF` gives each
machine its own `server_id` (both files boot `read_only=ON`); two servers with the same id cannot replicate, and
`repl-seed.sh` refuses before wiping anything if they match.

The installer renders the secrets **empty** (the file loads as is; no `@...@` placeholder). Fill `HA_ADMIN_PASSWORD`,
`REPL_GOLDEN_PASSWORD`, `RESYNC_GOLDEN_PASSWORD` before 1.6 (`apply-golden-ha-sql.sh` refuses empty ones) and, VPS optional,
`HA_ALERT_WEBHOOK`. `MT_URL`, `MT_USER`, `MT_PASS`, `MT_PINNED_KEY` may stay empty until the router user from 1.1 exists
(no router change is allowed before that): while `HA_AGENT_ACTIONS` is restricted the MikroTik then counts as "not configured"
(no call is made, the HA page shows "MikroTik: not configured", promote / fail-back / planned takeover refuse). Fill them before
T+80: `install-ha.sh --enable` refuses while any is empty, and with `HA_AGENT_ACTIONS=all` every script requires them. The installer writes `HA_DIR` into `COMPOSE_DIR/.env`
(the compose `.env`); because it read `COMPOSE_DIR` from the checkout path on this first run, **re-run the same install command
once more after editing ha.env** (it keeps your secrets and now writes `HA_DIR` into the right `.env`):

```bash
sudo bash /opt/golden-ha/deploy/ha/install-ha.sh --site local      # or: --site vps --egress-ip ... --pubkey-file ...
grep -E '^(HA_DIR|GOLDEN_DB_CNF)=' /data/golden_billing/.env       # Local: golden-primary.cnf;  VPS: /home/airlink_golden/.env, golden-replica.cnf
chmod 600 /etc/golden-ha/ha.env && stat -c '%a %U' /etc/golden-ha/ha.env     # 600 root
bash -c '. /opt/golden-ha/deploy/ha/lib/ha.sh; ha_load_env && echo env ok'
```

Check:

```bash
ls /opt/golden-ha/deploy/ha/role-guard.sh /etc/golden-ha/ha.env
test ! -e /etc/cron.d/golden-ha && echo "no cron.d yet (expected)"
systemctl is-enabled golden-role-guard.timer golden-ha-state.timer golden-ha-agent.path   # disabled (each)
crontab -l | grep ovpn-health                      # the old line is still live, uncommented
grep '^HA_AGENT_ACTIONS=' /etc/golden-ha/ha.env    # freeze,unfreeze (restricted agent until T+80)
```

Local also needs the tunnel and the replica config (the installer does not enable them):

```bash
# Local only: put golden-link.key (mode 600, owner golden) and known_hosts in /etc/golden-ha, then
systemctl enable --now golden-link && systemctl is-active golden-link
ls /data/golden_billing/docker/mariadb/conf.d/ || echo "MISSING: copy docker/mariadb/conf.d/*.cnf from the repo to Local before the new compose"
```

### 1.6 Database SQL on both servers, then the role marker (hard-gate steps 3 and 4)

Needs `REPL_GOLDEN_PASSWORD`, `HA_ADMIN_PASSWORD`, `RESYNC_GOLDEN_PASSWORD` (from ha.env). Idempotent; adds
`node_state.desired_at`. Run on BOTH servers before any Task 13+ code runs.

```bash
set -a; . /etc/golden-ha/ha.env; set +a
/opt/golden-ha/deploy/ha/apply-golden-ha-sql.sh --print | head -5      # preview, no change
/opt/golden-ha/deploy/ha/apply-golden-ha-sql.sh
. /opt/golden-ha/deploy/ha/lib/ha.sh; ha_load_env
ha_sql "SHOW COLUMNS FROM golden_ha.node_state LIKE 'desired_at'"      # one row
```

Role marker: Local `ha_role_set fenced` (its guard stays off until T+80; an unset marker keeps Local read-only anyway);
VPS `ha_role_set primary`. Check `cat "$HA_DIR/role"`.

**VPS only, right after the marker, before 1.10 and 1.12** (marker is `primary`, the guard's designed state):

```bash
grep '^HA_GUARD_JOBS=' /etc/golden-ha/ha.env          # 0: the guard never starts golden-jobs (the host cron still runs those jobs)
/opt/golden-ha/deploy/ha/role-guard.sh --dry-run      # read it: read_only OFF, radmin direct, up -d --no-deps --no-build app web queue scheduler nms
systemctl enable --now golden-role-guard.timer
ha_sql "SELECT @@read_only"          # 0
docker ps --format '{{.Names}}' | grep -c golden
ha_radmin "show module status golden_buffered"       # direct mode (before 1.10 the module does not exist yet: the guard logs the radmin error, harmless)
# HA page and Freeze VPS (restricted agent: freeze/unfreeze only, no peer requests, nothing that changes the router)
grep '^HA_AGENT_ACTIONS=' /etc/golden-ha/ha.env       # freeze,unfreeze; stop if it says all
systemctl enable --now golden-ha-state.timer golden-ha-agent.path
sleep 35; python3 -c 'import json;print(json.load(open("/var/lib/golden-ha/ha-state.json"))["actions_allowed"])'   # ['freeze', 'unfreeze']
grep 'peer requests not run: agent restricted' /var/lib/golden-ha/ha-history.log | head -1               # logged once
```

The VPS guard is on from here, so a reboot of the VPS (or the 1.12 database recreate) never leaves Golden read-only, and
the 1.10 rebuild of the shared FreeRADIUS is put back into direct mode within a minute (not while the VPS is frozen: then the
guard leaves the RADIUS mode as the runbook set it). It never builds (`--no-build`) and, until `HA_GUARD_JOBS=1` (written only
by the T+80 `--enable`), never starts `golden-jobs`. It stays on through the freeze too (it honours the frozen flag).

The VPS state timer and agent path are also on from here, but the agent is **restricted** (`HA_AGENT_ACTIONS=freeze,unfreeze`):
the HA page shows the state and can Freeze / Unfreeze the VPS; Switch to Local and Take over answer "Available after cut-over",
and `ha-agent.sh --peer-requests` does nothing. Nothing reachable from the page changes the router. On **Local** the agent path
and the state timer stay off until T+80. `golden-ha-watch.timer` and `golden-repl-monitor.timer` stay off on both servers
until T+80.

### 1.7 nginx standby snippet (VPS, by hand)

The installer writes `/etc/nginx/golden-standby.conf` but never edits nginx.conf. In the server block of
`golden.nepalairlink.com` add the line `include /etc/nginx/golden-standby.conf;`, then:

```bash
nginx -t && systemctl reload nginx
```

Check: `nginx -t` says `syntax is ok` first; only then reload. The domain still shows the app (the
standby page appears only when the Golden web container is stopped, T+55).

### 1.8 App container can write the HA request drop directory

The web UI writes `HA_DIR/requests/` as `www-data`; the group ids must match (33). The app container is
`airlink-backend-golden` on both servers.

```bash
docker exec airlink-backend-golden id -g www-data      # 33
getent group www-data                                   # www-data:x:33:
ls -ld /data/golden_billing/ha/requests                 # Local: drwxrws--- root www-data
ls -ld /var/lib/golden-ha/requests                      # VPS:   drwxrws--- root www-data
```

Check: both gids are 33 (if the app's differs, the page cannot request a switch).

### 1.9 ovpn-health: the cut-over install takes over the cron entry

Nothing changes until `install-ha.sh --enable` at T+80: it comments out the root-crontab line
`*/2 * * * * /usr/bin/flock -n /var/lock/ovpn_health.lock /usr/bin/timeout 90 /usr/local/sbin/ovpn-health.sh >> /var/log/ovpn_health.log 2>&1`
and runs `deploy/ha/ovpn-health.sh` from `/etc/cron.d/golden-ha` instead. Before cut-over, confirm the new copy
does what the deployed one does:

```bash
diff /usr/local/sbin/ovpn-health.sh /opt/golden-ha/deploy/ha/ovpn-health.sh
```

Check: every difference is understood (role-marker follow, NMS container name). After T+80 (see the table):

```bash
crontab -l | grep -c '^# replaced by /etc/cron.d/golden-ha'    # 1 on Local (on the VPS the line was commented at T+0 by Freeze VPS: "#FREEZE ")
crontab -l | grep -v '^#' | grep -c ovpn-health                  # 0
grep -c ovpn-health /etc/cron.d/golden-ha                        # 1
grep -c radacct-retention /etc/cron.d/golden-ha                  # 1 on Local, 0 on the VPS (its radacct volume is shared)
```

### 1.10 Shared FreeRADIUS rollout (Task 8, Mera repo): optional, not part of the cut-over

The cut-over no longer buffers accounting on the VPS: the gap is carried over with `acct-catchup.sh` (T+5, T+56).
This rollout is only needed for buffered mode in a later automatic takeover; skip it for the migration.

Task 8 lives in the Mera repository, branch `feat/golden-ha-radius`, in the `/home/airlink_mera` worktree. It rebuilds
the **shared** `airlink-prod-freeradius`, which serves Mera, Annapurna and Golden: expect a ~10-30 s RADIUS gap
for all three.

- Only **after the VPS role guard is enabled** (1.6): `systemctl is-enabled golden-role-guard.timer` = enabled on the VPS.
  It sets `golden_buffered` to direct mode (`fail`) every minute while the VPS is primary (and not frozen), whatever state
  the rebuilt module starts in.
- Only in the 01:00-04:00 NPT window.
- **Never touch the uncommitted `max=32` edit in `/home/airlink_mera`.**
- HA never stops this container; it only switches modes with `radmin`.
- Before: test logins for all three tenants. After: the same, plus the Golden mode switch:

```bash
. /opt/golden-ha/deploy/ha/lib/ha.sh; ha_load_env
ha_radmin "show module status golden_buffered"
ha_radmin "set module status golden_buffered fail"      # VPS in direct mode while it is still primary
```

Check: test login OK for Mera, Annapurna, Golden; `radclient`/portal login unchanged; `radacct` rows still arrive.

### 1.11 radacct must have a unique key (acct-catchup matches on it)

`acct-catchup.sh` matches sessions on `acctuniqueid`; duplicates must be rejected, not doubled.

```bash
. /opt/golden-ha/deploy/ha/lib/ha.sh; ha_load_env
ha_sql "SHOW INDEX FROM airlink_golden.radacct WHERE Column_name='acctuniqueid' AND Non_unique=0"
```

(`ha_sql` reads the root password inside the DB container from `MARIADB_ROOT_PASSWORD`, i.e. `DB_ROOT_PASSWORD` in the compose `.env`; it is never printed.)

Check: one row (`UNIQUE` on `acctuniqueid`, today named `radacct_acctuniqueid_unique`). No row: stop, add the unique index first (it fails if duplicates exist; clean those first).

### 1.12 Deploy the same version to both servers

Migrations run when the app starts (`RUN_MIGRATIONS=1`); the same tag on both servers means Local finds nothing to do
at T+35. The backend migration `2026_12_22_000001` (permission `manage_high_availability`) runs with this deploy on the
VPS. **Only after** the hard gate holds on that server and the VPS role guard is enabled (1.6).

The new compose files recreate `allinone-mariadb` with the HA config, which boots **`read_only=ON`**: an app started before
the role guard opened the database would fail its migrations and stop (it is not restarted). So every deploy from here on
starts the database alone, lets the guard apply the role, and only then starts the rest. `deploy/ha/deploy-up.sh` (installed
in `/opt/golden-ha`) does exactly that; on a node whose marker is not `primary` it starts only the database.

Pre-checks on the VPS (read-only; stop if any fails):

```bash
grep '^GOLDEN_DB_CNF=' /home/airlink_golden/.env           # golden-replica.cnf (written by install-ha.sh --site vps)
grep '^COMPOSE_FILE=' /etc/golden-ha/ha.env                 # docker-compose.golden.yml
docker network inspect airlink_golden_link -f '{{range .IPAM.Config}}{{.Subnet}} {{end}}'   # a subnet containing 172.30.0.2 (172.30.0.0/16)
docker network inspect airlink_golden_link -f '{{range .Containers}}{{.Name}} {{.IPv4Address}}{{"\n"}}{{end}}'
#   172.30.0.2 must be free or already airlink-mariadb-golden's: the new compose pins allinone-mariadb there
#   (the golden-link tunnel forwards to 172.30.0.2:3306). If airlink-prod-freeradius holds .2, stop and plan a window.
```

VPS deploy (from `/home/airlink_golden`, as root):

```bash
systemctl stop golden-role-guard.timer                        # pause during the deploy (stays enabled across reboots)
git pull                                                      # (the merge, once the hard gate holds)
docker compose -f docker-compose.golden.yml build
/opt/golden-ha/deploy/ha/deploy-up.sh --expect-dir /home/airlink_golden
#   = up -d --no-deps --no-build allinone-mariadb; wait healthy; role-guard.sh (marker primary: read_only=OFF,
#     radmin direct, guarded services up); then up -d --no-build --remove-orphans for the rest
systemctl start golden-role-guard.timer
```

By hand, if `deploy-up.sh` is not available: `docker compose -f docker-compose.golden.yml up -d --no-deps allinone-mariadb`,
wait until `docker inspect -f '{{.State.Health.Status}}' airlink-mariadb-golden` says `healthy`,
`/opt/golden-ha/deploy/ha/role-guard.sh` once, then `docker compose -f docker-compose.golden.yml up -d`. Every later VPS
deploy uses the same sequence.

Local: images come from the VPS registry (`127.0.0.1:5000`, pushed by `deploy/build-push.sh --version vX.Y.Z`),
which Local reaches as `127.0.0.1:5001` through `golden-link`. Compose files go over with `deploy/sync-local-compose.sh`
(settings in VPS `deploy/local.env`: `LOCAL_HOST=127.0.0.1`, `LOCAL_PORT=2223` once the tunnel is up; `LOCAL_DIR` =
Local `COMPOSE_DIR`, `/data/golden_billing`). On Local set `REGISTRY=127.0.0.1:5001` and `IMAGE_VERSION=vX.Y.Z` in
`.env`, then `sudo /opt/golden-ha/deploy/ha/deploy-up.sh --expect-dir /data/golden_billing` (it pulls the missing
images): the Local marker is `fenced`, so only its database starts (read-only) and the app stays down until T+35
(exit 4, "not primary").

```bash
grep '^IMAGE_VERSION=' /data/golden_billing/.env      # Local
git -C /home/airlink_golden describe --tags           # VPS: same version
# read-only, on the VPS after the deploy: the HA migration ran
docker exec airlink-backend-golden php artisan migrate:status | grep 2026_12_22_000001      # shows "Ran"
```

On the VPS run the deploy checks from the hard-gate section straight after it (`@@read_only` = 0, Golden containers up,
`golden_buffered` mode direct). The same `migrate:status` check on Local belongs after T+50 (Local is fenced and
read-only until then).

### 1.13 Other Phase 1 items

- VPS RAM ~16 GB and disk (spec section 10); tunnel `golden-link` up 24 h:
  `systemctl status golden-link` (Local) and `ss -ltn | grep -E '3307|2223'` (VPS).
- CPE correlate runs from **cron only**; the systemd `cpe-correlate.timer` stays disabled (Local too):
  `systemctl is-enabled cpe-correlate.timer` must say `disabled` or not found.
- Announce the freeze to staff.

---

### 1.14 Local database on UTC, like the VPS

FreeRADIUS writes `radacct` times with `FROM_UNIXTIME()`, in the database's time zone. The VPS database runs on UTC
and the restored history is UTC; Local's ran on Asia/Kathmandu (2026-12-22), which would put every session after the
cut-over 5:45 h off. `docker-compose.local.yml` now sets `TZ: UTC` on `allinone-mariadb` only. On Local (no traffic yet):

```bash
cd /data/golden_billing    # after copying the updated docker-compose.local.yml in as docker-compose.yml
docker compose up -d --no-deps allinone-mariadb
docker exec airlink-mariadb-golden sh -c 'mariadb -uroot -p"$MARIADB_ROOT_PASSWORD" -N -e "SELECT @@system_time_zone, NOW(), UTC_TIMESTAMP()"'
```

Check: `UTC` and the two times equal; the same `SELECT NOW()` on the VPS database agrees within seconds.

### 1.15 Pre-migration mode: run new versions on Local before the cut-over

Until the cut-over Local is not run by the role guard (its marker is unset, its timers off), so the HA database config
(read-only until the guard opens it) and `deploy-up.sh` would leave Local unusable. Pre-migration mode keeps the
pre-HA behaviour:

- Local `.env`: `GOLDEN_DB_CNF=golden-local-precutover.cnf` (golden-primary.cnf, but `read_only=OFF`). A default
  re-install keeps it; `install-ha.sh --site local --enable` switches it to `golden-primary.cnf`.
- Start Local with a plain `docker compose up -d` (no jobs profile: queue and scheduler stay off; `NMS_VPN_CONFIG`
  stays empty), not with `deploy-up.sh`.

```bash
./build-push.sh                                 # VPS, from /home/airlink_golden: asks Patch/Minor/Major, tags, builds, pushes
deploy/sync-local-compose.sh                    # VPS: only when the compose files or DB config changed
# Local, in /data/golden_billing: IMAGE_VERSION=vX.Y.Z in .env, then
docker compose up -d                            # pulls the new version through golden-link (127.0.0.1:5001)
```

Check: on Local `docker compose images` shows `vX.Y.Z`, `SELECT @@read_only` = 0, the app answers and Settings →
Branding shows `vX.Y.Z`, `docker ps` shows no queue or scheduler. Note the compose file sets `restart: "no"` on app, nms
and web (the guard owns them after the cut-over): after a Local reboot in this mode start them with `docker compose up -d`.

Leaving the mode is part of T+20 (below). From then on Local starts through `deploy-up.sh` as root; for the user
`golden` add this one sudoers rule on Local before T+20 (that script only):

```bash
echo 'golden ALL=(root) NOPASSWD: /opt/golden-ha/deploy/ha/deploy-up.sh' | sudo tee /etc/sudoers.d/golden-ha-deploy
sudo chmod 440 /etc/sudoers.d/golden-ha-deploy && sudo visudo -c
```

After the migration: change `IMAGE_VERSION`, then `sudo /opt/golden-ha/deploy/ha/deploy-up.sh --jobs --expect-dir
/data/golden_billing` (queue and scheduler restart on the new image). Roll back by setting the previous version.

## Phase 2: rehearsal (1-2 nights before)

Against the Local server only; the VPS database is untouched.

1. Time the dry run of T+10 ... T+35: `export-golden-state.sh` on the VPS (read-only), copy, restore on Local, start
   without jobs, compare counts, log in via the tunnel URL. Write down the time of every step.

```bash
# VPS (read-only: docker exec / docker cp only)
/home/airlink_golden/deploy/export-golden-state.sh /tmp/golden-export
# copy: rsync -a /tmp/golden-export/golden-state-<ts>/ golden-local:/data/restore-test/ (via the tunnel), then:
sha256sum -c MANIFEST.txt
```

   Restore on Local (`.restore-in-progress` marker), then `docker compose up -d` (no `--profile jobs`). Run the real
   T+20 command here, so the rehearsal proves it on this server's layout (`docker-compose.yml` + override as
   sync-local-compose.sh leaves them; install.sh accepts those when `docker-compose.local.yml` is absent):

```bash
ls /data/golden_billing/deploy/install.sh /data/golden_billing/docker-compose.yml   # the repo's deploy/ dir and the compose file
cd /data/golden_billing && sudo deploy/install.sh --only restore_db --force-restore --db-dump /data/restore-test/airlink_golden.sql.gz
test ! -e /data/golden_billing/.restore-in-progress && echo "restore clean"
```

   (to rehearse the NAS list too: `--only place_radius_clients,restore_db --radius-clients /data/restore-test/clients-allinone.conf`). Check row counts of `pppoe_customers`, `radcheck`, `radreply`, `radacct`, `payments`,
   `nas_devices`, `devices`, `olt_resellers` and `MAX(radacctid)` are equal on both sides.
2. Wipe the copy on Local afterwards (drop `airlink_golden`, delete the test export). Check the Local DB is empty again.
3. OLT access lists, **read-only**: from the Local NMS tunnel (not started yet in rehearsal) or from the Mera/VPS
   NMS, read each OLT's Telnet/SNMP access list (read-only, never restart; use the OLT vendor's `show` command for the ACL,
   `<olt-cli> show access-list` is a placeholder, take the exact command from the OLT manual) and confirm the Local login's tunnel address is allowed
   (OLTs `172.16.16.3, .4, .5, .7, .8, .11`; `.9` Diktel is out of scope). **Never restart or test-restart an OLT.**
4. Large orphans: any orphan `.sql` bigger than 12 MB exceeds `max_allowed_packet` for the `golden_ha.orphans`
   insert. Find them on Local and copy by hand to the VPS:

```bash
find /data/backups/golden -name 'orphaned-*' -size +12M
scp /data/backups/golden/orphaned-<YYYYmmdd-HHMM>.sql <vps-admin>@169.58.174.21:/root/orphans/   # review by hand
```

   Know this before drill (c). Such a file makes `resync-local.sh` fail at its orphan step, and the guard relaunches it
   every minute (an automatic backoff is deferred). Once every large orphan is copied and reviewed, skip that step on Local:

```bash
. /opt/golden-ha/deploy/ha/lib/ha.sh; ha_load_env
ha_role_set resyncing      # the orphans are saved: the guard's next relaunch only re-seeds (resync-local.sh, step 2)
```

---

## Phase 3: cutover night (T = freeze start)

Every row has its command and its check. All times in the 01:00-04:00 NPT window. Run `. /opt/golden-ha/deploy/ha/lib/ha.sh; ha_load_env`
in your shell on each server first.

| Time | Step | Command | Check |
|---|---|---|---|
| T-30 | Pre-flight | `systemctl is-active golden-link openvpn-client@goldenhub` (Local); fresh off-site backup: `/home/airlink_golden/deploy/backup-golden-db.sh`; router export: `curl -sk --pinnedpubkey "$MT_PINNED_KEY" -u "$MT_USER:$MT_PASS" -X POST "$MT_URL/rest/export" > /root/mt-pre-cutover.rsc`; `docker compose ps` on Local | all green else postpone |
| T+0 | Freeze | On the VPS: press **Freeze VPS** on Settings → High Availability (confirm `FREEZE VPS` + 2FA; the restricted agent from 1.6 carries it out). It sets the frozen flag (staff UI read-only, nginx blocks the staff API), stops queue/scheduler/nms/golden-jobs and comments the ovpn-health, correlate_cpe_serials and sync_ont_optical cron lines (`#FREEZE `). The role guard timer stays enabled: the guard honours the flag (database open, app and web up, the four services never started, RADIUS mode left alone), so a VPS reboot during the freeze brings the read-only UI back. CLI fallback: `/opt/golden-ha/deploy/ha/freeze-vps.sh --freeze` (it refreshes the HA state at once, so the page and the frozen screen follow). It does not touch RADIUS (that is T+5, a separate manual step). | HA page shows Frozen; no Golden jobs: `docker ps` shows no queue/scheduler/nms; `docker exec airlink-nms-golden ip link show tun0` fails or the container is stopped; `systemctl is-enabled golden-role-guard.timer` = enabled; `crontab -l \| grep -c '^#FREEZE '` = 3 on the VPS today (correlate_cpe_serials, sync_ont_optical, ovpn-health) |
| T+5 | Note the catch-up start (no RADIUS change) | VPS, just before T+10: `ha_sql "SELECT NOW()"` and write it down as `SINCE` (database clock, UTC). RADIUS is not touched: the shared server keeps writing Golden accounting into the VPS database until the switch; T+56 carries it over | `SINCE` recorded; test login OK |
| T+10 | Consistent dump + NAS list | `/home/airlink_golden/deploy/export-golden-state.sh /tmp/golden-export`; copy through the tunnel with `rsync` to Local | `sha256sum -c MANIFEST.txt` on Local |
| T+20 | Restore on Local; NAS list into Local RADIUS | Leave pre-migration mode (1.15) first: Local `.env` `GOLDEN_DB_CNF=golden-primary.cnf`, then `docker compose up -d --no-deps allinone-mariadb` (boots read-only; root restores regardless); Then Local: `docker compose stop app nms freeradius`; `deploy/install.sh --only place_radius_clients,restore_db --force-restore --db-dump <dir>/airlink_golden.sql.gz --radius-clients <dir>/clients-allinone.conf` (`<dir>` = the copied `golden-state-<ts>` directory; flags in `deploy/README.md`); then **add the router's LAN-address client** to the placed `clients-allinone.conf` (`172.16.17.1`, `virtual_server = allinone`, own new secret); `PORTAL_SECRET`, `PORTAL_COMPANY_NAME`, `PORTAL_TRUSTED_PEERS`, `PORTAL_CLIENT_CIDRS` into `.env` | restore clean (no `.restore-in-progress`) |
| T+35 | Start Local without jobs | `docker compose up -d app web freeradius` by hand (no `--profile jobs`; the role guard is still off, so it does not start services) | app container healthy; `docker exec airlink-backend-golden php artisan migrate:status` shows nothing pending; row counts equal to the VPS |
| T+40 | **Go / no-go** | record the decision in the change log. After GO only, make Local writable: `. /opt/golden-ha/deploy/ha/lib/ha.sh; ha_load_env; ha_sql "SET GLOBAL read_only=OFF"` | decision recorded; `ha_sql "SELECT @@read_only"` = 0 on Local before T+42 (before the GO Local has taken no writes); after read_only=OFF: staff UI login works via the tunnel URL |
| T+41 | Local database clock is UTC (1.14) | Local: `ha_sql "SELECT @@system_time_zone, NOW(), UTC_TIMESTAMP()"`; VPS: `ha_sql "SELECT NOW()"` | `UTC`, NOW() = UTC_TIMESTAMP(), and equal to the VPS within seconds; else stop: do not switch the router |
| T+45 | MikroTik RADIUS: Local #1, VPS #2 (1.5 s); DNS `golden-disabled...` to 172.16.17.17; walled garden for both | network admin (or approved REST calls); router export before and after | `/radius monitor` shows Local answering; test login on Local; interim update in Local `radacct`; disconnect from staff UI drops the session; expired page loads |
| T+50 | OLT VPN keys into Local `.env`; then role primary; start jobs | edit `/data/golden_billing/.env` (`NMS_VPN_CONFIG`, `OPENVPN_USER`, `OPENVPN_PASS`, `OPENVPN_KEY_PASS`); then `. /opt/golden-ha/deploy/ha/lib/ha.sh; ha_load_env; ha_role_set primary`; `/opt/golden-ha/deploy/ha/role-guard.sh`; jobs: `docker compose --profile jobs up -d` (or `deploy-up.sh --jobs`) | `docker exec airlink-nms-golden ip link show tun0` up; every live OLT pings; scheduler ticks; CPE run OK; `cat $HA_DIR/role` = primary; `SELECT @@read_only` = 0; `docker exec airlink-backend-golden php artisan migrate:status \| grep 2026_12_22_000001` shows "Ran" (moved here from 1.12: Local was read-only until now) |
| T+55 | Staff switch to `http://172.16.17.17`; VPS fenced, domain to standby page | VPS: `. /opt/golden-ha/deploy/ha/lib/ha.sh; ha_load_env; ha_role_set fenced; /opt/golden-ha/deploy/ha/role-guard.sh` (the guard, which runs every minute, would undo a plain `compose stop`; with the marker `fenced` it stops app, web and the rest, sets `read_only=ON` (no buffering: 1.10 is not rolled out); the nginx snippet then serves the standby page) | staff UI works from the LAN; `curl -s https://golden.nepalairlink.com \| grep -i standby`; VPS `ha_sql "SELECT @@read_only"` = 1; `ha_radmin "show module status golden_buffered"` = alive |
| T+56 | Accounting catch-up (the gap since `SINCE`) | VPS (now read-only, so the export is final): `/opt/golden-ha/deploy/ha/acct-catchup.sh --export --since "$SINCE" > /root/gap.sql`; copy it to Local through the reverse tunnel: `ssh -p 2223 golden@127.0.0.1 'cat > /data/backups/golden/gap.sql' < /root/gap.sql` (golden's password); Local: `/opt/golden-ha/deploy/ha/acct-catchup.sh --import /data/backups/golden/gap.sql --dry-run`, then the same without `--dry-run` | the import prints `exported ... ; radacct inserted=N updated=M radpostauth inserted=K` and commits; a second import prints `inserted=0 updated=0 ... inserted=0`; sessions that started during the gap show in the staff UI |
| T+60 | VPS DB becomes the replica; frozen flag cleared | VPS (marker already `fenced` since T+55): `/opt/golden-ha/deploy/ha/freeze-vps.sh --clear` (removes only the flag; the `#FREEZE ` cron lines stay commented, those jobs now belong to Local), then `/opt/golden-ha/deploy/ha/repl-seed.sh --from-peer` (it sets the VPS marker to `secondary` itself once the replica is current); Golden UI/web already stopped at T+55 | `test ! -e /var/lib/golden-ha/frozen`;  `SHOW SLAVE STATUS`: both threads Yes, lag 0; VPS `@@read_only` = 1; `cat /var/lib/golden-ha/role` = secondary |
| T+80 | Enable everything | On each server: `sudo bash /opt/golden-ha/deploy/ha/install-ha.sh --site local --enable` (VPS: `--site vps --egress-ip <ip> --pubkey-file <file> --enable`; it refuses while the frozen flag exists and points to `freeze-vps.sh --clear`, T+60). This enables the role guard, agent path, state and replication-monitor timers (and `golden-ha-watch.timer` on the VPS), writes `/etc/cron.d/golden-ha`, comments the old root-crontab ovpn-health line and sets `HA_GUARD_JOBS=1` (the guard now owns `golden-jobs`) and `HA_AGENT_ACTIONS=all` (every HA page action and the peer requests) in ha.env | Settings → High Availability shows Local primary, VPS standby; `systemctl list-timers 'golden-*'`; `systemctl is-enabled golden-ha-agent.path golden-role-guard.timer` = enabled; `grep '^HA_AGENT_ACTIONS=' /etc/golden-ha/ha.env` = all on both; `$HA_DIR/ha-history.log` has no errors; the 1.9 cron checks |

Notes for the table:

- The VPS role guard timer stays enabled through the freeze: with the frozen flag it keeps the database open and app/web
  up, never starts queue/scheduler/nms/golden-jobs and leaves the RADIUS mode alone. From T+55 the marker `fenced` makes it
  stop everything and set `read_only=ON` (its `radmin` call for buffered mode fails harmlessly while 1.10 is not rolled out).
- Accounting during the gap: T+5 records `SINCE`, T+56 copies every `radacct`/`radpostauth` row written on the VPS since
  then into Local (`acct-catchup.sh`: new sessions inserted, shared ones keep the higher counters; idempotent, so it can
  be run again). After T+55 the VPS database is read-only: if the router ever falls back to the VPS (#2), logins still
  work but that accounting is not recorded.
- The VPS agent path and state timer run from 1.6 with the restricted agent (`HA_AGENT_ACTIONS=freeze,unfreeze`): Freeze and
  Unfreeze only, no peer requests, nothing that changes the router. On Local they stay off until T+80. `--enable` (T+80)
  writes `HA_AGENT_ACTIONS=all` on both.
- The frozen flag must be gone before the VPS can be a primary again: T+60 clears it (`freeze-vps.sh --clear`). If a
  takeover ever finds it, `promote-vps.sh` raises a crit alert ("frozen flag present during takeover") and carries on; run
  `freeze-vps.sh --clear` on the VPS then. Switch to Local is refused while the VPS is frozen (Unfreeze first, or use this
  runbook).
- `ha-watch` (VPS) promotes only after 180 s of "peer DB down AND MikroTik sees Local down". Enabling it at T+80, not
  earlier, avoids a takeover during the freeze.
- The Laravel scheduler, queue and NMS run on **one server at a time**; on the VPS they are stopped at T+0.
- `golden-jobs` on the VPS before T+80: not running (checked on the live VPS 2026-12-22: no `airlink-jobs-golden`
  container; the host cron runs CPE correlate and ONT optical, and with `HA_GUARD_JOBS=0` the guard never starts it).
  Freeze's stop of it is a no-op and Unfreeze need not (and does not) restart it. If a later check
  (`docker ps --filter name=airlink-jobs-golden`) ever shows it running before a freeze, start it by hand after Unfreeze:
  `docker compose -f docker-compose.golden.yml --profile jobs up -d --no-deps --no-build golden-jobs` (from `/home/airlink_golden`).
- While the VPS is frozen, re-running `install-ha.sh` is refused. A deploy (`deploy-up.sh`) opens the database, lets the guard
  start app and web only (the web container starts without `nms`: nginx resolves `nms` per request, `/api/nms` answers 502
  while it is stopped) and exits 4 without starting the rest. Unfreeze first for a full deploy.
- If someone deletes `HA_DIR/frozen` by hand while the cron lines are still `#FREEZE `-marked, Unfreeze refuses. Restore the
  cron lines by hand: `crontab -l | sed 's/^#FREEZE //' | crontab -` and `sed -i 's/^#FREEZE //' /etc/cron.d/golden-ha` (if
  present), then make sure the guard timer is enabled (`systemctl is-enabled golden-role-guard.timer`, else
  `systemctl enable --now golden-role-guard.timer`): the guard (marker primary) starts the services.

### Rollback

Without the 1.10 rollout there is no `golden_buffered` module: skip the `ha_radmin` lines below (they fail harmlessly); the
VPS database has kept every gap row itself, so nothing needs draining.

Before T+40 (Local has no writes). `sql_allinone_primary` stays dead; no module file is edited:

```bash
. /opt/golden-ha/deploy/ha/lib/ha.sh; ha_load_env
ha_sql "SELECT @@read_only"                                 # must be 0 (the guard keeps a frozen primary open); else run role-guard.sh and re-check
ha_radmin "set module status golden_buffered fail"          # VPS back to direct mode
docker exec airlink-prod-freeradius ls /var/log/freeradius/radacct/golden-buffer/   # wait until no detail-* file is listed
# Then press Unfreeze VPS on Settings -> High Availability (confirm `UNFREEZE VPS`), or run
# /opt/golden-ha/deploy/ha/freeze-vps.sh --unfreeze. It restores the cron lines and removes the flag; the role guard
# (timer still enabled, marker primary) starts the services within a minute, so check `docker ps` afterwards.
# Local: docker compose down
```

In direct mode the replay site writes the held accounting into the VPS database (`sql_allinone`, `allinone-mariadb:3306`); the
spool drains within about 30-60 s (held packets retry every 30 s). No module file is edited. As a safety net, if detail files
remain after 10 minutes, stop and escalate. (Behaviour proven by case (g) of `docker/freeradius/it/golden_modes.sh` in the Mera
repository, branch `feat/golden-ha-radius`.)

Check: `ha_sql "SELECT @@read_only"` = 0; `ha_radmin "show module status golden_buffered"` = direct (fail); test login answered by the VPS; `radacct` rows grow on the VPS; no buffered detail file left; `systemctl is-enabled golden-role-guard.timer` = enabled; `crontab -l | grep -c '^#FREEZE '` = 0; HA page no longer shows Frozen.

T+40 to T+60 (Local took writes; the VPS holds the drained accounting). This also undoes everything done at T+0 on the VPS:

```bash
# MikroTik: VPS RADIUS first again (network admin / approved REST)
# Local: stop jobs
docker compose --profile jobs stop queue scheduler nms golden-jobs
# Local: dump, copy to the VPS and restore there (see the Local dump in the Phase 2 restore notes), then on the VPS:
. /opt/golden-ha/deploy/ha/lib/ha.sh; ha_load_env
test -e "$HA_DIR/frozen" && echo frozen         # after T+60 the flag is cleared: then skip Unfreeze below, the guard starts everything
ha_role_set primary
/opt/golden-ha/deploy/ha/role-guard.sh          # marker primary: read_only=OFF, app/web up (while frozen: nothing else, RADIUS left as is)
ha_sql "SELECT @@read_only"                      # must be 0 BEFORE direct mode (direct accounting writes the VPS DB); else stop and fix
ha_radmin "set module status golden_buffered fail"          # direct mode
docker exec airlink-prod-freeradius ls /var/log/freeradius/radacct/golden-buffer/   # drains in ~30-60 s
# Then press Unfreeze VPS on Settings -> High Availability (confirm `UNFREEZE VPS`), or run
# /opt/golden-ha/deploy/ha/freeze-vps.sh --unfreeze. It restores the cron lines and removes the flag; the role guard
# (marker primary) starts the services within a minute, so check `docker ps` afterwards.
```

Check: `ha_sql "SELECT @@read_only"` = 0; `ha_radmin "show module status golden_buffered"` = direct (fail); `systemctl is-enabled golden-role-guard.timer` = enabled; `crontab -l | grep -c '^#FREEZE '` = 0; HA page no longer shows Frozen; the staff UI answers (no 503).
Check: VPS row counts equal the Local dump; test login; jobs running on the VPS only.

After T+60: no rollback. Use the designed takeover (drill (c) / (d) below).

---

## Phase 4: verify and drill

Same night: online count vs open sessions (`SELECT COUNT(*) FROM radacct WHERE acctstoptime IS NULL`), accounting arriving on
Local, one test recharge, an expired test customer (expired page), CPE and optical sync ran (`ha-history.log`/NMS),
Local nightly backup in `/data/backups/golden/`. Next morning: staff checks; lag about 0 (`cat /data/golden_billing/ha/repl.json`).

Drills. **Never restart an OLT.** (c) and (d) only in the 01:00-04:00 NPT window.

- **(a) Stop Local RADIUS for 10 minutes.** `docker compose stop freeradius` on Local; wait 10 min; start it again.
  Observe: the router moves to the VPS (#2) within 1.5 s per request; logins keep working; the VPS buffers accounting
  (`ha_radmin "show module status golden_buffered"` = alive on the VPS); NO takeover (database up, `golden-local`
  netwatch still up); after the restart accounting replays and the session counts match.
- **(b) Cut only the tunnel.** `systemctl stop golden-link` on Local for ~5 min. Observe: `ha-watch.sh` on the VPS does **not**
  promote (the MikroTik still sees Local alive; the counter resets); replication stalls and lag shows on the HA page;
  `systemctl start golden-link` and replication resumes, lag back to 0.
- **(c) Power off Local.** Observe: after about 4 minutes (180 s confirmed down) the VPS takes over automatically
  (`promote-vps.sh --reason auto` via `ha-watch.sh`); HA page: VPS primary; logins work; staff domain serves the app.
  Power Local on: its guard fences it (marker `fenced`, `read_only=ON`), saves orphaned writes (`/data/backups/golden/orphaned-*.sql`
  and `golden_ha.orphans` on the VPS), `resync-local.sh` re-seeds it from the VPS, the role ends at `standby`.
  Check: HA page lists Local as standby with lag 0; the orphans (if any) are listed on the page. Files over 12 MB: see 2.4.
- **(d) Switch back from the HA page.** Settings → High Availability → "Switch to Local" (VPS runs
  `failback-to-local.sh` through `ha-agent.sh`). Observe: VPS read-only, Local becomes primary, router lists Local first,
  VPS standby; the page shows Local primary. Also try **Take over now** once (runs `takeover-planned.sh`) and switch back again.
  By hand if the page is unavailable: `/opt/golden-ha/deploy/ha/failback-to-local.sh --dry-run` first on the VPS, then without it.

---

## Phase 5: clean up (after 7 quiet days)

- Remove the old expired-page vhost, and the Golden CPE and optical cron lines, from the VPS host (`crontab -l`).
- Keep the VPN as the admin fallback.
- Prune old test images (`docker image prune`); remove `/var/lib/docker` on Local once `/data/docker` has proved itself.
- Update the in-app Deployment Guide (done: deploys over the tunnel, `LOCAL_HOST=127.0.0.1`, `LOCAL_PORT=2223`).
- Remove the pre-cutover files: `/tmp/golden-export`, `/root/mt-pre-cutover.rsc`.
