# Tests for deploy/ha/freeze-vps.sh (runbook T+0 as an agent action), the agent's freeze/unfreeze actions
# and the frozen flag in ha-state.json. Stubs only: docker (fakes), systemctl, crontab, a staged cron.d file.
. "$TESTS_DIR/ha_fakes.sh"
FREEZE="$REPO_ROOT/deploy/ha/freeze-vps.sh"

_FZ_CRON='# m h dom mon dow command
*/2 * * * * /usr/bin/flock -n /var/lock/ovpn_health.lock /usr/bin/timeout 90 /usr/local/sbin/ovpn-health.sh >> /var/log/ovpn_health.log 2>&1
15 * * * * cd /home/airlink_golden && docker exec airlink-app-golden php artisan correlate_cpe_serials >> /var/log/cpe.log 2>&1
5 * * * * /usr/bin/python3 /home/airlink_golden/scripts/sync_ont_optical.py >> /var/log/ont.log 2>&1
#T0 7 * * * * /usr/local/bin/sync_ont_optical_old.sh
# replaced by /etc/cron.d/golden-ha: */2 * * * * /usr/local/sbin/ovpn-health.sh
0 3 * * * /usr/local/bin/backup.sh'

_FZ_CROND='# Golden HA host jobs (installed by deploy/ha/install-ha.sh).
SHELL=/bin/bash
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
*/2 * * * * root /usr/bin/flock -n /var/lock/ovpn_health.lock /usr/bin/timeout 90 /opt/golden-ha/deploy/ha/ovpn-health.sh >> /var/log/ovpn_health.log 2>&1'

# _fz_env <site> <marker> [crontab content|-none-]: fakes (docker), stub systemctl with a timer state, stub
# crontab on $TMP/crontab.txt, staged cron.d path. Every stub call is a line in order.log; "[frozen]" is
# appended while HA_DIR/frozen exists.
_fz_env() {
  _ha_test_env "$1" "$2"
  _fakes_install vps
  : > "$TMP/db.rules"
  echo enabled > "$TMP/timer.state"
  cat > "$TMP/bin/systemctl" <<'EOT'
#!/usr/bin/env bash
f=""; [ -e "$HA_DIR/frozen" ] && f=" [frozen]"
echo "systemctl $*$f" >> "$TMP/order.log"
case "$1" in
  disable) [ -e "$TMP/systemctl.fail" ] && exit 1; echo disabled > "$TMP/timer.state" ;;
  enable)  [ -e "$TMP/systemctl.fail" ] && exit 1; echo enabled > "$TMP/timer.state" ;;
  is-enabled) s="$(cat "$TMP/timer.state")"; [ "$2" = --quiet ] || echo "$s"; [ "$s" = enabled ] ;;
  is-active) s="$(cat "$TMP/timer.state")"; [ "$s" = enabled ] && { echo active; exit 0; }; echo inactive; exit 3 ;;
esac
exit 0
EOT
  cat > "$TMP/bin/crontab" <<'EOT'
#!/usr/bin/env bash
if [ "$1" = -l ]; then
  [ -e "$TMP/crontab.fail" ] && { echo "crontab: read error" >&2; exit 2; }
  [ -e "$TMP/crontab.txt" ] || { echo "no crontab for root" >&2; exit 1; }
  cat "$TMP/crontab.txt"; exit 0
fi
f=""; [ -e "$HA_DIR/frozen" ] && f=" [frozen]"
echo "crontab write$f" >> "$TMP/order.log"
cat > "$TMP/crontab.txt"
EOT
  chmod +x "$TMP/bin/systemctl" "$TMP/bin/crontab"
  mkdir -p "$TMP/cron.d"
  export HA_CRONTAB="$TMP/bin/crontab" HA_CRON_D_FILE="$TMP/cron.d/golden-ha"
  rm -f "$TMP/crontab.txt"
  if [ "${3:-}" != -none- ]; then printf '%s\n' "${3:-$_FZ_CRON}" > "$TMP/crontab.txt"; fi
  return 0
}
_fz() { local rc=0; bash "$FREEZE" "$@" >"$TMP/fz.out" 2>&1 </dev/null || rc=$?; echo "$rc"; }
_fz_cron() { cat "$TMP/crontab.txt"; }

