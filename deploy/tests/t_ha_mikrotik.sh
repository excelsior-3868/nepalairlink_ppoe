# Tests for deploy/ha/lib/mikrotik.sh (curl stub only; never the real router).
_mt_setup() {
  use_stubs
  export HA_DIR="$TMP/ha"; mkdir -p "$HA_DIR"
  export HA_SITE=vps MT_URL=https://rtr.invalid MT_USER=api MT_PASS=s3cretpw MT_PINNED_KEY=sha256//abc=
  . "$REPO_ROOT/deploy/ha/lib/ha.sh"
  . "$REPO_ROOT/deploy/ha/lib/mikrotik.sh"
}
_MT_LOCAL_FIRST='[{".id":"*1","address":"172.16.17.17","service":"ppp"},{".id":"*2","address":"169.58.174.21","service":"ppp"}]'
_MT_VPS_FIRST='[{".id":"*1","address":"169.58.174.21","service":"ppp"},{".id":"*2","address":"172.16.17.17","service":"ppp"}]'

test_mt_radius_first_local() {
  _mt_setup; echo "$_MT_LOCAL_FIRST" > "$TMP/stub.curl.out"
  assert_eq "$(mt_radius_first)" local
}
test_mt_radius_first_vps() {
  _mt_setup; echo "$_MT_VPS_FIRST" > "$TMP/stub.curl.out"
  assert_eq "$(mt_radius_first)" vps
}
test_mt_radius_first_other_and_skips_non_ppp() {
  _mt_setup
  echo '[{".id":"*9","address":"172.16.17.17","service":"hotspot"},{".id":"*1","address":"10.9.9.9","service":"ppp"}]' > "$TMP/stub.curl.out"
  assert_eq "$(mt_radius_first)" other
}
test_mt_timeout_is_unreachable() {
  _mt_setup; echo 28 > "$TMP/stub.curl.rc"
  local rc=0; mt_radius_first >/dev/null || rc=$?
  assert_eq "$rc" 2
}
test_mt_html_body_is_unreachable() {
  _mt_setup; echo '<html>oops</html>' > "$TMP/stub.curl.out"
  local rc=0; mt_radius_first >/dev/null || rc=$?
  assert_eq "$rc" 2
}
test_mt_empty_body_is_unreachable() {
  _mt_setup; : > "$TMP/stub.curl.out"
  local rc=0; mt_call GET radius >/dev/null || rc=$?
  assert_eq "$rc" 2
}
test_mt_error_json_is_failure_not_unreachable() {
  _mt_setup; echo '{"error":400,"message":"Bad Request"}' > "$TMP/stub.curl.out"
  local rc=0; mt_call GET radius >/dev/null || rc=$?
  assert_eq "$rc" 1
}
test_mt_call_uses_pinned_key_and_hides_nothing_extra() {
  _mt_setup; echo '[]' > "$TMP/stub.curl.out"
  mt_call GET radius >/dev/null 2>"$TMP/err"
  assert_contains "$(cat "$TMP/calls.log")" "--pinnedpubkey sha256//abc="
  assert_contains "$(cat "$TMP/calls.log")" "https://rtr.invalid/rest/radius"
  assert_not_contains "$(cat "$TMP/err")" s3cretpw
}
test_mt_make_first_noop_when_already_first() {
  _mt_setup; echo "$_MT_LOCAL_FIRST" > "$TMP/stub.curl.out"
  mt_radius_make_first local
  assert_not_contains "$(cat "$TMP/calls.log")" POST
}
test_mt_make_first_posts_move_and_logs() {
  _mt_setup
  echo "$_MT_LOCAL_FIRST" > "$TMP/stub.curl.out.1"
  echo '[]' > "$TMP/stub.curl.out.2"
  echo "$_MT_VPS_FIRST" > "$TMP/stub.curl.out.3"
  mt_radius_make_first vps 2>/dev/null
  local calls; calls="$(cat "$TMP/calls.log")"
  assert_contains "$calls" "POST"
  assert_contains "$calls" "/rest/radius/move"
  assert_contains "$calls" '"numbers":"*2"'
  assert_contains "$calls" '"destination":"*1"'
  assert_contains "$(cat "$HA_DIR/ha-history.log")" "mikrotik write:"
  assert_not_contains "$(cat "$HA_DIR/ha-history.log")" s3cretpw
}
test_mt_make_first_fails_if_recheck_wrong() {
  _mt_setup
  echo "$_MT_LOCAL_FIRST" > "$TMP/stub.curl.out"
  assert_fails mt_radius_make_first vps
}
test_mt_make_first_rejects_bad_arg() {
  _mt_setup
  assert_fails mt_radius_make_first other
}
test_mt_local_seen_states() {
  _mt_setup
  echo '[{"comment":"other","status":"down"},{"comment":"golden-local","status":"up"}]' > "$TMP/stub.curl.out"
  local rc=0; mt_local_seen || rc=$?; assert_eq "$rc" 0
  echo '[{"comment":"golden-local","status":"down"}]' > "$TMP/stub.curl.out"
  rc=0; mt_local_seen || rc=$?; assert_eq "$rc" 1
  echo 28 > "$TMP/stub.curl.rc"
  rc=0; mt_local_seen || rc=$?; assert_eq "$rc" 2
}
test_mt_dns_set_patches_entry() {
  _mt_setup
  echo '[{".id":"*A","name":"x.example","address":"1.1.1.1"},{".id":"*B","name":"portal.example","address":"1.1.1.1"}]' > "$TMP/stub.curl.out.1"
  echo '{".id":"*B"}' > "$TMP/stub.curl.out.2"
  mt_dns_set portal.example 9.9.9.9 2>/dev/null
  assert_contains "$(cat "$TMP/calls.log")" "PATCH"
  assert_contains "$(cat "$TMP/calls.log")" "/rest/ip/dns/static/*B"
  assert_contains "$(cat "$TMP/calls.log")" '"address":"9.9.9.9"'
  assert_contains "$(cat "$HA_DIR/ha-history.log")" "mikrotik write:"
}
test_mt_dns_set_missing_entry_fails() {
  _mt_setup; echo '[{".id":"*A","name":"x.example","address":"1.1.1.1"}]' > "$TMP/stub.curl.out"
  assert_fails mt_dns_set nope.example 9.9.9.9
  assert_not_contains "$(cat "$TMP/calls.log")" PATCH
}

