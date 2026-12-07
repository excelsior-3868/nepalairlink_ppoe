# GenieACS pilot (TR-069 ACS)

Manages ONT WiFi password / reboot over TR-069. Pilot only: ~520 MB RAM total (limits set in the compose file).

```bash
cd deploy/genieacs
echo "GENIEACS_JWT_SECRET=$(head -c 32 /dev/urandom | base64 | tr -dc A-Za-z0-9 | head -c 40)" > .env && chmod 600 .env
docker compose -f docker-compose.genieacs.yml up -d --build
```

| Port | Service | Bound to |
|---|---|---|
| 7547 | CWMP (ONTs connect here) | 127.0.0.1 |
| 7557 | NBI (REST API for the billing app) | 127.0.0.1 |
| 7567 | file server | 127.0.0.1 |
| 3000 | admin UI | 127.0.0.1 (`ssh -L 3000:127.0.0.1:3000 <host>`) |

**Not exposed on purpose.** Docker-published ports bypass UFW. Before pointing ONTs at it, expose 7547 only
(e.g. publish it and restrict the source with an iptables `DOCKER-USER` rule to the ONTs' egress NAT address),
and set ACS username/password on the ONT/OLT profile. Keep 7557/3000 private.

UI has no login yet (no users in Mongo); it is localhost-only. Create an admin user before any wider exposure.
