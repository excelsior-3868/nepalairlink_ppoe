# acct-catchup.sh argument checks (the database behaviour is in deploy/ha/it/acct-catchup.sh, run on Local).
ACU="$REPO_ROOT/deploy/ha/acct-catchup.sh"
test_acct_catchup_needs_a_mode()            { assert_fails bash "$ACU"; }
test_acct_catchup_rejects_unknown_option()  { assert_fails bash "$ACU" --export --since '2026-12-22 05:55:00' --bogus; }
test_acct_catchup_export_needs_since()      { assert_fails bash "$ACU" --export; }
test_acct_catchup_export_rejects_bad_since() {
  for v in 'yesterday' '2026-12-22' '2026-12-22 5:55:00' "2026-12-22 05:55:00'; DROP TABLE radacct; --"; do
    assert_fails bash "$ACU" --export --since "$v"
  done
}
test_acct_catchup_dry_run_is_import_only()  { assert_fails bash "$ACU" --export --since '2026-12-22 05:55:00' --dry-run; }
test_acct_catchup_since_is_export_only()    { echo x > "$TMP/f"; assert_fails bash "$ACU" --import "$TMP/f" --since '2026-12-22 05:55:00'; }
test_acct_catchup_import_refuses_foreign_file() {
  printf 'DROP TABLE radacct;\n' > "$TMP/f"
  out="$(bash "$ACU" --import "$TMP/f" 2>&1 || true)"; assert_contains "$out" "not an acct-catchup export"
}
test_acct_catchup_import_refuses_cut_short_file() {
  printf -- "-- acct-catchup export: since=2026-12-22 05:55:00\nSET NAMES utf8mb4;\n" > "$TMP/f"
  out="$(bash "$ACU" --import "$TMP/f" 2>&1 || true)"; assert_contains "$out" "incomplete"
}