test_freeze_runs_t0_in_order() {
  _fz_env vps primary
  assert_eq "$(_fz --freeze)" 0 "$(cat "$TMP/fz.out")"
  assert_file "$HA_DIR/frozen"
  assert_contains "$(cat "$HA_DIR/frozen")" "frozen_at="
  # flag first, then the four services, then cron, then the ha-state refresh
  assert_contains "$(_ol)" "stop queue scheduler nms golden-jobs"
  _before "stop queue scheduler nms golden-jobs" "crontab write [frozen]"
  _before "crontab write" "systemctl start --no-block golden-ha-state.service"
  assert_contains "$(_ol)" "--profile jobs stop queue scheduler nms golden-jobs"
  assert_contains "$(_ol)" "-f $TMP/compose/docker-compose.golden.yml"
  assert_eq "$(grep -c '^crontab write' "$TMP/order.log")" 1
  assert_eq "$(grep -c '^#FREEZE ' "$TMP/crontab.txt")" 3
  grep -qxF '#FREEZE */2 * * * * /usr/bin/flock -n /var/lock/ovpn_health.lock /usr/bin/timeout 90 /usr/local/sbin/ovpn-health.sh >> /var/log/ovpn_health.log 2>&1' "$TMP/crontab.txt"
  grep -q '^#FREEZE 15 .*correlate_cpe_serials' "$TMP/crontab.txt"
  grep -q '^#FREEZE 5 .*sync_ont_optical' "$TMP/crontab.txt"
  # other comments and lines untouched
  grep -qxF '#T0 7 * * * * /usr/local/bin/sync_ont_optical_old.sh' "$TMP/crontab.txt"
  grep -qxF '# replaced by /etc/cron.d/golden-ha: */2 * * * * /usr/local/sbin/ovpn-health.sh' "$TMP/crontab.txt"
  grep -qxF '0 3 * * * /usr/local/bin/backup.sh' "$TMP/crontab.txt"
  # R4: the role guard timer is never touched (the guard honours the flag)
  assert_eq "$(cat "$TMP/timer.state")" enabled
  assert_not_contains "$(_ol)" "golden-role-guard.timer"
  assert_eq "$(_status_field state)" done
  assert_contains "$(cat "$HA_DIR/ha-history.log")" "frozen"
  # never: database read_only, RADIUS, MikroTik
  assert_not_contains "$(_ol)" "read_only"
  assert_not_contains "$(_ol)" "radmin"
  assert_not_contains "$(_ol)" "mt: "
}
test_freeze_refused_when_frozen() {
  _fz_env vps primary
  touch "$HA_DIR/frozen"
  assert_eq "$(_fz --freeze)" 1
  assert_eq "$(_status_field state)" failed
  assert_contains "$(_status_field message)" "already frozen"
  assert_eq "$(_ol)" ""
  assert_eq "$(_fz_cron)" "$_FZ_CRON"
  # and unfreeze is refused when not frozen
  rm -f "$HA_DIR/frozen"
  assert_eq "$(_fz --unfreeze)" 1
  assert_contains "$(_status_field message)" "not frozen"
  assert_eq "$(_ol)" ""
}
test_freeze_refused_on_local() {
  _fz_env local primary
  assert_eq "$(_fz --freeze)" 1
  assert_contains "$(_status_field message)" "VPS only"
  assert_eq "$(_ol)" ""
  [ ! -e "$HA_DIR/frozen" ]
}
test_freeze_refused_when_not_primary() {
  for r in secondary standby fenced; do
    _fz_env vps "$r"
    assert_eq "$(_fz --freeze)" 1 "($r)"
    assert_contains "$(_status_field message)" "not primary"
    assert_eq "$(_ol)" ""
    [ ! -e "$HA_DIR/frozen" ]
  done
}
test_freeze_refused_while_switch_lock_held() {
  _fz_env vps primary
  exec 9>"$HA_DIR/switch.lock"; flock -n 9
  assert_eq "$(_fz --freeze)" 1
  assert_contains "$(_status_field message)" "another switch is running"
  assert_eq "$(_ol)" ""
  [ ! -e "$HA_DIR/frozen" ]
  exec 9>&-
  # the role guard mid-run blocks it too
  exec 8>"$HA_DIR/role-guard.lock"; flock -n 8
  assert_eq "$(_fz --freeze)" 1
  assert_contains "$(_status_field message)" "role guard is busy"
  [ ! -e "$HA_DIR/frozen" ]
}
test_unfreeze_restores_cron_and_removes_flag() {
  _fz_env vps primary
  printf '%s\n' "$_FZ_CROND" > "$HA_CRON_D_FILE"
  assert_eq "$(_fz --freeze)" 0 "$(cat "$TMP/fz.out")"
  : > "$TMP/order.log"
  assert_eq "$(_fz --unfreeze)" 0 "$(cat "$TMP/fz.out")"
  assert_eq "$(_fz_cron)" "$_FZ_CRON"
  assert_eq "$(cat "$HA_CRON_D_FILE")" "$_FZ_CROND"
  [ ! -e "$HA_DIR/frozen" ]
  # cron first (still frozen), then the flag goes; the guard timer is only read, never changed
  assert_contains "$(_ol)" "crontab write [frozen]"
  assert_not_contains "$(_ol)" "enable --now"
  assert_not_contains "$(_ol)" "disable --now"
  _before "crontab write" "systemctl start --no-block golden-ha-state.service"
  assert_not_contains "$(grep 'golden-ha-state.service' "$TMP/order.log")" "[frozen]"
  # the guard starts the services: unfreeze does not
  assert_not_contains "$(_ol)" " up -d"
  assert_eq "$(_status_field state)" done
  assert_contains "$(_status_field message)" "the role guard starts"
  assert_not_contains "$(_status_field message)" "WARNING"
  assert_contains "$(cat "$HA_DIR/ha-history.log")" "unfrozen"
}
test_unfreeze_warns_when_guard_timer_not_enabled() {
  _fz_env vps primary
  touch "$HA_DIR/frozen"; echo disabled > "$TMP/timer.state"
  assert_eq "$(_fz --unfreeze)" 0 "$(cat "$TMP/fz.out")"
  [ ! -e "$HA_DIR/frozen" ]
  assert_eq "$(cat "$TMP/timer.state")" disabled
  assert_eq "$(_status_field state)" done
  assert_contains "$(_status_field message)" "WARNING: golden-role-guard.timer is 'disabled', not enabled"
  assert_contains "$(cat "$HA_DIR/ha-history.log")" "WARN: golden-role-guard.timer"
  assert_not_contains "$(_ol)" "enable --now"
}
test_unfreeze_idempotent_when_cron_already_restored() {
  _fz_env vps primary
  touch "$HA_DIR/frozen"
  assert_eq "$(_fz --unfreeze)" 0 "$(cat "$TMP/fz.out")"
  assert_not_contains "$(_ol)" "crontab write"
  assert_eq "$(_fz_cron)" "$_FZ_CRON"
  [ ! -e "$HA_DIR/frozen" ]
  assert_eq "$(_status_field state)" done
}
test_unfreeze_verify_failure_puts_flag_back_and_says_services_may_run() {
  _fz_env vps primary
  echo frozen_at=2026-12-22T10:00:00Z > "$HA_DIR/frozen"; touch -d '2026-12-22 10:00:00 UTC' "$HA_DIR/frozen"
  # a crontab that accepts the write but keeps the marked lines (the read-back still differs)
  printf '%s\n' "$_FZ_CRON" | sed 's/^\(.*ovpn-health.sh >>.*\)$/#FREEZE \1/' > "$TMP/crontab.txt"
  cat > "$TMP/bin/crontab" <<'EOT'
#!/usr/bin/env bash
if [ "$1" = -l ]; then cat "$TMP/crontab.txt"; exit 0; fi
echo "crontab write" >> "$TMP/order.log"; cat > /dev/null
EOT
  chmod +x "$TMP/bin/crontab"
  assert_eq "$(_fz --unfreeze)" 2
  # the read-back check fails at step 1: flag never removed
  assert_file "$HA_DIR/frozen"
  assert_contains "$(_status_field message)" "step 1"
  # cron restored but the read stays marked (another writer): step 3, flag put back as it was
  cat > "$TMP/bin/crontab" <<'EOT'
#!/usr/bin/env bash
if [ "$1" = -l ]; then
  n="$(cat "$TMP/reads" 2>/dev/null || echo 0)"; echo $((n+1)) > "$TMP/reads"
  if [ "$n" -lt 2 ]; then cat "$TMP/crontab.txt"; else sed 's/^\(.*ovpn-health.sh >>.*\)$/#FREEZE \1/' "$TMP/crontab.txt"; fi
  exit 0
fi
echo "crontab write" >> "$TMP/order.log"; cat > "$TMP/crontab.txt"
EOT
  chmod +x "$TMP/bin/crontab"
  assert_eq "$(_fz --unfreeze)" 2 "$(cat "$TMP/fz.out")"
  assert_file "$HA_DIR/frozen"
  assert_eq "$(cat "$HA_DIR/frozen")" "frozen_at=2026-12-22T10:00:00Z"
  assert_eq "$(date -u -r "$HA_DIR/frozen" +%FT%T)" "2026-12-22T10:00:00"
  assert_eq "$(_status_field state)" failed
  assert_contains "$(_status_field message)" "step 3"
  assert_contains "$(_status_field message)" "may already have started"
  assert_contains "$(_alerts)" "may already have started"
  assert_contains "$(_ol)" "systemctl start --no-block golden-ha-state.service"
}
test_freeze_comments_cron_d_lines() {
  _fz_env vps primary "$(printf '%s\n' "$_FZ_CRON" | sed '/ovpn-health.sh >>/d')"
  printf '%s\n' "$_FZ_CROND" > "$HA_CRON_D_FILE"; chmod 644 "$HA_CRON_D_FILE"
  assert_eq "$(_fz --freeze)" 0 "$(cat "$TMP/fz.out")"
  grep -qxF '#FREEZE */2 * * * * root /usr/bin/flock -n /var/lock/ovpn_health.lock /usr/bin/timeout 90 /opt/golden-ha/deploy/ha/ovpn-health.sh >> /var/log/ovpn_health.log 2>&1' "$HA_CRON_D_FILE"
  assert_eq "$(grep -c '^#FREEZE ' "$HA_CRON_D_FILE")" 1
  grep -qxF 'SHELL=/bin/bash' "$HA_CRON_D_FILE"
  assert_eq "$(stat -c %a "$HA_CRON_D_FILE")" 644
  # no temp file left behind in cron.d
  assert_eq "$(ls -A "$TMP/cron.d")" golden-ha
  assert_eq "$(grep -c '^#FREEZE ' "$TMP/crontab.txt")" 2
}
test_freeze_no_matching_lines_reports() {
  _fz_env vps primary '0 3 * * * /usr/local/bin/backup.sh'
  assert_eq "$(_fz --freeze)" 0 "$(cat "$TMP/fz.out")"
  assert_contains "$(_status_field message)" "no matching cron lines"
  assert_contains "$(cat "$HA_DIR/ha-history.log")" "no matching cron lines"
  assert_not_contains "$(_ol)" "crontab write"
  assert_eq "$(_fz_cron)" '0 3 * * * /usr/local/bin/backup.sh'
  # no root crontab at all: the same report, nothing written
  rm -rf "$TMP/ha"; _fz_env vps primary -none-
  assert_eq "$(_fz --freeze)" 0 "$(cat "$TMP/fz.out")"
  assert_contains "$(_status_field message)" "no matching cron lines"
  [ ! -e "$TMP/crontab.txt" ]
  # an unreadable crontab is a failed step, never "no lines"
  rm -rf "$TMP/ha"; _fz_env vps primary; touch "$TMP/crontab.fail"
  assert_eq "$(_fz --freeze)" 2
  assert_contains "$(_status_field message)" "step 3"
  assert_not_contains "$(_ol)" "crontab write"
}
test_freeze_still_running_service_fails_verify() {
  _fz_env vps primary
  _rule db.rules '*' 'compose: *ps --status running --services*' 0 'web\nnms'
  assert_eq "$(_fz --freeze)" 2
  assert_eq "$(_status_field state)" failed
  assert_contains "$(_status_field message)" "nms"
  assert_contains "$(_alerts)" "crit"
}
test_dry_run_changes_nothing() {
  _fz_env vps primary
  printf '%s\n' "$_FZ_CROND" > "$HA_CRON_D_FILE"
  assert_eq "$(_fz --freeze --dry-run)" 0 "$(cat "$TMP/fz.out")"
  [ ! -e "$HA_DIR/frozen" ]
  [ ! -e "$HA_DIR/ha-status.json" ]
  assert_eq "$(_fz_cron)" "$_FZ_CRON"
  assert_eq "$(cat "$HA_CRON_D_FILE")" "$_FZ_CROND"
  assert_eq "$(cat "$TMP/timer.state")" enabled
  assert_not_contains "$(_ol)" "stop queue"
  assert_not_contains "$(_ol)" "disable"
  assert_not_contains "$(_ol)" "crontab write"
  assert_contains "$(cat "$TMP/fz.out")" "DRY: write_flag frozen_at="
  assert_contains "$(cat "$TMP/fz.out")" "4 cron line(s) to comment"
  assert_not_contains "$(_ol)" "golden-ha-state.service"
  touch "$HA_DIR/frozen"; : > "$TMP/order.log"
  assert_eq "$(_fz --unfreeze --dry-run)" 0 "$(cat "$TMP/fz.out")"
  assert_file "$HA_DIR/frozen"
  assert_not_contains "$(_ol)" "crontab write"
  assert_not_contains "$(_ol)" "golden-ha-state.service"
}
test_freeze_bad_usage() {
  _fz_env vps primary
  assert_eq "$(_fz)" 2
  assert_eq "$(_fz --freeze --unfreeze)" 2
  assert_eq "$(_fz --clear --freeze)" 2
  assert_eq "$(_fz --bogus)" 2
  assert_eq "$(_ol)" ""
}
test_freeze_refuses_real_crontab_in_tests() {
  _fz_env vps primary
  assert_eq "$(HA_CRONTAB='' _fz --freeze)" 1
  assert_eq "$(HA_CRON_D_FILE='' _fz --freeze)" 1
  assert_eq "$(_ol)" ""
}

