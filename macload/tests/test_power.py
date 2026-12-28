"""Tests for the power mode picker's back end: power/fleet-powermode's argument checks (its --print mode, which
runs nothing and needs no root), collect.py's `pmset -g custom` parse and powermode action, menu.py's
`act powermode` routing, and the per-Mac fields in "macs".
Run: /usr/bin/python3 -m unittest discover -s tests -p 'test_power.py'"""
import importlib.util
import contextlib
import io
import json
import os
import re
import subprocess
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

HELPER = os.path.join(ROOT, "power", "fleet-powermode")

# An M5 Max MacBook Pro (Laptop, 2026-11-23): High Power Mode, so `powermode`.
LAPTOP = """Battery Power:
 Sleep On Power Button 1
 powermode            1
 standby              1
 lessbright           0
 disksleep            10
AC Power:
 Sleep On Power Button 1
 powermode            2
 standby              1
 sleep                0
"""
# An M1 Pro MacBook Pro (the worker): no High Power Mode, so `lowpowermode`.
M1_PRO = LAPTOP.replace(" powermode            1", " lowpowermode         1").replace(
    " powermode            2", " lowpowermode         0")
# A desktop has only the charger's section.
DESKTOP = """AC Power:
 Sleep On Power Button 1
 powermode            0
 womp                 1
 sleep                0
"""


REAL_POWER_LOCK = collect.POWER_LOCK


def setUpModule():  # no test touches this Mac's own lock or picks
    state = tempfile.TemporaryDirectory()
    unittest.addModuleCleanup(state.cleanup)
    patcher = mock.patch.object(collect, "POWER_LOCK", os.path.join(state.name, "power.lock"))
    patcher.start()
    unittest.addModuleCleanup(patcher.stop)


class Run:
    """A stand-in for subprocess.run that records the command and answers with fixed output."""

    def __init__(self, out=b"", code=0, exc=None):
        self.out, self.code, self.exc, self.calls = out, code, exc, []

    def __call__(self, cmd, **kw):
        self.calls.append(cmd)
        if self.exc:
            raise self.exc
        return subprocess.CompletedProcess(cmd, self.code, stdout=self.out)


# What this Mac has, which the helper reads itself: a virtual Mac has no power mode, and a desktop no battery.
CUSTOM = subprocess.run(["/usr/bin/pmset", "-g", "custom"], stdout=subprocess.PIPE, check=False).stdout.decode()
HAS_MODE = re.search(r"^\s+(low)?powermode\s", CUSTOM, re.M) is not None
HAS_BATTERY = re.search(r"^Battery Power:", CUSTOM, re.M) is not None


