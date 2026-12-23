#!/bin/bash
# Airlink v3.0 — render per-tenant FreeRADIUS config from environment settings.
#
# Renders, for every tenant in RADIUS_TENANTS (or the single tenant named by
# RADIUS_VIRTUAL_SERVER when RADIUS_TENANTS is unset):
#   mods-enabled/sql_<tenant>   from templates/sql_tenant.tmpl
#   sites-enabled/<tenant>      from sites-enabled/default via gen-tenant-site.sh
#   <shared>/<clients file>     from templates/clients_tenant.seed.tmpl,
#                               ONLY if that file does not exist yet
#   tenants-clients.inc         $INCLUDE line per clients file (read by clients.conf)
#
# Settings for tenant <id> (upper-cased in the variable name, e.g. TENANT_ALLINONE_DB_HOST):
#   required:  TENANT_<ID>_DB_HOST  TENANT_<ID>_DB_NAME  TENANT_<ID>_DB_USER
#              TENANT_<ID>_DB_PASS  TENANT_<ID>_CLIENTS_CONF_NAME
#   required only when the clients file has to be seeded (first run):
#              TENANT_<ID>_DOCKER_SUBNET  TENANT_<ID>_DOCKER_SECRET
#   optional:  TENANT_<ID>_SQL_MODULE (default sql_<id>)  TENANT_<ID>_DOCKER_CLIENT (default <id>_docker)
# With exactly ONE tenant the unprefixed names also work: TENANT_DB_HOST, TENANT_DB_NAME,
# TENANT_DB_USER, TENANT_DB_PASS, RADIUS_CLIENTS_CONF_NAME, TENANT_DOCKER_SUBNET, TENANT_DOCKER_SECRET,
# TENANT_SQL_MODULE, TENANT_DOCKER_CLIENT. The prefixed name wins when both are set.
#
# A missing required setting stops startup with a message naming the variable.
# Values are never printed. Never overwrites an existing clients file.
set -euo pipefail

FR_ETC="${FR_ETC:-/etc/freeradius}"
SHARED_DIR="${RADIUS_SHARED_DIR:-/var/lib/airlink-radius}"
TEMPLATE_DIR="${TEMPLATE_DIR:-${FR_ETC}/templates}"
GEN_SITE="${GEN_SITE:-/usr/local/bin/gen-tenant-site.sh}"
MARK="# airlink-generated"

die() { echo "[freeradius] ERROR: $*" >&2; exit 1; }

# Replace every @NAME@ in a template with the matching RT_<NAME> environment value.
# awk + index/substr, not sed/bash substitution: values may contain & \ / | $.
render() {
  awk '
    function repl(s, from, to,   out, i) {
      out = ""
      while ((i = index(s, from)) > 0) { out = out substr(s, 1, i - 1) to; s = substr(s, i + length(from)) }
      return out s
    }
    BEGIN { n = split("TENANT SQL_MODULE DB_HOST DB_NAME DB_USER DB_PASS CLIENTS_FILE DOCKER_CLIENT DOCKER_SUBNET DOCKER_SECRET", k, " ") }
    { line = $0; for (j = 1; j <= n; j++) line = repl(line, "@" k[j] "@", ENVIRON["RT_" k[j]]); print line }
  ' "$1"
}

# Escape for a FreeRADIUS double-quoted string. Reject what cannot be escaped safely.
fr_quote() {
  case "$1" in *$'\n'*|*$'\r'*) die "$2 contains a line break";; esac
  case "$1" in *'${'*) die "$2 contains '\${', which FreeRADIUS would expand";; esac
  local v="${1//\\/\\\\}"; printf '%s' "${v//\"/\\\"}"
}

# ---- tenant list ----------------------------------------------------------
tenants_raw="${RADIUS_TENANTS:-}"
if [ -z "$tenants_raw" ]; then
  [ -n "${RADIUS_VIRTUAL_SERVER:-}" ] || die "set RADIUS_TENANTS (comma list) or RADIUS_VIRTUAL_SERVER (single tenant): no tenant is configured"
  tenants_raw="$RADIUS_VIRTUAL_SERVER"
