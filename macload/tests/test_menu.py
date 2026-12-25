"""Tests for menu.py's H2 line, history and fan toggle, and collect.py's fan pin. Run: /usr/bin/python3 -m unittest discover -s ~/.local/share/fleet/mac-load/tests -p 'test_menu*.py'"""
import contextlib
import importlib.util
import io
import os
import sys
import tempfile
import unittest
from unittest import mock

ROOT = os.path.dirname(os.path.dirname(os.path.realpath(__file__)))
sys.path.insert(0, ROOT)
spec = importlib.util.spec_from_file_location("menu", os.path.join(ROOT, "menu.py"))
menu = importlib.util.module_from_spec(spec)
spec.loader.exec_module(menu)
import collect  # noqa: E402

GIB = 1024 ** 3


def mm(cpu=0.59, gpu=0.13, used=18.3, total=32, swap=0.0):
    return {"cpu_usage_pct": cpu, "gpu_usage": [1000, gpu],
            "memory": {"ram_usage": used * GIB, "ram_total": total * GIB, "swap_usage": swap * GIB}}


class History(unittest.TestCase):
    def test_appends_and_caps(self):
        hist = []
        for i in range(25):
            hist = menu.update_history(hist, 1000 + i * 5, 50 + i, 10)
        self.assertEqual(len(hist), 18)
        self.assertEqual(hist[-1][1], 74)

    def test_drops_old_samples(self):
        hist = [[100, 10, 1], [250, 20, 2], [290, 30, 3]]
        self.assertEqual(menu.update_history(hist, 400), [[250, 20, 2], [290, 30, 3]])

    def test_offline_adds_nothing(self):
        self.assertEqual(menu.update_history([[95, 10, 1]], 100), [[95, 10, 1]])

    def test_round_trip(self):
        with tempfile.TemporaryDirectory() as d:
            p = os.path.join(d, "h.json")
            self.assertEqual(menu.load_history(p), [])
            menu.save_history([[1, 2, 3, 4]], p)
            self.assertEqual(menu.load_history(p), [[1, 2, 3, 4]])

    def test_old_samples_without_memory_still_load(self):
        with tempfile.TemporaryDirectory() as d:
            p = os.path.join(d, "h.json")
            menu.save_history([[1, 2, 3], [2, 3, 4, 55]], p)
            self.assertEqual(menu.load_history(p), [[1, 2, 3, None], [2, 3, 4, 55]])

    def test_records_memory(self):
        self.assertEqual(menu.update_history([], 100, 50.04, 10, 61.26), [[100, 50.0, 10, 61.3]])


class FirstLine(unittest.TestCase):
    def test_normal(self):
        line = menu.first_line(mm(), {"disk": {"free": 124e9, "total": 995e9}, "battery": {"pct": 80, "ac": True}},
                               [[0, 30.4, 12.0, None], [10, 59.0, 13.2, 57.2]])
        self.assertEqual(line, "H2 cpu=59:0 gpu=13:0 mem=57:0 cpuh=30,59 gpuh=12,13 memh=57 off=0")

    def test_hot_capped_and_extras(self):
        line = menu.first_line(mm(cpu=1.0, gpu=0.95, used=29.5), {"disk": {"free": 22e9, "total": 995e9},
                                                                    "battery": {"pct": 15, "ac": False}}, [])
        self.assertEqual(line, "H2 cpu=99:2 gpu=95:2 mem=92:2 cpuh= gpuh= memh= disk=22:2 batt=15:2 off=0")

    def test_swap_makes_memory_amber(self):
        self.assertIn("mem=50:1", menu.first_line(mm(used=16, swap=3), {}, []))

    def test_offline(self):
        self.assertEqual(menu.first_line(None, None, [[0, 40, 5, 60]]),
                         "H2 cpu=--:0 gpu=--:0 mem=--:0 cpuh=40 gpuh=5 memh=60 off=1")


