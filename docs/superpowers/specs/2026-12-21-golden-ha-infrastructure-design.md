# Golden: Local primary + VPS secondary with automatic takeover

Date: 2026-12-21
Status: complete, awaiting final approval (planning only; nothing implemented)

## Why

Golden is moving into production on the on-prem **Local server** (`172.16.17.17`) and must carry about
**5,000 PPPoE customers**. Everything runs from the Local server. The current live VPS
(`169.58.174.21`, which also hosts the Mera and Annapurna tenants and the shared FreeRADIUS) becomes
the **secondary**: when the Local server is down, the VPS takes over **everything** automatically
(customer logins, billing UI, jobs, NMS, expired-customer page) so customers stay online and staff
keep working.

Everything on the Local server lives on its `/data` partition, which was provisioned for this purpose.

## Measured starting point (2026-12-21)

| | Today (VPS) | At 5,000 customers (×4.4) |
|---|---|---|
| PPPoE customers | 1,138 (1,094 active) | 5,000 |
| Open RADIUS sessions | 1,037 | ~4,500 |
| New sessions / day | ~3,600 | ~16,000 |
| Accounting interim | 300 s | 300 s → ~15 Interim-Updates/s |
| `radacct` rows | 274k since 2026-10-06 | ~6M / year |
| Database size | 479 MB | +2–3 GB / year |
| FreeRADIUS logs | 11 GB (unrotated) | ~50 GB / year if unrotated |
| NAS | 1 MikroTik CCR2116 (`182.93.80.178`, also `111.119.46.2`) | same |
| OLTs / ONTs | 6 / 3,848 | grows with customers |
| Hotspot vouchers | 0 (`pppoe_only = 1`) | PPPoE only |

| Server | CPU | RAM | Disk | Internet |
|---|---|---|---|---|
| Local `172.16.17.17` (Ubuntu 26.04) | 4 | 22 GB | 98 GB root, **688 GB `/data`** | none; outbound to the VPS to be opened (section 0) |
| VPS `169.58.174.21` (shared, 3 tenants) | 4 | 7.8 GB (6.1 used) | 96 GB, 79% used | yes |

| Path | Measured |
|---|---|
| VPS → Golden MikroTik, internet | ~210 ms, steady (177–235) |
| VPS → Local via `goldenhub` VPN | ~434 ms avg, spikes to 870 ms, ~88 KB/s account limit |

The Local server is comfortably sized for 5,000 customers. **The VPS is not**: it must run all of
Golden during a takeover on top of Mera and Annapurna (section 10).

## Goals

- When the Local server fails, customer logins continue within seconds and the VPS takes over the
  whole Golden service within minutes, with **no human action**.
- No accounting lost across an outage or a takeover.
- Exactly one writable Golden database at any moment; never two primaries.
- All Local-server state on `/data`; nightly backups kept off the box.
- Return to the Local server is a planned, tested procedure.

## Non-goals

- Automatic **fail-back** to the Local server. Re-syncing the returned Local server from the VPS is
  automatic (6b); only the switch back is manual and planned (6c), to avoid flapping.
- Changing Mera or Annapurna behaviour (the shared FreeRADIUS is touched only for Golden's virtual
  server; see open decision 1).
- Zero data loss for staff edits made in the last seconds before a crash (replication is async).

## Anti-goals (failure even if it "works")

- Two Golden databases accepting writes at once (split brain), including the Local server coming back
  by itself after a takeover.
- Queue/scheduler jobs running on both servers (double charges, double router actions).
- A second OLT OpenVPN session with the shared certificate knocking the other one off.
- The VPS taking over because only the link between the servers failed.
- Anything that makes the VPS default route, Mera or Annapurna depend on the Local server.

## Approaches considered

**A. One-way replication + buffered accounting + automatic promotion refereed by the MikroTik
(chosen).** The Local server holds the only writable database; the VPS keeps a read-only replica.
Customer logins fail over at the MikroTik. If the Local server is really down (confirmed by the
MikroTik, which sits next to it on the LAN), the VPS promotes itself and starts every Golden service.
Chosen because a dropped link only delays replication and never creates conflicting data, and the
MikroTik can tell "Local down" from "link down", which the two servers cannot do alone.