# ---- agent --------------------------------------------------------------------------------------------
_FZ_NONCE=7a1c2a8e-3b4d-4e5f-9a0b-1c2d3e4f5a6b
_fz_agent_env() { # <site> <marker>
  _fz_env "$1" "$2"
  cat > "$TMP/bin/fake-freeze" <<EOT
#!/usr/bin/env bash
echo "fake-freeze \$* nonce=\${HA_NONCE:-}" >> "$TMP/order.log"
exit \$(cat "$TMP/freeze.rc" 2>/dev/null || echo 0)
EOT
  chmod +x "$TMP/bin/fake-freeze"
  export HA_FREEZE_CMD="$TMP/bin/fake-freeze" HA_AGENT_LOCK_WAIT=0
}
_fz_req() { # <action>
  local at; at="$(date -u -d '-5 seconds' +%Y-%m-%dT%H:%M:%SZ)"
  printf '{"action":"%s","requested_by":"admin","requested_at":"%s","nonce":"%s"}\n' "$1" "$at" "${2:-$_FZ_NONCE}" \
    > "$HA_DIR/requests/ha-request.json"
}
_fz_agent() { bash "$REPO_ROOT/deploy/ha/ha-agent.sh" "$@" >"$TMP/agent.out" 2>&1 </dev/null || true; }