class Helper(unittest.TestCase):
    def run_helper(self, *args):
        r = subprocess.run(["/bin/bash", HELPER] + list(args), stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                           timeout=10, check=False)
        return r.returncode, r.stdout.decode().strip(), r.stderr.decode().strip()

    @unittest.skipUnless(HAS_MODE, "this Mac has no power mode")
    def test_print_names_the_pmset_command(self):
        for args, flag, value in ((("low", "battery"), "-b", "1"), (("auto", "charger"), "-c", "0"),
                                  (("auto",), "-[bc]", "0")):
            code, out, err = self.run_helper("--print", *args)
            if "battery" in args and not HAS_BATTERY:
                self.assertEqual((code, err), (3, "fleet-powermode: this Mac has no battery"))
                continue
            self.assertEqual(code, 0, err)
            self.assertRegex(out, r"^/usr/bin/pmset %s (powermode|lowpowermode) %s$" % (flag, value))

    @unittest.skipUnless(HAS_MODE, "this Mac has no power mode")
    def test_high_is_powermode_2_or_refused(self):
        code, out, err = self.run_helper("--print", "high", "charger")
        if code == 0:
            self.assertEqual(out, "/usr/bin/pmset -c powermode 2")
        else:
            self.assertEqual((code, err), (3, "fleet-powermode: this Mac has no High Power Mode"))

    @unittest.skipIf(HAS_MODE, "this Mac has a power mode")
    def test_refuses_a_mac_with_no_power_mode(self):
        code, out, err = self.run_helper("--print", "low", "charger")
        self.assertEqual((code, out, err), (3, "", "fleet-powermode: pmset shows no power mode on this Mac"))

    def test_refuses_anything_else(self):
        for args in ((), ("--print",), ("turbo",), ("LOW",), ("low", "ups"), ("low", "battery", "x"),
                     ("--print", "low", "battery", "x"), ("low;id",), ("-b",), ("auto", "--print"),
                     ("--print", "--print", "low")):
            code, out, err = self.run_helper(*args)
            self.assertEqual(code, 2, args)
            self.assertEqual(out, "", args)
            self.assertIn("usage", err, args)

    @unittest.skipUnless(HAS_MODE, "this Mac has no power mode")
    def test_needs_root_to_run_pmset(self):
        if os.getuid() == 0:
            self.skipTest("running as root")
        code, out, err = self.run_helper("auto", "charger")
        self.assertEqual((code, err), (1, "fleet-powermode: needs root (sudo -n)"))

    def test_raises_its_priority_before_it_reads_anything(self):
        # At 24 per core in Low Power Mode, a helper at normal priority took over 30 s (Laptop, 2026-12-26).
        with open(HELPER) as f:
            code = f.read().split("set -eu", 1)[1]
        self.assertLess(code.index("/usr/bin/renice -n -20 -p $$"), code.index("/usr/bin/pmset -g custom"))
        for forked in ("/usr/bin/grep", "/usr/bin/head", "/usr/bin/id"):
            self.assertNotIn(forked, code)

    def test_trusts_no_environment(self):
        with open(HELPER) as f:
            text = f.read()
        self.assertTrue(text.startswith("#!/bin/bash -p\n"))
        self.assertIn("\nPATH=/usr/bin:/bin:/usr/sbin:/sbin\n", text)
        code = re.sub(r'echo "[^"]*"', "", text.split("set -eu", 1)[1])
        for tool in ("pmset", "renice", "grep", "head", "id"):
            bare = re.findall(r"(?<![/\w-])%s " % tool, code)
            self.assertEqual(bare, [], "%s without its absolute path" % tool)

    def test_install_allows_exactly_nine_commands(self):
        with open(os.path.join(ROOT, "power", "install-power.sh")) as f:
            text = f.read()
        self.assertIn("/usr/sbin/visudo -cf", text)
        self.assertIn("-m 440", text)
        self.assertIn('for mode in low auto high; do', text)
        self.assertIn('for source in "" " battery" " charger"; do', text)
        self.assertIn("for d in / /usr /usr/local; do check_dir", text, "refuses a folder others can write to")
        self.assertIn('if [ -L "$1" ]', text, "refuses a symlinked folder")
        self.assertLess(text.index("/etc/sudoers.d/fleet-powermode\n"), text.index('"$tool"\nif'),
                        "the sudoers rule goes in before the helper")
        self.assertTrue(text.index("for d in /") < text.index('-m 755 "$src/fleet-powermode"'))


