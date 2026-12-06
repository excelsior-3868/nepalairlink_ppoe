COMPOSE="$REPO_ROOT/docker-compose.local.yml"
_dummy_env() {
  cat > "$TMP/.env" <<E
APP_KEY=base64:dGVzdA==
DB_ROOT_PASSWORD=r
DB_PASSWORD=airlink_pass
NMS_SECRET_KEY=n
RADIUS_DOCKER_NETWORKS_SECRET=testing123
E
}
_cfg() { _dummy_env; docker compose -f "$COMPOSE" --project-directory "$REPO_ROOT" --env-file "$TMP/.env" "$@"; }

test_compose_valid()          { _cfg config -q; }
test_compose_no_mera_refs() {
  ! grep -nE 'airlink_golden_link|airlink3-prod_radius_shared|airlink3-prod_radius_logs|airlink-prod-freeradius' "$COMPOSE"
}
test_compose_jobs_profile() {
  assert_contains "$(_cfg config --profiles)" jobs
  svc="$(_cfg config --services)"
  for s in golden-mariadb freeradius app nms web docker-proxy; do assert_contains "$svc" "$s"; done
  assert_not_contains "$svc" queue; assert_not_contains "$svc" scheduler
  assert_contains "$(_cfg --profile jobs config --services)" scheduler
}
test_compose_subnet()         { assert_contains "$(_cfg config)" 172.30.0.0/16; }
test_compose_nms_vpn_gated() {
  assert_not_contains "$(_cfg config)" /vpn/olt.ovpn
  echo "NMS_VPN_CONFIG=/vpn/olt.ovpn" >> "$TMP/.env"
  assert_contains "$(docker compose -f "$COMPOSE" --project-directory "$REPO_ROOT" --env-file "$TMP/.env" config)" /vpn/olt.ovpn
}

test_compose_default_network_pinned_for_cron_scripts() {
  out="$(_cfg config)"
  assert_contains "$out" 172.21.0.0/16; assert_contains "$out" 172.21.0.2
}
