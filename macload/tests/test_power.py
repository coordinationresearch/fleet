"""Tests for the power mode picker's back end: power/fleet-powermode's argument checks (its --print mode, which
runs nothing and needs no root), collect.py's `pmset -g custom` parse and powermode action, menu.py's
`act powermode` routing, and the per-Mac fields in "macs".
Run: /usr/bin/python3 -m unittest discover -s tests -p 'test_power.py'"""
import importlib.util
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


class Run:
    """A stand-in for subprocess.run that records the command and answers with fixed output."""

    def __init__(self, out=b"", code=0):
        self.out, self.code, self.calls = out, code, []

    def __call__(self, cmd, **kw):
        self.calls.append(cmd)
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

    def test_trusts_no_environment(self):
        with open(HELPER) as f:
            text = f.read()
        self.assertTrue(text.startswith("#!/bin/bash -p\n"))
        self.assertIn("\nPATH=/usr/bin:/bin:/usr/sbin:/sbin\n", text)
        code = re.sub(r'echo "[^"]*"', "", text.split("set -eu", 1)[1])
        for tool in ("pmset", "grep", "head", "id"):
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


if __name__ == "__main__":
    unittest.main()
