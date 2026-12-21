# Golden "account disabled" captive portal

**The vhost now lives in the web container** (`docker/web/templates/default.conf.template`, a second
server block for `golden-disabled.nepalairlink.com`), so it runs wherever `web` runs. It talks
FastCGI to `app` directly and sets `X-Portal-Secret/Peer/XFF` itself; client request headers are not
passed on that location. `PORTAL_SECRET` (same value Laravel reads) is passed to `web` as an env var;
empty means the portal answers 503. `PORTAL_SECRET` must be alphanumeric (e.g. `openssl rand -hex 32`): `"`, `\`, `$` or `;` break the rendered nginx config. While `/ha/maintenance` exists the portal also answers 503.
The host vhost file below (`golden-disabled.nepalairlink.com.conf`) and its secret include stay in
place until the runbook's clean-up step; they are the legacy path and no longer needed once DNS /
port 80 reach the web container.

**`PORTAL_TRUSTED_PEERS` must include the MikroTik's address as seen by the container.** The
container sees the TCP peer, which is the NAS source address (or a docker-NAT address if traffic
reaches it through a published port), not necessarily the public address listed below. Check
`X-Portal-Peer` in a Laravel log line and add that address.

Expired PPPoE subscribers (restricted profile, pool 10.100.32.0/21) see a page with their
customer ID, service name, package and amount due, like an ISP "disabled" page.

```
subscriber 10.100.32.x --http--> NAS web proxy :8080 (adds X-Forwarded-For)
  --> http://golden-disabled.nepalairlink.com/expired   (web container, vhost in docker/web/templates/)
  --> fastcgi app:9000, REQUEST_URI /api/portal/expired  (Laravel)
  --> live radacct session on that IP -> pppoe_customers -> page
```

Code: `backend/app/Http/Controllers/ExpiredPortalController.php`,
`backend/app/Services/Portal/ExpiredCustomerResolver.php`,
`backend/resources/views/portal/expired.blade.php`.

## 1. DNS (Cloudflare)
`golden-disabled.nepalairlink.com` A `169.58.174.21`, **DNS only (grey cloud)**.
Proxied (orange), Cloudflare forces https and the NAS proxy cannot fetch the page.
Check: `dig +short golden-disabled.nepalairlink.com` must print `169.58.174.21`.

## 2. Billing server
```bash
# shared secret between host nginx and Laravel
S=$(openssl rand -hex 32)
printf 'set $portal_secret "%s";\n' "$S" > /etc/nginx/airlink-portal-golden.secret
chmod 600 /etc/nginx/airlink-portal-golden.secret
cat >> /home/airlink_golden/.env <<EOF
PORTAL_SECRET=$S
PORTAL_TRUSTED_PEERS=182.93.80.178,111.119.46.2
PORTAL_CLIENT_CIDRS=10.100.32.0/21
PORTAL_COMPANY_NAME=Golden Hub
EOF

cp deploy/portal/golden-disabled.nepalairlink.com.conf /etc/nginx/sites-enabled/
nginx -t && systemctl reload nginx

docker compose -p airlink3-golden -f docker-compose.golden.yml up -d --build app
```
`PORTAL_TRUSTED_PEERS` = the NAS's public source addresses (Subisu and NDS uplinks; same as its
RADIUS client entries). Only their X-Forwarded-For is believed, and only its last entry.

## 3. NAS (MikroTik, golden CCR2116)
The redirect must send the portal request itself through the web proxy too, or the server
never learns the subscriber's address.
```routeros
# HTTP to the portal also goes through the proxy (drop the !PORTAL_WHITELIST exclusion)
/ip firewall nat set [find comment="Expired PPPoE: redirect HTTP to captive portal"] !dst-address-list

# Proxy: let the portal through, send everything else to it
/ip proxy access
add dst-host=golden-disabled.nepalairlink.com action=allow comment="Portal" place-before=0
set [find comment="Serve expired notice HTML for all other HTTP"] action=redirect \
    action-data="golden-disabled.nepalairlink.com/expired"
# OS connectivity checks (captive.apple.com, gstatic, msftconnecttest...) currently point at
# the router's static page: point them at the portal, and retire the static page too.
set [find action-data="expired.notice/"] action-data="golden-disabled.nepalairlink.com/expired"
set [find dst-host=expired.notice] action=redirect action-data="golden-disabled.nepalairlink.com/expired"

# Paying subscribers share the NAS's public IPs: stop them reaching the portal directly,
# where they could send a forged X-Forwarded-For.
/ip firewall filter add chain=forward src-address=10.100.0.0/19 dst-address=169.58.174.21 \
    protocol=tcp dst-port=80 action=reject reject-with=tcp-reset \
    comment="Portal: no direct http from paying subscribers" place-before=0
```
## Rollback
NAS: restore `!PORTAL_WHITELIST` on the NAT rule; set the `expired.notice` and catch-all proxy
rules back to `action=deny`, and the connectivity-check rules back to
`action-data="expired.notice/"`; remove the two "Portal" rules. The router's own static notice
(webproxy/error.html, kept as is) is back.
