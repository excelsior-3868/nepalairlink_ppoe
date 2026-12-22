# deploy/build-push.sh: build the Golden images on the VPS, stamp the version, push them to the VPS registry.
# Every test runs against a throwaway git repo (BUILD_PUSH_ROOT): the real repository's tags are never touched.
BP="$REPO_ROOT/deploy/build-push.sh"

_bp_repo() { # a git repo with one commit; optional existing tags
  local r="$TMP/repo"
  mkdir -p "$r" && git -C "$r" init -q && git -C "$r" config user.email t@t && git -C "$r" config user.name t
  echo a > "$r/f" && git -C "$r" add f && git -C "$r" commit -qm one
  local t; for t in "$@"; do git -C "$r" tag -a "$t" -m "$t"; done
  echo "$r"
}
_bp_env() { printf 'LOCAL_HOST=h\nLOCAL_USER=u\nLOCAL_PORT=2223\nLOCAL_DIR=/data/x\n' > "$TMP/local.env"; }
_bp() { _bp_env; LOCAL_ENV="$TMP/local.env" BUILD_PUSH_ROOT="$TMP/repo" bash "$BP" "$@" 2>&1; }

test_build_push_needs_a_version() {
  _bp_repo >/dev/null
  assert_fails env BUILD_PUSH_ROOT="$TMP/repo" bash "$BP" --dry-run
}
test_build_push_rejects_bad_versions() {
  _bp_repo >/dev/null
  local v; for v in 1.2.3 v1.2 v1.2.3.4 'v1.2.3;rm' V1.2.3 v01.2.3 latest; do
    assert_fails env BUILD_PUSH_ROOT="$TMP/repo" bash "$BP" --version "$v" --dry-run
  done
}
test_build_push_dry_run_plan() {
  _bp_repo >/dev/null
  local c; c="$(git -C "$TMP/repo" rev-parse --short=10 HEAD)"
  out="$(_bp --version v1.0.0 --dry-run)" || { echo "$out"; return 1; }
  assert_contains "$out" "+ git tag -a v1.0.0"
  assert_contains "$out" "127.0.0.1:5000"                                   # the VPS registry
  assert_contains "$out" "IMAGE_VERSION=v1.0.0"
  assert_contains "$out" "APP_COMMIT=$c"
  for i in app nms web freeradius jobs; do assert_contains "$out" "docker push 127.0.0.1:5000/golden/$i:v1.0.0"; done
  assert_contains "$out" "IMAGE_VERSION=v1.0.0"                             # the hint for Local's .env
  # Local is never built on, pulled to or started: only the compose files are copied (step 5)
  assert_contains "$out" "docker-compose.nexus.yml u@h:/data/x/docker-compose.override.yml"
  cmds="$(printf '%s\n' "$out" | grep '^+ ' || true)"
  assert_not_contains "$cmds" "up -d"
  assert_not_contains "$cmds" "docker pull"
  assert_eq "$(git -C "$TMP/repo" tag)" ""                                   # dry run tags nothing
}
test_build_push_version_must_be_higher_than_the_last() {
  _bp_repo v1.2.0 >/dev/null
  echo b > "$TMP/repo/f"; git -C "$TMP/repo" commit -qam two
  for v in v1.1.9 v1.2.0 v0.9.0; do assert_fails env BUILD_PUSH_ROOT="$TMP/repo" bash "$BP" --version "$v" --dry-run; done
  _bp --version v1.2.1 --dry-run >/dev/null
  _bp --version v1.10.0 --dry-run >/dev/null                                 # numeric, not text, order
}
test_build_push_same_version_on_its_own_commit_is_a_re_push() {
  _bp_repo v1.0.0 >/dev/null
  out="$(_bp --version v1.0.0 --dry-run)" || { echo "$out"; return 1; }
  assert_not_contains "$out" "git tag -a"
  assert_contains "$out" "already tagged"
}
test_build_push_refuses_uncommitted_changes() {
  _bp_repo >/dev/null
  echo dirty >> "$TMP/repo/f"
  out="$(_bp --version v1.0.0 --dry-run)" && { echo "succeeded"; return 1; }
  assert_contains "$out" "uncommitted"
}
test_build_push_starts_the_vps_registry_when_missing() {
  _bp_repo >/dev/null
  out="$(_bp --version v1.0.0 --dry-run)"
  assert_contains "$out" "-p 127.0.0.1:5000:5000"
  assert_contains "$out" "/var/lib/golden-registry"
  assert_not_contains "$out" "0.0.0.0:5000"
}
# Interactive: no --version asks. First release proposes v1.0.1; later ones ask patch / minor (feature) / major.
_bpi() { _bp_env; printf "$1" | LOCAL_ENV="$TMP/local.env" BUILD_PUSH_ROOT="$TMP/repo" bash "$BP" --dry-run 2>&1; }
_bp_next_commit() { echo "$RANDOM" >> "$TMP/repo/f"; git -C "$TMP/repo" commit -qam next; }
test_build_push_asks_and_starts_at_v1_0_1() {
  _bp_repo >/dev/null
  out="$(_bpi 'y\n')" || { echo "$out"; return 1; }
  assert_contains "$out" "+ git tag -a v1.0.1"
  assert_contains "$out" "docker push 127.0.0.1:5000/golden/app:v1.0.1"
}
test_build_push_asks_patch_minor_or_major() {
  _bp_repo v1.0.1 >/dev/null; _bp_next_commit
  out="$(_bpi '1\ny\n')" || { echo "$out"; return 1; }
  assert_contains "$out" "Patch"; assert_contains "$out" "Minor"; assert_contains "$out" "Major"
  assert_contains "$out" "+ git tag -a v1.0.2"
  out="$(_bpi '2\ny\n')"; assert_contains "$out" "+ git tag -a v1.1.0"
  out="$(_bpi '3\ny\n')"; assert_contains "$out" "+ git tag -a v2.0.0"
}
test_build_push_interactive_can_be_cancelled() {
  _bp_repo v1.0.1 >/dev/null; _bp_next_commit
  out="$(_bpi '1\nn\n')" && { echo "succeeded: $out"; return 1; }
  assert_not_contains "$out" "git tag -a"
  out="$(_bpi '9\n')" && { echo "bad choice accepted"; return 1; }
  assert_not_contains "$out" "git tag -a"
}
test_build_push_interactive_offers_a_re_push_of_a_tagged_commit() {
  _bp_repo v1.0.1 >/dev/null
  out="$(_bpi 'y\n')" || { echo "$out"; return 1; }
  assert_contains "$out" "already tagged"
  assert_contains "$out" "docker push 127.0.0.1:5000/golden/app:v1.0.1"
}
test_build_push_runs_from_the_repo_root_link() {
  [ "$(readlink "$REPO_ROOT/build-push.sh")" = deploy/build-push.sh ]
}
test_build_push_refuses_uncommitted_changes_before_asking() {
  _bp_repo v1.0.1 >/dev/null; _bp_next_commit; echo dirty >> "$TMP/repo/f"
  out="$(_bpi '1\ny\n')" && { echo "succeeded"; return 1; }
  assert_contains "$out" "uncommitted"
  assert_not_contains "$out" "Patch"
}
test_build_push_no_sync_skips_the_compose_copy() {
  _bp_repo >/dev/null
  out="$(_bp --version v1.0.1 --dry-run --no-sync)" || { echo "$out"; return 1; }
  assert_contains "$out" "docker push 127.0.0.1:5000/golden/app:v1.0.1"
  assert_not_contains "$out" "rsync"
}
test_build_push_reports_a_failed_compose_copy_after_pushing() {
  _bp_repo >/dev/null
  local rc=0
  out="$(LOCAL_ENV="$TMP/absent.env" BUILD_PUSH_ROOT="$TMP/repo" bash "$BP" --version v1.0.1 --dry-run 2>&1)" || rc=$?
  assert_eq "$rc" 3
  assert_contains "$out" "docker push 127.0.0.1:5000/golden/app:v1.0.1"
  assert_contains "$out" "deploy/sync-local-compose.sh"
}