test_agent_accepts_freeze_on_vps() {
  _fz_agent_env vps primary
  _fz_req freeze; _fz_agent
  assert_contains "$(_ol)" "fake-freeze --freeze nonce=$_FZ_NONCE"
  grep -qxF "$_FZ_NONCE" "$HA_DIR/nonces.log"
  # no switch preflight (peer DB, MikroTik) for freeze
  assert_not_contains "$(_ol)" "peer-sql"
  assert_not_contains "$(_ol)" "mt: "
  assert_contains "$(cat "$HA_DIR/ha-history.log")" "freeze requested by admin"
  assert_eq "$(_status_field state)" done
  : > "$TMP/order.log"
  _fz_req unfreeze 8b1c2a8e-3b4d-4e5f-9a0b-1c2d3e4f5a6b; _fz_agent
  assert_contains "$(_ol)" "fake-freeze --unfreeze nonce=8b1c2a8e"
  # nonce reuse is still refused
  : > "$TMP/order.log"
  _fz_req freeze; _fz_agent
  assert_contains "$(_status_field message)" "nonce already used"
  assert_not_contains "$(_ol)" "fake-freeze"
  # a failed step (exit 2) is reported by the script; the agent fills in failed when it did not
  echo 2 > "$TMP/freeze.rc"
  _fz_req freeze 9c1c2a8e-3b4d-4e5f-9a0b-1c2d3e4f5a6b; _fz_agent
  assert_eq "$(_status_field state)" failed
  # dry run passes --dry-run through
  rm -f "$TMP/freeze.rc"; : > "$TMP/order.log"
  _fz_req freeze 0d1c2a8e-3b4d-4e5f-9a0b-1c2d3e4f5a6b; _fz_agent --dry-run
  assert_contains "$(_ol)" "fake-freeze --freeze --dry-run"
}
test_agent_rejects_freeze_on_local() {
  _fz_agent_env local primary
  _fz_req freeze; _fz_agent
  assert_eq "$(_status_field state)" failed
  assert_contains "$(_status_field message)" "not valid on this site"
  assert_not_contains "$(_ol)" "fake-freeze"
  _fz_agent_env vps secondary
  _fz_req unfreeze 1e1c2a8e-3b4d-4e5f-9a0b-1c2d3e4f5a6b; _fz_agent
  assert_contains "$(_status_field message)" "not valid on this site"
  assert_not_contains "$(_ol)" "fake-freeze"
}

