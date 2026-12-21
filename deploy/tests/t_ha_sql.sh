APPLY="$REPO_ROOT/deploy/ha/apply-golden-ha-sql.sh"
_pw_env() { export REPL_GOLDEN_PASSWORD=rp HA_ADMIN_PASSWORD=ap RESYNC_GOLDEN_PASSWORD=sp; }

test_ha_sql_print_substitutes_all_placeholders() {
  _pw_env
  out="$(bash "$APPLY" --print)"
  assert_not_contains "$out" "@REPL_GOLDEN_PASSWORD@"
  assert_not_contains "$out" "@HA_ADMIN_PASSWORD@"
  assert_not_contains "$out" "@RESYNC_GOLDEN_PASSWORD@"
  assert_contains "$out" "IDENTIFIED BY 'rp'"
  assert_contains "$out" "IDENTIFIED BY 'ap'"
  assert_contains "$out" "IDENTIFIED BY 'sp'"
}
test_ha_sql_escapes_quote_and_backslash() {
  _pw_env; export HA_ADMIN_PASSWORD="a'b\\c"
  out="$(bash "$APPLY" --print)"
  assert_contains "$out" "IDENTIFIED BY 'a\\'b\\\\c'"
}
test_ha_sql_missing_var_names_it() {
  _pw_env; unset RESYNC_GOLDEN_PASSWORD
  out="$(bash "$APPLY" --print 2>&1)" && return 1
  assert_contains "$out" RESYNC_GOLDEN_PASSWORD
}
test_ha_sql_only_repl_requires_ssl() {
  _pw_env
  out="$(bash "$APPLY" --print)"
  assert_eq "$(grep -c 'REQUIRE SSL' <<<"$out")" 1
  grep 'REQUIRE SSL' <<<"$out" | grep -q "'repl_golden'"
}
test_ha_sql_pipes_to_ha_sql() {
  _pw_env; use_stubs
  export DB_ROOT_PASSWORD=r DB_CONTAINER=c
  bash "$APPLY" >/dev/null
  assert_contains "$(cat "$TMP/calls.log")" "exec -i c sh -c"
  assert_not_contains "$(cat "$TMP/calls.log")" "'rp'"
  assert_contains "$(cat "$TMP/docker.stdin")" "IDENTIFIED BY 'rp'"
}