fi
IFS=',' read -r -a TENANTS <<<"${tenants_raw// /}"
[ "${#TENANTS[@]}" -gt 0 ] || die "RADIUS_TENANTS is empty"
single=""; [ "${#TENANTS[@]}" -eq 1 ] && single=1

declare -A seen=()
errors=()
for t in "${TENANTS[@]}"; do
  [[ "$t" =~ ^[a-z][a-z0-9_]*$ ]] || { errors+=("tenant id '$t' must match ^[a-z][a-z0-9_]*\$ (lower-case letters, digits, _)"); continue; }
  case "$t" in default|inner-tunnel|inner_tunnel|sql) errors+=("tenant id '$t' is reserved");; esac
  [ -z "${seen[$t]:-}" ] || errors+=("tenant id '$t' listed twice"); seen[$t]=1
done
[ "${#errors[@]}" -eq 0 ] || { printf '[freeradius] ERROR: %s\n' "${errors[@]}" >&2; exit 1; }

# get <ID> <FIELD> [<single-tenant fallback var>] -> value on stdout, empty if unset
get() {
  local id="${1^^}" f="$2" fb="${3:-TENANT_$2}" v p="TENANT_${1^^}_$2"
  v="${!p:-}"
  if [ -z "$v" ] && [ -n "$single" ]; then v="${!fb:-}"; fi
  printf '%s' "$v"
}
needed_name() { local id="${1^^}" f="$2" fb="${3:-TENANT_$2}"; if [ -n "$single" ]; then echo "TENANT_${id}_$f (or $fb)"; else echo "TENANT_${id}_$f"; fi; }

# ---- validate everything first (all problems reported together) -------------
for t in "${TENANTS[@]}"; do
  for f in DB_HOST DB_NAME DB_USER DB_PASS; do
    [ -n "$(get "$t" "$f")" ] || errors+=("tenant '$t': required setting $(needed_name "$t" "$f") is not set")
  done
  cf="$(get "$t" CLIENTS_CONF_NAME RADIUS_CLIENTS_CONF_NAME)"
  if [ -z "$cf" ]; then errors+=("tenant '$t': required setting $(needed_name "$t" CLIENTS_CONF_NAME RADIUS_CLIENTS_CONF_NAME) is not set")
  else
    [[ "$cf" =~ ^[A-Za-z0-9._-]+\.conf$ ]] && [ "$cf" != clients.conf ] || errors+=("tenant '$t': clients file '$cf' must be a plain *.conf file name other than clients.conf")
  fi
done
# Two tenants must never share a clients file (they would write each other's NAS list).
declare -A cf_owner=()
for t in "${TENANTS[@]}"; do
  cf="$(get "$t" CLIENTS_CONF_NAME RADIUS_CLIENTS_CONF_NAME)"; [ -n "$cf" ] || continue
  [ -z "${cf_owner[$cf]:-}" ] || errors+=("tenants '${cf_owner[$cf]}' and '$t' use the same clients file '$cf'")
  cf_owner[$cf]="$t"
done
# Seeding needs subnet + secret, but only when the clients file is missing.
for t in "${TENANTS[@]}"; do
  cf="$(get "$t" CLIENTS_CONF_NAME RADIUS_CLIENTS_CONF_NAME)"; [ -n "$cf" ] || continue
  if [ ! -f "${SHARED_DIR}/${cf}" ]; then
    for f in DOCKER_SUBNET DOCKER_SECRET; do
      [ -n "$(get "$t" "$f")" ] || errors+=("tenant '$t': ${SHARED_DIR}/${cf} does not exist yet, so $(needed_name "$t" "$f") is required to seed it")
    done
  fi