# ---- ha-state -----------------------------------------------------------------------------------------
test_state_reports_frozen() {
  _state_setup vps primary vps   # from t_ha_state.sh (run.sh sources every t_*.sh)
  bash "$REPO_ROOT/deploy/ha/ha-state.sh" </dev/null
  assert_eq "$(_state_json frozen)" false
  assert_eq "$(_state_json frozen_at)" null
  touch -d '2026-12-22 10:15:30 UTC' "$HA_DIR/frozen"
  bash "$REPO_ROOT/deploy/ha/ha-state.sh" </dev/null
  assert_eq "$(_state_json frozen)" true
  assert_eq "$(_state_json frozen_at)" '"2026-12-22T10:15:30Z"'
}

# ---- installer: the script travels with the tree --------------------------------------------------------
test_install_ships_freeze_vps_executable() {
  _cron_stub "$_OLD"   # from t_ha_state.sh: a stub crontab, never the real one
  bash "$REPO_ROOT/deploy/ha/install-ha.sh" --site local >/dev/null 2>&1
  [ -x "$HA_INSTALL_ROOT/opt/golden-ha/deploy/ha/freeze-vps.sh" ] || { echo "    freeze-vps.sh not installed executable"; return 1; }
  assert_eq "$(cat "$TMP/crontab.txt")" "$_OLD"
}