class Parse(unittest.TestCase):
    def test_laptop(self):
        self.assertEqual(collect.parse_powermode(LAPTOP),
                         ({"battery": "low", "charger": "high"}, ["low", "auto", "high"]))

    def test_m1_pro(self):
        self.assertEqual(collect.parse_powermode(M1_PRO), ({"battery": "low", "charger": "auto"}, ["low", "auto"]))

    def test_desktop(self):
        self.assertEqual(collect.parse_powermode(DESKTOP), ({"battery": None, "charger": "auto"}, ["low", "auto", "high"]))

    def test_none(self):
        self.assertEqual(collect.parse_powermode(""), (None, None))
        self.assertEqual(collect.parse_powermode("AC Power:\n sleep 0\n"), (None, None))

    def test_unknown_value(self):
        self.assertEqual(collect.parse_powermode(DESKTOP.replace("powermode            0", "powermode            7"))[0],
                         {"battery": None, "charger": None})

    def test_state(self):
        with tempfile.NamedTemporaryFile() as tool:
            st = collect.powermode_state(tool=tool.name, run=Run(LAPTOP.encode()), sudoers=tool.name)
            self.assertEqual(st, {"powermode": {"battery": "low", "charger": "high"},
                                  "power_modes": ["low", "auto", "high"], "power_tool": True})
            # The helper without its sudoers rule, from an install cut short, counts as not installed.
            half = collect.powermode_state(tool=tool.name, run=Run(LAPTOP.encode()), sudoers="/nonexistent/rule")
            self.assertFalse(half["power_tool"])
        st = collect.powermode_state(tool="/nonexistent/fleet-powermode", run=Run(b""))
        self.assertEqual(st, {"powermode": None, "power_modes": None, "power_tool": False})

    def test_state_survives_pmset_failing(self):
        def boom(*a, **k):
            raise OSError("no pmset")
        self.assertIsNone(collect.powermode_state(run=boom)["powermode"])


class Action(unittest.TestCase):
    def test_runs_the_helper_under_sudo_n(self):
        run = Run(b"power mode low (powermode 1) for battery")
        with tempfile.NamedTemporaryFile() as tool:
            msg = collect.action_powermode("low", "battery", tool=tool.name, run=run)
            self.assertEqual(run.calls, [["/usr/bin/sudo", "-n", tool.name, "low", "battery"]])
            self.assertEqual(msg, "power mode low (powermode 1) for battery")
            run.calls = []
            collect.action_powermode("auto", tool=tool.name, run=run)
            self.assertEqual(run.calls, [["/usr/bin/sudo", "-n", tool.name, "auto"]])

    def test_reports_a_failure(self):
        run = Run(b"sudo: a password is required", code=1)
        with tempfile.NamedTemporaryFile() as tool:
            msg = collect.action_powermode("high", "charger", tool=tool.name, run=run)
        self.assertEqual(msg, "power mode not changed: exit 1 sudo: a password is required")

    def test_refuses_bad_arguments_without_running(self):
        run = Run()
        with tempfile.NamedTemporaryFile() as tool:
            self.assertEqual(collect.action_powermode("turbo", tool=tool.name, run=run), "bad power mode 'turbo'")
            self.assertEqual(collect.action_powermode("low", "ups", tool=tool.name, run=run), "bad power source 'ups'")
        self.assertEqual(run.calls, [])

    def test_not_installed(self):
        run = Run()
        msg = collect.action_powermode("low", "battery", tool="/nonexistent/fleet-powermode", run=run)
        self.assertEqual(msg, "power mode helper not installed; run: sudo ~/.local/share/fleet/mac-load/power/install-power.sh")
        self.assertEqual(run.calls, [])

    def test_a_pick_that_timed_out_cannot_land_after_the_next(self):
        # Laptop, 2026-12-26: Automatic timed out at 16:26:19, High ran at 16:26:21, and Automatic's root helper, which
        # nobody could stop, then set Automatic. The helper keeps the lock as its stdin, so the next pick waits for it.
        with tempfile.TemporaryDirectory() as d:
            tool, landed = os.path.join(d, "tool"), os.path.join(d, "landed")
            open(tool, "w").close()
            helpers = []

            def run(cmd, stdin=None, **kw):
                slow = cmd[3] == "auto"
                p = subprocess.Popen(["/bin/sh", "-c", "sleep %s; echo %s >> %s" % (1 if slow else 0, cmd[3], landed)],
                                     stdin=stdin)
                helpers.append(p)
                if slow:
                    raise subprocess.TimeoutExpired(cmd, 30)
                p.wait()
                return subprocess.CompletedProcess(cmd, 0, stdout=b"ok")
            lock = os.path.join(d, "power.lock")
            self.assertIsInstance(collect.action_powermode("auto", "charger", tool=tool, run=run, lock=lock), collect.Unsure)
            self.assertEqual(collect.action_powermode("high", "charger", tool=tool, run=run, lock=lock), "ok")
            for p in helpers:
                p.wait()
            with open(landed) as f:
                self.assertEqual(f.read().split(), ["auto", "high"])

    def test_a_pick_waiting_behind_a_newer_one_gives_way(self):
        run = Run(b"ok")
        with tempfile.TemporaryDirectory() as d:
            tool, lock = os.path.join(d, "tool"), os.path.join(d, "power.lock")
            open(tool, "w").close()
            real = collect.power_lock

            @contextlib.contextmanager
            def newer_first(*args, **kw):  # High is picked while this Automatic waits
                with real(*args, **kw) as held:
                    collect.note_pick("charger", lock)
                    yield held
            with mock.patch.object(collect, "power_lock", newer_first):
                got = collect.action_powermode("auto", "charger", tool=tool, run=run, lock=lock)
            self.assertIsInstance(got, collect.Refused)
            self.assertEqual(run.calls, [])
            with real(lock), mock.patch.object(collect, "POWER_LOCK_WAIT", 0):
                self.assertIsInstance(collect.action_powermode("auto", "charger", tool=tool, run=run, lock=lock), collect.Refused)
            self.assertEqual(run.calls, [])


    def test_main_routes_powermode(self):
        for argv, call in ((["powermode", "low", "battery"], ("low", "battery")), (["powermode", "high"], ("high", None))):
            with mock.patch.object(collect, "action_powermode", return_value="ok") as a, \
                    mock.patch("sys.stdout", new_callable=io.StringIO) as out:
                collect.main(argv)
            a.assert_called_once_with(*call)
            self.assertEqual(out.getvalue(), "ok\n")