class Thresholds(unittest.TestCase):
    def test_disk(self):
        self.assertIsNone(menu.disk_cell({"free": 60e9, "total": 1e12}))
        self.assertEqual(menu.disk_cell({"free": 59.5e9, "total": 1e12}), (59, 1))
        self.assertEqual(menu.disk_cell({"free": 24e9, "total": 1e12}), (24, 2))
        self.assertIsNone(menu.disk_cell(None))

    def test_battery(self):
        self.assertIsNone(menu.batt_cell({"pct": 50, "ac": True}))
        self.assertEqual(menu.batt_cell({"pct": 50, "ac": False}), (50, 0))
        self.assertEqual(menu.batt_cell({"pct": 19, "ac": False}), (19, 2))
        self.assertIsNone(menu.batt_cell(None))

    def test_status(self):
        self.assertEqual(menu.status(1.0, 50), ("calm", 0))
        self.assertEqual(menu.status(2.5, 50), ("busy", 1))
        self.assertEqual(menu.status(1.0, 85), ("busy", 1))
        self.assertEqual(menu.status(4.2), ("overloaded", 2), "no CPU reading: load decides")
        self.assertEqual(menu.status(4.8, 40, 50), ("busy", 1), "high load with half the CPU idle isn't overloaded")
        self.assertEqual(menu.status(4.8, 40, 95), ("overloaded", 2))
        self.assertEqual(menu.status(10.5, 40, 50), ("overloaded", 2), "runaway load whatever the CPU reads")
        self.assertEqual(menu.status(1.8, 60, 97), ("busy", 1), "every core busy reads busy at low load")
        self.assertEqual(menu.status(1.8, 60, 50), ("calm", 0))

    def test_per_core_takes_higher_of_1_and_5_minute(self):
        self.assertAlmostEqual(menu.per_core({"load": [60, 40, 30], "cores": 10}), 6.0)
        self.assertAlmostEqual(menu.per_core({"load": [25, 70, 69], "cores": 18}), 70 / 18)


class Collect(unittest.TestCase):
    def test_pmset(self):
        self.assertEqual(collect.parse_pmset("Now drawing from 'AC Power'\n -InternalBattery-0 (id=1)\t80%; AC attached;"),
                         {"pct": 80, "ac": True})
        self.assertEqual(collect.parse_pmset("Now drawing from 'Battery Power'\n -InternalBattery-0\t64%; discharging;"),
                         {"pct": 64, "ac": False})
        self.assertIsNone(collect.parse_pmset("Now drawing from 'AC Power'\n"))

    def test_heavy_command(self):
        self.assertEqual(collect.heavy_command("/usr/bin/python3 /Users/x/.local/bin/heavy -- npm run typecheck"),
                         "npm run typecheck")
        self.assertEqual(collect.heavy_command("python3 heavy --here -- bash -c npm test"), "npm test")

    def test_heavy_jobs_reads_held_slots_only(self):
        import fcntl
        with tempfile.TemporaryDirectory() as d:
            held, free = os.path.join(d, "slot1.lock"), os.path.join(d, "slot2.lock")
            for p in (held, free):
                with open(p, "w") as f:
                    f.write(str(os.getpid()))
            fd = os.open(held, os.O_RDWR)
            fcntl.flock(fd, fcntl.LOCK_EX)
            try:
                jobs = collect.heavy_jobs({}, folder=d)
            finally:
                os.close(fd)
            self.assertEqual([j["slot"] for j in jobs], [1])
            self.assertEqual(jobs[0]["pid"], os.getpid())