test_freeze_step1_failure_says_nothing_changed() {
  _fz_env vps primary
  printf '#!/usr/bin/env bash\ncase "$*" in *frozen.tmp*) exit 1 ;; esac\nexec /bin/chmod "$@"\n' > "$TMP/bin/chmod"; chmod +x "$TMP/bin/chmod"
  assert_eq "$(_fz --freeze)" 2
  [ ! -e "$HA_DIR/frozen" ]
  assert_contains "$(_status_field message)" "nothing changed"
  assert_not_contains "$(_status_field message)" "Unfreeze"
  assert_not_contains "$(_ol)" "stop queue"
  [ -z "$(ls "$HA_DIR" | grep 'frozen.tmp' || true)" ]
}
test_freeze_cron_d_symlink_kept() {
  _fz_env vps primary
  mkdir -p "$TMP/real"; printf '%s\n' "$_FZ_CROND" > "$TMP/real/golden-ha"
  ln -s "$TMP/real/golden-ha" "$HA_CRON_D_FILE"
  assert_eq "$(_fz --freeze)" 0 "$(cat "$TMP/fz.out")"
  [ -L "$HA_CRON_D_FILE" ] || { echo "    the cron.d symlink was replaced"; return 1; }
  assert_eq "$(grep -c '^#FREEZE ' "$TMP/real/golden-ha")" 1
  assert_eq "$(_fz --unfreeze)" 0 "$(cat "$TMP/fz.out")"
  [ -L "$HA_CRON_D_FILE" ]
  assert_eq "$(cat "$TMP/real/golden-ha")" "$_FZ_CROND"
}
test_freeze_takes_role_guard_lock_before_switch_lock() {
  _fz_env vps primary
  # role-guard held: refused on that lock, and the switch lock was never taken meanwhile
  exec 8>"$HA_DIR/role-guard.lock"; flock -n 8
  assert_eq "$(_fz --freeze)" 1
  assert_contains "$(_status_field message)" "role guard is busy"
  exec 8>&-
  # freeze/unfreeze path (after the --clear branch, which takes only the switch lock)
  sed -n '/^\[ "$(ha_role_get)" = primary \]/,$p' "$FREEZE" | grep -n 'ha_lock_wait role-guard\|ha_lock switch' > "$TMP/locks"
  [ "$(grep -n 'role-guard' "$TMP/locks" | head -n1 | cut -d: -f1)" -lt "$(grep -n 'switch' "$TMP/locks" | head -n1 | cut -d: -f1)" ]
}
test_install_refuses_while_frozen() {
  _cron_stub "$_OLD"
  mkdir -p "$HA_INSTALL_ROOT/data/golden_billing/ha"; touch "$HA_INSTALL_ROOT/data/golden_billing/ha/frozen"
  local rc=0 out
  out="$(bash "$REPO_ROOT/deploy/ha/install-ha.sh" --site local --enable 2>&1)" || rc=$?
  assert_eq "$rc" 1
  assert_contains "$out" "frozen"
  assert_contains "$out" "nothing changed"
  [ ! -e "$HA_INSTALL_ROOT/opt" ] && [ ! -e "$HA_INSTALL_ROOT/etc" ] || { echo "    the installer wrote files"; find "$HA_INSTALL_ROOT" | head; return 1; }
  assert_eq "$(cat "$TMP/crontab.txt")" "$_OLD"
  # unfrozen it installs
  rm "$HA_INSTALL_ROOT/data/golden_billing/ha/frozen"
  bash "$REPO_ROOT/deploy/ha/install-ha.sh" --site local >/dev/null 2>&1
  [ -x "$HA_INSTALL_ROOT/opt/golden-ha/deploy/ha/freeze-vps.sh" ]
}

# ---- --clear (R2): the flag only, any role, CLI only ---------------------------------------------------
test_clear_removes_flag_only_on_any_role() {
  for r in fenced secondary standby primary; do
    _fz_env vps "$r"
    printf '%s\n' "$_FZ_CROND" > "$HA_CRON_D_FILE"
    printf '%s\n' "$_FZ_CRON" | sed -E '/^#|backup/! s/^/#FREEZE /' > "$TMP/crontab.txt"
    sed -i 's|^\*/2|#FREEZE */2|' "$HA_CRON_D_FILE"
    cp "$TMP/crontab.txt" "$TMP/crontab.before"; cp "$HA_CRON_D_FILE" "$TMP/crond.before"
    touch "$HA_DIR/frozen"
    assert_eq "$(_fz --clear)" 0 "($r) $(cat "$TMP/fz.out")"
    [ ! -e "$HA_DIR/frozen" ] || { echo "    ($r) flag still there"; return 1; }
    # the #FREEZE cron lines are kept, nothing else is touched
    assert_eq "$(cat "$TMP/crontab.txt")" "$(cat "$TMP/crontab.before")" "($r)"
    assert_eq "$(cat "$HA_CRON_D_FILE")" "$(cat "$TMP/crond.before")" "($r)"
    assert_not_contains "$(_ol)" "crontab write"
    assert_not_contains "$(_ol)" " up -d"
    assert_not_contains "$(_ol)" " stop "
    assert_not_contains "$(_ol)" "golden-role-guard"
    assert_eq "$(_status_field state)" done
    assert_contains "$(_status_field message)" "role $r"
    assert_contains "$(_status_field message)" "4 '#FREEZE' cron line(s) kept"
    assert_contains "$(cat "$HA_DIR/ha-history.log")" "frozen flag cleared"
    assert_contains "$(_ol)" "systemctl start --no-block golden-ha-state.service"
  done
}
test_clear_refused_when_not_frozen_or_on_local_or_locked() {
  _fz_env vps fenced
  assert_eq "$(_fz --clear)" 1
  assert_contains "$(_status_field message)" "not frozen"
  assert_eq "$(_ol)" ""
  _fz_env local fenced; touch "$HA_DIR/frozen"
  assert_eq "$(_fz --clear)" 1
  assert_contains "$(_status_field message)" "VPS only"
  assert_file "$HA_DIR/frozen"
  _fz_env vps fenced; touch "$HA_DIR/frozen"
  exec 9>"$HA_DIR/switch.lock"; flock -n 9
  assert_eq "$(_fz --clear)" 1
  assert_contains "$(_status_field message)" "another switch is running"
  assert_file "$HA_DIR/frozen"
  exec 9>&-
}
test_clear_dry_run_changes_nothing() {
  _fz_env vps fenced; touch "$HA_DIR/frozen"
  assert_eq "$(_fz --clear --dry-run)" 0 "$(cat "$TMP/fz.out")"
  assert_file "$HA_DIR/frozen"
  [ ! -e "$HA_DIR/ha-status.json" ]
  assert_contains "$(cat "$TMP/fz.out")" "DRY: rm -f $HA_DIR/frozen"
  assert_not_contains "$(_ol)" "golden-ha-state.service"
}
test_clear_is_not_an_agent_action() {
  _fz_agent_env vps fenced; touch "$HA_DIR/frozen"
  _fz_req clear_freeze; _fz_agent
  assert_eq "$(_status_field state)" failed
  assert_contains "$(_status_field message)" "unknown action"
  assert_not_contains "$(_ol)" "fake-freeze"
  assert_file "$HA_DIR/frozen"
}