MACS = [{"key": "Laptop", "name": "Atlas", "role": "daily", "color": "green", "symbol": "laptopcomputer",
         "ssh": "daily-mac", "here": True},
        {"key": "Server", "name": "Ember", "role": "worker", "color": "teal", "symbol": "server.rack",
         "ssh": "ember", "here": False},
        {"key": "Third", "name": "Third", "role": "worker", "color": "orange", "symbol": "desktopcomputer",
         "ssh": None, "here": False}]


class ActRouting(unittest.TestCase):
    def test_host(self):
        self.assertEqual(menu.powermode_host(["Laptop", "low", "battery"], MACS), ("local", None))
        self.assertEqual(menu.powermode_host(["Server", "auto"], MACS), ("ember", None))
        self.assertEqual(menu.powermode_host(["Nope", "auto"], MACS), (None, "no Mac 'Nope' in hosts.json"))
        self.assertEqual(menu.powermode_host(["Third", "auto"], MACS), (None, "no ssh alias for Third in hosts.json"))
        for bad in (["Server"], ["Server", "turbo"], ["Server", "low", "ups"], ["Server", "low", "battery", "x"]):
            host, why = menu.powermode_host(bad, MACS)
            self.assertIsNone(host, bad)
            self.assertIn("usage", why)

    def act(self, argv, macs=MACS):
        run = Run(b"power mode low (powermode 1) for battery")
        with tempfile.TemporaryDirectory() as state, \
                mock.patch.object(menu, "STATE_DIR", state), \
                mock.patch.object(menu, "mac_list", return_value=macs), \
                mock.patch.object(menu.hostload, "this_mac", return_value="Laptop"), \
                mock.patch.object(menu.subprocess, "run", run), \
                mock.patch("sys.stdout", new_callable=io.StringIO) as out:
            menu.act(argv)
            with open(os.path.join(state, "actions.jsonl")) as f:
                logged = [json.loads(line) for line in f]
        return run.calls, out.getvalue(), logged

    def test_local(self):
        calls, out, logged = self.act(["powermode", "Laptop", "low", "battery"])
        self.assertEqual(calls, [[menu.PY, menu.COLLECT, "powermode", "low", "battery"]])
        self.assertEqual(out, "power mode low (powermode 1) for battery\n")
        self.assertEqual((logged[0]["host"], logged[0]["action"]), ("local", ["powermode", "low", "battery"]))

    def test_remote_over_ssh(self):
        calls, _, logged = self.act(["powermode", "Server", "high"])
        cmd = calls[0]
        self.assertEqual(cmd[0], "/usr/bin/ssh")
        self.assertEqual(cmd[-5:], ["ember", menu.PY, "-", "powermode", "high"])
        self.assertEqual(logged[0]["host"], "ember")

    def test_unknown_key_runs_nothing(self):
        run = Run()
        with mock.patch.object(menu, "mac_list", return_value=MACS), mock.patch.object(menu.subprocess, "run", run), \
                mock.patch.object(menu.hostload, "this_mac", return_value="Laptop"), \
                mock.patch("sys.stdout", new_callable=io.StringIO) as out:
            with self.assertRaises(SystemExit):
                menu.act(["powermode", "Nope", "low"])
        self.assertEqual(run.calls, [])
        self.assertEqual(out.getvalue(), "no Mac 'Nope' in hosts.json\n")

    def test_host_form_still_works(self):
        calls, _, _ = self.act(["local", "powermode", "auto", "charger"])
        self.assertEqual(calls, [[menu.PY, menu.COLLECT, "powermode", "auto", "charger"]])