**B. Two-way (master-master) replication.** Both sides writable. Rejected: a link drop while both take
writes produces divergent data with no automatic repair.

**C. Galera / synchronous cluster.** Rejected: needs a third node and every write would wait for the
~210 ms round trip.

**Semi-synchronous replication** (every write confirmed by the VPS before commit) was considered on
top of A and **not adopted**: +~210 ms on every accounting record and staff save, and it falls back to
async exactly when the link is unhealthy. It remains a configuration switch if a faster link appears.

## Design

### 0. Network: public address, staff addresses and the link between the servers

**Public IP for the Local server.** The Local server gets a public IP so staff reach it directly and
it gains internet access. Two ways (open decision 1):
- *Preferred:* 1:1 NAT on the Golden MikroTik of a spare address in its `182.93.80.176/29` block to
  `172.16.17.17`, inbound limited to TCP 443 (and 80 for redirects). No cabling or server routing
  changes; the router firewall stays the one front door.
- *Alternative:* the second port `eno2` with its own public IP from the ISP. Then the default route
  moves to `eno2` while the LAN, customer and OLT networks stay routed via `eno1` (172.16.17.1), so
  RADIUS replies keep leaving towards the MikroTik; the host firewall becomes the only protection.

Either way: Cloudflare record **proxied**, 443 accepted only from Cloudflare's address ranges, SSH
only from admin IPs, MariaDB and RADIUS never exposed publicly, a Cloudflare Origin Certificate on the
Local server (up to 15 years, no renewal job). With internet the Local server can verify reCAPTCHA
again and could upload its own backups.

**Two fixed staff addresses, no DNS changes on takeover:**

| Address | Points to | Used when |
|---|---|---|
| `https://golden.nepalairlink.com` | Local server public IP (proxied) | normal running |
| `https://golden-vps.nepalairlink.com` | VPS (proxied) | after a takeover |

- While the VPS is standby its app is stopped, so `golden-vps` serves a static status page from the
  agent's `ha-state.json` via VPS nginx: "This is the standby server. Golden is running on the Local
  server: https://golden.nepalairlink.com", with replication lag and last sync. After a takeover the
  same address serves the full app (nginx switches on the role).
- The takeover alert names the address to use; the HA page shows both, active one marked.
- When the Local server is down, `golden.nepalairlink.com` shows Cloudflare's unreachable page; staff
  switch to `golden-vps`. Accepted in exchange for no DNS automation.

**Link between the servers.** With internet on the Local server, it opens the link to the VPS itself:

- The Local server keeps one persistent SSH connection to the VPS (`autossh` systemd unit, restarts on
  drop) as VPS user `golden-link`: key-only, no shell, `restrict`, `permitlisten` limited to the
  forwards below, accepted by the VPS sshd only from the Golden site's public egress IP.
