#!/usr/bin/env python3
"""
Airlink Golden - record why and when each ONT last went down (dying-gasp = power, LOS = fibre).

Reads `display ont register-info <port> <ont>` on the Bijule Huawei OLT and fills last_down_cause, last_down_at,
online_since and info_at in ont_inventory, which the NMS ONT health panel shows. Display commands only.

The OLT allows ONE login at a time for this account ("Reenter times have reached the upper limit"), so while this
runs, provisioning and correlate_cpe_serials.py cannot log in. Hence:
  * one short session per run (SESSION_BUDGET seconds), scheduled between the other jobs;
  * one login attempt; a busy OLT means skip, the next run catches up;
  * ONTs whose customer's PPPoE session just ended go first, then those checked longest ago.
The OLT keeps the last 10 registrations of an ONT, so checking later does not lose the last down cause.

Usage: sync_ont_down_cause.py [--ont F/S/P/ID] [--dry-run]
"""

import argparse
import os
import re
import subprocess
import sys
import time
import warnings
from datetime import datetime, timedelta

warnings.filterwarnings("ignore", category=DeprecationWarning)
import telnetlib

import sync_ont_optical as common

OLT_ID = int(os.getenv("DOWN_CAUSE_OLT_ID", "1"))  # Bijule
SESSION_BUDGET = 40  # seconds of OLT session per run
MAX_ONTS = 60        # more than fit in the budget
HA_DIR = os.getenv("HA_DIR", "/var/lib/golden-ha")

PAGER_RE = re.compile(r"---- More \( Press 'Q' to break \) ----|\x1b\[\d+D")
FIELD_RE = re.compile(r"^\s*([A-Za-z-]+)\s*:\s*(.*?)\s*$")
TOTAL_RE = re.compile(r"^\s*Total\s*:\s*(\d+)", re.M)
TIME_RE = re.compile(r"\d{4}-\d\d-\d\d \d\d:\d\d:\d\d[+-]\d\d:\d\d")
SAFE_CMD_RE = re.compile(r"enable|config|quit|scroll 512|interface gpon \d+/\d+|display [a-z0-9 -]+")


class Busy(Exception):
    """The OLT has no free session for this account."""


def ha_blocked(ha_dir=HA_DIR):
    """Why this node must not touch the OLT (frozen, or not the primary), or None."""
    if os.path.exists(os.path.join(ha_dir, "frozen")):
        return "node is frozen"
    try:
        with open(os.path.join(ha_dir, "role")) as f:
            role = f.read().strip()
    except FileNotFoundError:
        return None  # no HA on this node
    return None if role == "primary" else f"node role is '{role}'"


def parse_time(text):
    m = TIME_RE.search(text or "")
    return datetime.fromisoformat(m.group(0)) if m else None


def parse_register_info(out):
    """List of {"sn", "up", "down", "cause"}, newest first; None when the output is not a complete answer."""
    out = PAGER_RE.sub("", out)
    total = TOTAL_RE.search(out)
    if not total:
        return None
    entries = []
    for line in out.splitlines():
        m = FIELD_RE.match(line)
        if not m:
            continue
        key, val = m.group(1).lower(), m.group(2)
        if key == "index":
            entries.append({"sn": "", "up": None, "down": None, "cause": None})
        elif not entries:
            continue
        elif key == "sn":
            entries[-1]["sn"] = val.split()[0].upper() if val else ""
        elif key == "uptime":
            entries[-1]["up"] = parse_time(val)
        elif key == "downtime":
            entries[-1]["down"] = parse_time(val)
        elif key == "downcause" and val not in ("", "-"):
            # "ONT dying-gasp" here is "dying-gasp" in `display ont info`, the form the NMS uses
            entries[-1]["cause"] = re.sub(r"^ONT\s+", "", val)[:64]
    if len(entries) != int(total.group(1)):
        return None  # truncated
    return entries