# ---- restricted agent before the cut-over (R1) ----------------------------------------------------------
_fz_restrict() { sed -i '/^HA_AGENT_ACTIONS=/d' "$HA_ENV"; [ -z "${1+x}" ] || echo "HA_AGENT_ACTIONS=$1" >> "$HA_ENV"; }
test_agent_restricted_runs_only_freeze_and_unfreeze() {
  for v in freeze,unfreeze -missing- ""; do
    rm -rf "$TMP/ha" "$TMP/order.log"
    _fz_agent_env vps primary
    if [ "$v" = -missing- ]; then _fz_restrict; else _fz_restrict "$v"; fi
    _fz_req freeze; _fz_agent
    assert_contains "$(_ol)" "fake-freeze --freeze" "($v)"
    : > "$TMP/order.log"
    _fz_req switch_to_local 2a1c2a8e-3b4d-4e5f-9a0b-1c2d3e4f5a6b; _fz_agent
    assert_eq "$(_status_field state)" failed
    assert_contains "$(_status_field message)" "switch_to_local is available after cut-over"
    assert_contains "$(_status_field message)" "freeze,unfreeze"
    # refused before any preflight: no peer DB, no MikroTik
    assert_not_contains "$(_ol)" "peer-sql"
    assert_not_contains "$(_ol)" "mt: "
    assert_not_contains "$(_ol)" "fake-"
  done
  rm -rf "$TMP/ha"; _fz_agent_env local primary; _fz_restrict freeze,unfreeze
  _fz_req take_over; _fz_agent
  assert_contains "$(_status_field message)" "take_over is available after cut-over"
}
test_agent_restricted_peer_requests_noop_logged_once() {
  _agent_env local standby   # from t_ha_agent.sh
  _fz_restrict freeze,unfreeze
  _rule db.rules '*' 'local-sql: SHOW SLAVE STATUS*' 0 "$_SLAVE_OK"
  _pending 5 become_primary 3
  _agent_run --peer-requests
  assert_eq "$(cat "$TMP/agent.rc")" 0
  _agent_run --peer-requests
  assert_eq "$(cat "$TMP/agent.rc")" 0
  assert_not_contains "$(_ol)" "peer_requests"
  assert_not_contains "$(_ol)" "desired_role"
  assert_eq "$(grep -c 'peer requests not run: agent restricted' "$HA_DIR/ha-history.log")" 1
  assert_file "$HA_DIR/agent-restricted.logged"
  # unrestricted (cut-over): the note goes, the pending row runs
  _fz_restrict all
  _agent_run --peer-requests
  [ ! -e "$HA_DIR/agent-restricted.logged" ]
  assert_contains "$(_ol)" "golden_ha.peer_requests"
  assert_contains "$(_ol)" "desired_role='primary'"
}
test_agent_switch_to_local_refused_while_frozen() {
  _agent_env vps primary   # from t_ha_agent.sh: every switch preflight answer ready
  touch "$HA_DIR/frozen"
  _req switch_to_local; _agent_run
  _assert_rejected "the VPS is frozen: Unfreeze first, or use the runbook"
  assert_not_contains "$(_ol)" "mt: "
}
test_state_reports_actions_allowed() {
  _state_setup vps primary vps
  bash "$REPO_ROOT/deploy/ha/ha-state.sh" </dev/null
  assert_eq "$(_state_json actions_allowed)" '["switch_to_local", "take_over", "freeze", "unfreeze"]'
  _fz_restrict freeze,unfreeze
  bash "$REPO_ROOT/deploy/ha/ha-state.sh" </dev/null
  assert_eq "$(_state_json actions_allowed)" '["freeze", "unfreeze"]'
  _fz_restrict
  bash "$REPO_ROOT/deploy/ha/ha-state.sh" </dev/null
  assert_eq "$(_state_json actions_allowed)" '["freeze", "unfreeze"]'
}