test_mt_password_not_on_argv() {
  _mt_setup; echo '[]' > "$TMP/stub.curl.out"
  mt_call GET radius >/dev/null 2>&1
  assert_not_contains "$(cat "$TMP/calls.log")" s3cretpw
  assert_contains "$(cat "$TMP/curl.stdin")" 'user = "api:s3cretpw"'
}
test_mt_radius_first_object_is_unreachable() {
  _mt_setup; echo '{}' > "$TMP/stub.curl.out"
  local rc=0; mt_radius_first >/dev/null || rc=$?
  assert_eq "$rc" 2
}
test_mt_radius_first_empty_list_is_unreachable() {
  _mt_setup; echo '[]' > "$TMP/stub.curl.out"
  local rc=0; mt_radius_first >/dev/null || rc=$?
  assert_eq "$rc" 2
}
test_mt_requires_pinned_key() {
  _mt_setup; MT_PINNED_KEY=""; echo '[]' > "$TMP/stub.curl.out"
  local rc=0; mt_call GET radius >/dev/null 2>&1 || rc=$?
  assert_eq "$rc" 2
  [ ! -e "$TMP/calls.log" ]
}
test_mt_dns_set_rejects_non_ipv4() {
  _mt_setup; echo '[{".id":"*A","name":"x.example"}]' > "$TMP/stub.curl.out"
  local rc=0; mt_dns_set x.example '1.1.1.1","x":"y' >/dev/null 2>&1 || rc=$?
  assert_eq "$rc" 1
  [ ! -e "$TMP/calls.log" ]
}
test_mt_curl_failure_logs_exit_code() {
  _mt_setup; echo 28 > "$TMP/stub.curl.rc"
  mt_call GET radius >/dev/null 2>&1 || true
  assert_contains "$(cat "$HA_DIR/ha-history.log")" "curl exit 28"
  assert_not_contains "$(cat "$HA_DIR/ha-history.log")" s3cretpw
}
test_mt_export_writes_text_body() {
  _mt_setup; printf '# jan/01/2026\n/ip address\nadd address=1.2.3.4\n' > "$TMP/stub.curl.out"
  mt_export "$TMP/x.rsc"
  assert_contains "$(cat "$TMP/x.rsc")" "/ip address"
  assert_contains "$(cat "$TMP/curl.args")" "--pinnedpubkey sha256//abc="
  assert_contains "$(cat "$TMP/curl.args")" "-X POST"
  assert_contains "$(cat "$TMP/curl.args")" "/rest/export"
  assert_contains "$(cat "$TMP/curl.stdin")" 'user = "api:s3cretpw"'
  assert_not_contains "$(cat "$TMP/curl.args")" s3cretpw
}
test_mt_export_empty_or_failed_is_nonzero() {
  _mt_setup; : > "$TMP/stub.curl.out"
  local rc=0; mt_export "$TMP/x.rsc" >/dev/null 2>&1 || rc=$?
  assert_eq "$rc" 2
  echo 28 > "$TMP/stub.curl.rc"; echo text > "$TMP/stub.curl.out"; rc=0
  mt_export "$TMP/y.rsc" >/dev/null 2>&1 || rc=$?
  assert_eq "$rc" 2
  [ ! -e "$TMP/y.rsc" ]
}
test_mt_export_requires_pinned_key() {
  _mt_setup; MT_PINNED_KEY=""
  local rc=0; mt_export "$TMP/x.rsc" >/dev/null 2>&1 || rc=$?
  assert_eq "$rc" 2
  [ ! -e "$TMP/calls.log" ]
}