def summarize(entries, serial, olt_now):
    """
    Seconds since the last down and since the ONT came online, by the OLT's own clock: that clock is wrong
    (Bijule runs about an hour slow), so only differences are used and the caller subtracts them from NOW().
    """
    mine = [e for e in entries if e["sn"] == serial.upper() and e["up"]]
    mine.sort(key=lambda e: e["up"], reverse=True)
    res = {"cause": None, "down_ago": None, "online_secs": None}
    if not mine:
        return res

    def ago(t):
        return max(0, int((olt_now - t).total_seconds()))

    if mine[0]["down"] is None:
        res["online_secs"] = ago(mine[0]["up"])
    last = next((e for e in mine if e["down"]), None)
    if last:
        res["cause"], res["down_ago"] = last["cause"], ago(last["down"])
    return res


def pick_targets(cur, olt_id, limit=MAX_ONTS):
    """ONTs whose customer dropped since their last check (newest drop first), then the longest unchecked."""
    cur.execute("""
        SELECT i.id, i.serial_number, i.frame, i.slot, i.pon_port, i.ont_id, MAX(a.acctstoptime) AS dropped
        FROM radacct a
        JOIN pppoe_customers c ON c.username = a.username
        JOIN ont_inventory i ON i.serial_number = c.onu_serial_number AND i.olt_id = %s
        WHERE a.acctstoptime > NOW() - INTERVAL 1 DAY
          AND (i.info_at IS NULL OR a.acctstoptime > i.info_at)
        GROUP BY i.id ORDER BY dropped DESC LIMIT %s""", (olt_id, limit))
    dropped = list(cur.fetchall())
    cur.execute("""
        SELECT id, serial_number, frame, slot, pon_port, ont_id FROM ont_inventory
        WHERE olt_id = %s ORDER BY info_at IS NOT NULL, info_at, run_state <> 'online', slot, pon_port, ont_id
        LIMIT %s""", (olt_id, limit))
    seen = {r["id"] for r in dropped}
    return (dropped + [r for r in cur.fetchall() if r["id"] not in seen])[:limit]


def store(cur, row_id, s):
    cur.execute("""
        UPDATE ont_inventory SET
          last_down_cause = %s,
          last_down_at = NOW() - INTERVAL %s SECOND,
          online_since = NOW() - INTERVAL %s SECOND,
          info_at = NOW()
        WHERE id = %s""", (s["cause"], s["down_ago"], s["online_secs"], row_id))


def run_cmd(tn, cmd, timeout=8):
    if not SAFE_CMD_RE.fullmatch(cmd):
        raise ValueError(f"refusing to send '{cmd}'")
    return common.exec_cmd(tn, cmd, timeout=timeout)


def login(host, user, password):
    tn = telnetlib.Telnet(host, 23, timeout=12)
    try:
        tn.expect([re.compile(rb"(?i)user(name)?\s*:\s*")], timeout=10)
        tn.write(user.encode("ascii") + b"\r\n")
        tn.expect([re.compile(rb"(?i)pass(word)?\s*:\s*")], timeout=10)
        tn.write(password.encode("ascii") + b"\r\n")
        idx, _, out = tn.expect([re.compile(rb"(?i)reenter times"), common.PROMPT_RE], timeout=10)
        if idx == 0 or b"eenter times" in out:
            raise Busy("another session of this account is open")
        if idx != 1:
            raise RuntimeError("login failed: no prompt")
        return tn
    except EOFError:
        tn.close()
        raise Busy("the OLT closed the connection")
    except BaseException:
        tn.close()
        raise


