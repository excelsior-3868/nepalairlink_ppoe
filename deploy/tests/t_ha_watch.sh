# Tests for deploy/ha/ha-watch.sh (stubs only; the watcher must never run outside the harness).
WATCH="$REPO_ROOT/deploy/ha/ha-watch.sh"
_W_UP='[{".id":"*1","comment":"golden-local","status":"up"}]'
_W_DOWN='[{".id":"*1","comment":"golden-local","status":"down"}]'

_watch_env() { # marker
  export HA_DIR="$TMP/ha"; mkdir -p "$HA_DIR"
  cat > "$TMP/ha.env" <<EOT
HA_SITE=vps
HA_DIR=$HA_DIR
COMPOSE_DIR=$TMP/compose
DB_CONTAINER=golden-db
RADIUS_CONTAINER=golden-radius
MT_URL=https://10.0.0.1
MT_USER=ha
MT_PASS=secret
MT_PINNED_KEY=abc123
HA_ADMIN_PASSWORD=adminpw
EOT
  _ha_compose_fixture
  export HA_ENV="$TMP/ha.env"
  [ -n "$1" ] && echo "$1" > "$HA_DIR/role"
  cat > "$TMP/fake-promote.sh" <<EOT
#!/usr/bin/env bash
echo "\$*" >> "$TMP/promote.args"
exit \$(cat "$TMP/promote.rc" 2>/dev/null || echo 0)
EOT
  chmod +x "$TMP/fake-promote.sh"
  export HA_PROMOTE_CMD="$TMP/fake-promote.sh"
  export HA_NOW=1000000
  use_stubs
}
# _tick <probe ok|fail> <mt up|down|unreachable>
_tick() {
  rm -f "$TMP/stub.docker.rc" "$TMP/stub.curl.rc"
  [ "$1" = fail ] && echo 1 > "$TMP/stub.docker.rc"
  case "$2" in
    up) echo "$_W_UP" > "$TMP/stub.curl.out" ;;
    down) echo "$_W_DOWN" > "$TMP/stub.curl.out" ;;
    unreachable) echo 28 > "$TMP/stub.curl.rc" ;;
  esac
  bash "$WATCH" >"$TMP/watch.out" 2>&1
}
_seed() { echo "$1" > "$HA_DIR/watch.count"; echo "${2:-$HA_NOW}" > "$HA_DIR/watch.count.ts"; }
_count() { cat "$HA_DIR/watch.count" 2>/dev/null || echo none; }
_promotes() { cat "$TMP/promote.args" 2>/dev/null || true; }