def data(**extra):
    d = {"cores": 10, "load": [10.0, 10.0, 10.0], "host": "x", "groups": [],
         "readings": {"memory": {"free_gb": 20.0}}, "powermode": {"battery": "auto", "charger": "auto"},
         "power_modes": ["low", "auto", "high"], "power_tool": False}
    d.update(extra)
    return d


class EntryFields(unittest.TestCase):
    def test_this_mac(self):
        e = menu.mac_entry(MACS[0], data(power_tool=True), None)
        self.assertIsNone(e["ssh"])
        self.assertEqual(e["fan_install"], "sudo ~/.local/share/fleet/mac-load/fans/install-fans.sh")
        self.assertEqual(e["power_install"], "sudo ~/.local/share/fleet/mac-load/power/install-power.sh")
        self.assertEqual(e["powermode"], {"battery": "auto", "charger": "auto"})
        self.assertEqual(e["power_modes"], ["low", "auto", "high"])
        self.assertTrue(e["power_tool"])

    def test_remote_mac(self):
        e = menu.mac_entry(MACS[1], data(powermode={"battery": "low", "charger": "auto"}, power_modes=["low", "auto"]), None)
        self.assertEqual(e["ssh"], "ember")
        self.assertEqual(e["fan_install"], "ssh -t ember 'sudo ~/.local/share/fleet/mac-load/fans/install-fans.sh'")
        self.assertEqual(e["power_install"],
                         "ssh -t ember 'sudo ~/.local/share/fleet/mac-load/power/install-power.sh'")
        self.assertEqual(e["powermode"], {"battery": "low", "charger": "auto"})
        self.assertEqual(e["power_modes"], ["low", "auto"])
        self.assertFalse(e["power_tool"])

    def test_no_alias(self):
        e = menu.mac_entry(MACS[2], data(), None)
        self.assertEqual((e["ssh"], e["fan_install"], e["power_install"]), (None, None, None))

    def test_unreachable(self):
        e = menu.mac_entry(MACS[1], None, "timed out")
        self.assertEqual(e["ssh"], "ember")
        self.assertEqual((e["powermode"], e["power_modes"], e["power_tool"]), (None, None, None))
        self.assertIn("install-power.sh", e["power_install"])

    def test_collect_adds_the_fields(self):
        reuse = dict((k, []) for k in collect.REUSED)
        with mock.patch.object(collect, "powermode_state",
                               return_value={"powermode": None, "power_modes": None, "power_tool": False}):
            d = collect.collect(with_macmon=False, reuse=reuse)
        self.assertEqual((d["powermode"], d["power_modes"], d["power_tool"]), (None, None, False))