class Fans(unittest.TestCase):
    """The three fan modes, follow's temperature hysteresis and the per-minute step, against a fake worker-fans."""

    def setUp(self):
        self.d = tempfile.mkdtemp()
        self.tool = os.path.join(self.d, "worker-fans")
        self.pin = os.path.join(self.d, "state", "fans-pinned")
        self.mode = os.path.join(self.d, "state", "fans-mode")
        self.follow = os.path.join(self.d, "state", "fans-follow.json")
        self.log = os.path.join(self.d, "calls")
        self.runs = []
        self.real_run = collect.fan_run
        collect.fan_run = lambda mode, tool=None: (self.runs.append(mode), (True, "ok"))[1]
        self.real_thermal = collect.thermal_state
        collect.thermal_state = lambda: "nominal"   # this Mac's live state would make follow's tests flaky

    def tearDown(self):
        collect.fan_run = self.real_run
        collect.thermal_state = self.real_thermal

    def fake(self, forced, target=4296):
        with open(self.tool, "w") as f:
            f.write("#!/bin/sh\necho \"$@\" >> %s\n" % self.log)
            f.write("echo '{\"forced\": %s, \"fans\": [{\"id\": 0, \"mode\": %d, \"max\": 4296, \"target\": %d}]}'\n"
                    % ("true" if forced else "false", 1 if forced else 0, target))
        os.chmod(self.tool, 0o755)

    def paths(self):
        return {"tool": self.tool, "pin": self.pin, "mode_path": self.mode, "follow_path": self.follow}

    def set_mode(self, mode):
        os.makedirs(os.path.dirname(self.mode), exist_ok=True)
        with open(self.mode, "w") as f:
            f.write(mode + "\n")

    def test_state_when_not_installed(self):
        st = collect.fan_state(self.tool, self.pin, self.mode, self.follow)
        self.assertEqual((st["installed"], st["mode"], st["pinned"], st["forced"]), (False, "auto", False, False))

    def test_old_pin_file_reads_as_pinned(self):
        os.makedirs(os.path.dirname(self.pin))
        open(self.pin, "w").close()
        self.assertEqual(collect.fan_mode(self.mode, self.pin), "pinned")
        self.set_mode("follow")
        self.assertEqual(collect.fan_mode(self.mode, self.pin), "follow")

    def test_at_max(self):
        self.assertTrue(collect.fans_at_max({"fans": [{"mode": 1, "max": 4296, "target": 4296}]}))
        self.assertFalse(collect.fans_at_max({"fans": [{"mode": 1, "max": 4296, "target": 2000}]}))
        self.assertFalse(collect.fans_at_max({"fans": [{"mode": 0, "max": 4296, "target": 4296}]}))
        self.assertFalse(collect.fans_at_max({"fans": []}))
        self.assertFalse(collect.fans_at_max(None))

    def test_follow_step_hysteresis(self):
        st = collect.follow_step({}, 1.0, 60, 0)
        self.assertFalse(st["up"])
        st = collect.follow_step(st, 1.0, 88, 60)           # one hot reading isn't enough
        self.assertEqual((st["up"], st["hot_run"]), (False, 1))
        st = collect.follow_step(st, 1.0, 89, 120)          # the second in a row is
        self.assertTrue(st["up"])
        self.assertEqual(st["changed"], 120)
        st = collect.follow_step(st, 1.0, 65, 180)          # calm starts
        self.assertEqual((st["up"], st["calm_since"]), (True, 180))
        st = collect.follow_step(st, 1.0, 75, 240)          # between the marks: the calm clock restarts
        self.assertEqual((st["up"], st["calm_since"]), (True, None))
        for t in (300, 360, 420, 480, 540):
            st = collect.follow_step(st, 1.0, 65, t)
            self.assertTrue(st["up"], t)
        st = collect.follow_step(st, 1.0, 65, 600)          # 5 minutes under 70 °C: the first step down
        self.assertEqual((st["up"], st["level"], st["changed"], st["calm_since"]), (True, 60, 600, 600))
        st = collect.follow_step(st, 1.0, 65, 660)
        self.assertEqual(st["level"], 60)
        st = collect.follow_step(st, 1.0, 65, 720)          # 2 more minutes: the next
        self.assertEqual((st["up"], st["level"], st["changed"]), (True, 35, 720))
        st = collect.follow_step(st, 1.0, 65, 840)          # 2 more: macOS gets them back
        self.assertEqual((st["up"], st["level"], st["changed"]), (False, None, 840))

    def test_follow_step_steps_hold_and_climb(self):
        st = {"up": True, "level": 60, "calm_since": 0, "changed": 0}
        st = collect.follow_step(st, 1.0, 75, 60)           # warm but not hot: holds 60%, calm clock restarts
        self.assertEqual((st["up"], st["level"], st["calm_since"]), (True, 60, None))
        st = collect.follow_step(st, 1.0, 88, 120)
        st = collect.follow_step(st, 1.0, 88, 180)          # hot twice: straight back to max
        self.assertEqual((st["level"], st["changed"]), (100, 180))
        st = collect.follow_step({"up": True, "level": 35, "calm_since": 0}, 1.0, 60, 60, "serious")
        self.assertEqual(st["level"], 100)                  # throttling: max at once from any step
        st = collect.follow_step({"up": True, "calm_since": 0}, 1.0, 60, 300)
        self.assertEqual(st["level"], 60)                   # a state from before the steps reads as max

    def test_follow_step_ignores_load(self):
        st = {}
        for t in (0, 60, 120):
            st = collect.follow_step(st, 10.0, 60, t)
            self.assertFalse(st["up"])
        self.assertEqual(st["per_core"], 10.0)              # still recorded

    def test_follow_step_hot_run_breaks(self):
        st = collect.follow_step({}, 0.5, 88, 0)
        st = collect.follow_step(st, 0.5, 80, 60)           # not hot: the run starts over
        st = collect.follow_step(st, 0.5, 88, 120)
        self.assertEqual((st["up"], st["hot_run"]), (False, 1))
        st = collect.follow_step(st, 0.5, None, 180)        # a missing reading breaks it too
        self.assertEqual(st["hot_run"], 0)

    def test_follow_step_temperature(self):
        st = collect.follow_step({"up": True, "calm_since": 0}, 0.5, 72, 400)   # 72 °C isn't cool yet
        self.assertEqual((st["up"], st["calm_since"]), (True, None))
        st = collect.follow_step({"up": True, "calm_since": 0}, 0.5, 86, 400)   # one hot reading keeps it up
        self.assertEqual((st["up"], st["calm_since"]), (True, None))
        self.assertEqual(collect.follow_step({"up": True, "calm_since": 0}, 0.5, None, 400)["level"], 60)

    def test_follow_step_thermal_state(self):
        st = collect.follow_step({}, 1.0, 72, 0, "serious")      # macOS throttling: up at once, under 85 °C
        self.assertEqual((st["up"], st["changed"], st["thermal"]), (True, 0, "serious"))
        self.assertTrue(collect.follow_step({}, 1.0, None, 0, "critical")["up"])
        self.assertFalse(collect.follow_step({}, 1.0, 72, 0, "fair")["up"])
        for t in (60, 120, 180, 240, 300, 360):                  # cool CPU, still serious: stays up, no calm clock
            st = collect.follow_step(st, 1.0, 60, t, "serious")
            self.assertEqual((st["up"], st["calm_since"]), (True, None))
        st = collect.follow_step(st, 1.0, 60, 420, "fair")       # calm starts once both are down
        self.assertEqual((st["up"], st["calm_since"]), (True, 420))
        st = collect.follow_step(st, 1.0, 60, 720, "nominal")
        self.assertEqual((st["up"], st["level"]), (True, 60))

    def test_follow_moves_the_fans_on_thermal_state(self):
        self.set_mode("follow")
        self.fake(forced=False)
        msg, info = collect.apply_fans(2.5, 75, now=0, thermal="serious", **self.paths())
        self.assertIn("follow load: up", msg)
        self.assertIn("thermal serious", msg)
        self.assertEqual((info["up"], info["thermal"]), (True, "serious"))
        self.assertEqual(self.runs, ["max"])

    def test_auto_does_nothing(self):
        self.fake(forced=True)
        self.set_mode("auto")
        self.assertEqual(collect.apply_fans(3.0, 90, **self.paths()), (None, {"mode": "auto"}))
        self.assertEqual(self.runs, [])

    def test_not_installed_does_nothing(self):
        self.set_mode("follow")
        self.assertEqual(collect.apply_fans(3.0, 90, **self.paths()), (None, None))

    def test_pinned_reapplies_max_only_when_released(self):
        self.set_mode("pinned")
        self.fake(forced=True)
        self.assertIsNone(collect.apply_fans(0.1, None, **self.paths())[0])
        self.fake(forced=False)
        self.assertIn("ok", collect.apply_fans(0.1, None, **self.paths())[0])
        self.assertEqual(self.runs, ["max"])

    def test_follow_moves_the_fans(self):
        self.set_mode("follow")
        self.fake(forced=False)
        self.assertIsNone(collect.apply_fans(2.5, 90, now=0, **self.paths())[0])
        msg, info = collect.apply_fans(2.5, 90, now=60, **self.paths())
        self.assertIn("follow load: up", msg)
        self.assertEqual((info["mode"], info["up"], info["temp"]), ("follow", True, 90))
        self.fake(forced=True)
        for t in (120, 180, 240, 300, 360):
            self.assertIsNone(collect.apply_fans(1.0, 60, now=t, **self.paths())[0])
        msg, info = collect.apply_fans(1.0, 60, now=420, **self.paths())
        self.assertIn("down to 60%", msg)
        self.assertEqual((info["up"], info["level"]), (True, 60))
        self.fake(forced=True, target=2578)                 # 60% of 4296, as worker-fans set 60 leaves it
        self.assertIsNone(collect.apply_fans(1.0, 60, now=480, **self.paths())[0])
        self.assertIn("down to 35%", collect.apply_fans(1.0, 60, now=540, **self.paths())[0])
        self.fake(forced=True, target=1504)
        msg, info = collect.apply_fans(1.0, 60, now=660, **self.paths())
        self.assertIn("back to automatic", msg)
        self.assertEqual(self.runs, ["max", "set 60", "set 35", "auto"])
        # Not forced and calm: nothing to do.
        self.fake(forced=False)
        self.assertIsNone(collect.apply_fans(1.0, 60, now=720, **self.paths())[0])
        self.assertEqual(self.runs, ["max", "set 60", "set 35", "auto"])

    def test_follow_without_set_goes_back_to_automatic(self):
        self.set_mode("follow")
        self.fake(forced=True)
        collect._write(self.follow, '{"up": true, "calm_since": 0, "changed": 0}')
        collect.fan_run = lambda mode, tool=None: (self.runs.append(mode), (not mode.startswith("set"), "no"))[1]
        msg, info = collect.apply_fans(1.0, 60, now=300, **self.paths())
        self.assertIn("couldn't step down to 60%", msg)
        self.assertEqual(self.runs, ["set 60", "auto"])
        self.assertEqual((info["up"], info["level"]), (False, None))
        self.assertFalse(collect.load_follow(self.follow)["up"])

    def test_at_level(self):
        self.assertTrue(collect.fans_at({"fans": [{"mode": 1, "max": 4296, "target": 2578}]}, 60))
        self.assertFalse(collect.fans_at({"fans": [{"mode": 1, "max": 4296, "target": 4296}]}, 60))
        self.assertFalse(collect.fans_at({"fans": [{"mode": 0, "max": 4296, "target": 2578}]}, 60))

    def test_follow_reads_temperature_only_in_follow(self):
        calls = []
        self.fake(forced=False)
        self.set_mode("pinned")
        collect.apply_fans(0.1, lambda: calls.append(1) or 90, **self.paths())
        self.assertEqual(calls, [])
        self.set_mode("follow")
        collect.apply_fans(0.1, lambda: calls.append(1) or 90, **self.paths())
        self.assertEqual(calls, [1])

    def test_pin_only_after_max_succeeds(self):
        self.fake(forced=False)
        collect.fan_run = lambda mode, tool=None: (False, "sudo: a password is required")
        self.assertIn("not pinned", collect.action_fans("max", **self.paths()))
        self.assertEqual(collect.fan_mode(self.mode, self.pin), "auto")
        collect.fan_run = lambda mode, tool=None: (True, "ok")
        self.assertIn("pinned at max", collect.action_fans("pin", **self.paths()))
        self.assertEqual(collect.fan_mode(self.mode, self.pin), "pinned")
        self.assertIn("automatic", collect.action_fans("auto", **self.paths()))
        self.assertEqual(collect.fan_mode(self.mode, self.pin), "auto")
        self.assertIn("bad fan mode", collect.action_fans("loud", **self.paths()))

    def test_a_fan_pick_and_the_minutes_step_never_overlap(self):
        self.fake(forced=False)
        paths = self.paths()
        collect.action_fans("auto", **paths)
        with collect.fan_lock(0, paths["mode_path"]), mock.patch.object(collect, "FAN_LOCK_WAIT", 0):
            self.assertIsInstance(collect.action_fans("follow", **paths), collect.Refused)
            self.assertEqual(collect.fan_mode(paths["mode_path"], paths["pin"]), "auto", "a busy pick writes nothing")
            self.assertEqual(collect.tick_fans(3.0, temp=90, **paths), (None, None), "that minute does nothing")
        self.assertEqual(collect.tick_fans(3.0, temp=90, **paths), (None, {"mode": "auto"}))

    def test_switching_from_pinned_to_follow_keeps_max_through_the_calm_minutes(self):
        os.makedirs(os.path.dirname(self.pin))
        open(self.pin, "w").close()
        self.fake(forced=True)
        msg = collect.action_fans("follow", temp=50, **self.paths())
        self.assertIn("following load, fans at max", msg)
        self.assertFalse(os.path.exists(self.pin))
        self.assertEqual(collect.fan_mode(self.mode, self.pin), "follow")
        self.assertEqual(self.runs, [])
        self.assertTrue(collect.fan_state(self.tool, self.pin, self.mode, self.follow)["up"])

    def test_menu_radio_items(self):
        mmv = {"fans": [{"name": "Fan0", "rpm": 4292, "max_rpm": 4296}]}
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            menu.fan_rows(mmv, {"installed": True, "mode": "follow", "up": True, "forced": True, "since": 1795000000})
        text = out.getvalue()
        self.assertIn("4292 rpm, follow load, at max since", text)
        lines = text.splitlines()
        follow = next(line for line in lines if line.startswith("Follow load |"))
        self.assertIn("param5=follow", follow)
        self.assertIn("checked=true", follow)
        pin = next(line for line in lines if line.startswith("Pin at max |"))
        self.assertIn("param5=pinned", pin)
        self.assertNotIn("checked=true", pin)
        self.assertTrue(any(line.startswith("Automatic |") and "param5=auto" in line for line in lines))
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            menu.fan_rows(mmv, {"installed": True, "mode": "follow", "up": False, "forced": False})
        self.assertIn("follow load, automatic", out.getvalue())
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            menu.fan_rows(mmv, {"installed": True, "mode": "pinned", "forced": False})
        self.assertIn("pinning...", out.getvalue())
        self.assertIn("Pin at max | bash=", out.getvalue())

    def test_menu_not_installed(self):
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            menu.fan_rows({"fans": []}, {"installed": False})
        self.assertIn("Fan control not installed", out.getvalue())
        self.assertIn("install-fans.sh", out.getvalue())