test_watch_noop_when_not_secondary() {
  _watch_env primary
  _tick fail down
  assert_eq "$(_count)" none
  assert_eq "$(_promotes)" ""
  [ ! -e "$TMP/calls.log" ]
}
test_watch_resets_on_healthy_probe() {
  _watch_env secondary
  _seed 120
  _tick ok down
  assert_eq "$(_count)" 0
  assert_eq "$(_promotes)" ""
}
test_watch_probe_uses_peer_sql_select_1() {
  _watch_env secondary
  _tick ok up
  assert_eq "$(cat "$TMP/docker.stdin")" "SELECT 1"
  assert_contains "$(cat "$TMP/calls.log")" "-h 172.30.0.1 -P 3307"
}
test_watch_link_only_never_promotes() {
  _watch_env secondary
  for i in 1 2 3 4 5 6 7 8; do _tick fail up; done
  assert_eq "$(_count)" 0
  assert_eq "$(_promotes)" ""
  assert_contains "$(cat "$HA_DIR/ha-alerts.log")" "link down, Local alive"
}
test_watch_mikrotik_unreachable_never_promotes() {
  _watch_env secondary
  for i in 1 2 3 4 5 6 7 8; do _tick fail unreachable; done
  assert_eq "$(_count)" 0
  assert_eq "$(_promotes)" ""
  assert_contains "$(cat "$HA_DIR/ha-alerts.log")" warn
}
test_watch_promotes_after_six_confirmed_ticks() {
  _watch_env secondary
  for i in 1 2 3 4 5; do _tick fail down; export HA_NOW=$((HA_NOW + 30)); done
  assert_eq "$(_count)" 150
  assert_eq "$(_promotes)" ""
  _tick fail down
  assert_eq "$(_promotes)" "--reason auto"
  assert_eq "$(_count)" 0
}
test_watch_flap_resets_counter() {
  _watch_env secondary
  _tick fail down; export HA_NOW=$((HA_NOW + 30)); _tick fail down; export HA_NOW=$((HA_NOW + 30)); _tick ok down
  for i in 1 2 3 4 5; do export HA_NOW=$((HA_NOW + 30)); _tick fail down; done
  assert_eq "$(_promotes)" ""
  assert_eq "$(_count)" 150
}
test_watch_promote_failure_alerts_and_resets() {
  _watch_env secondary
  echo 7 > "$TMP/promote.rc"
  _seed 150
  _tick fail down
  assert_eq "$(_promotes)" "--reason auto"
  assert_eq "$(_count)" 0
  assert_contains "$(cat "$HA_DIR/ha-alerts.log")" crit
}
test_watch_bad_counter_counts_as_zero() {
  _watch_env secondary
  echo garbage > "$HA_DIR/watch.count"
  _tick fail down
  assert_eq "$(_count)" 30
}
test_watch_skips_when_locked() {
  _watch_env secondary
  exec 8>"$HA_DIR/watch.lock"; flock -n 8
  _tick fail down
  exec 8>&-
  assert_eq "$(_count)" none
}
test_watch_alert_throttled() {
  _watch_env secondary
  _tick fail up; _tick fail up
  assert_eq "$(grep -c 'link down, Local alive' "$HA_DIR/ha-alerts.log")" 1
  export HA_NOW=$((1000000 + 1799)); _tick fail up
  assert_eq "$(grep -c 'link down, Local alive' "$HA_DIR/ha-alerts.log")" 1
  export HA_NOW=$((1000000 + 1800)); _tick fail up
  assert_eq "$(grep -c 'link down, Local alive' "$HA_DIR/ha-alerts.log")" 2
}
test_watch_stale_counter_does_not_promote() {
  _watch_env secondary
  _seed 150 $((HA_NOW - 600))
  _tick fail down
  assert_eq "$(_promotes)" ""
  assert_eq "$(_count)" 30
}
test_watch_fresh_counter_promotes() {
  _watch_env secondary
  _seed 150 $((HA_NOW - 30))
  _tick fail down
  assert_eq "$(_promotes)" "--reason auto"
}
test_watch_non_secondary_clears_counter() {
  _watch_env primary
  _seed 120
  _tick fail down
  [ ! -e "$HA_DIR/watch.count" ]
  [ ! -e "$HA_DIR/watch.count.ts" ]
}
test_watch_skips_tick_while_switch_running() {
  # A planned switch holds lock "switch": no probe, no counter change, no promote.
  _watch_env secondary
  _seed 150 $((HA_NOW - 30))
  exec 8>"$HA_DIR/switch.lock"; flock -n 8
  _tick fail down
  exec 8>&-
  assert_eq "$(_promotes)" ""
  assert_eq "$(_count)" 150
  assert_eq "$(cat "$HA_DIR/watch.count.ts")" $((HA_NOW - 30))
  [ ! -e "$TMP/calls.log" ] || { echo "    probed during a switch"; cat "$TMP/calls.log"; return 1; }
  [ ! -e "$TMP/curl.args" ] || { echo "    asked the MikroTik during a switch"; return 1; }
  # The lock is free once the switch ends: the very next tick behaves as before, and the watcher
  # does not keep the switch lock itself.
  _tick fail down
  assert_eq "$(_promotes)" "--reason auto"
  flock -n "$HA_DIR/switch.lock" true || { echo "    watcher left the switch lock held"; return 1; }
}
test_watch_switch_lock_free_keeps_normal_behaviour() {
  # Crashed switch (intent file left, lock free): the watcher promotes only on MikroTik-confirmed down.
  _watch_env secondary
  echo "failback-to-local.sh 4 2026-12-22T10:00:00Z" > "$HA_DIR/switch-intent"
  : > "$HA_DIR/switch.lock"
  _seed 150 $((HA_NOW - 30))
  _tick fail up
  assert_eq "$(_promotes)" ""
  assert_eq "$(_count)" 0
  _seed 150 $((HA_NOW - 30))
  _tick fail down
  assert_eq "$(_promotes)" "--reason auto"
}