class ActionOutcome(unittest.TestCase):
    """Each action's line says whether it ran, was refused, or may have run."""

    def kind(self, line):
        return collect.outcome_of(line)["outcome"]

    def test_powermode(self):
        with tempfile.NamedTemporaryFile() as tool:
            ok = collect.action_powermode("low", "battery", tool=tool.name, run=Run(b"power mode low"))
            failed = collect.action_powermode("low", "battery", tool=tool.name, run=Run(b"no", code=1))
            late = collect.action_powermode("low", "battery", tool=tool.name,
                                            run=Run(exc=subprocess.TimeoutExpired("x", 30)))
            both = collect.action_powermode("low", tool=tool.name, run=Run(b"no", code=1))
        # A helper that started and failed may have run pmset before it failed: only its own pre-checks refuse.
        self.assertEqual([self.kind(x) for x in (ok, failed, late, both)], ["ran", "unsure", "unsure", "unsure"])
        self.assertEqual(self.kind(collect.action_powermode("turbo")), "refused")
        self.assertEqual(self.kind(collect.action_powermode("low", "battery", tool="/nonexistent")), "refused")

    def test_stop(self):
        with mock.patch.object(collect, "process_table", return_value={}):
            self.assertEqual(collect.outcome_of(collect.action_stop(42, 5)),
                             {"outcome": "refused", "line": "pid 42 is gone"})

    def test_a_stop_that_signals_nothing_is_refused(self):
        p = mock.MagicMock(uid=collect.ME, args="node test")
        with mock.patch.object(collect, "process_table", return_value={42: p}), \
                mock.patch.object(collect, "proc_start", return_value=5), \
                mock.patch.object(collect, "children_map", return_value={}), \
                mock.patch.object(collect, "Grouper") as g, \
                mock.patch.object(collect, "exempt_pids", return_value=set()), \
                mock.patch.object(collect, "stop_refusal", return_value=None), \
                mock.patch.object(collect, "descendants", return_value=[]), \
                mock.patch.object(collect.os, "kill", side_effect=ProcessLookupError()):
            g.return_value.group.return_value = ("wt:x",)
            self.assertEqual(self.kind(collect.action_stop(42, 5)), "refused")
            with mock.patch.object(collect.os, "kill"):
                self.assertEqual(self.kind(collect.action_stop(42, 5)), "ran")

    def test_sim_shutdown(self):
        udid = "0A1B2C3D-4E5F-4A6B-8C7D-9E0F1A2B3C4D"
        for run, kind in ((Run(b""), "ran"), (Run(b"Unable to shutdown device in current state: Shutdown", code=149),
                                               "unsure"),
                          (Run(exc=subprocess.TimeoutExpired("x", 60)), "unsure"),
                          (Run(exc=FileNotFoundError(2, "No such file")), "refused")):
            with mock.patch.object(collect.subprocess, "run", run):
                self.assertEqual(self.kind(collect.action_sim_shutdown(udid)), kind, run.code)
        self.assertEqual(self.kind(collect.action_sim_shutdown("bad")), "refused")

    def test_fans(self):
        with tempfile.TemporaryDirectory() as d:
            paths = {"tool": os.path.join(d, "tool"), "pin": os.path.join(d, "pin"),
                     "mode_path": os.path.join(d, "mode"), "follow_path": os.path.join(d, "follow")}
            open(paths["tool"], "w").close()
            self.assertEqual(self.kind(collect.action_fans("loud", **paths)), "refused")
            with mock.patch.object(collect, "fan_run", return_value=(False, "fan control not installed")):
                self.assertEqual(self.kind(collect.action_fans("pinned", **paths)), "refused")
                self.assertEqual(self.kind(collect.action_fans("auto", **paths)), "unsure",
                                 "the mode file changed, the fans didn't")
            with mock.patch.object(collect, "fan_run", return_value=(None, "worker-fans max timed out")):
                self.assertEqual(self.kind(collect.action_fans("pinned", **paths)), "unsure")
            with mock.patch.object(collect, "fan_run", return_value=(True, "worker-fans max: exit 0")):
                self.assertEqual(self.kind(collect.action_fans("pinned", **paths)), "ran")

    def test_fan_run_says_a_timeout_may_have_run(self):
        with tempfile.NamedTemporaryFile() as tool, \
                mock.patch.object(collect.subprocess, "run", Run(exc=subprocess.TimeoutExpired("x", 60))):
            self.assertEqual(collect.fan_run("max", tool.name), (None, "worker-fans max timed out"))

    def test_worker_fans_failing_after_it_started_may_have_moved_the_fans(self):
        # worker-fans max can force one fan, fail on the next and exit 1: the fans may have moved.
        with tempfile.TemporaryDirectory() as d:
            paths = self.fan_paths(d)
            with mock.patch.object(collect.subprocess, "run", Run(b"fan 2: SMC write failed", code=1)):
                self.assertEqual(self.kind(collect.action_fans("pinned", **paths)), "unsure")
                self.assertEqual(collect.fan_run("max", paths["tool"])[0], None)
        self.assertEqual(collect.fan_run("max", "/nonexistent")[0], False)

    def test_a_power_helper_that_started_and_failed_may_have_run(self):
        with tempfile.NamedTemporaryFile() as tool:
            for code in (1, 3, -9):
                line = collect.action_powermode("low", "battery", tool=tool.name, run=Run(b"pmset failed", code=code))
                self.assertEqual(self.kind(line), "unsure", code)

    def test_simctl_failing_after_it_started_may_have_run(self):
        with mock.patch.object(collect.subprocess, "run", Run(b"lost the reply", code=1)):
            self.assertEqual(self.kind(collect.action_sim_shutdown("0A1B2C3D-4E5F-4A6B-8C7D-9E0F1A2B3C4D")), "unsure")

    def test_no_started_helper_ending_is_a_refusal(self):
        udid = "0A1B2C3D-4E5F-4A6B-8C7D-9E0F1A2B3C4D"
        for code in (1, 2, 3, 75, 137, -15):
            with tempfile.TemporaryDirectory() as d:
                paths = self.fan_paths(d)
                run = Run(b"failed", code=code)
                with mock.patch.object(collect.subprocess, "run", run):
                    lines = [collect.action_powermode("high", "charger", tool=paths["tool"], run=run),
                             collect.action_powermode("auto", tool=paths["tool"], run=run),
                             collect.action_sim_shutdown(udid), collect.action_sim_shutdown("all"),
                             collect.action_fans("pinned", **paths), collect.action_fans("auto", **paths)]
                self.assertNotIn("refused", [self.kind(x) for x in lines], code)

    def test_the_protocol_line_is_in_both_scripts(self):
        # A caller that needs the kind runs nothing while a deployed collect.py or menu.py lacks it.
        self.assertEqual(collect.OUTCOME, "act --outcome 2")
        self.assertEqual(menu.OUTCOME, collect.OUTCOME)

    def fan_paths(self, d):
        paths = {"tool": os.path.join(d, "tool"), "pin": os.path.join(d, "pin"),
                 "mode_path": os.path.join(d, "mode"), "follow_path": os.path.join(d, "follow")}
        open(paths["tool"], "w").close()
        return paths

    def test_main_prints_the_outcome_as_json(self):
        for line, want in ((collect.Refused("pid 42 is gone"), "refused"), (collect.Unsure("timed out"), "unsure"),
                           ("power mode low", "ran")):
            with mock.patch.object(collect, "action_powermode", return_value=line), \
                    mock.patch("sys.stdout", new_callable=io.StringIO) as out:
                collect.main(["--outcome", "powermode", "low", "battery"])
            self.assertEqual(json.loads(out.getvalue()), {"outcome": want, "line": str(line)})

    def test_an_error_inside_an_action_may_have_run(self):
        with mock.patch.object(collect, "action_fans", side_effect=KeyError("x")), \
                mock.patch("sys.stdout", new_callable=io.StringIO) as out:
            collect.main(["--outcome", "fans", "auto"])
        self.assertEqual(json.loads(out.getvalue())["outcome"], "unsure")

    def test_without_the_flag_main_prints_the_line_alone(self):
        with mock.patch.object(collect, "action_powermode", return_value=collect.Refused("bad power mode 'x'")), \
                mock.patch("sys.stdout", new_callable=io.StringIO) as out:
            collect.main(["powermode", "x"])
        self.assertEqual(out.getvalue(), "bad power mode 'x'\n")