class LowDiskMenu(unittest.TestCase):
    def data(self, free_gb):
        return {"disk": {"free": free_gb * 1e9, "total": 1000e9},
                "low_disk": {"ts": 1795000000, "derived_data": ["a", "b"], "derived_data_gb": 1.25}}

    def test_warning_line_under_50(self):
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            menu.disk_battery_rows(self.data(42), always_battery=False)
        self.assertIn("Low disk: under 50 GB free. Cleanup at", out.getvalue())
        self.assertIn("removed 2 Xcode build folders (1.2 GB)", out.getvalue())
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            menu.disk_battery_rows(self.data(80), always_battery=False)
        self.assertNotIn("Low disk", out.getvalue())


if __name__ == "__main__":
    unittest.main()


class AwayMark(unittest.TestCase):
    def test_away_marks_the_workers_that_take_sessions(self):
        hosts = {"A": {"role": "daily", "ssh": "a"}, "B": {"role": "worker", "ssh": "b"},
                 "C": {"role": "worker", "ssh": "c", "ui": True}, "D": {"role": "worker", "ssh": "d", "spare": True},
                 "E": {"role": "worker", "ssh": "e", "sessions": False}, "F": {"ssh": "f", "ui": True}}
        macs = {m["key"]: m for m in menu.mac_list(hosts, here="A", spread_off=False)}
        self.assertEqual({key: m["away"] for key, m in macs.items()},
                         {"A": False, "B": True, "C": True, "D": False, "E": False, "F": True})
        # With away's spread off, only the ui workers take sessions.
        off = {m["key"]: m["away"] for m in menu.mac_list(hosts, here="A", spread_off=True)}
        self.assertEqual(off, {"A": False, "B": False, "C": True, "D": False, "E": False, "F": True})
        self.assertIs(menu.mac_entry(macs["B"], None, "no reading")["away"], True)
        self.assertIs(menu.mac_entry(macs["D"], None, "no reading")["away"], False)


class FreeLevel(unittest.TestCase):
    def test_levels(self):
        G = 1024 ** 3
        self.assertIsNone(menu.free_level(None, 1, None))
        self.assertEqual(menu.free_level(40, 1, None), 0)
        self.assertEqual(menu.free_level(40, 1, 0.6 * G), 1)  # swap growing
        self.assertEqual(menu.free_level(40, 1, -2 * G), 0)
        self.assertEqual(menu.free_level(12, 1, 0), 1)
        self.assertEqual(menu.free_level(6, 1, 0), 2)
        self.assertEqual(menu.free_level(40, 2, 0), 2)  # warning pressure
