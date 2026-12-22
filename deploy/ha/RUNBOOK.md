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
|   1. apply-golden-ha-sql.sh has run (golden_ha schema), AND                                  |
|   2. install-ha.sh (role guard) is installed, AND                                            |
|   3. the role marker is set.                                                                 |
| The new MariaDB config boots read_only=ON; only the role guard turns writes on.              |
| Order per server:  apply-golden-ha-sql.sh -> install-ha.sh --site X (timers off)             |
|                    -> set role marker -> only then deploy the new compose/images.            |
+--------------------------------------------------------------------------------------------+
```

Check on each server before any deploy:

```bash
test -f /etc/cron.d/golden-ha && test -x /opt/golden-ha/deploy/ha/role-guard.sh && echo installed
cat /data/golden_billing/ha/role        # Local;  VPS: cat /var/lib/golden-ha/role
docker exec golden-db mariadb -uroot -p"$(docker exec golden-db printenv MARIADB_ROOT_PASSWORD)" -e "SHOW DATABASES LIKE 'golden_ha'"
```

All three must succeed, else stop. (Container name: `DB_CONTAINER` in ha.env; on the live VPS the
database container is the existing one, `airlink-mariadb-golden`, until the new compose is deployed.)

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

The network admin creates a **separate** OVPN login for the Local server on the Golden MikroTik
(`182.93.80.178:1194/tcp`). Do not reuse the VPS NMS login unless there is no choice.

- Keep the credentials ready; they go into Local `.env` at T+50 only (`NMS_VPN_CONFIG=/vpn/olt.ovpn`,
  `OPENVPN_USER`, `OPENVPN_PASS`, `OPENVPN_KEY_PASS`). Never in git.
- `vpn/olt.ovpn` must contain `data-ciphers AES-256-CBC:...` (OpenVPN 2.6 dropped it from the defaults).
- The OLT access lists must allow the Local login's tunnel address (checked read-only in Phase 2).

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

### 1.5 Database SQL on both servers (hard gate step 1)

Needs `REPL_GOLDEN_PASSWORD`, `HA_ADMIN_PASSWORD`, `RESYNC_GOLDEN_PASSWORD` in the environment (from ha.env).
Idempotent; adds `node_state.desired_at`. Run it on BOTH servers before any Task 13+ code runs.

```bash
# on each server, as root
set -a; . /etc/golden-ha/ha.env; set +a
/opt/golden-ha/deploy/ha/apply-golden-ha-sql.sh --print | head -5     # preview, no change
/opt/golden-ha/deploy/ha/apply-golden-ha-sql.sh
```

Check: exit 0; `SHOW COLUMNS FROM golden_ha.node_state LIKE 'desired_at'` returns a row.
`ha.env` is written by the installer (1.6), so on a first install do 1.6 first, then this step, and only then
any deploy of new code (the gate is about the order before the new code runs).

### 1.6 Install the HA tooling on both servers (timers disabled)

Run from the checkout of branch feat/golden-ha (copy it to a scratch directory on Local; the installer
puts the tree in `/opt/golden-ha`). Preview first, it changes nothing:

```bash
bash deploy/ha/install-ha.sh --site local --dry-run     # on Local
bash deploy/ha/install-ha.sh --site vps --egress-ip <ip> --pubkey-file <file> --dry-run   # on the VPS
```

Real install:

```bash
# Local (optional: --key-file FILE --known-hosts-file FILE)
sudo bash deploy/ha/install-ha.sh --site local
# VPS
sudo bash deploy/ha/install-ha.sh --site vps --egress-ip <Local-egress-ip> --pubkey-file <golden-link.pub>
```

The installer creates `/etc/golden-ha/ha.env` from `ha.env.example` with placeholders and enables the
timers straight away. Do these in this exact order so nothing acts on an unset role:

1. **VPS only, before installing:** `install -d -m 2750 /var/lib/golden-ha` and write the current role so the
   guard never sees `unknown` on the live VPS (an unknown marker on the VPS makes the guard stop the stack):
   `. /opt/golden-ha/deploy/ha/lib/ha.sh 2>/dev/null || . deploy/ha/lib/ha.sh; HA_DIR=/var/lib/golden-ha ha_role_set primary`
   (on the first install, source the lib from the checkout, since `/opt/golden-ha` does not exist yet).
2. Run the installer.
3. **Immediately disable what it enabled (everything stays off until T+80):**

```bash
# Local
systemctl disable --now golden-role-guard.timer
# VPS
systemctl disable --now golden-role-guard.timer golden-ha-watch.timer
# both (they act only through the guard / agent; safe to keep, they do not change roles)
systemctl is-enabled golden-ha-state.timer golden-repl-monitor.timer golden-ha-agent.path
```

4. Fill the secrets in `/etc/golden-ha/ha.env` (mode 600, from `ha.env.example`): `MT_URL`, `MT_USER`, `MT_PASS`,
   `MT_PINNED_KEY`, `HA_ADMIN_PASSWORD`, `REPL_GOLDEN_PASSWORD`, `RESYNC_GOLDEN_PASSWORD`, optional
   `HA_ALERT_WEBHOOK` (VPS). On the VPS set `RADIUS_CONTAINER=airlink-prod-freeradius`. Never commit these.

```bash
chmod 600 /etc/golden-ha/ha.env && stat -c '%a %U' /etc/golden-ha/ha.env     # 600 root
bash -c '. /opt/golden-ha/deploy/ha/lib/ha.sh; ha_load_env && echo env ok'
```

5. Role marker on Local: `ha_role_set fenced` (writes nothing active; the guard is off). Check
   `cat /data/golden_billing/ha/role` is `fenced`; the VPS file says `primary`.

Check the result:

```bash
ls /opt/golden-ha/deploy/ha/role-guard.sh /etc/cron.d/golden-ha /etc/golden-ha/ha.env
systemctl is-enabled golden-role-guard.timer      # disabled
crontab -l | grep -c 'replaced by /etc/cron.d/golden-ha'     # 1 (see 1.9)
```

### 1.7 nginx standby snippet (VPS, by hand)

The installer writes `/etc/nginx/golden-standby.conf` but never edits nginx.conf. In the server block of
`golden.nepalairlink.com` add the line `include /etc/nginx/golden-standby.conf;`, then:

```bash
nginx -t && systemctl reload nginx
```

Check: `nginx -t` says `syntax is ok` first; only then reload. The domain still shows the app (the
standby page appears only when the Golden web container is stopped, T+55).

### 1.8 App container can write the HA request drop directory

The web UI writes `HA_DIR/requests/` as `www-data`; the group ids must match (33).

```bash
docker exec <app-container> id -g www-data     # 33
getent group www-data                            # www-data:x:33:
ls -ld /var/lib/golden-ha/requests               # drwxrws--- root www-data
```

Check: both gids are 33 (if the app's differs, the page cannot request a switch).

### 1.9 ovpn-health: the installer takes over the cron entry

The installer comments out the root-crontab line
`*/2 * * * * /usr/bin/flock -n /var/lock/ovpn_health.lock /usr/bin/timeout 90 /usr/local/sbin/ovpn-health.sh >> /var/log/ovpn_health.log 2>&1`
and runs `deploy/ha/ovpn-health.sh` from `/etc/cron.d/golden-ha` instead. Before cut-over, confirm the new copy
does what the deployed one does:

```bash
diff /usr/local/sbin/ovpn-health.sh /opt/golden-ha/deploy/ha/ovpn-health.sh
crontab -l | grep -c '^# replaced by /etc/cron.d/golden-ha.*ovpn-health'    # exactly 1
crontab -l | grep -vc '^#.*ovpn-health' ; grep -c ovpn-health /etc/cron.d/golden-ha   # 1 entry live
```

Check: every difference is understood (role-marker follow, NMS container name), the old line is commented
exactly once, and exactly one live entry exists.

### 1.10 Shared FreeRADIUS rollout (Task 8, Mera repo)

Task 8 lives in the Mera repository, branch `feat/golden-ha-radius`, in the `/home/airlink_mera` worktree. It rebuilds
the **shared** `airlink-prod-freeradius`, which serves Mera, Annapurna and Golden: expect a ~10-30 s RADIUS gap
for all three.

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

### 1.11 radacct must have a unique key (before buffered replay)

Buffered replay re-inserts accounting; duplicates must be rejected, not doubled.

```bash
docker exec airlink-mariadb-golden mariadb -uroot -p"$DB_ROOT_PASSWORD" airlink_golden \
  -e "SHOW INDEX FROM radacct WHERE Key_name='acctuniqueid' AND Non_unique=0"