class MenuActOutcome(unittest.TestCase):
    def act(self, argv, run):
        with tempfile.TemporaryDirectory() as state, mock.patch.object(menu, "STATE_DIR", state), \
                mock.patch.object(menu.subprocess, "run", run), \
                mock.patch("sys.stdout", new_callable=io.StringIO) as out:
            menu.act(argv)
            with open(os.path.join(state, "actions.jsonl")) as f:
                logged = [json.loads(line) for line in f]
        return out.getvalue(), logged

    def test_local_passes_the_flag_to_collect_and_prints_its_outcome(self):
        run = Run(b'{"outcome": "refused", "line": "pid 42 is gone"}\n')
        out, logged = self.act(["--outcome", "local", "stop", "42", "5"], run)
        self.assertEqual(run.calls, [[menu.PY, menu.COLLECT, "--outcome", "stop", "42", "5"]])
        self.assertEqual(json.loads(out), {"outcome": "refused", "line": "pid 42 is gone"})
        self.assertEqual((logged[0]["result"], logged[0]["outcome"], logged[0]["action"]),
                         ("pid 42 is gone", "refused", ["stop", "42", "5"]))

    def test_remote_passes_the_flag_over_ssh(self):
        run = Run(b'Warning: Permanently added atlas.\n{"outcome": "ran", "line": "automatic. ok"}\n')
        out, _ = self.act(["--outcome", "atlas", "fans", "auto"], run)
        self.assertEqual(run.calls[0][0], "/usr/bin/ssh")
        self.assertEqual(run.calls[0][-6:], ["atlas", menu.PY, "-", "--outcome", "fans", "auto"])
        self.assertEqual(json.loads(out), {"outcome": "ran", "line": "automatic. ok"})

    def test_no_answer_from_collect_reports_the_exit(self):
        run = Run(b"ssh: connect to host atlas port 22: Operation timed out", code=255)
        out, logged = self.act(["--outcome", "atlas", "fans", "auto"], run)
        self.assertEqual(json.loads(out), {"outcome": "unknown", "exit": 255,
                                           "line": "ssh: connect to host atlas port 22: Operation timed out"})
        self.assertEqual(logged[0]["outcome"], "unknown")

    def test_a_timeout_may_have_run(self):
        out, _ = self.act(["--outcome", "atlas", "fans", "auto"], Run(exc=subprocess.TimeoutExpired("x", 90)))
        self.assertEqual(json.loads(out), {"outcome": "unsure", "line": "timed out"})

    def test_without_the_flag_nothing_changes(self):
        run = Run(b"pid 42 is gone\n")
        out, logged = self.act(["local", "stop", "42", "5"], run)
        self.assertEqual(run.calls, [[menu.PY, menu.COLLECT, "stop", "42", "5"]])
        self.assertEqual(out, "pid 42 is gone\n")
        self.assertNotIn("outcome", logged[0])


if __name__ == "__main__":
    unittest.main()
