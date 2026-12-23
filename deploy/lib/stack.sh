# Importing state that lives outside git (VPN profile, RADIUS clients) and starting the stack.

COMPOSE_PROJECT="airlink3-golden-local"
RADIUS_VOLUME="${COMPOSE_PROJECT}_radius_shared"

compose() {
  local f a=()
  while IFS= read -r f; do a+=(-f "$f"); done < <(local_compose_files || true)
  docker compose "${a[@]}" --project-directory "$INSTALL_DIR" --env-file "$INSTALL_DIR/.env" "$@"
}

place_vpn() {
  if [ -z "$VPN_FILE" ]; then
    log "warning: no --vpn-file given: NMS will run without the OLT OpenVPN tunnel"; return 0
  fi
  [ -r "$VPN_FILE" ] || die "cannot read VPN file $VPN_FILE"
  run install -d -m 700 "$INSTALL_DIR/vpn"
  run install -m 600 "$VPN_FILE" "$INSTALL_DIR/vpn/olt.ovpn"
}

# prepare_radius_clients SRC DEST DOCKER_SECRET
# Validates that every client block routes to the allinone tenant and sets the
# allinone_docker client's secret to DOCKER_SECRET. Writes DEST.
prepare_radius_clients() {
  local src="$1" dest="$2" secret="$3" bad
  bad="$(awk '
    /^[[:space:]]*#/ {next}
    /^[[:space:]]*client[[:space:]]+[^ {]+[[:space:]]*\{/ { name=$2; sub(/\{.*/,"",name); inblk=1; depth=0; vs=0 }
    inblk {
      if ($0 ~ /virtual_server[[:space:]]*=[[:space:]]*allinone[[:space:]]*$/) vs=1
      n=gsub(/\{/,"{"); m=gsub(/\}/,"}"); depth+=n-m
      if (depth<=0) { if (!vs) print name; inblk=0 }
    }' "$src")"
  [ -z "$bad" ] || die "client block(s) without 'virtual_server = allinone' in $src: $(echo $bad): they would write into another tenant's database"
  awk -v sec="$secret" '
    /^[[:space:]]*client[[:space:]]+allinone_docker[[:space:]]*\{/ {ing=1}
    ing && /^[[:space:]]*secret[[:space:]]*=/ { sub(/=.*/, "= \"" sec "\""); ing=0 }
    {print}' "$src" > "$dest"
}

place_radius_clients() {
  if [ -z "$RADIUS_CLIENTS_FILE" ]; then
    log "warning: no --radius-clients given: the NAS (router) list is not in the database; re-add NAS devices in the UI or re-run with the file exported from the live server"
    return 0
  fi
  [ -r "$RADIUS_CLIENTS_FILE" ] || die "cannot read RADIUS clients file $RADIUS_CLIENTS_FILE"
  local secret tmp
  secret="$(grep -E '^RADIUS_DOCKER_NETWORKS_SECRET=' "$INSTALL_DIR/.env" 2>/dev/null | head -1 | cut -d= -f2- || true)"
  tmp="$(umask 077; mktemp -d)"
  prepare_radius_clients "$RADIUS_CLIENTS_FILE" "$tmp/clients-allinone.conf" "$secret"

  run docker volume create "$RADIUS_VOLUME"
  if [ "$FORCE_RESTORE" != 1 ] && [ "$DRY_RUN" != 1 ] && \
     docker run --rm -v "$RADIUS_VOLUME:/v" alpine test -f /v/clients-allinone.conf; then
    log "clients-allinone.conf already in the RADIUS volume: leaving it (use --force-restore to replace)"
    rm -rf "$tmp"; return 0
  fi
  run docker run --rm -v "$RADIUS_VOLUME:/v" -v "$tmp:/src:ro" alpine \
    sh -c 'cp /src/clients-allinone.conf /v/clients-allinone.conf && chown 0:5555 /v/clients-allinone.conf && chmod 660 /v/clients-allinone.conf'
  rm -rf "$tmp"
}

# Start only the database and wait for it, so the dump can be restored before
# the app's first-boot migrations touch the schema.
db_up() {
  if [ "$DRY_RUN" = 1 ]; then
    echo "+ docker compose $(local_compose_args) --env-file $INSTALL_DIR/.env up -d allinone-mariadb"
    echo "+ wait for airlink-mariadb-golden healthy (300s)"
    return 0
  fi
  compose up -d allinone-mariadb
  local i status
  for ((i = 0; i < 150; i++)); do
    status="$(docker inspect -f '{{.State.Health.Status}}' airlink-mariadb-golden 2>/dev/null || true)"
    [ "$status" = healthy ] && { log "database healthy"; return 0; }
    sleep 2
  done
  die "airlink-mariadb-golden did not become healthy within 300s: check 'docker logs airlink-mariadb-golden'"
}

stack_up() {
  local profile=()
  [ "$ENABLE_JOBS" = 1 ] && profile=(--profile jobs)
  if [ "$DRY_RUN" = 1 ]; then
    echo "+ docker compose $(local_compose_args) --env-file $INSTALL_DIR/.env ${profile[*]} up -d --build"
    return 0
  fi
  compose "${profile[@]}" up -d --build
}
