# GenieACS pilot (TR-069 ACS)

Manages ONT WiFi password / reboot over TR-069. Pilot only: ~520 MB RAM total (limits set in the compose file).

```bash
cd deploy/genieacs
echo "GENIEACS_JWT_SECRET=$(head -c 32 /dev/urandom | base64 | tr -dc A-Za-z0-9 | head -c 40)" > .env && chmod 600 .env
docker compose -f docker-compose.genieacs.yml up -d --build
```

| Port | Service | Bound to |
|---|---|---|
| 7547 | CWMP (ONTs connect here) | 0.0.0.0, but only 182.93.80.178 (the NAS) is allowed through |
| 7557 | NBI (REST API for the billing app) | 127.0.0.1 |
| 7567 | file server | 127.0.0.1 |
| 3000 | admin UI | 127.0.0.1 (`ssh -L 3000:127.0.0.1:3000 <host>`) |

**CWMP exposure.** Docker-published ports bypass UFW INPUT, so 7547 is restricted in `DOCKER-USER`
(persisted in `/etc/ufw/after.rules`, next to the existing port-8000 rule):

```
-A DOCKER-USER -i eth0 -p tcp -m conntrack --ctorigdstport 7547 --ctdir ORIGINAL ! -s 182.93.80.178 -j DROP
```

If ONTs egress from a different address, add it (`! -s` takes one address; use an ipset or a second ACCEPT rule above it).
IPv6 is blocked by ufw6 (INPUT policy DROP, no rule for 7547). Keep 7557/3000/7567 on 127.0.0.1.
Set an ACS username/password on the OLT TR-069 profile; the UI has no login yet (localhost-only) - create an admin before widening access.

## ACS credentials (ONT -> ACS)
Username/password live in `.env` (`GENIEACS_ACS_USER`, `GENIEACS_ACS_PASS`, git-ignored). They are enforced by the
GenieACS config key `cwmp.auth`, stored in Mongo (persisted in the `genieacs_mongo` volume). Re-apply after a fresh volume:

```bash
. ./.env
docker exec -e U="$GENIEACS_ACS_USER" -e P="$GENIEACS_ACS_PASS" genieacs-mongo mongosh --quiet genieacs --eval \
 'db.config.updateOne({_id:"cwmp.auth"},{$set:{value:`AUTH("${process.env.U}", "${process.env.P}")`}},{upsert:true})'
```
Use the same user/password in the OLT `tr069-server-profile`. Test: an Inform without/with wrong digest gets 401; correct gets 200
(GenieACS ties the digest nonce to a session cookie, so a naive `curl --digest` test returns 400 "Invalid session").

## Accessing the admin UI
The UI listens on 127.0.0.1:3000 of the server only. From your PC:

```bash
ssh -L 3000:127.0.0.1:3000 <user>@169.58.174.21     # keep this session open
# then browse to http://localhost:3000
```
Login: `GENIEACS_UI_USER` / `GENIEACS_UI_PASS` in `deploy/genieacs/.env` (random password; `grep GENIEACS_UI deploy/genieacs/.env` on the server).
First-run seed (admin role, permissions, default presets/provisions, device page layout) was done via `POST /init`;
the default `admin/admin` it creates was replaced immediately (PBKDF2-SHA512, 10000 iterations, 128 bytes, hex, random salt).