def collect(tn, targets, budget, save, clock=time.monotonic):
    """Checks targets until the budget runs out. Returns (checked, causes)."""
    started, checked, causes, board = clock(), 0, {}, None
    run_cmd(tn, "enable")
    run_cmd(tn, "scroll 512")
    olt_now, at = parse_time(run_cmd(tn, "display time")), clock()
    if olt_now is None:
        raise RuntimeError("cannot read the OLT clock")
    run_cmd(tn, "config")
    for t in targets:
        if clock() - started > budget:
            break
        fs = f"{t['frame']}/{t['slot']}"
        if board != fs:
            if board is not None:
                run_cmd(tn, "quit")
            run_cmd(tn, f"interface gpon {fs}")
            board = fs
        cmd = f"display ont register-info {t['pon_port']} {t['ont_id']}"
        out = run_cmd(tn, cmd)
        entries = parse_register_info(out) if common.output_is_for(out, cmd) else None
        if entries is None:
            print(f"  [!] {fs}/{t['pon_port']} ONT {t['ont_id']}: no usable answer, skipped")
            continue
        s = summarize(entries, t["serial_number"], olt_now + timedelta(seconds=clock() - at))
        save(t, s)
        checked += 1
        causes[s["cause"] or "none recorded"] = causes.get(s["cause"] or "none recorded", 0) + 1
    return checked, causes


def enter_nms_netns():
    """The OLTs are reachable only through the NMS container's tunnel: re-run inside its network namespace."""
    if os.getenv("GOLDEN_JOBS_IN_NMS_NETNS") == "1":
        return
    pid = subprocess.check_output(["docker", "inspect", "airlink-nms-golden", "--format", "{{.State.Pid}}"]).decode().strip()
    if pid in ("", "0"):
        raise RuntimeError("airlink-nms-golden is not running")
    os.environ["GOLDEN_JOBS_IN_NMS_NETNS"] = "1"
    os.execvp("nsenter", ["nsenter", "-t", pid, "-n", sys.executable, os.path.abspath(__file__)] + sys.argv[1:])


def main():
    ap = argparse.ArgumentParser(description="Record the last down cause of the Bijule OLT's ONTs")
    ap.add_argument("--ont", help="check one ONT only, F/S/P/ID")
    ap.add_argument("--dry-run", action="store_true", help="print, do not write to the database")
    args = ap.parse_args()

    blocked = ha_blocked()
    if blocked:
        print(f"[*] Skipped: {blocked}")
        return 0
    enter_nms_netns()

    conn = common.get_db()
    with conn.cursor() as cur:
        cur.execute("""SELECT d.name, d.ip, o.login_user, o.login_pass_enc FROM olts o
                       JOIN devices d ON d.id = o.device_id WHERE o.device_id = %s AND d.enabled = 1""", (OLT_ID,))
        olt = cur.fetchone()
        if not olt:
            print(f"[-] OLT #{OLT_ID} not found or disabled")
            return 1
        if args.ont:
            f, s, p, o = (int(x) for x in args.ont.split("/"))
            cur.execute("""SELECT id, serial_number, frame, slot, pon_port, ont_id FROM ont_inventory
                           WHERE olt_id=%s AND frame=%s AND slot=%s AND pon_port=%s AND ont_id=%s""", (OLT_ID, f, s, p, o))
            targets = list(cur.fetchall())
        else:
            targets = pick_targets(cur, OLT_ID)

        def save(t, s):
            if args.ont or args.dry_run:
                print(f"  {t['frame']}/{t['slot']}/{t['pon_port']} ONT {t['ont_id']} {t['serial_number']}: {s}")
            if not args.dry_run:
                store(cur, t["id"], s)

        stamp = time.strftime("%F %T")
        try:
            tn = login(olt["ip"], olt["login_user"], common.decrypt_password(olt["login_pass_enc"]))
        except Busy as e:
            print(f"[*] {stamp} {olt['name']}: skipped, {e}")
            return 0
        began = time.monotonic()
        try:
            checked, causes = collect(tn, targets, SESSION_BUDGET, save)
        finally:
            try:
                for _ in range(3):  # interface, config, enable: free the only session at once
                    tn.write(b"quit\r\n")
                time.sleep(0.5)
            except OSError:
                pass
            tn.close()
    print(f"[+] {stamp} {olt['name']}: {checked} of {len(targets)} ONTs checked in "
          f"{time.monotonic() - began:.0f}s: {causes}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