- Reverse forwards, bound to the VPS loopback only:
  - `127.0.0.1:3307` → Local MariaDB `3306` (replication; the secondary's accounting replay)
  - `127.0.0.1:2223` → Local sshd `22` (deploys: `ship-images.sh` targets this instead of the VPN)
- Replication also uses TLS and its own user inside the tunnel.
- The `goldenhub` OpenVPN stays configured on the VPS as a fallback admin path only.
- If the tunnel is down: replication pauses and catches up; buffered accounting waits; RADIUS is
  unaffected (the MikroTik reaches both servers itself). The tunnel being down alone **never**
  triggers a takeover (section 6).

### 1. Local server storage (`/data`)

- Docker `data-root` → `/data/docker` (`/etc/docker/daemon.json`): images, containers and **all named
  volumes (MariaDB, RADIUS logs, registry)** on `/data`. Done once with the stack stopped.
- `/data/golden_billing/` compose files, `.env`, `registry/`, `role` marker (section 6);
  `/data/backups/golden/` nightly dumps.
- Docker log driver `local` with caps (`max-size 50m`, `max-file 5`).

### 2. Roles

| Component | Local (normal: primary) | VPS (normal: secondary) | VPS after takeover |
|---|---|---|---|
| MariaDB `airlink_golden` | read-write, binlog, `server_id=10` | read-only replica, `server_id=20` | read-write |
| FreeRADIUS (Golden) | own container, direct SQL | shared `airlink-prod-freeradius`, `golden` site in buffered mode (section 5) | `golden` site in direct mode |
| app / web (staff UI, expired page) | running | stopped | running |
| queue / scheduler | running | stopped | running |
| NMS + OLT tunnel | running | stopped | running |
| Host crons (CPE correlate, ONT optical) | enabled | disabled | enabled |

### 3. Database replication (Local → VPS)

- Primary: `log_bin`, `binlog_format=ROW`, `server_id=10`, GTID, `gtid_strict_mode=ON`,
  `sync_binlog=1`, binlogs kept 7 days (catch-up headroom).
- Replica: `server_id=20`, `read_only=ON`, `replicate_do_db=airlink_golden`,
  `MASTER_HOST=127.0.0.1, MASTER_PORT=3307, MASTER_USE_GTID=slave_pos, MASTER_SSL=1`,
  `slave_compressed_protocol=1`. Also keeps its own binlog (`log_slave_updates`) so it can become
  primary with a consistent GTID history.
- Users: `repl_golden` (`REPLICATION SLAVE` only). The app user `airlink` has no `SUPER`/
  `READ_ONLY ADMIN` (verified), so `read_only` really blocks it on the replica.
- MariaDB on the Local server is never published on the LAN or internet.
- ~10 KB/s of change stream at 5,000 customers.
- Monitor (every minute on the VPS): IO/SQL threads running, `Seconds_Behind_Master`; alert after
  5 minutes of lag or a stopped thread.

### 4. RADIUS on the Golden MikroTik

```
/radius
add service=ppp address=172.16.17.17  secret=<local-secret> src-address=<router LAN IP, e.g. 172.16.17.1> \
    timeout=1500ms comment="Golden PRIMARY - Local server"
add service=ppp address=169.58.174.21 secret=<vps-secret> \
    timeout=1500ms comment="Golden SECONDARY - VPS"
/ppp aaa set use-radius=yes accounting=yes interim-update=5m
/radius incoming set accept=yes port=3799
```

- Order = priority: RouterOS asks the first entry and moves to the next on timeout. With
  `timeout=1500ms` a dead primary costs a 1.5 s delay per login, not a failed login.
- Each FreeRADIUS lists the MikroTik's source address for that path as a client with
  `virtual_server = golden` and the matching secret (Local: the LAN address; VPS: the public ones,
  already configured).
- `/radius incoming` lets either server send Disconnect/CoA (expiry, recharge).
- The **order of these two entries is the record of who is primary**; only the takeover (section 6)
  and the planned fail-back change it.

### 4a. "Account disabled" page (expired customers)

Served from whichever server is primary. Today: subscriber → MikroTik web proxy →
`http://golden-disabled.nepalairlink.com/expired` → host nginx on the VPS (adds `X-Portal-Secret`) →
Golden web → Laravel `ExpiredPortalController`. Plain HTTP, so no certificate is needed.

- The vhost moves into the `web` container's nginx config (a `server_name
  golden-disabled.nepalairlink.com` block setting the secret header from the container environment),
  so it ships with every deploy and runs wherever `web` runs.
- MikroTik static DNS `golden-disabled.nepalairlink.com` → primary (`172.16.17.17` normally,
  `169.58.174.21` after takeover). Walled-garden proxy/forward rules allow both servers on port 80.
- `PORTAL_TRUSTED_PEERS`: Local adds the MikroTik's LAN address; VPS keeps the public ones.
- Export the MikroTik config before and after each change (`deploy/portal/backups/`).

### 5. Golden on the shared FreeRADIUS (VPS)

Two generated variants of the `golden` virtual server (both from `sites-enabled/default` via
`gen-tenant-site.sh`, so policy never drifts):

**Buffered mode (VPS is secondary):**
- `authorize`/`authenticate`: from the replica via `sql_golden`, unchanged.
- `accounting`: write to `detail` under `/var/log/freeradius/radacct/golden-buffer/`; a `detail`
  listener replays it through `sql_golden_primary` → `127.0.0.1:3307` (the Local primary). While the
  primary is unreachable the listener retries; packets stay in the file.
- Writes the shared policy makes during auth are removed in this variant: `UPDATE pppoe_customers
  SET mac_address` (refreshed at the next login on the primary) and the voucher updates (Golden has
  no vouchers). `radpostauth` inserts are skipped.
- Accepted: during an outage the VPS can't see sessions it started itself until they are replayed,
  so Simultaneous-Use and quota checks are blind to them for the outage.

**Direct mode (VPS is primary after takeover):** same as the Local server's site: auth and
accounting straight to the now-writable local database. Switching modes = pointing the
`sites-enabled/golden` link at the other variant and `radmin`/HUP, no container rebuild.

### 6. Automatic takeover (MikroTik as referee)

`golden-ha-watch` on the VPS (systemd timer, every 30 s):

1. Probe the Local server through the tunnel (MariaDB on `127.0.0.1:3307` and app health).
2. If that fails, ask the MikroTik over its API (restricted user, section 6a): run a ping /
   TCP check from the router to `172.16.17.17` (MariaDB container port is internal, so check
   `:80` and `:1812/udp` via netwatch status).
3. Decision:
   - Local reachable through the tunnel → healthy, do nothing.
   - Tunnel down, **MikroTik sees Local** → only the link failed: alert, do nothing.
   - MikroTik **unreachable** → whole site down (customers offline anyway): alert, do nothing.
   - Tunnel down **and** MikroTik confirms Local unreachable for **3 consecutive minutes** → take over.
4. Takeover (idempotent script `promote-vps.sh`, also runnable by hand):
   1. Drain the accounting buffer into the replica's own database once replication is stopped
      (`STOP SLAVE; RESET SLAVE ALL`, then `read_only=OFF`).
   2. Switch the `golden` site to direct mode.
   3. Start Golden app, web, queue, scheduler, NMS (with `olt.ovpn`) on the VPS; enable host crons.
   4. On the MikroTik: move the VPS entry to the top of `/radius`; set the static DNS entry
      `golden-disabled…` to `169.58.174.21`. Staff addresses don't change: `golden-vps` now serves the
      full app instead of the standby page.
   5. Alert: "Golden is now running on the VPS: use https://golden-vps.nepalairlink.com".
5. **Fencing the Local server.** Its stack is started by `golden-role-guard.service` instead of plain
   `restart: unless-stopped` for app/web/queue/scheduler/NMS/FreeRADIUS. On boot (and every minute)
   the guard reads `/radius` order from the MikroTik on the LAN:
   - Local first → it is primary: start/keep everything, write `role=primary` to `/data/golden_billing/role`.
   - VPS first → it was replaced: stop app/jobs/NMS/FreeRADIUS, set MariaDB `read_only=ON`, write
     `role=fenced`, alert. It never takes writes again until the planned fail-back.
   - MikroTik unreachable → keep the last known role from the marker; never promote itself.

### 6a. MikroTik access for automation

A dedicated RouterOS user group `golden-ha` with only `api`, `read`, `write` on `/radius` and
`/ip dns static` (enforced by a policy script/allow-list, no other menus), login allowed only from
`169.58.174.21` and `172.16.17.17`. First automated write to the router: every change is logged and
the config is exported before each takeover.

### 6b. Automatic re-sync of a fenced Local server (from the VPS database)

When the Local server comes back after a takeover its database is behind in two ways: it misses
everything written on the VPS since the takeover, and it may hold a few seconds of writes the VPS
never received (committed just before the crash, not yet replicated). Because of that extra tail the
two GTID histories differ, so it cannot simply start replicating from the VPS.

As soon as the role guard has fenced the Local server **and** the tunnel is up, `golden-resync.sh`
on the Local server runs automatically (the Local server stays read-only throughout, so this is safe):

1. **Rescue the lost tail.** Read the GTID position the VPS took over from (recorded by
   `promote-vps.sh` on the VPS) and the Local `gtid_binlog_pos`; extract the Local-only transactions
   with `mariadb-binlog` into `/data/backups/golden/orphaned-<timestamp>.sql` and alert a human to
   review it (typically a recharge or a customer edit; accounting is resent by the MikroTik).
2. **Re-seed from the VPS database.** Dump `airlink_golden` on the VPS
   (`--single-transaction --gtid`), stream it through the tunnel, restore into the Local MariaDB
   (`role=resyncing` in the marker while this runs).
3. **Replicate VPS → Local.** Start GTID replication with the VPS as source. The Local server is now a
   current read-only standby of the VPS (`role=standby`), so a VPS failure in this period is covered.

Only the switch back is manual (6c), to avoid flapping.

### 6c. Planned fail-back to the Local server (manual, started from the UI)

Started by an admin with the **Switch to Local server** button (6e); carried out by the host agent
(6d). The VPS is never writable once step 3 starts:

| Step | Action | VPS state |
|---|---|---|
| 1 | Staff UI on the VPS into maintenance mode ("Switching servers, back in a few minutes"); queue, scheduler, NMS and host crons stopped | UI closed, jobs off |
| 2 | VPS `golden` site to **buffered mode** pointing at the Local server: logins continue from the VPS database, accounting goes to the detail file | no RADIUS writes to the DB |
| 3 | VPS MariaDB `read_only=ON` | **nothing writable** |
| 4 | Wait until the Local standby has applied every change (GTID equal, lag 0; timeout 5 min) | read-only |
| 5 | Local: stop replication, `read_only=OFF`. VPS: becomes a replica of Local. MikroTik: Local entry back to the top of `/radius`, DNS entries back to `172.16.17.17` | replica of Local |
| 6 | Local stack started (the role guard now sees Local first and writes `role=primary`); the VPS accounting buffer from step 2 drains into Local | normal secondary |
| 7 | Checks: staff login, a customer login on Local, expired page; result recorded | — |

**Failure handling:** if any of steps 1–5 fails, the agent stops, undoes what it did in reverse order
(MikroTik back, VPS `read_only=OFF`, direct mode, jobs and UI back), leaves the VPS as primary and
reports the error. There is never a moment with two writable databases or none left running.

### 6d. Host agent `golden-ha-agent` (both servers)

The UI never performs a switch itself (a switch stops the app it runs in). Same pattern as the
existing RADIUS restart trigger (`RADIUS_RESTART_TRIGGER_PATH`):

- The app writes a request file `ha-request.json` (`{action, requested_by, requested_at, nonce}`) to
  a volume shared with the host, e.g. `/data/golden_billing/ha/` on the Local server and the
  equivalent on the VPS.
- `golden-ha-agent` (systemd path unit + service, root, on each server) picks the request up, checks
  it is still allowed (the same preflight as the UI, re-evaluated on the host), runs
  `failback-to-local.sh` or `promote-vps.sh`, and writes progress and the result to
  `ha-status.json` plus an append-only `ha-history.log`.
- One request at a time (lock file); a request older than 2 minutes is ignored.
- The agent also publishes the live state for the UI every 30 s to `ha-state.json`: role of each
  server, replication lag, tunnel up, MikroTik reachable, `/radius` order, last takeover time,
  orphaned-write files and whether each was marked reviewed.

### 6e. Settings → High Availability (frontend)

New admin-only page under **Settings**, next to Deployment Guide. Shown on whichever server is
primary.

```
High Availability
─────────────────────────────────────────────────────────────
 Primary: VPS (since 21 Dec 14:05, automatic takeover)
 Local server: STANDBY · replication lag 0 s · tunnel up
 MikroTik: reachable · RADIUS order: VPS, Local
 Saved writes to review: orphaned-20261221-1402.sql  [Mark reviewed]

 [ Switch to Local server ]     [ Take over now ] (disabled: VPS is primary)

 History
 21 Dec 14:05  Automatic takeover (Local unreachable 3 min, MikroTik confirmed)
 21 Dec 14:31  Local re-synced from VPS, now standby
─────────────────────────────────────────────────────────────
```

- **Switch to Local server** (fail-back, 6c): enabled only when the VPS is primary, the Local server is
  `role=standby` with lag 0, the tunnel is up, the MikroTik is reachable and every orphaned-write file
  is marked reviewed. Otherwise disabled with the reason shown.
- **Take over now** (planned VPS takeover, e.g. Local maintenance): enabled only when the Local server
  is primary and the VPS replica is current; runs the same `promote-vps.sh` as the automatic
  takeover, after first putting the Local UI into maintenance and the Local database `read_only=ON`
  so no write is lost.
- Both buttons: confirmation dialog that requires typing `SWITCH TO LOCAL` / `TAKE OVER` and a fresh
  2FA code; the request is logged with the admin's name.
- After pressing, the page shows "Switch started; the system moves to the other server in about
  5 minutes" (the current UI goes into maintenance); the outcome appears in History on the new primary.
- **Mark reviewed** on an orphaned-write file records who reviewed it; the file can be downloaded
  from the page.
- Permission: admin role plus a new permission `manage_high_availability`.

### 7. Backups

- Local: nightly `mariadb-dump --single-transaction` → `/data/backups/golden/`, 14 days
  (`deploy/backup-golden-db.sh`).
- Off-site: the VPS dumps **from the replica** nightly and uploads to Google Drive as today
  (`backup-tenant-db.sh golden`); the Local server has no internet.

### 8. Logs and growth

- FreeRADIUS `radius.log` and `detail`: logrotate daily, compressed, 30 days (both servers).
- `radacct`: schedule the existing archive/rollup monthly on the primary.
- `radpostauth`, `metrics`: 90-day retention job on the primary.

### 9. Migration plan: VPS → Local server (one night, lossless)

Customers stay online throughout (logins keep working from the VPS while data moves). Staff freeze
about 60–90 min in the 01:00–04:00 NPT window. Until the go/no-go point the VPS database is untouched.

**Phase 1 – prepare (week before, no customer impact):** public IP for the Local server (NAT or
`eno2`, open decision 1) with the firewall limits of section 0, Cloudflare Origin Certificate,
Cloudflare record `golden-vps.nepalairlink.com` → VPS with its nginx block and standby page;
outbound Local → VPS; tunnel with forwards 3307/2223, stable 24 h; VPS RAM ~16 GB + disk; restricted MikroTik
user and a full router export; Docker on `/data` on the Local server; HA pieces built and deployed
switched off (role guard, agent, watcher, replication config, HA page, expired page in the web
container); shared FreeRADIUS rebuilt with both Golden site variants, VPS left in direct mode (test
logins for all three tenants); check OLT reachability from the Local server; announce the freeze.

**Phase 2 – rehearse (1–2 nights before):** dump the VPS database (~480 MB) and NAS list, restore on
the Local server, time every step, start without jobs, compare row counts of the main tables, log in
through the tunnel URL, then wipe the copy.

**Phase 3 – cutover night (T = freeze start):**

| Time | Step | Check |
|---|---|---|
| T−30 | Tunnel up, fresh off-site backup, MikroTik export, Local healthy, staff told | all green else postpone |
| T+0 | Freeze: VPS staff UI maintenance; stop Golden queue/scheduler/NMS; disable CPE timer + optical cron on the VPS | no Golden jobs on VPS |
| T+5 | VPS Golden RADIUS → buffered, replay target = Local DB | test login OK; buffer grows; no new VPS `radacct` rows |
| T+10 | Consistent dump (with GTID position) + NAS list, copied through the tunnel | checksums match |
| T+20 | Local: replace DB with the dump; NAS list into Local RADIUS; trusted router address | restore clean |
| T+35 | Start Local stack without jobs; compare row counts; staff UI via tunnel URL | counts match |
| T+40 | **Go / no-go** (Local has taken no writes yet) | decision recorded |
| T+42 | Enable buffer replay into the Local DB | buffer empty; open sessions match |
| T+45 | MikroTik: Local RADIUS #1, VPS #2 (1.5 s); router LAN address in Local RADIUS; DNS `golden-disabled…` → 172.16.17.17; walled garden allows both | test login answered by Local; expired page loads |
| T+50 | Start jobs on Local (queue, scheduler, NMS, CPE/optical) | scheduler ticks; OLTs up |
| T+55 | Cloudflare: `golden.nepalairlink.com` → Local public IP (proxied); `golden-vps` already → VPS | staff UI over https from outside, served by Local |
| T+60 | VPS DB becomes the replica (fresh Local dump, start replication, `read_only=ON`); stop Golden UI/web on VPS | lag 0 |
| T+80 | Enable role guard (Local) and takeover watcher (VPS); end freeze | HA page: Local primary, VPS standby |

**Rollback:** before T+40 – re-point the buffer replay to the VPS DB and drain it, VPS RADIUS back to
direct, restart VPS jobs/UI, stop Local (no data at risk). T+40–T+60 – VPS back to RADIUS #1, stop
Local jobs, dump Local and restore on the VPS (it holds the drained accounting), restart VPS in direct
mode. After T+60 – no rollback; use the designed takeover.

**Phase 4 – verify and drill:** same night: online count vs open sessions, accounting arriving on
Local, test recharge, expired test customer, CPE/optical ran, backups ran. Next morning: staff checks,
lag ≈ 0. Drills (a) stop Local RADIUS 10 min, (b) cut only the tunnel → no takeover, (c) power off
Local → takeover ~4 min, power on → fence, orphan save, re-sync, standby, (d) switch back from the HA
page; (c) and (d) in the 01:00–04:00 window.

**Phase 5 – clean up after 7 quiet days:** remove the old expired-page vhost and the Golden CPE timer /
optical cron from the VPS host; keep the VPN as admin fallback; prune old test images; update the
in-app Deployment Guide (deploys via the tunnel).

### 10. VPS capacity

During a takeover the VPS runs all of Golden (≈5,000 customers) next to Mera and Annapurna. Today it
has 7.8 GB RAM with 6.1 GB used and a 79%-full disk. Before go-live: **upgrade to ~16 GB RAM and add
disk** (Golden replica + binlogs + RADIUS logs), and size MariaDB's buffer pool for Golden at about
2 GB.

## Decided (2026-12-21)

- Everything runs on the Local server; when it is down **the VPS takes over everything automatically**.
- The Golden MikroTik is the referee for takeover and the record of who is primary.
- One-way async replication; semi-sync not adopted.
- Path between servers: Local outbound to the VPS, reverse SSH tunnel; VPN as fallback only.
- MikroTik `/radius`: Local primary, VPS secondary, 1.5 s timeout.
- Expired-customer page served by whichever server is primary.
- All Local-server state on `/data`.
- Two fixed staff addresses: `golden.nepalairlink.com` → Local server, `golden-vps.nepalairlink.com`
  → VPS (standby page until a takeover); no DNS changes on takeover.
- reCAPTCHA off on the Local server until it has internet; re-enable once its public IP is live.
- Rebuilding the shared `airlink-prod-freeradius` on the VPS (built from `/home/airlink_mera`) to add
  the Golden buffered/direct site variants is **approved**, accepting a ~10–30 s RADIUS interruption
  for Mera, Annapurna and Golden. Window: low traffic, 01:00–04:00 NPT (builder's call within that);
  the change is committed in both repos.
- Fail-back is manual but started from **Settings → High Availability** (with a **Take over now**
  button for planned VPS takeovers); a host agent carries it out, and the VPS is read-only during it.

## Open decisions (owner: user)

1. How the Local server gets its public IP: 1:1 NAT of a spare `182.93.80.176/29` address on the
   Golden MikroTik (preferred), or `eno2` with a separate ISP address. Needs: whether a spare address
   exists in that block.

## Left to the builder

- Exact MariaDB config drop-ins and compose mounts on each server.
- The FreeRADIUS buffered/direct site variants and `sql_golden_primary`.
- Host firewall rules on the Local server (1812/1813 from the MikroTik LAN address; 80 from the
  LAN/walled garden).
- Alert channel for `golden-ha-watch`, the replication monitor and the role guard.
- Whether the NMS on the Local server reaches the OLTs on the LAN (`172.16.16.0/24`) or needs `olt.ovpn`.
