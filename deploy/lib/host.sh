# Host provisioning: system packages and the .env file.

APT_PACKAGES="ca-certificates curl git ufw fail2ban rclone python3 python3-pymysql python3-cryptography cron openssl gzip"
DOCKER_PACKAGES="docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin"

install_packages() {
  run apt-get update -y
  run env DEBIAN_FRONTEND=noninteractive apt-get install -y $APT_PACKAGES

  if ! docker compose version >/dev/null 2>&1; then
    run install -m 0755 -d /etc/apt/keyrings
    run curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
    run chmod a+r /etc/apt/keyrings/docker.asc
    run bash -c 'echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu $(. /etc/os-release && echo $VERSION_CODENAME) stable" > /etc/apt/sources.list.d/docker.list'
    run apt-get update -y
    run env DEBIAN_FRONTEND=noninteractive apt-get install -y $DOCKER_PACKAGES
  fi
  run systemctl enable --now docker cron
  run timedatectl set-timezone Asia/Kathmandu
}

# Output order of .env; keys not listed here are appended after these.
ENV_KEYS=(APP_KEY DB_ROOT_PASSWORD DB_DATABASE DB_USERNAME DB_PASSWORD LEGACY_DB_DATABASE
  RADIUS_DOCKER_NETWORKS_SECRET GOLDEN_WEB_PORT PPPOE_USERNAME_PREFIX TOTP_ISSUER
  OPENVPN_USER OPENVPN_PASS OPENVPN_KEY_PASS
  RECAPTCHA_SITE_KEY RECAPTCHA_SECRET_KEY RECAPTCHA_MIN_SCORE NMS_SECRET_KEY NMS_VPN_CONFIG)

_read_kv() { # _read_kv FILE ARRAYNAME  — KEY=VALUE lines into an associative array
  local f="$1" line k v; local -n _arr="$2"
  [ -r "$f" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    [[ "$line" =~ ^[A-Za-z_][A-Za-z0-9_]*= ]] || continue
    k="${line%%=*}"; v="${line#*=}"
    v="${v#"${v%%[![:space:]]*}"}"
    case "$v" in
      \#*) v="" ;;                                          # value is only a comment
      \"*) v="${v#\"}"; v="${v%%\"*}" ;;                    # "quoted"
      \'*) v="${v#\'}"; v="${v%%\'*}" ;;                    # 'quoted'
      *)   v="${v%%[[:space:]]#*}"; v="${v%"${v##*[![:space:]]}"}" ;;   # strip " # comment"
    esac
    [ -n "$v" ] || continue                                 # empty means "not set"
    _arr["$k"]="$v"
  done < "$f"
}

write_env() {
  local envfile="$INSTALL_DIR/.env"
  declare -A existing=() given=() final=()
  _read_kv "$envfile" existing
  [ -n "$SECRETS_FILE" ] && { [ -r "$SECRETS_FILE" ] || die "cannot read secrets file $SECRETS_FILE"; _read_kv "$SECRETS_FILE" given; }

  local k
  for k in "${!given[@]}"; do
    case "${given[$k]}" in *CHANGE_ME*) die "secrets file still has a placeholder for $k: fill it in" ;; esac
  done
  for k in "${!existing[@]}"; do final["$k"]="${existing[$k]}"; done
  for k in "${!given[@]}"; do final["$k"]="${given[$k]}"; done
  # Keys that protect already-encrypted data: an existing value always wins.
  for k in APP_KEY NMS_SECRET_KEY; do [ -n "${existing[$k]:-}" ] && final["$k"]="${existing[$k]}"; done

  if [ -z "${final[RADIUS_DOCKER_NETWORKS_SECRET]:-}" ]; then
    if [ -t 0 ]; then
      read -r -s -p "RADIUS_DOCKER_NETWORKS_SECRET (tenant docker client secret): " v; echo >&2
      final[RADIUS_DOCKER_NETWORKS_SECRET]="$v"
    fi
    [ -n "${final[RADIUS_DOCKER_NETWORKS_SECRET]:-}" ] || die "missing RADIUS_DOCKER_NETWORKS_SECRET: put it in the --secrets file"
  fi
  # Tenant names come from the secrets file, never from a default.
  for k in TENANT_DB_HOST RADIUS_VIRTUAL_SERVER RADIUS_CLIENTS_CONF_NAME; do
    [ -n "${final[$k]:-}" ] || die "missing setting $k: add it to the --secrets file (see deploy/env-examples/golden.env.example)"
  done
  [ -n "${final[APP_KEY]:-}" ] || final[APP_KEY]="base64:$(openssl rand -base64 32)"
  [ -n "${final[DB_ROOT_PASSWORD]:-}" ] || final[DB_ROOT_PASSWORD]="$(openssl rand -hex 16)"
  [ -n "${final[NMS_SECRET_KEY]:-}" ] || log "warning: NMS_SECRET_KEY not set: OLT passwords already stored encrypted in the restored DB will not decrypt"

  final[DB_DATABASE]="${final[DB_DATABASE]:-airlink_golden}"
  final[DB_USERNAME]="${final[DB_USERNAME]:-airlink}"
  final[LEGACY_DB_DATABASE]="${final[LEGACY_DB_DATABASE]:-airlink_golden_legacy}"
  final[DB_PASSWORD]="airlink_pass"
  # What the FreeRADIUS container renders its SQL module from (render-tenants.sh).
  final[TENANT_DB_NAME]="${final[DB_DATABASE]}"
  final[TENANT_DB_USER]="${final[DB_USERNAME]}"
  final[TENANT_DB_PASS]="${final[DB_PASSWORD]}"
  final[TENANT_DOCKER_SECRET]="${final[RADIUS_DOCKER_NETWORKS_SECRET]}"
  final[TENANT_DOCKER_SUBNET]="${final[TENANT_DOCKER_SUBNET]:-172.30.0.0/16}"   # the fixed subnet of golden_link in docker-compose.local.yml
  final[GOLDEN_WEB_PORT]="${final[GOLDEN_WEB_PORT]:-80}"
  if [ "$ENABLE_JOBS" = 1 ]; then final[NMS_VPN_CONFIG]="/vpn/olt.ovpn"; else final[NMS_VPN_CONFIG]=""; fi

  if [ "$DRY_RUN" = 1 ]; then echo "+ write $envfile (mode 600, ${#final[@]} keys)"; return 0; fi

  local tmp; tmp="$(umask 077; mktemp "$envfile.XXXXXX")"
  {
    echo "# Generated by deploy/install.sh — Golden. Do not commit."
    for k in "${ENV_KEYS[@]}"; do [ -n "${final[$k]+x}" ] && echo "$k=${final[$k]}"; done
    for k in "${!final[@]}"; do
      case " ${ENV_KEYS[*]} " in *" $k "*) ;; *) echo "$k=${final[$k]}" ;; esac
    done
  } > "$tmp"
  chmod 600 "$tmp"; mv "$tmp" "$envfile"
  log "wrote $envfile"
}