done
[ "${#errors[@]}" -eq 0 ] || { printf '[freeradius] ERROR: %s\n' "${errors[@]}" >&2; echo "[freeradius] ERROR: refusing to start with an incomplete tenant configuration" >&2; exit 1; }

# ---- clean previously generated files (a restart re-renders from scratch) ---
for d in "${FR_ETC}/mods-enabled" "${FR_ETC}/sites-enabled"; do
  for f in "$d"/*; do
    [ -f "$f" ] && [ ! -L "$f" ] && head -n1 "$f" | grep -qxF "$MARK" && rm -f "$f"
  done
done

mkdir -p "${SHARED_DIR}"
inc="${FR_ETC}/tenants-clients.inc"
{ echo "$MARK"; } > "$inc"

for t in "${TENANTS[@]}"; do
  export RT_TENANT="$t"
  export RT_SQL_MODULE="$(get "$t" SQL_MODULE)";       [ -n "$RT_SQL_MODULE" ] || RT_SQL_MODULE="sql_${t}"; export RT_SQL_MODULE
  export RT_DOCKER_CLIENT="$(get "$t" DOCKER_CLIENT)"; [ -n "$RT_DOCKER_CLIENT" ] || RT_DOCKER_CLIENT="${t}_docker"; export RT_DOCKER_CLIENT
  [[ "$RT_SQL_MODULE" =~ ^[a-z][a-z0-9_]*$ ]] || die "tenant '$t': SQL module name '$RT_SQL_MODULE' is not [a-z][a-z0-9_]*"
  [[ "$RT_DOCKER_CLIENT" =~ ^[A-Za-z][A-Za-z0-9_]*$ ]] || die "tenant '$t': Docker client name is not [A-Za-z][A-Za-z0-9_]*"
  RT_DB_HOST="$(fr_quote "$(get "$t" DB_HOST)" "tenant '$t' DB host")"; export RT_DB_HOST
  RT_DB_NAME="$(fr_quote "$(get "$t" DB_NAME)" "tenant '$t' DB name")"; export RT_DB_NAME
  RT_DB_USER="$(fr_quote "$(get "$t" DB_USER)" "tenant '$t' DB user")"; export RT_DB_USER
  RT_DB_PASS="$(fr_quote "$(get "$t" DB_PASS)" "tenant '$t' DB password")"; export RT_DB_PASS
  RT_CLIENTS_FILE="$(get "$t" CLIENTS_CONF_NAME RADIUS_CLIENTS_CONF_NAME)"; export RT_CLIENTS_FILE

  render "${TEMPLATE_DIR}/sql_tenant.tmpl" > "${FR_ETC}/mods-enabled/${RT_SQL_MODULE}"
  "$GEN_SITE" "$t" "$RT_SQL_MODULE" "${FR_ETC}/sites-enabled/default" "${FR_ETC}/sites-enabled/${t}" >/dev/null
  sed -i "1i ${MARK}" "${FR_ETC}/sites-enabled/${t}"
  echo "[freeradius] tenant '${t}': module ${RT_SQL_MODULE} -> $(get "$t" DB_HOST)/$(get "$t" DB_NAME), clients ${RT_CLIENTS_FILE}"

  target="${SHARED_DIR}/${RT_CLIENTS_FILE}"
  if [ ! -f "$target" ]; then
    echo "[freeradius] Seeding ${target} (first run on this volume)..."
    RT_DOCKER_SUBNET="$(fr_quote "$(get "$t" DOCKER_SUBNET)" "tenant '$t' Docker subnet")" \
    RT_DOCKER_SECRET="$(fr_quote "$(get "$t" DOCKER_SECRET)" "tenant '$t' Docker secret")" \
      render "${TEMPLATE_DIR}/clients_tenant.seed.tmpl" > "${target}.tmp.$$"
    mv "${target}.tmp.$$" "$target"
  fi
  echo "\$INCLUDE ${target}" >> "$inc"
done
unset RT_DB_PASS RT_DOCKER_SECRET
