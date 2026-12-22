# MikroTik not configured yet (empty MT_* in ha.env, allowed while HA_AGENT_ACTIONS is restricted): no router
# call is ever made, the state says so, and every script that changes the router refuses. Fakes only.
. "$TESTS_DIR/ha_fakes.sh"

# _mt_unconf [actions]: the current $HA_ENV with empty MT_* and HA_AGENT_ACTIONS (default freeze,unfreeze).
_mt_unconf() {
  sed -i -e '/^MT_/d' -e '/^HA_AGENT_ACTIONS=/d' "$HA_ENV"
  printf 'MT_URL=\nMT_USER=\nMT_PASS=\nMT_PINNED_KEY=\nHA_AGENT_ACTIONS=%s\n' "${1:-freeze,unfreeze}" >> "$HA_ENV"
}
_mt_curl_calls() { cat "$TMP/curl.args" "$TMP/calls.log" 2>/dev/null | grep -c 'rest/' || true; }

test_mt_unconfigured_loads_while_restricted_and_refused_when_all() {
  _ha_test_env vps primary; _mt_unconf
  ( . "$REPO_ROOT/deploy/ha/lib/ha.sh"; ha_load_env "$HA_ENV" && ! ha_mt_configured )
  _mt_unconf all
  local rc=0 out
  out="$( (. "$REPO_ROOT/deploy/ha/lib/ha.sh"; ha_load_env "$HA_ENV") 2>&1)" || rc=$?
  assert_eq "$rc" 1
  assert_contains "$out" "missing key MT_URL"
  assert_contains "$out" "HA_AGENT_ACTIONS=all"
  # placeholders are still refused, restricted or not
  _mt_unconf; echo 'MT_PASS=@MT_PASS@' >> "$HA_ENV"
  rc=0; out="$( (. "$REPO_ROOT/deploy/ha/lib/ha.sh"; ha_load_env "$HA_ENV") 2>&1)" || rc=$?
  assert_eq "$rc" 1; assert_contains "$out" "placeholder"
}
test_mt_unconfigured_every_call_is_unreachable_without_curl_logged_once() {
  _ha_test_env vps primary; _fakes_install vps; _mt_unconf
  local rc
  for f in mt_radius_first mt_radius_order mt_local_seen "mt_radius_make_first vps" "mt_dns_set x 1.2.3.4" "mt_export $TMP/x.rsc" "mt_call GET radius"; do
    rc=0
    ( . "$REPO_ROOT/deploy/ha/lib/ha.sh"; . "$REPO_ROOT/deploy/ha/lib/mikrotik.sh"; ha_load_env "$HA_ENV"; $f ) >/dev/null 2>&1 || rc=$?
    assert_eq "$rc" 2 "($f)"
  done
  assert_eq "$(_mt_curl_calls)" 0
  [ ! -e "$TMP/x.rsc" ]
  assert_eq "$(grep -c 'MikroTik not configured' "$HA_DIR/ha-history.log")" 1
  # configured again: the note goes and calls are made
  sed -i -e '/^MT_/d' "$HA_ENV"; printf 'MT_URL=https://10.0.0.1\nMT_USER=ha\nMT_PASS=s\nMT_PINNED_KEY=abc\n' >> "$HA_ENV"
  ( . "$REPO_ROOT/deploy/ha/lib/ha.sh"; . "$REPO_ROOT/deploy/ha/lib/mikrotik.sh"; ha_load_env "$HA_ENV"; mt_radius_first ) >/dev/null 2>&1 || true
  [ ! -e "$HA_DIR/mikrotik-unconfigured.logged" ]
  [ "$(_mt_curl_calls)" -gt 0 ]
}
test_mt_unconfigured_state_reports_not_configured() {
  _state_setup vps primary vps   # t_ha_state.sh
  _mt_unconf
  bash "$REPO_ROOT/deploy/ha/ha-state.sh" </dev/null
  assert_eq "$(_state_json mikrotik)" '{"configured": false, "reachable": false, "radius_order": []}'
  assert_eq "$(_mt_curl_calls)" 0
  assert_eq "$(_state_json role)" '"primary"'
  _ha_test_env vps primary; _fakes_install vps
  bash "$REPO_ROOT/deploy/ha/ha-state.sh" </dev/null
  assert_contains "$(_state_json mikrotik)" '"configured": true'
}
test_mt_unconfigured_vps_guard_primary_unchanged_no_alerts() {
  _guard_env vps primary vps   # t_ha_guard.sh
  sed -i '/^MT_/d' "$HA_ENV"; printf 'MT_URL=\nMT_USER=\nMT_PASS=\nMT_PINNED_KEY=\n' >> "$HA_ENV"
  _guard_run; _guard_run
  assert_eq "$(cat "$HA_DIR/role")" primary
  assert_contains "$(_calls)" "up -d --no-deps --no-build app web queue scheduler nms"
  assert_contains "$(_calls)" "golden_buffered fail"
  assert_contains "$(cat "$TMP/docker.stdin.all")" "SET GLOBAL read_only=OFF"
  assert_not_contains "$(cat "$TMP/docker.stdin.all")" "read_only=ON"
  assert_not_contains "$(_calls)" "rest/"
  [ ! -s "$HA_DIR/ha-alerts.log" ]
}
test_mt_unconfigured_router_changing_scripts_refuse() {
  # promote
  _promote_env vps secondary   # t_ha_promote.sh
  sed -i '/^MT_/d' "$HA_ENV"; printf 'MT_URL=\nMT_USER=\nMT_PASS=\nMT_PINNED_KEY=\n' >> "$HA_ENV"
  local rc=0; _promote_run --reason auto || rc=$?
  assert_eq "$rc" 1
  assert_contains "$(cat "$HA_DIR/ha-alerts.log")" "promote refused: MikroTik not configured"
  assert_eq "$(cat "$HA_DIR/role")" secondary
  assert_not_contains "$(_pcalls)" "read_only=OFF"
  assert_not_contains "$(_pcalls)" "STOP SLAVE"
  # fail-back (VPS) and planned takeover (Local)
  rm -rf "$TMP/ha" "$TMP/order.log"; _ha_test_env vps primary; _fakes_install vps; _mt_unconf
  rc=0; bash "$REPO_ROOT/deploy/ha/failback-to-local.sh" >"$TMP/fb.out" 2>&1 </dev/null || rc=$?
  assert_eq "$rc" 1
  assert_contains "$(_status_field message)" "fail-back refused: MikroTik not configured"
  assert_not_contains "$(_ol)" "mt: "; [ ! -e "$HA_DIR/maintenance" ]
  rm -rf "$TMP/ha" "$TMP/order.log"; _ha_test_env local primary; _fakes_install local; _mt_unconf
  rc=0; bash "$REPO_ROOT/deploy/ha/takeover-planned.sh" >"$TMP/tk.out" 2>&1 </dev/null || rc=$?
  assert_eq "$rc" 1
  assert_contains "$(_status_field message)" "planned takeover refused: MikroTik not configured"
  [ ! -e "$HA_DIR/maintenance" ]
}
test_mt_install_default_ha_env_loads_and_enable_needs_mt() {
  local r out rc
  r="$(_staged_install vps)"   # t_ha_state.sh
  E="$r/etc/golden-ha/ha.env"
  assert_not_contains "$(cat "$E")" "@"
  for k in MT_URL MT_USER MT_PASS MT_PINNED_KEY HA_ADMIN_PASSWORD REPL_GOLDEN_PASSWORD RESYNC_GOLDEN_PASSWORD; do
    grep -qx "$k=" "$E" || { echo "    $k not empty"; return 1; }
  done
  # loadable as rendered (HA_DIR moved into the test dir: the fence refuses /var/lib/golden-ha)
  sed "s|^HA_DIR=.*|HA_DIR=$TMP/ha|" "$E" > "$TMP/loaded.env"; mkdir -p "$TMP/ha"
  ( . "$REPO_ROOT/deploy/ha/lib/ha.sh"; ha_load_env "$TMP/loaded.env" && [ "$HA_AGENT_ACTIONS" = freeze,unfreeze ] )
  # --enable refuses with empty MT_* before any change
  cp -a "$r" "$TMP/before"
  rc=0; out="$(HA_INSTALL_ROOT="$r" bash "$INSTALL_HA" --site vps --egress-ip 203.0.113.9 --pubkey-file "$TMP/k.pub" --enable 2>&1)" || rc=$?
  assert_eq "$rc" 1
  assert_contains "$out" "--enable refused: MikroTik not configured"
  assert_contains "$out" "MT_URL MT_USER MT_PASS MT_PINNED_KEY"
  diff -r "$TMP/before" "$r" >/dev/null || { echo "    --enable changed files"; return 1; }
  # placeholders count as not configured too
  _mt_seed "$r"; sed -i 's/^MT_PASS=.*/MT_PASS=@MT_PASS@/' "$E"
  rc=0; out="$(HA_INSTALL_ROOT="$r" bash "$INSTALL_HA" --site vps --egress-ip 203.0.113.9 --pubkey-file "$TMP/k.pub" --enable 2>&1)" || rc=$?
  assert_eq "$rc" 1; assert_contains "$out" "MT_PASS"
  # filled: --enable goes through
  _mt_seed "$r"
  HA_INSTALL_ROOT="$r" bash "$INSTALL_HA" --site vps --egress-ip 203.0.113.9 --pubkey-file "$TMP/k.pub" --enable >/dev/null 2>&1
  assert_eq "$(grep '^HA_AGENT_ACTIONS=' "$E")" "HA_AGENT_ACTIONS=all"
  assert_contains "$(_inst --site vps --enable)" "check: MT_URL, MT_USER, MT_PASS, MT_PINNED_KEY filled"
}
test_mt_apply_sql_refuses_empty_passwords() {
  for n in REPL_GOLDEN_PASSWORD HA_ADMIN_PASSWORD RESYNC_GOLDEN_PASSWORD; do
    local out rc=0
    out="$(env REPL_GOLDEN_PASSWORD=rp HA_ADMIN_PASSWORD=ap RESYNC_GOLDEN_PASSWORD=sp "$n=" bash "$REPO_ROOT/deploy/ha/apply-golden-ha-sql.sh" --print 2>&1)" || rc=$?
    assert_eq "$rc" 1 "($n)"; assert_contains "$out" "$n"
  done
}
