# Shared helpers for the planned switches (failback-to-local.sh, takeover-planned.sh) and the host
# agent (ha-agent.sh). Sourced after ha.sh and mikrotik.sh, never executed.
# SW_DRY=1 (set by the caller's --dry-run): nothing is changed, sent or written; each action is logged
# as "DRY: ...".

SW_DRY="${SW_DRY:-0}"

# sw_act <cmd...>: run it, or only log it under --dry-run.
sw_act() { if [ "$SW_DRY" = 1 ]; then ha_log "DRY: $*"; else "$@"; fi; }

# sw_alert <warn|crit> <msg>: ha_alert, or "DRY: alert ..." under --dry-run.
sw_alert() { if [ "$SW_DRY" = 1 ]; then ha_log "DRY: alert $*"; else ha_alert "$@"; fi; }

# Switch intent: HA_DIR/switch-intent = "<script> <step> <started ISO8601>", written when a switch starts
# and updated with every running step; removed when the switch finishes or its undo completes. A switch
# also holds lock "switch" for its whole run. role-guard.sh treats intent present + lock free as an
# interrupted switch (see there).
SW_INTENT_SCRIPT="" SW_INTENT_STARTED=""
sw_intent_start() {
  SW_INTENT_SCRIPT="$HA_SCRIPT" SW_INTENT_STARTED="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  sw_intent_step 0
}
sw_intent_step() {
  [ "$SW_DRY" = 1 ] || [ -z "$SW_INTENT_SCRIPT" ] && return 0
  local tmp="$HA_DIR/switch-intent.tmp.$$"
  printf '%s %s %s\n' "$SW_INTENT_SCRIPT" "$1" "$SW_INTENT_STARTED" > "$tmp" && mv "$tmp" "$HA_DIR/switch-intent"
}
sw_intent_clear() {
  [ "$SW_DRY" = 1 ] || rm -f "$HA_DIR/switch-intent"
  SW_INTENT_SCRIPT=""
}

# sw_status <running|done|failed> <step> <message>: HA_DIR/ha-status.json (atomic), nonce from HA_NONCE,
# plus one history line; a running step also updates the switch intent.
sw_status() {
  ha_log "status $1 (step $2): $3"
  [ "$SW_DRY" = 1 ] && return 0
  [ "$1" = running ] && sw_intent_step "$2"
  local tmp="$HA_DIR/ha-status.json.tmp.$$"
  SW_STATE="$1" SW_STEP="$2" SW_MSG="$3" python3 -c 'import json,os,time
print(json.dumps({"state":os.environ["SW_STATE"],"step":os.environ["SW_STEP"],"message":os.environ["SW_MSG"],
  "nonce":os.environ.get("HA_NONCE",""),"updated_at":time.strftime("%Y-%m-%dT%H:%M:%S%z")}))' > "$tmp" \
    && chmod 644 "$tmp" && mv "$tmp" "$HA_DIR/ha-status.json"
}

# sw_gtid_norm <gtid-list>: canonical form (no blanks, entries sorted) for equality checks.
sw_gtid_norm() { printf '%s' "${1//[[:space:]]/}" | tr ',' '\n' | sed '/^$/d' | sort | paste -sd, -; }

# sw_repl_current <SHOW SLAVE STATUS\G text>: 0 when both threads run and Seconds_Behind_Master is 0.
# Sets SW_REPL_DESC ("io=.. sql=.. lag=..") for messages.
sw_repl_current() {
  local io sq lag
  io="$(sed -n 's/^ *Slave_IO_Running: //p' <<<"$1" | head -n1)"
  sq="$(sed -n 's/^ *Slave_SQL_Running: //p' <<<"$1" | head -n1)"
  lag="$(sed -n 's/^ *Seconds_Behind_Master: //p' <<<"$1" | head -n1)"
  SW_REPL_DESC="io=${io:-none} sql=${sq:-none} lag=${lag:-none}"
  [ "$io" = Yes ] && [ "$sq" = Yes ] && [ "$lag" = 0 ]
}

# sw_peer_result <action> <token>: the peer's view of our request, on stdout:
#   none (no such row) | pending | <result text>. Exit 1 when the peer does not answer.
sw_peer_result() {
  local out
  out="$(ha_peer_sql "SELECT IF(done_at IS NULL,'pending',IFNULL(result,'')) FROM golden_ha.peer_requests WHERE action='$1' AND JSON_UNQUOTE(JSON_EXTRACT(payload,'\$.token'))='$2' ORDER BY id DESC LIMIT 1;" 2>/dev/null)" || return 1
  out="$(printf '%s' "$out" | head -n1)"
  printf '%s\n' "${out:-none}"
}

# sw_peer_send <action> <token>: insert a golden_ha.peer_requests row on the peer (never binlogged).
sw_peer_send() {
  ha_peer_sql_nolog "INSERT INTO golden_ha.peer_requests (action, payload) VALUES ('$1', JSON_OBJECT('token','$2','from','$HA_SITE')); SELECT LAST_INSERT_ID();" >/dev/null 2>&1
}

# sw_peer_request <action> <wait-seconds>: send a peer request and poll every HA_POLL seconds for its
# result. A failed insert is never taken as "not delivered" (it may still commit): while the peer shows
# no row for the token the insert is re-sent with the same token (every peer action is idempotent).
# Sets SW_PEER_TOKEN and SW_PEER_RESULT = ok | <error text> | pending | none (no row) | unknown
# (peer silent). Exit 0 only when the result is ok.
sw_peer_request() {
  local action="$1" wait="$2" end r
  SW_PEER_TOKEN="$(python3 -c 'import uuid; print(uuid.uuid4().hex)')"
  if [ "$SW_DRY" = 1 ]; then
    ha_log "DRY: peer request $action (wait ${wait}s for its result)"
    SW_PEER_RESULT=ok; return 0
  fi
  SW_PEER_RESULT=unknown
  sw_peer_send "$action" "$SW_PEER_TOKEN" || ha_log "peer request $action: insert failed, will look for the row"
  ha_log "peer request $action sent (token $SW_PEER_TOKEN), waiting up to ${wait}s"
  end=$((SECONDS + wait))
  while :; do
    if r="$(sw_peer_result "$action" "$SW_PEER_TOKEN")"; then
      SW_PEER_RESULT="$r"
      case "$r" in
        none) sw_peer_send "$action" "$SW_PEER_TOKEN" || true ;;
        pending) ;;
        *) break ;;
      esac
    fi
    [ "$SECONDS" -ge "$end" ] && break
    sleep "${HA_POLL:-5}"
  done
  ha_log "peer request $action: $SW_PEER_RESULT"
  [ "$SW_PEER_RESULT" = ok ]
}