# ---- installer: HA_AGENT_ACTIONS default vs --enable; --clear hint ---------------------------------------
test_install_agent_actions_default_and_enable() {
  grep -q '^HA_AGENT_ACTIONS=freeze,unfreeze$' "$REPO_ROOT/deploy/ha/ha.env.example"
  local r; r="$(_staged_install vps)"
  assert_eq "$(grep '^HA_AGENT_ACTIONS=' "$r/etc/golden-ha/ha.env")" "HA_AGENT_ACTIONS=freeze,unfreeze"
  # an existing ha.env without the key gets the restricted default
  sed -i '/^HA_AGENT_ACTIONS=/d' "$r/etc/golden-ha/ha.env"
  HA_INSTALL_ROOT="$r" bash "$INSTALL_HA" --site vps --egress-ip 203.0.113.9 --pubkey-file "$TMP/k.pub" >/dev/null 2>&1
  assert_eq "$(grep -c '^HA_AGENT_ACTIONS=freeze,unfreeze$' "$r/etc/golden-ha/ha.env")" 1
  _mt_seed "$r"
  HA_INSTALL_ROOT="$r" bash "$INSTALL_HA" --site vps --egress-ip 203.0.113.9 --pubkey-file "$TMP/k.pub" --enable >/dev/null 2>&1
  assert_eq "$(grep '^HA_AGENT_ACTIONS=' "$r/etc/golden-ha/ha.env")" "HA_AGENT_ACTIONS=all"
  assert_eq "$(stat -c %a "$r/etc/golden-ha/ha.env")" 600
  # a later default re-install keeps "all"
  HA_INSTALL_ROOT="$r" bash "$INSTALL_HA" --site vps --egress-ip 203.0.113.9 --pubkey-file "$TMP/k.pub" >/dev/null 2>&1
  assert_eq "$(grep '^HA_AGENT_ACTIONS=' "$r/etc/golden-ha/ha.env")" "HA_AGENT_ACTIONS=all"
  assert_contains "$(_inst --site local --enable)" "+ set HA_AGENT_ACTIONS=all in"
  assert_contains "$(_inst --site local)" "HA_AGENT_ACTIONS=freeze,unfreeze"
  assert_not_contains "$(_inst --site local)" "HA_AGENT_ACTIONS=all"
}
test_install_enable_frozen_non_primary_points_to_clear() {
  _cron_stub "$_OLD"
  local d="$HA_INSTALL_ROOT/var/lib/golden-ha" rc=0 out
  mkdir -p "$d"; touch "$d/frozen"; echo fenced > "$d/role"
  out="$(bash "$REPO_ROOT/deploy/ha/install-ha.sh" --site vps --egress-ip 203.0.113.9 --pubkey-file /dev/null --enable 2>&1)" || rc=$?
  assert_eq "$rc" 1
  assert_contains "$out" "freeze-vps.sh --clear"
  assert_contains "$out" "nothing changed"
  [ ! -e "$HA_INSTALL_ROOT/opt" ] || { echo "    the installer wrote files"; return 1; }
  # primary + frozen: unfreeze is the way
  echo primary > "$d/role"; rc=0
  out="$(bash "$REPO_ROOT/deploy/ha/install-ha.sh" --site vps --egress-ip 203.0.113.9 --pubkey-file /dev/null --enable 2>&1)" || rc=$?
  assert_eq "$rc" 1
  assert_contains "$out" "unfreeze it first"
  assert_not_contains "$out" "--clear"
}

# ---- promote while the flag exists: crit alert, never blocked (R2) -------------------------------------
test_promote_with_frozen_flag_alerts_and_continues() {
  _promote_env vps secondary; _promote_router_ok   # from t_ha_promote.sh
  echo "Slave_IO_Running: Yes" > "$TMP/stub.docker.out.1"
  touch "$HA_DIR/frozen"
  _promote_run --reason auto
  assert_contains "$(cat "$HA_DIR/ha-alerts.log")" "crit frozen flag present during takeover"
  assert_contains "$(cat "$HA_DIR/ha-alerts.log")" "freeze-vps.sh --clear"
  assert_eq "$(cat "$HA_DIR/role")" primary
  assert_contains "$(_pcalls)" "read_only=OFF"
  assert_file "$HA_DIR/frozen"
  # no flag: no such alert
  rm -rf "$TMP/ha" "$TMP/order.log"; _promote_env vps secondary; _promote_router_ok
  echo "Slave_IO_Running: Yes" > "$TMP/stub.docker.out.1"
  _promote_run --reason auto
  assert_not_contains "$(cat "$HA_DIR/ha-alerts.log")" "frozen flag"
}