```

Check: one row (`UNIQUE` on `acctuniqueid`). No row: stop, add the unique index first (it fails if duplicates exist; clean those first).

### 1.12 Deploy the same image tag to both servers

Migrations run when the app starts (`RUN_MIGRATIONS=1`); the same tag on both servers means Local finds nothing to do
at T+35. The backend migration `2026_12_22_000001` (permission `manage_high_availability`) runs with this normal
deploy. **Only after** the hard gate holds on that server. Local: from the VPS with `deploy/ship-images.sh`
(tunnel path in the Deployment Guide; `LOCAL_HOST=127.0.0.1`, `LOCAL_PORT=2223` once the tunnel is up). VPS: the
normal deploy.

```bash
cat /data/golden_billing/.deployed_tag      # Local
git -C /home/airlink_golden rev-parse --short HEAD   # VPS: same tag
```

### 1.13 Other Phase 1 items

- VPS RAM ~16 GB and disk (spec section 10); tunnel `golden-link` up 24 h:
  `systemctl status golden-link` (Local) and `ss -ltn | grep -E '3307|2223'` (VPS).
- CPE correlate runs from **cron only**; the systemd `cpe-correlate.timer` stays disabled (Local too):
  `systemctl is-enabled cpe-correlate.timer` must say `disabled` or not found.
- Announce the freeze to staff.

---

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

   Restore on Local with `deploy/install.sh --only restore_db --force-restore` (`.restore-in-progress` marker), `docker compose up -d`
   (no `--profile jobs`). Check row counts of `pppoe_customers`, `radcheck`, `radreply`, `radacct`, `payments`,
   `nas_devices`, `devices`, `olt_resellers` and `MAX(radacctid)` are equal on both sides.
2. Wipe the copy on Local afterwards (drop `airlink_golden`, delete the test export). Check the Local DB is empty again.
3. OLT access lists, **read-only**: from the Local NMS tunnel (not started yet in rehearsal) or from the Mera/VPS
   NMS, read each OLT's Telnet/SNMP access list and confirm the Local login's tunnel address is allowed
   (OLTs `172.16.16.3, .4, .5, .7, .8, .11`; `.9` Diktel is out of scope). **Never restart or test-restart an OLT.**
4. Large orphans: any orphan `.sql` bigger than 12 MB exceeds `max_allowed_packet` for the `golden_ha.orphans`
   insert. The manual path: copy the file from `/data/backups/golden` on Local to the VPS with `scp`, review by hand.
   Know this before drill (c).

---

## Phase 3: cutover night (T = freeze start)

Every row has its command and its check. All times in the 01:00-04:00 NPT window. Run `. /opt/golden-ha/deploy/ha/lib/ha.sh; ha_load_env`
in your shell on each server first.

| Time | Step | Command | Check |
|---|---|---|---|
| T-30 | Pre-flight | `systemctl is-active golden-link openvpn-client@goldenhub` (Local); fresh off-site backup: `/home/airlink_golden/deploy/backup-golden-db.sh`; router export: `curl -sk --pinnedpubkey "$MT_PINNED_KEY" -u "$MT_USER:$MT_PASS" -X POST "$MT_URL/rest/export" > /root/mt-pre-cutover.rsc`; `docker compose ps` on Local | all green else postpone |
| T+0 | Freeze | VPS: staff UI to maintenance; `docker compose stop queue scheduler nms`; `crontab -l`, then comment CPE correlate and optical sync lines; `sed -i 's|^\(\*/2.*ovpn-health\)|#\1|' /etc/cron.d/golden-ha` | no Golden jobs: `docker ps` shows no queue/scheduler/nms; `ip link show tun0` fails |
| T+5 | VPS RADIUS to buffered, replay paused | `ha_radmin "set module status golden_buffered alive"` then `ha_radmin "set module status sql_golden_primary dead"` | test login OK; detail file grows: `ls -l /var/log/freeradius/radacct/*/detail-*`; no new VPS `radacct` rows |
| T+10 | Consistent dump + NAS list | `/home/airlink_golden/deploy/export-golden-state.sh /tmp/golden-export`; copy through the tunnel with `rsync` to Local | `sha256sum -c MANIFEST.txt` on Local |
| T+20 | Restore on Local; NAS list into Local RADIUS | Local: `docker compose stop app nms freeradius`; restore with `deploy/install.sh --only restore_db --force-restore` (see `deploy/README.md`); place `clients-golden.conf` in the `radius_shared` volume and **add the router's LAN-address client** (`172.16.17.1`, `virtual_server = golden`, own new secret); `PORTAL_SECRET`, `PORTAL_COMPANY_NAME`, `PORTAL_TRUSTED_PEERS`, `PORTAL_CLIENT_CIDRS` into `.env` | restore clean (no `.restore-in-progress`) |
| T+35 | Start Local without jobs | `docker compose up -d app web freeradius` by hand (no `--profile jobs`; the role guard is still off, so it does not start services) | row counts equal to the VPS; staff UI works via the tunnel URL |
| T+40 | **Go / no-go** | record the decision in the change log | Local has taken no writes yet |
| T+42 | Replay buffered accounting into Local DB | On the VPS: `ha_radmin "set module status sql_golden_primary alive"` (the replay module's target is the reverse-tunnel forward `172.30.0.1:3307`, which is the Local DB) | buffer empty; Local open sessions equal the router's |
| T+45 | MikroTik RADIUS: Local #1, VPS #2 (1.5 s); DNS `golden-disabled...` to 172.16.17.17; walled garden for both | network admin (or approved REST calls); router export before and after | `/radius monitor` shows Local answering; test login on Local; interim update in Local `radacct`; disconnect from staff UI drops the session; expired page loads |
| T+50 | OLT VPN keys into Local `.env`; then role primary; start jobs | edit `/data/golden_billing/.env` (`NMS_VPN_CONFIG`, `OPENVPN_USER`, `OPENVPN_PASS`, `OPENVPN_KEY_PASS`); then `. /opt/golden-ha/deploy/ha/lib/ha.sh; ha_load_env; ha_role_set primary`; `/opt/golden-ha/deploy/ha/role-guard.sh`; jobs: `docker compose --profile jobs up -d` (or `deploy/ship-images.sh --enable-jobs`) | NMS `tun0` up; every live OLT pings; scheduler ticks; CPE run OK; `cat $HA_DIR/role` = primary; `SELECT @@read_only` = 0 |
| T+55 | Staff switch to `http://172.16.17.17`; VPS domain to standby page | VPS: `docker compose stop web app` (the nginx snippet then serves the standby page) | staff UI works from the LAN; `curl -s https://golden.nepalairlink.com | grep -i standby` |
| T+60 | VPS DB becomes the replica | VPS: `. /opt/golden-ha/deploy/ha/lib/ha.sh; ha_load_env; /opt/golden-ha/deploy/ha/repl-seed.sh --from-peer` then `ha_role_set secondary`; stop Golden UI/web on the VPS | `SHOW SLAVE STATUS`: both threads Yes, lag 0; VPS `@@read_only` = 1; `cat /var/lib/golden-ha/role` = secondary |
| T+80 | Enable guard and watcher; end freeze | Local: `systemctl enable --now golden-role-guard.timer`; VPS: `systemctl enable --now golden-role-guard.timer golden-ha-watch.timer` | Settings → High Availability shows Local primary, VPS standby; `systemctl list-timers 'golden-*'`; `$HA_DIR/ha-history.log` has no errors |

Notes for the table:

- The VPS role guard timer must wait until the marker is `secondary` (T+60), because with the marker `primary` it
  would restart the VPS stack.
- `ha-watch` (VPS) promotes only after 180 s of "peer DB down AND MikroTik sees Local down". Enabling it at T+80, not
  earlier, avoids a takeover during the freeze.
- The Laravel scheduler, queue and NMS run on **one server at a time**; on the VPS they are stopped at T+0.

### Rollback

Before T+40 (Local has no writes):

```bash
# VPS: the replay target (mods-enabled/sql_golden_primary: server 172.30.0.1, port 3307) must point at the
# VPS Golden DB for the drain: edit server/port in that file inside airlink-prod-freeradius (rehearse this in
# Phase 2), reload the module, then drain, then restore the file.
ha_radmin "set module status sql_golden_primary alive"       # drains the buffer into the VPS DB
ha_radmin "set module status golden_buffered fail"          # direct mode
# restart VPS jobs and UI
docker compose start queue scheduler nms web app
sed -i 's|^#\(\*/2.*ovpn-health\)|\1|' /etc/cron.d/golden-ha   # and re-enable the CPE and optical cron lines
# Local: docker compose down
```

Check: test login answered by the VPS in direct mode, `radacct` rows grow on the VPS, no buffered detail file left.

T+40 to T+60 (Local took writes; the VPS holds the drained accounting):

```bash
# MikroTik: VPS RADIUS first again (network admin / approved REST)
# Local: stop jobs
docker compose --profile jobs stop queue scheduler nms golden-jobs
# Local: dump, copy to the VPS and restore there (`deploy/install.sh --only restore_db --force-restore`), VPS direct mode
ha_radmin "set module status golden_buffered fail"
docker compose start queue scheduler nms web app           # VPS
```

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
