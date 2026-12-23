"""python3 -m unittest discover -s scripts/tests   (no OLT, no database)"""
import os
import sys
import tempfile
import unittest
from unittest import mock

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
import sync_ont_down_cause as m

SN = "5A544547CF50E223"
# Bijule MA5683T, 2026-12-23, with a pager break as the OLT prints it
REAL = """display ont register-info 0 108
 ------------------------------------------------------------------------------
  Index               : 10
  Auth-type           : SN-auth
  SN                  : 5A544547CF50E223 (ZTEG-CF50E223)
  TYPE                : F6620V2.0
  UpTime              : 2026-12-23 17:20:06+05:45
  DownTime            : -
  DownCause           : -
 ------------------------------------------------------------------------------
  Index               : 9
  Auth-type           : SN-auth
---- More ( Press 'Q' to break ) ----\x1b[37D                                     \x1b[37D  SN                  : 5A544547CF50E223 (ZTEG-CF50E223)
  TYPE                : F6620V2.0
  UpTime              : 2026-12-23 17:16:57+05:45
  DownTime            : 2026-12-23 17:19:19+05:45
  DownCause           : ONT dying-gasp
 ------------------------------------------------------------------------------
 Total :  2

Bijule-Olt-hauwei(config-if-gpon-0/4)#"""
NOW = m.parse_time("2026-12-23 17:27:32+05:45")


class Parse(unittest.TestCase):
    def test_online_ont_with_a_power_loss(self):
        s = m.summarize(m.parse_register_info(REAL), SN, NOW)
        self.assertEqual(s, {"cause": "dying-gasp", "down_ago": 493, "online_secs": 446})

    def test_offline_ont_has_no_online_time(self):
        out = REAL.replace("DownTime            : -", "DownTime            : 2026-12-23 17:25:32+05:45") \
                  .replace("DownCause           : -", "DownCause           : LOS")
        s = m.summarize(m.parse_register_info(out), SN, NOW)
        self.assertEqual(s, {"cause": "LOS", "down_ago": 120, "online_secs": None})

    def test_other_onts_history_on_a_reused_id_is_ignored(self):
        s = m.summarize(m.parse_register_info(REAL), "485754430D88059C", NOW)
        self.assertEqual(s, {"cause": None, "down_ago": None, "online_secs": None})

    def test_never_registered(self):
        self.assertEqual(m.parse_register_info("display ont register-info 0 1\n Total :  0\n"), [])

    def test_truncated_or_rejected_output_is_not_an_answer(self):
        self.assertIsNone(m.parse_register_info(REAL.split(" Total")[0]))
        self.assertIsNone(m.parse_register_info(REAL.replace("Total :  2", "Total :  3")))
        self.assertIsNone(m.parse_register_info("  % Parameter error, the error locates at '^'"))


class Session(unittest.TestCase):
    ONTS = [{"id": i, "serial_number": SN, "frame": 0, "slot": s, "pon_port": 0, "ont_id": i} for i, s in ((108, 4), (7, 4), (9, 0))]

    def fake(self, step=0.0):
        self.sent, self.t = [], 0.0

        def ex(tn, cmd, timeout=30):
            self.sent.append(cmd)
            self.t += step
            if cmd == "display time":
                return "display time\n  2026-12-23 17:27:32+05:45\n"
            return REAL.replace("register-info 0 108", cmd.split("ont ")[-1]) if "register" in cmd else ""
        return mock.patch.object(m.common, "exec_cmd", ex)

    def test_checks_all_and_switches_board(self):
        saved = []
        with self.fake():
            n, causes = m.collect(None, self.ONTS, 40, lambda t, s: saved.append(t["id"]), clock=lambda: self.t)
        self.assertEqual((n, saved, causes), (3, [108, 7, 9], {"dying-gasp": 3}))
        self.assertEqual([c for c in self.sent if "interface" in c], ["interface gpon 0/4", "interface gpon 0/0"])

    def test_stops_at_the_budget(self):
        with self.fake(step=10):
            n, _ = m.collect(None, self.ONTS * 10, 60, lambda t, s: None, clock=lambda: self.t)
        self.assertLess(n, 5)

    def test_only_display_and_navigation_commands_can_be_sent(self):
        for bad in ("reboot", "undo ont 0 1", "ont reset 0 1", "display time\r\nreboot", "save"):
            with self.assertRaises(ValueError):
                m.run_cmd(None, bad)


class Ha(unittest.TestCase):
    def test_only_an_unfrozen_primary_or_a_node_without_ha_runs(self):
        with tempfile.TemporaryDirectory() as d:
            self.assertIsNone(m.ha_blocked(d))
            for role, ok in (("primary\n", True), ("secondary\n", False), ("", False)):
                with open(os.path.join(d, "role"), "w") as f:
                    f.write(role)
                self.assertEqual(m.ha_blocked(d) is None, ok, role)
            with open(os.path.join(d, "role"), "w") as f:
                f.write("primary")
            open(os.path.join(d, "frozen"), "w").close()
            self.assertIsNotNone(m.ha_blocked(d))


if __name__ == "__main__":
    unittest.main()
