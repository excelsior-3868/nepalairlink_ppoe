_export_env() {
  mkdir -p "$TMP/bin"; export PATH="$TMP/bin:$PATH"
  cat > "$TMP/bin/docker" <<'D'
#!/bin/sh
echo "$*" | tr '\n' ' ' >> "$TMP/docker.log"; echo >> "$TMP/docker.log"
case "$1" in
  exec)
    case "$*" in
      *mariadb-dump*) [ "${FAKE_DUMP:-big}" = big ] && { echo 'CREATE TABLE t(a int);'; head -c 4000 /dev/urandom | base64; } ;;
      *"tar czf"*)    printf 'fake-tar-bytes' ;;
    esac ;;
  cp) printf 'client allinone_docker {\n\tvirtual_server = allinone\n}\n' > "$3" ;;
esac
exit 0
D
  chmod +x "$TMP/bin/docker"
}
test_export_creates_bundle_with_manifest() {
  _export_env; bash "$REPO_ROOT/deploy/export-golden-state.sh" "$TMP/exp" >"$TMP/log" 2>&1
  b="$(ls -d "$TMP"/exp/golden-state-*)"
  for f in airlink_golden.sql.gz clients-allinone.conf freeradius-etc.tar.gz MANIFEST.txt; do assert_file "$b/$f"; done
  assert_contains "$(cat "$b/MANIFEST.txt")" airlink_golden.sql.gz
  (cd "$b" && sha256sum -c MANIFEST.txt >/dev/null)
  assert_contains "$(cat "$TMP/log")" "--db-dump"; assert_contains "$(cat "$TMP/log")" "--radius-clients"
  assert_eq "$(stat -c %a "$b")" 700
}
test_export_excludes_secrets() {
  _export_env; bash "$REPO_ROOT/deploy/export-golden-state.sh" "$TMP/exp" >/dev/null 2>&1
  b="$(ls -d "$TMP"/exp/golden-state-*)"
  [ -z "$(find "$b" -name '.env' -o -name '*.ovpn')" ]
}
test_export_rejects_tiny_dump() {
  _export_env; export FAKE_DUMP=none
  ! bash "$REPO_ROOT/deploy/export-golden-state.sh" "$TMP/exp" >/dev/null 2>&1
  [ -z "$(find "$TMP/exp" -name 'airlink_golden.sql.gz' 2>/dev/null)" ] || [ ! -s "$(find "$TMP/exp" -name 'airlink_golden.sql.gz' | head -1)" ] || return 1
}
test_export_does_not_mutate_live_server() {
  _export_env; bash "$REPO_ROOT/deploy/export-golden-state.sh" "$TMP/exp" >/dev/null 2>&1
  while read -r sub rest; do
    case "$sub" in exec|cp) ;; *) echo "mutating/unknown docker subcommand: $sub $rest"; return 1;; esac
  done < "$TMP/docker.log"
  assert_not_contains "$(cat "$TMP/docker.log")" " rm "; assert_not_contains "$(cat "$TMP/docker.log")" restart
}
