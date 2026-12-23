#!/bin/bash
# Airlink v3.0 — FreeRADIUS entrypoint.
# Seeds the shared clients.conf (only if the volume is empty), starts a
# background watcher that reloads FreeRADIUS when the app touches the
# restart-trigger file, then execs freeradius in the foreground.
set -euo pipefail

SHARED_DIR="${RADIUS_SHARED_DIR:-/var/lib/airlink-radius}"
CLIENTS_CONF="${SHARED_DIR}/clients.conf"
TRIGGER_FILE="${SHARED_DIR}/.restart-trigger"

mkdir -p "${SHARED_DIR}"

if [ ! -f "${CLIENTS_CONF}" ]; then
    echo "[freeradius] Seeding ${CLIENTS_CONF} (first run on this volume)..."
    cp /etc/freeradius/clients.conf.seed "${CLIENTS_CONF}"
fi

# Per-tenant SQL module, virtual server and clients file, all driven by the
# environment (RADIUS_TENANTS / TENANT_* — see render-tenants.sh). Each tenant
# owns a separate clients file on the shared volume, $INCLUDEd via
# tenants-clients.inc, so apps never write the same file and their block-name
# sequences can never collide. Exits non-zero, naming the variable, if a
# required setting is missing. Existing clients files are never overwritten.
/usr/local/bin/render-tenants.sh

touch "${TRIGGER_FILE}"
chown -R freerad:radiusweb "${SHARED_DIR}"
chmod 660 "${CLIENTS_CONF}" "${TRIGGER_FILE}" "${SHARED_DIR}"/clients-*.conf 2>/dev/null || true
chown freerad:freerad /etc/freeradius/tenants-clients.inc /etc/freeradius/mods-enabled/sql_* /etc/freeradius/sites-enabled/* 2>/dev/null || true

# No wait for a database here: every SQL module connects lazily (pool start = 0),
# so FreeRADIUS starts and serves whichever tenant databases are reachable.

# Watch the trigger file the app touches after editing clients.conf
# (ClientsConfService::requestRestart) and HUP radiusd (pid 1) to reload —
# same job the host's freeradius-restart-watch.path systemd unit used to do.
(
    last=""
    seen_once=""
    while true; do
        cur="$(stat -c %Y "${TRIGGER_FILE}" 2>/dev/null || echo "")"
        if [ -n "${cur}" ] && [ "${cur}" != "${last}" ]; then
            last="${cur}"
            if [ -n "${seen_once}" ]; then
                echo "[freeradius] clients.conf changed — reloading (HUP)."
                kill -HUP 1 2>/dev/null || true
            fi
            seen_once=1
        fi
        sleep 2
    done
) &

exec freeradius -f
