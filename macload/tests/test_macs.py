"""Tests for the per-Mac readings (collect.py), the "macs" JSON (menu.py), and the power and heat routing rules
(hostload.py). Run: /usr/bin/python3 -m unittest discover -s tests -p 'test_macs.py'"""
import contextlib
import importlib.util
import io
import json
import os
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest import mock

ROOT = os.path.dirname(os.path.dirname(os.path.realpath(__file__)))
sys.path.insert(0, ROOT)
spec = importlib.util.spec_from_file_location("menu", os.path.join(ROOT, "menu.py"))
menu = importlib.util.module_from_spec(spec)
spec.loader.exec_module(menu)
import collect  # noqa: E402
import hostload  # noqa: E402
# resources() here is the real one: its shared process table and saver read go to scratch files, never
# ~/.local/state/mac-load.
hostload.PROCS = os.path.join(tempfile.mkdtemp(), "process-table.json")
hostload.SAVER_NOW = os.path.join(tempfile.mkdtemp(), "saver-now.json")

GIB = 1024 ** 3

VM_STAT = """Mach Virtual Memory Statistics: (page size of 16384 bytes)
Pages free:                                     7376.
Pages active:                                1216239.
Pages speculative:                             18143.
Pages wired down:                             515565.
Pages purgeable:                               16160.
"Translation faults":                    87685695785.
File-backed pages:                            895981.
Anonymous pages:                             1534992.
Pages occupied by compressor:                1180222.
"""

NETSTAT = """Name       Mtu   Network       Address            Ipkts Ierrs     Ibytes    Opkts Oerrs     Obytes  Coll
lo0        16384 <Link#1>                      50329259     0 165265015866 50329259     0 165265015866     0
en0        1500  <Link#15>   ca:49:eb:d2:e4:a9 92398608     0 1000 133144435     0 2000     0
en0        1500  10/24         10.0.0.249      92398608     - 1000 133144435     - 2000     -
en5        1500  <Link#20>                     10     0 300 20     0 400     0
utun4      1280  <Link#30>                     10     0 99999 20     0 99999     0
"""

SMART_AC = {"ExternalConnected": True, "IsCharging": False, "CurrentCapacity": 100,
            "AdapterDetails": {"Watts": 140, "Name": "140W USB-C Power Adapter"},
            "PowerTelemetryData": {"SystemPowerIn": 103000, "SystemLoad": 113000}}
SMART_BATT = {"ExternalConnected": False, "IsCharging": False, "CurrentCapacity": 62,
              "PowerTelemetryData": {"SystemPowerIn": 0, "SystemLoad": 40000}}


def macmon(cpu=0.5, gpu=0.1, used=20, total=64, tiers=True):
    mm = {"cpu_usage_pct": cpu, "gpu_usage": [700, gpu], "gpu_active_ratio": 0.8, "gpu_freq_mhz": 700,
          "gpu_power": 3.7, "cpu_power": 53.2, "ane_power": 0.2, "sys_power": 112.7,
          "temp": {"cpu_temp_avg": 74.3, "gpu_temp_avg": 64.6},
          "fans": [{"name": "fan0", "rpm": 5355, "max_rpm": 5349}],
          "memory": {"ram_usage": used * GIB, "ram_total": total * GIB, "swap_usage": 0}}
    core = {"active_ratio": 1.0, "scaled_ratio": 0.98, "freq_mhz": 4313}
    if tiers:
        mm["cpu_tiers"] = [{"label": "P", "cores": [core] * 12, "freq_mhz": 4158, "active_ratio": 1.0,
                            "scaled_ratio": 0.95},
                           {"label": "S", "cores": [core] * 6, "freq_mhz": 3984, "active_ratio": 1.0,
                            "scaled_ratio": 0.86}]
    else:
        mm.update({"ecpu_cores": [core] * 2, "ecpu_freq_mhz": 2064, "ecpu_active_ratio": 1.0,
                   "ecpu_usage": [2064, 1.0], "pcpu_cores": [core] * 8, "pcpu_freq_mhz": 3228,
                   "pcpu_active_ratio": 0.4, "pcpu_usage": [3228, 0.4]})
    return mm


def reading_data(per_core_load=2.0, cores=10, mm=None, readings=None):
    return {"cores": cores, "load": [per_core_load * cores, per_core_load * cores, per_core_load * cores],
            "host": "x", "groups": [], "macmon": mm if mm is not None else macmon(),
            "readings": readings if readings is not None else {"memory": {"free_gb": 12.0},
                                                               "sensors": {"thermal": "nominal"},
                                                               "power": {"adapter_deficit": 0.0}}}


class CollectParsers(unittest.TestCase):
    def test_vm_stat(self):
        v = collect.parse_vm_stat(VM_STAT)
        page = 16384
        self.assertEqual(v["app"], (1534992 - 16160) * page)
        self.assertEqual(v["wired"], 515565 * page)
        self.assertEqual(v["compressed"], 1180222 * page)
        self.assertEqual(v["cached"], (895981 + 16160) * page)
        self.assertEqual(v["vm_free"], (7376 + 18143) * page)
        self.assertIsNone(collect.parse_vm_stat("garbage"))

    def test_netstat_counts_en_link_rows_only(self):
        self.assertEqual(collect.parse_netstat(NETSTAT), (1300, 2400))
        self.assertIsNone(collect.parse_netstat("Name Mtu\n"))

    def test_block_stats(self):
        import plistlib
        raw = plistlib.dumps([{"Statistics": {"Bytes (Read)": 100, "Bytes (Write)": 50}},
                              {"Statistics": {"Bytes (Read)": 1, "Bytes (Write)": 2}}, {}])
        self.assertEqual(collect.parse_block_stats(raw), (101, 52))
        self.assertIsNone(collect.parse_block_stats(b"not a plist"))

    def test_cpu_split(self):
        self.assertEqual(collect.cpu_split([100, 50, 800, 50], [200, 100, 900, 50]),
                         {"user": 40.0, "system": 20.0, "idle": 40.0})
        self.assertIsNone(collect.cpu_split([100, 50, 800, 50], [50, 100, 900, 50]), "a wrapped counter")
        self.assertIsNone(collect.cpu_split(None, [1, 2, 3, 4]))
        self.assertIsNone(collect.cpu_split([1, 2, 3, 4], [1, 2, 3, 4]))

    def test_energy_watts(self):
        w = collect.energy_watts({1: 0, 2: 5e9, 3: None}, {1: 2e9, 2: 4e9, 3: 9e9, 4: 1e9}, 2.0)
        self.assertEqual(w, {1: 1.0})

    def test_tiers_from_cpu_tiers(self):
        clusters, cores = collect.tiers(macmon())
        self.assertEqual([(c["label"], c["cores"], c["freq_mhz"]) for c in clusters], [("P", 12, 4158), ("S", 6, 3984)])
        self.assertEqual(len(cores), 18)
        self.assertEqual(cores[0], {"tier": "P", "active": 100.0, "usage": 98.0, "freq_mhz": 4313})

    def test_tiers_from_older_macmon(self):
        clusters, cores = collect.tiers(macmon(tiers=False))
        self.assertEqual([(c["label"], c["cores"], c["usage"]) for c in clusters], [("E", 2, 100.0), ("P", 8, 40.0)])
        self.assertEqual(len(cores), 10)

    def test_smart_battery(self):
        ac = collect.parse_smart_battery(SMART_AC)
        self.assertEqual((ac["on_battery"], ac["adapter_w"], ac["sys_in_w"], ac["adapter_deficit"]), (False, 140, 103.0, 10.0))
        batt = collect.parse_smart_battery(SMART_BATT)
        self.assertEqual((batt["on_battery"], batt["battery_pct"], batt["adapter_w"], batt["adapter_deficit"]),
                         (True, 62, None, None))
        desk = collect.parse_smart_battery({})
        self.assertEqual((desk["has_battery"], desk["on_battery"], desk["adapter_deficit"]), (False, False, None))

    def test_mac_studio_battery_entry_reads_as_none(self):
        """A Mac Studio's ioreg has AppleSmartBattery with BatteryInstalled false and 0%, and live watts in
        (Forge, 2026-12-16): no battery, but the watts stay."""
        import plistlib
        studio = {"BatteryInstalled": False, "CurrentCapacity": 0, "ExternalConnected": True, "IsCharging": False,
                  "PowerTelemetryData": {"SystemLoad": 12814, "SystemPowerIn": 12814}}
        for entry, has in ((studio, False), (dict(SMART_AC, BatteryInstalled=True), True)):
            done = subprocess.CompletedProcess([], 0, stdout=plistlib.dumps([entry]))
            with mock.patch.object(collect.subprocess, "run", return_value=done):
                p = collect.power_state()
                self.assertEqual(p["has_battery"], has)
                self.assertEqual(p["battery_pct"] is not None, has)
                self.assertIsNotNone(p["sys_in_w"])
        p = collect.parse_smart_battery(studio)
        self.assertEqual((p["on_battery"], p["charging"], p["sys_in_w"], p["sys_load_w"]), (False, None, 12.8, 12.8))

    def test_build_readings_shape(self):
        before = {"t": 100.0, "ticks": [100, 50, 800, 50], "net": (1000, 2000), "disk": (0, 0)}
        after = {"t": 102.0, "ticks": [200, 100, 900, 50], "net": (3000, 2400), "disk": (4e6, 2e6)}
        vm = collect.parse_vm_stat(VM_STAT)
        r = collect.build_readings(macmon(), before, after, vm, collect.parse_smart_battery(SMART_AC), "fair",
                                   [70.0, 72.0, 60.0], {"free": 1e11, "total": 2e12}, {"used": 4 * GIB, "total": 8 * GIB},
                                   1, 64 * GIB, 3600)
        self.assertEqual(sorted(r), ["cpu", "disk", "gpu", "memory", "network", "power", "sensors", "window_s"])
        self.assertEqual((r["cpu"]["user"], r["cpu"]["system"], r["cpu"]["idle"]), (40.0, 20.0, 40.0))
        self.assertEqual([c["label"] for c in r["cpu"]["clusters"]], ["P", "S"])
        self.assertEqual((r["cpu"]["load"], r["cpu"]["uptime_s"]), ([70.0, 72.0, 60.0], 3600))
        m = r["memory"]
        self.assertEqual(m["free"], 64 * GIB - m["app"] - m["wired"] - m["compressed"])
        self.assertEqual((m["pressure"], m["free_gb"], m["swap_used"]), ("normal", round(m["free"] / GIB, 1), 4 * GIB))
        self.assertEqual((r["gpu"]["util"], r["gpu"]["usage"], r["gpu"]["freq_mhz"], r["gpu"]["watts"]), (80.0, 10.0, 700, 3.7))
        self.assertEqual((r["sensors"]["thermal"], r["sensors"]["cpu_temp"], len(r["sensors"]["fans"])), ("fair", 74.3, 1))
        self.assertEqual((r["power"]["sys_w"], r["power"]["ane_w"], r["power"]["adapter_w"], r["power"]["adapter_deficit"]),
                         (112.7, 0.2, 140, 10.0))
        self.assertEqual((r["disk"]["read_mbps"], r["disk"]["write_mbps"]), (2.0, 1.0))
        self.assertEqual((r["network"]["down_bps"], r["network"]["up_bps"]), (1000, 200))

    def test_build_readings_with_nothing(self):
        r = collect.build_readings(None, None, None, None, None, None, None, None, None, None, None, None)
        self.assertIsNone(r["cpu"]["user"])
        self.assertIsNone(r["memory"]["free_gb"])
        self.assertIsNone(r["network"]["down_bps"])
        self.assertEqual((r["network"]["wifi"], r["network"]["speedtest"]), (None, None))
        self.assertEqual(r["sensors"]["fans"], [])


class WifiAndSpeedtest(unittest.TestCase):
    NQ = json.dumps({"dl_throughput": 616384576, "ul_throughput": 37814296, "responsiveness": 331.6,
                     "interface_name": "en0", "other": {}})

    def test_speedtest_parses_networkquality(self):
        self.assertEqual(collect.parse_speedtest(self.NQ, 5.0),
                         {"t": 5.0, "down_bps": 616384576, "up_bps": 37814296, "rpm": 331, "interface": "en0"})

    def test_speedtest_without_throughput_is_an_error(self):
        for text in ("", "not json", json.dumps({"error_code": -1009})):
            r = collect.parse_speedtest(text, 5.0)
            self.assertEqual(sorted(r), ["error", "t"], text)

    def test_action_keeps_the_result_and_says_it(self):
        with tempfile.TemporaryDirectory() as d:
            path = os.path.join(d, "state", "speedtest.json")
            run = mock.Mock(return_value=mock.Mock(stdout=self.NQ.encode()))
            with mock.patch.object(collect.subprocess, "run", run):
                line = collect.action_speedtest(path)
            self.assertEqual(line, "↓ 616 Mbps · ↑ 38 Mbps")
            self.assertEqual(collect.speedtest_result(path)["down_bps"], 616384576)

    def test_a_failed_test_is_kept_and_refused(self):
        with tempfile.TemporaryDirectory() as d:
            path = os.path.join(d, "speedtest.json")
            with mock.patch.object(collect.subprocess, "run", mock.Mock(return_value=mock.Mock(stdout=b""))):
                line = collect.action_speedtest(path)
            self.assertIsInstance(line, collect.Refused)
            self.assertIn("error", collect.speedtest_result(path))

    def test_default_route(self):
        out = lambda text: mock.Mock(return_value=mock.Mock(stdout=text.encode()))  # noqa: E731
        for text, want in (("   route to: default\n  interface: en0\n", True), ("  interface: en7\n", False),
                           ("  interface: utun4\n", None), ("route: writing to routing socket: not in table", None)):
            with mock.patch.object(collect.subprocess, "run", out(text)):
                self.assertEqual(collect.default_route_via("en0"), want, text)

    def test_live_wifi_read_has_its_shape(self):
        w = collect.wifi_or_error()
        self.assertNotIn("error", w or {})
        if w and w.get("joined"):
            self.assertLess(w["rssi"], 0)
            self.assertIn(w["band"], ("2.4", "5", "6", None))


class CollectMatchesHostload(unittest.TestCase):
    """collect.py runs alone over ssh, so it repeats some of hostload.py's rules and constants; they must agree."""

    def test_free_bytes(self):
        for args in [(64 * GIB, 40 * GIB, 1, 0), (64 * GIB, 20 * GIB, 2, 40 * GIB), (32 * GIB, 10 * GIB, 4, 0),
                     (32 * GIB, None, 1, 0), (32 * GIB, 40 * GIB, 1, 0)]:
            self.assertEqual(collect.free_bytes(*args), hostload.free_bytes(*args), args)
        self.assertEqual(hostload.free_bytes(64 * GIB, 40 * GIB, 1, 40 * GIB), 16 * GIB)

    def test_live_memory_matches_vm_stat(self):
        """hostload reads Memory Used through host_statistics64; vm_stat's split must agree within a GB."""
        vm = collect.vm_stat()
        used = hostload.vm_used()[0]
        self.assertIsNotNone(used)
        self.assertLess(abs(used - (vm["app"] + vm["wired"] + vm["compressed"])), GIB)

    def test_thermal_names(self):
        self.assertEqual(collect.THERMAL, hostload.THERMAL)

    def test_live_thermal_reads(self):
        self.assertIn(hostload.thermal_state(), ("nominal", "fair", "serious", "critical", None))
        self.assertEqual(hostload.thermal_state(), collect.thermal_state())

    def test_power_max_age(self):
        self.assertEqual(collect.POWER_MAX_AGE, hostload.POWER_MAX_AGE)
        self.assertEqual(collect.POWER_FILE, hostload.POWER_FILE)


class MacList(unittest.TestCase):
    FOUR = {"Server": {"name": "the worker", "label": "Ember", "role": "worker", "ssh": "s", "ui": True,
                       "color": "teal", "symbol": "server.rack"},
            "Laptop": {"name": "Laptop", "label": "Atlas", "role": "worker", "ssh": "p"},
            "Air": {"name": "Air", "role": "daily", "ssh": "l"},
            "Studio": {"ssh": "st"}}

    def test_daily_first_then_file_order(self):
        macs = menu.mac_list(self.FOUR, here="Air")
        self.assertEqual([m["key"] for m in macs], ["Air", "Studio", "Server", "Laptop"],
                         "Studio has no role and no ui mark, so it reads as daily")
        self.assertEqual([m["here"] for m in macs], [True, False, False, False])

    def test_names_and_fallbacks(self):
        macs = dict((m["key"], m) for m in menu.mac_list(self.FOUR))
        self.assertEqual((macs["Server"]["name"], macs["Server"]["color"], macs["Server"]["symbol"]),
                         ("Ember", "teal", "server.rack"))
        self.assertEqual(macs["Air"]["name"], "Air")
        self.assertEqual(macs["Studio"]["name"], "Studio")
        self.assertEqual(macs["Laptop"]["symbol"], "desktopcomputer")
        self.assertIn(macs["Studio"]["color"], menu.PALETTE)

    def test_role_from_ui_mark(self):
        macs = menu.mac_list({"A": {"ssh": "a"}, "B": {"ssh": "b", "ui": True}})
        self.assertEqual([(m["key"], m["role"]) for m in macs], [("A", "daily"), ("B", "worker")])


    def test_legacy_worker_is_the_ui_mac(self):
        saved = hostload.MACS
        hostload.MACS = self.FOUR
        try:
            macs = menu.mac_list(self.FOUR, here="Air")
            self.assertEqual(menu.legacy_worker(macs)["key"], "Server")
            macs = menu.mac_list(self.FOUR, here="Server")
            self.assertEqual(menu.legacy_worker(macs)["key"], "Air")
        finally:
            hostload.MACS = saved


class FakeProc(object):
    def __init__(self, out=b"", err=b"", code=0, hang=False):
        self.out, self.err, self.returncode, self.hang = out, err, code, hang

    def communicate(self, timeout=None):
        import subprocess
        if self.hang and timeout is not None:
            self.hang = False
            raise subprocess.TimeoutExpired("ssh", timeout)
        return self.out, self.err

    def kill(self):
        pass


class ReadMacs(unittest.TestCase):
    def test_reads_every_mac(self):
        macs = [{"key": "A", "ssh": "a", "here": True}, {"key": "B", "ssh": "b", "here": False},
                {"key": "C", "ssh": "c", "here": False}, {"key": "D", "ssh": None, "here": False}]
        procs = {"b": FakeProc(json.dumps({"cores": 10}).encode()), "c": FakeProc(err=b"boom\nno route", code=255)}
        found = menu.read_macs(macs, local_collect=lambda: {"cores": 18}, start=lambda alias: procs[alias])
        self.assertEqual(found["A"], ({"cores": 18}, None))
        self.assertEqual(found["B"], ({"cores": 10}, None))
        self.assertEqual(found["C"], (None, "no route"))
        self.assertEqual(found["D"], (None, "no ssh alias in hosts.json"))

    def test_timeout(self):
        macs = [{"key": "B", "ssh": "b", "here": False}]
        found = menu.read_macs(macs, start=lambda alias: FakeProc(hang=True), timeout=0.1)
        self.assertEqual(found["B"], (None, "timed out after 0.1 s"))

    def test_timeout_reaps_with_a_deadline(self):
        # The worker_result timeout: after the kill, a pipe that stays stuck can't hold the menu.
        class Stuck(FakeProc):
            def __init__(self):
                FakeProc.__init__(self)
                self.timeouts = []

            def communicate(self, timeout=None):
                import subprocess
                self.timeouts.append(timeout)
                raise subprocess.TimeoutExpired("ssh", timeout)
        proc = Stuck()
        self.assertEqual(menu.worker_result(proc, time.time() + 0.05, 0.05), (None, "timed out after 0.1 s"))
        self.assertEqual(proc.timeouts[1], 1)

    def test_local_failure(self):
        found = menu.read_macs([{"key": "A", "ssh": "a", "here": True}], local_collect=lambda: 1 / 0)
        self.assertIsNone(found["A"][0])
        self.assertIn("division", found["A"][1])


class HoldLast(unittest.TestCase):
    def setUp(self):
        self.path = os.path.join(tempfile.mkdtemp(), "remote-last.json")

    def test_misses_show_the_last_reading_until_its_too_old(self):
        menu.hold_last({"B": ({"cores": 18}, None)}, self.path, now=100)
        held = menu.hold_last({"B": (None, "timed out after 7.0 s")}, self.path, now=110)
        self.assertEqual(held["B"], ({"cores": 18, "stale_s": 10, "stale_error": "timed out after 7.0 s"}, None))
        again = menu.hold_last({"B": (None, "x")}, self.path, now=100 + menu.HOLD_SECS)["B"][0]
        self.assertEqual(again["stale_s"], menu.HOLD_SECS, "a held reading doesn't restart its own clock")
        self.assertEqual(menu.hold_last({"B": (None, "x")}, self.path, now=101 + menu.HOLD_SECS)["B"], (None, "x"))

    def test_a_patient_reads_answer_is_held(self):
        macs = [dict(MAC, key="B", ssh="b")]
        with mock.patch.object(menu, "mac_list", return_value=macs), mock.patch.object(menu, "STATE_DIR", os.path.dirname(self.path)), \
                mock.patch.object(menu, "remote_collect") as start, \
                mock.patch.object(menu, "worker_result", return_value=({"cores": 18}, None)):
            menu.patient_main("B", self.path)
            self.assertEqual(start.call_args, mock.call("b", connect=60, wait=menu.PATIENT_SECS))
            with open(os.path.join(os.path.dirname(self.path), "patient-B.lock"), "w") as f:
                menu.fcntl.flock(f, menu.fcntl.LOCK_EX)
                menu.patient_main("B", self.path)
            self.assertEqual(start.call_count, 1, "one at a time")
        self.assertEqual(menu.hold_last({"B": (None, "x")}, self.path)["B"][0]["cores"], 18)

    def test_a_waiting_run_starts_one_reader_a_mac_until_it_ends(self):
        hung = mock.Mock(**{"poll.return_value": None})
        with mock.patch.dict(hostload.READERS, clear=True), \
                mock.patch.object(hostload.subprocess, "Popen", return_value=hung) as p:
            for _ in range(5):
                hostload.connect("B")
            hostload.connect("C")
            self.assertEqual([c[0][0][-1] for c in p.call_args_list], ["B", "C"], "a hung reader isn't joined by more")
            hung.poll.return_value = 0
            hostload.connect("B")
            self.assertEqual(p.call_count, 3, "one that ended is followed by a new one")
            hung.poll.return_value = None
            hostload.connect("B")
            hung.kill.assert_not_called()
            hostload.READERS["B"] = (hung, time.monotonic() - hostload.READER_SECS - 1)
            hostload.connect("B")
            hung.kill.assert_called_once_with()
            self.assertEqual(p.call_count, 3, "never two at once, even while the stuck one goes")
            hung.poll.return_value = -9
            hostload.connect("B")
            self.assertEqual(p.call_count, 4)

    def test_only_remote_misses_are_chased(self):
        macs = [dict(MAC, key=k, ssh=k, here=k == "A") for k in "ABC"]
        with mock.patch.object(menu.subprocess, "Popen") as p:
            menu.chase({"A": (None, "x"), "B": (None, "x"), "C": ({}, None)}, macs)
        self.assertEqual([c[0][0][-2:] for c in p.call_args_list], [["patient", "B"]])

    def test_a_held_reading_adds_no_history_point(self):
        self.assertIsNone(menu.history_point({"macmon": {"x": 1}, "stale_s": 5}))

    def test_this_mac_passes_through(self):
        macs = [{"key": "A", "here": True}, {"key": "B", "here": False}]
        with mock.patch.object(menu, "hold_last", side_effect=lambda f: f) as h:
            found = menu.remote_held({"A": (None, "boom"), "B": ({"cores": 1}, None)}, macs)
        self.assertEqual(h.call_args[0][0], {"B": ({"cores": 1}, None)})
        self.assertEqual(found["A"], (None, "boom"))


MAC = {"key": "Server", "name": "Ember", "role": "worker", "color": "teal", "symbol": "server.rack", "here": False}
ENTRY_KEYS = {"key", "name", "role", "color", "symbol", "here", "status", "level", "per_core", "free_gb", "trend",
              "error", "readings", "load_level", "free_level", "badge", "ssh", "fan_install", "power_install",
              "powermode", "power_modes", "power_tool"}


class Quiet(unittest.TestCase):
    NET = {"BackendState": "Running", "Self": {"Online": True},
           "Peer": {"k": {"DNSName": "server.tail.ts.net.", "Online": True}}}

    def why(self, err, net):
        with mock.patch.object(hostload, "MACS", {"Server": {"tailscale": "server"}}):
            return menu.why_quiet(MAC, err, net)

    def test_why(self):
        self.assertEqual(self.why("timed out after 7.0 s", self.NET), "Online on Tailscale, but SSH times out.")
        self.assertEqual(self.why("ssh: connect to host x port 22: Connection refused", self.NET), "Online on Tailscale, but it refuses SSH.")
        self.assertEqual(self.why("timed out after 7.0 s", None), "SSH times out.")
        self.assertEqual(self.why("bad output", None), "Bad output.")
        off = dict(self.NET, Peer={"k": {"DNSName": "server.tail.ts.net.", "Online": False}})
        self.assertEqual(self.why("x", off), "Off Tailscale: asleep, shut down or without internet.")
        self.assertEqual(self.why("x", dict(self.NET, BackendState="Stopped")), "This Mac isn't connected to Tailscale.")

    def test_reach_counts_by_ten_minutes_and_keeps_a_day(self):
        path = os.path.join(tempfile.mkdtemp(), "reach.json")
        for now, data in ((600, {}), (610, None), (1300, {})):
            menu.count_reach({"B": (data, None)}, path, now=now)
        self.assertEqual(menu.read_json(path), {"B": [[600, 1, 2], [1200, 1, 1]]})
        menu.count_reach({"B": (None, "x")}, path, now=1200 + menu.REACH_SECS)
        self.assertEqual([r[0] for r in menu.read_json(path)["B"]], [1200, 1200 + menu.REACH_SECS])

    def test_the_last_reading(self):
        d = tempfile.mkdtemp()
        last, reach = os.path.join(d, "last.json"), os.path.join(d, "reach.json")
        menu.hold_last({"Server": (reading_data(12.5), None)}, last, now=100)
        with mock.patch.object(menu, "REMOTE_LAST", last), mock.patch.object(menu, "REACH", reach), \
                mock.patch.object(menu, "tailnet", return_value=None), mock.patch.object(menu, "power_high") as high:
            q = menu.quiet({"Server": (None, "timed out")}, [MAC], now=1000)["Server"]
            self.assertEqual((q["ts"], q["entry"]["per_core"], q["why"], q["reach"]), (100, 12.5, "SSH times out.", []))
            high.assert_not_called()
            never = menu.quiet({"X": (None, "timed out")}, [dict(MAC, key="X")])["X"]
            self.assertEqual((never["ts"], never["entry"]), (None, None))
            self.assertEqual(menu.quiet({"Server": (reading_data(1), None)}, [MAC]), {})


class MacEntry(unittest.TestCase):
    def test_reachable(self):
        e = menu.mac_entry(MAC, reading_data(2.5), None)
        self.assertTrue(ENTRY_KEYS <= set(e))
        self.assertEqual((e["status"], e["level"], e["per_core"], e["load_level"]), ("busy", 1, 2.5, 1))
        self.assertEqual((e["free_gb"], e["free_level"], e["trend"], e["error"], e["badge"]), (12.0, 1, "steady", None, None))
        self.assertNotIn("macmon", e)
        self.assertIn("memory", e["readings"], "the structured readings, not the worker's old flat summary")

    def test_the_number_is_the_load_now_and_the_word_is_heavys(self):
        # Ember on 2026-12-22: the burst had ended, but the 5-minute load was still 111 on 10 cores.
        e = menu.mac_entry(MAC, dict(reading_data(), load=[19.7, 110.95, 118.09]), None)
        self.assertEqual((e["per_core"], e["load_level"]), (1.97, 0))
        self.assertEqual((e["status"], e["level"]), ("overloaded", 2), "heavy still starts nothing there")
        # A burst starting shows at once.
        e = menu.mac_entry(MAC, dict(reading_data(), load=[60, 20, 10]), None)
        self.assertEqual((e["per_core"], e["load_level"]), (6.0, 2))

    def test_unreachable(self):
        e = menu.mac_entry(MAC, None, "timed out after 4.5 s")
        self.assertTrue(ENTRY_KEYS <= set(e))
        held = menu.mac_entry(MAC, dict(reading_data(2.5), stale_s=8, stale_error="timed out"), None)
        self.assertEqual((held["status"], held["stale_s"], held["error"]), ("busy", 8, None))
        self.assertEqual((e["status"], e["error"], e["readings"], e["per_core"]), ("unreachable", "timed out after 4.5 s", None, None))

    def test_free_levels(self):
        for gb, lvl in ((20, 0), (15.9, 1), (7.9, 2)):
            e = menu.mac_entry(MAC, reading_data(readings={"memory": {"free_gb": gb}}), None)
            self.assertEqual(e["free_level"], lvl, gb)

    def test_power_and_heat_set_the_word(self):
        over = {"memory": {"free_gb": 12.0}, "sensors": {"thermal": "nominal"}, "power": {"adapter_deficit": 25.0}}
        e = menu.mac_entry(MAC, reading_data(1.0, readings=over), None)
        self.assertEqual((e["status"], e["level"], e["badge"]), ("busy", 1, "over adapter"))
        hot = dict(over, sensors={"thermal": "serious"}, power={"adapter_deficit": 0.0})
        e = menu.mac_entry(MAC, reading_data(1.0, readings=hot), None)
        self.assertEqual((e["status"], e["level"]), ("throttling", 1))
        # 10 per core is overloaded whatever the CPU reads; 4 per core needs a saturated CPU (hostload.overloaded).
        e = menu.mac_entry(MAC, reading_data(10.5, readings=hot), None)
        self.assertEqual((e["status"], e["level"]), ("overloaded", 2), "overloaded outranks the badge")

    def test_high_power_reads_busy_on_the_second_reading(self):
        path = os.path.join(tempfile.mkdtemp(), "power-high.json")
        with mock.patch.object(menu, "POWER_HIGH", path):
            def entry(w):
                rd = {"memory": {"free_gb": 40.0}, "sensors": {"thermal": "nominal"},
                      "power": {"adapter_deficit": 0.0, "sys_w": w}}
                return menu.mac_entry(MAC, reading_data(0.5, readings=rd), None)["status"]
            self.assertEqual(entry(130.0), "calm", "one reading isn't enough")
            self.assertEqual(entry(125.0), "busy")
            self.assertEqual(entry(60.0), "calm")
            self.assertEqual(entry(110.0), "calm")
            self.assertEqual(entry(None), "calm")

    def test_badge(self):
        self.assertEqual(menu.badge({"sensors": {"thermal": "serious"}}), "throttling")
        self.assertEqual(menu.badge({"sensors": {"thermal": "fair"}, "power": {"adapter_deficit": 10.0}}), "over adapter")
        self.assertIsNone(menu.badge({"sensors": {"thermal": "fair"}, "power": {"adapter_deficit": 1.0}}))
        self.assertIsNone(menu.badge(None))


class LocalReuse(unittest.TestCase):
    """Finding 7: `json --only` for this Mac reuses a full reading's process groups under REUSE_SECS old."""

    def test_reuse(self):
        calls = []

        def read(with_macmon, reuse=None):
            calls.append(reuse)
            out = {"cores": 10, "load": [1, 1, 1]}
            out.update(reuse or dict((k, ["full"]) for k in collect.REUSED))
            return out
        with tempfile.TemporaryDirectory() as d:
            p = os.path.join(d, "g.json")
            menu.local_read(only=True, path=p, now=100.0, read=read)
            self.assertIsNone(calls[-1], "no saved groups: a full read")
            data = menu.local_read(only=True, path=p, now=105.0, read=read)
            self.assertEqual(calls[-1]["groups"], ["full"], "5 s old: reused")
            self.assertEqual(data["groups_age"], 5.0)
            menu.local_read(only=True, path=p, now=111.0, read=read)
            self.assertIsNone(calls[-1], "11 s old: a full read again")
            menu.local_read(only=False, path=p, now=112.0, read=read)
            self.assertIsNone(calls[-1], "plain json always reads in full")

    def test_collect_reuse_skips_the_process_table(self):
        reuse = dict((k, []) for k in collect.REUSED)
        reuse["groups"] = [{"label": "kept", "cpu": 1.0, "procs": 1, "rss_mb": 1}]
        with mock.patch.object(collect, "process_table", side_effect=AssertionError("read the table")), \
                mock.patch.object(collect, "untracked_jobs", side_effect=AssertionError("ran ps")):
            data = collect.collect(with_macmon=True, reuse=reuse)
        self.assertEqual(data["groups"][0]["label"], "kept")
        self.assertIn("readings", data)


class BuildsState(unittest.TestCase):
    """hostload.builds_state: what the Macs item says about builds on a Mac."""

    def state(self, waits=(), held=(), health=None, **reading):
        r = dict({"room": 2, "overloaded": False, "daily_busy": False, "mem_gate": None, "free_gb": 30, "ram_gb": 64,
                  "thermal": "nominal", "adapter_deficit": 0.0, "adapter_busy": False, "on_battery": False}, **reading)
        waits = {"side_effect": waits} if isinstance(waits, Exception) else {"return_value": list(waits)}
        with mock.patch.object(hostload, "waiting_runs", **waits), mock.patch.object(hostload, "resources", return_value=r), \
                mock.patch.object(hostload, "holds", return_value=list(held)), \
                mock.patch.object(hostload, "with_screen", return_value=health):
            return hostload.builds_state("Server")

    def test_room_and_waiting(self):
        self.assertEqual(self.state(waits=[{}, {}]), {"waiting": 2, "room": 2, "full": []})
        self.assertEqual(self.state()["waiting"], 0)
        self.assertIsNone(self.state(waits=PermissionError("x"))["waiting"], "an unreadable folder isn't an empty queue")

    def test_why_there_is_no_room(self):
        for want, given in ((["load"], {"overloaded": True, "room": 0}), (["load"], {"daily_busy": True, "room": 0}),
                            (["memory"], {"mem_gate": "swap at 30 GB", "room": 0}), (["memory"], {"free_gb": 1, "room": 0}),
                            (["jobs"], {"room": 0}), (["heat"], {"thermal": "serious"}), (["battery"], {"on_battery": True}),
                            (["adapter"], {"adapter_busy": True}), (["saver"], {"saver": "out", "room": 0}),
                            (["held"], {"held": [{"what": "x", "exclusive": True}]}),
                            (["health"], {"health": {"stops": ["builds"], "stopping": {"Disk": ["builds"]}}}),
                            (["heat", "load", "memory"],
                             {"thermal": "critical", "overloaded": True, "mem_gate": "swap", "room": 0})):
            got = self.state(**given)
            self.assertEqual((got["full"], got["room"]), (want, 0), given)
        self.assertEqual(self.state(overloaded=True, room=1)["full"], [], "overloaded with nothing running still takes one")

    def test_collect_carries_it_or_none(self):
        with mock.patch.object(hostload, "builds_state", return_value={"waiting": 0, "room": 1, "full": []}):
            self.assertEqual(collect.builds_state()["room"], 1)
        with mock.patch.object(hostload, "builds_state", side_effect=RuntimeError("x")):
            self.assertIsNone(collect.builds_state())


class CollectGuard(unittest.TestCase):
    def test_readings_failure_keeps_the_rest(self):
        # Finding 2: an error building the readings leaves readings_error and every other field.
        reuse = dict((k, []) for k in collect.REUSED)
        with mock.patch.object(collect, "build_readings", side_effect=KeyError("memory")):
            data = collect.collect(with_macmon=True, reuse=reuse)
        self.assertNotIn("readings", data)
        self.assertIn("KeyError", data["readings_error"])
        for key in ("cores", "load", "disk", "battery", "groups"):
            self.assertIn(key, data)


class Histories(unittest.TestCase):
    def test_per_mac(self):
        found = {"A": (reading_data(mm=macmon(cpu=0.5, gpu=0.1, used=32, total=64)), None), "B": (None, "down")}
        h = menu.update_histories({"B": [[95, 1, 2, 3]], "Z": [[1, 1, 1, 1]]}, found, 100)
        self.assertEqual(h, {"A": [[100, 50.0, 10.0, 50.0]], "B": [[95, 1, 2, 3]]},
                         "a Mac that didn't answer keeps its samples; one gone from hosts.json is dropped")

    def test_round_trip(self):
        with tempfile.TemporaryDirectory() as d:
            p = os.path.join(d, "h.json")
            self.assertEqual(menu.load_histories(p), {})
            menu.save_history({"A": [[1, 2, 3, 4]], "B": [[1, 2, 3]]}, p)
            self.assertEqual(menu.load_histories(p), {"A": [[1, 2, 3, 4]], "B": [[1, 2, 3, None]]})


class MacsJson(unittest.TestCase):
    MACS = [dict(MAC, key="Laptop", name="Atlas", role="daily", here=True, ssh="p"), dict(MAC, ssh="s")]

    def run_json(self, found, only=None):
        buf = io.StringIO()
        saved = hostload.MACS
        hostload.MACS = {"Laptop": {}, "Server": {"ui": True}}
        try:
            with contextlib.redirect_stdout(buf):
                with mock.patch.object(menu, "tailnet", return_value=None):
                    menu.print_macs_json(found, self.MACS, {"Server": [[1, 2, 3, 4]]}, 0, only=only)
        finally:
            hostload.MACS = saved
        return json.loads(buf.getvalue())

    def test_full_has_no_legacy_fields(self):
        d = self.run_json({"Laptop": (reading_data(1.0), None), "Server": (reading_data(3.0), None)})
        self.assertEqual(sorted(d), ["elapsed", "histories", "macs", "menu", "python", "quiet", "watchdog"])
        self.assertEqual([m["key"] for m in d["macs"]], ["Laptop", "Server"])

    def test_worker_down(self):
        d = self.run_json({"Laptop": (reading_data(1.0), None), "Server": (None, "timed out after 4.5 s")})
        self.assertEqual(d["macs"][1]["status"], "unreachable")
        self.assertEqual(d["macs"][1]["error"], "timed out after 4.5 s")

    def test_worker_macmon_error(self):
        worker = reading_data(3.0)
        del worker["macmon"]
        worker["macmon_error"] = "timed out"
        d = self.run_json({"Laptop": (reading_data(1.0), None), "Server": (worker, None)})
        self.assertIn("memory", d["macs"][1]["readings"])
        self.assertEqual(d["macs"][1]["readings_error"], "timed out")

    def test_one_bad_mac_leaves_the_others(self):
        # A macmon that drops a key, or a reading missing its load, marks only that Mac.
        mm = macmon()
        del mm["temp"]
        broken = reading_data(1.0)
        del broken["load"]
        d = self.run_json({"Laptop": (broken, None), "Server": (reading_data(3.0, mm=mm), None)})
        self.assertEqual(d["macs"][0]["status"], "error")
        self.assertIn("KeyError", d["macs"][0]["error"])
        self.assertEqual(d["macs"][1]["status"], "busy")
        self.assertIn("macmon output unreadable", d["macs"][1]["readings_error"])
        self.assertIsNone(menu.history_point(reading_data(mm={"cpu_usage_pct": 0.5})))

    def test_mem_groups_keep_all_eight(self):
        groups = [{"label": "g%d" % i, "mb": 100 - i, "procs": 1} for i in range(8)]
        local, worker = reading_data(1.0), reading_data(3.0)
        local["mem_groups"], worker["mem_groups"] = list(groups), list(groups)
        d = self.run_json({"Laptop": (local, None), "Server": (worker, None)})
        self.assertEqual([len(m["mem_groups"]) for m in d["macs"]], [8, 8])

    def test_only(self):
        d = self.run_json({"Server": (reading_data(3.0), None)}, only="Server")
        self.assertEqual([m["key"] for m in d["macs"]], ["Server"])
        self.assertEqual(d["only"], "Server")
        self.assertNotIn("watchdog", d)


def mac(per_core=1.0, room=2, **extra):
    r = {"per_core": per_core, "room": room, "cpu_busy": 0.5, "cpu_saturated": False, "held": []}
    r.update(extra)
    return r


class PowerRouting(unittest.TestCase):
    def test_power_busy(self):
        self.assertIsNone(hostload.power_busy(mac()))
        self.assertIsNone(hostload.power_busy(mac(thermal="fair", on_battery=False, adapter_deficit=2.0)))
        self.assertEqual(hostload.power_busy(mac(thermal="serious")), "throttling (thermal state serious)")
        self.assertEqual(hostload.power_busy(mac(thermal="critical")), "throttling (thermal state critical)")
        self.assertEqual(hostload.power_busy(mac(adapter_deficit=12.4)), "drawing 12 W more than its adapter gives")
        self.assertEqual(hostload.power_busy(mac(on_battery=True)), "on battery")
        self.assertIsNone(hostload.power_busy(None))

    @mock.patch.object(hostload, "takes_builds", lambda mac: True)  # "Server" stands in for any worker here
    def test_daily_on_battery_sends_work_elsewhere(self):
        mine = mac(0.5, room=3, on_battery=True)
        self.assertEqual(hostload.choose_among(mine, {"Server": mac(2.0, room=1)}), ("there", "Server"))
        self.assertEqual(hostload.choose_among(dict(mine, on_battery=False), {"Server": mac(2.0, room=1)}),
                         ("here", None), "on the charger it keeps the job")

    def test_on_battery_with_nowhere_to_go_runs_here(self):
        mine = mac(0.5, room=3, on_battery=True)
        self.assertEqual(hostload.choose_among(mine, {"Server": mac(2.0, room=0)}), ("here", None))
        self.assertEqual(hostload.choose_among(mine, {"Server": None}), ("here", None))

    def test_worker_on_battery_counts_as_busy(self):
        mine = mac(1.0, room=0)  # this Mac is full, so it would send the job out
        self.assertEqual(hostload.choose_among(mine, {"Atlas": mac(0.2, room=4, on_battery=True)}), ("here", None))
        self.assertEqual(hostload.choose_among(mine, {"Atlas": mac(0.2, room=4, on_battery=True),
                                                      "Ember": mac(1.5, room=1)}), ("there", "Ember"))

    def test_hot_or_over_adapter_takes_nothing(self):
        mine = mac(1.0, room=0)
        self.assertEqual(hostload.choose_among(mine, {"A": mac(0.2, room=4, thermal="serious")}), ("here", None))
        self.assertEqual(hostload.choose_among(mine, {"A": mac(0.2, room=4, adapter_deficit=20.0)}), ("here", None))
        self.assertEqual(hostload.choose_among(mine, {"A": mac(0.2, room=4, thermal="fair", adapter_deficit=1.0)}),
                         ("there", "A"))

    def test_a_mac_near_its_ssh_limit_takes_no_sent_run(self):
        # ForgeB on 2026-12-24: 42 connections, all Remote Login takes, and every new one was dropped.
        mine = mac(1.0, room=0)
        full, below = mac(0.2, room=4, ssh=hostload.SSH_GATE), mac(0.2, room=4, ssh=hostload.SSH_GATE - 1)
        self.assertEqual(hostload.choose_among(mine, {"A": full, "B": mac(1.5, room=1, ssh=3)}), ("there", "B"))
        self.assertEqual(hostload.choose_among(mine, {"A": below}), ("there", "A"))
        self.assertEqual(hostload.choose_among(mine, {"A": mac(0.2, room=4, ssh=None)}), ("there", "A"), "no count")
        self.assertEqual(hostload.choose_among(mac(1.0, room=2, ssh=42), {"A": below}), ("here", None),
                         "a run started there needs no connection")
        self.assertIn("32 SSH connections open", hostload.refusal(mine, full))
        self.assertIsNone(hostload.refusal(mine, below))

    def test_ssh_connections_counts_launchds_sshds(self):
        rows = [{"ppid": 1, "command": "sshd-session: someone [postauth]"}, {"ppid": 1, "command": "sshd: someone [priv]"},
                {"ppid": 1, "command": "/usr/sbin/sshd -i"}, {"ppid": 821, "command": "sshd-session: someone@notty"},
                {"ppid": 1, "command": "/usr/bin/ssh host"}, {"ppid": 1, "command": "sshd-keygen-wrapper-like"}]
        self.assertEqual(hostload.ssh_connections(rows), 3)

    def test_hot_mac_sends_its_own_work_out(self):
        mine = mac(0.5, room=3, thermal="critical")
        self.assertEqual(hostload.choose_among(mine, {"B": mac(1.0, room=1)}), ("there", "B"))

    def test_daily_mac_builds_only_when_no_worker_answers(self):
        # user, 2026-12-08: Atlas stays on AC power, so Laptop sends every run to a worker that has room, at any
        # load, waits for one that answers (choice "wait", hostload.DAILY_WAIT), and builds only when none does.
        # Since 2026-12-10 Laptop takes a run only when no worker has room, a last resort (PortableBuildsAgain in
        # test_heavy.py), so these readings give it none: they cover what happens when it can't take the run.
        choose = hostload.choose_among
        mine = mac(0.6, room=0)
        self.assertEqual(choose(mac(0.6, room=2), {"Atlas": mac(0.2, room=3)}), ("here", None), "a worker keeps it")
        self.assertEqual(choose(mac(0.6, room=2, free_gb=90.0), {"Atlas": mac(0.2, room=3, free_gb=26.0)}, daily=True),
                         ("there", "Atlas"), "a worker with room comes before Laptop, whatever its free memory")
        self.assertEqual(choose(mine, {"Atlas": mac(0.2, room=3)}, daily=True), ("there", "Atlas"))
        self.assertEqual(choose(mine, {"Atlas": mac(3.5, room=1)}, daily=True), ("there", "Atlas"),
                         "no SPARE_UNDER cutoff")
        self.assertEqual(choose(mine, {"Atlas": mac(0.2, room=0)}, daily=True), ("wait", None), "full: wait for it")
        self.assertEqual(choose(mine, {"Atlas": mac(5.0, room=0, cpu_busy=0.97, cpu_saturated=True)}, daily=True),
                         ("wait", None), "overloaded: wait for it")
        self.assertEqual(choose(mine, {"Atlas": mac(0.2, room=3, held=[{"what": "phone-shot"}])}, daily=True),
                         ("there", "Atlas"), "a plain hold takes builds")
        self.assertEqual(choose(mine, {"Atlas": mac(0.2, room=3, held=[{"what": "x", "exclusive": True}])},
                                daily=True), ("wait", None), "an exclusive hold ends in minutes")
        self.assertEqual(choose(mine, {"Atlas": None}, daily=True), ("here", None), "no worker answers: build here")
        self.assertEqual(choose(mine, {"Atlas": mac(0.2, room=3, on_battery=True)}, daily=True), ("here", None),
                         "a worker on battery isn't worth waiting for")
        sick = {"stopping": {"disk": ["builds"]}, "stops": ["builds"], "failing": ["disk"]}
        self.assertEqual(choose(mine, {"Atlas": mac(0.2, room=3, health=sick)}, daily=True), ("here", None),
                         "nor one failing its health check")
        self.assertEqual(choose(mine, {"Atlas": mac(0.2, room=3, saver="out")}, daily=True), ("here", None))
        with mock.patch.dict(hostload.MACS, {"Server": dict(hostload.MACS["Server"], builds=False)}):
            self.assertEqual(choose(mine, {"Server": mac(0.2, room=3)}, daily=True), ("here", None),
                             "a Mac that takes no builds (hosts.json) isn't waited for")
            self.assertEqual(choose(mine, {"Atlas": mac(0.3, room=4), "Server": mac(1.5, room=1)}, daily=True),
                             ("there", "Atlas"))
            self.assertEqual(hostload.refusals(mine, {"Server": mac(0.2, room=3)}, "here", None, daily=True)["Server"],
                             "takes no builds (hosts.json)")
        loaded = mac(6.0, room=0, cpu_busy=0.97, cpu_saturated=True)
        self.assertEqual(choose(loaded, {"Atlas": mac(3.5, room=1, cpu_busy=0.95, cpu_saturated=True)}, daily=True),
                         ("there", "Atlas"), "no CLEAR_RATIO for the daily Mac")
        self.assertEqual(choose(loaded, {"Atlas": mac(3.5, room=1, cpu_busy=0.95, cpu_saturated=True)}),
                         ("busy", None), "a worker still keeps CLEAR_RATIO")
        refused = hostload.refusals(mine, {"Atlas": mac(0.2, room=0, slots=6, jobs=6, free_gb=40.0)}, "wait", None,
                                    daily=True)
        self.assertEqual(refused["Atlas"], "0 of 6 slots free (6 heavy jobs running)")


    @mock.patch.object(hostload, "takes_builds", lambda mac: True)  # "Server" stands in for any worker here
    def test_faster_mac_first(self):
        theirs = {"Server": mac(0.2, room=4), "Atlas": mac(1.0, room=1)}
        self.assertEqual(hostload.choose_among(mac(1.0, room=0), theirs), ("there", "Atlas"), "Atlas before Ember")
        self.assertEqual(hostload.choose_among(mac(1.0, room=0), dict(theirs, Atlas=mac(1.0, room=0))),
                         ("there", "Server"))
        self.assertEqual(hostload.choose_among(mac(1.0, room=0), {"Laptop": mac(0.1, room=4), "Server": mac(1.5, room=1)}),
                         ("there", "Server"), "a worker never prefers the daily Mac")
        self.assertEqual(hostload.refusals(mac(1.0, room=0), theirs, "there", "Atlas")["Server"], "Atlas is faster")

    @mock.patch.dict(hostload.MACS, {"Server": dict(hostload.MACS["Server"], builds=False)})
    def test_a_mac_marked_builds_false_takes_no_runs(self):
        # A hosts.json entry with "builds": false takes no other Mac's runs.
        self.assertTrue(hostload.takes_builds("Atlas"))
        self.assertTrue(hostload.takes_builds("Unlisted"))
        self.assertFalse(hostload.takes_builds("Server"))
        mine = mac(1.0, room=0)
        self.assertEqual(hostload.choose_among(mine, {"Server": mac(0.2, room=4)}), ("here", None))
        self.assertEqual(hostload.choose_among(mine, {"Server": mac(0.2, room=4), "Atlas": mac(1.0, room=1)}), ("there", "Atlas"))
        self.assertEqual(hostload.refusals(mine, {"Server": mac(0.2, room=4)}, "here", None)["Server"], "takes no builds (hosts.json)")

    @mock.patch.dict(hostload.MACS, {"Server": dict(hostload.MACS["Server"], signs=False)})
    def test_a_mac_that_cant_sign_takes_no_signed_build(self):
        # "signs": false keeps only HEAVY_SIGNS runs (Fleet's Release, Fleet Guard) off a Mac with no Developer ID key.
        self.assertTrue(hostload.takes_builds("Server"))
        with mock.patch.dict(os.environ, {"HEAVY_SIGNS": "1"}):
            self.assertFalse(hostload.takes_builds("Server"))
            self.assertTrue(hostload.takes_builds("Atlas"))

    def test_a_plain_hold_takes_builds_and_an_exclusive_one_none(self):
        mine = mac(1.0, room=0)
        phone = [{"pid": 9, "what": "phone-shot", "since": 1.0}]
        self.assertEqual(hostload.choose_among(mine, {"Atlas": mac(0.5, room=4, held=phone, jobs=0)}), ("there", "Atlas"))
        self.assertEqual(hostload.choose_among(mine, {"Atlas": mac(0.5, room=4, held=phone, jobs=3)}), ("there", "Atlas"),
                         "since 2026-12-08 a plain hold no longer stops the second job")
        self.assertFalse(hostload.reading_held(mac(held=phone)))
        self.assertTrue(hostload.ui_held(mac(held=phone)), "a UI check moving there still waits for it")
        bench = [{"pid": 9, "what": "quick-add-bench", "since": 1.0}]
        self.assertEqual(hostload.choose_among(mine, {"Atlas": mac(0.5, room=4, held=bench, jobs=0)}), ("here", None))
        marked = [{"pid": 9, "what": "phone-shot", "since": 1.0, "exclusive": True}]
        self.assertEqual(hostload.choose_among(mine, {"Atlas": mac(0.5, room=4, held=marked, jobs=0)}), ("here", None))

    @mock.patch.dict(hostload.MACS, {"Server": dict(hostload.MACS["Server"], extra_job_gb=16)})  # Ember's, to 2026-12-10 and since 12-15
    def test_a_small_worker_takes_a_second_job_only_with_16_gb_free(self):
        def room(gb, jobs, fresh=0):
            return hostload.slot_math({"cores": 10, "free_cores": 8.0, "free_gb": gb, "slots_used": jobs,
                                       "slots_recent": fresh, "slot_weights": [0.25] * jobs}, "Server")["room"]
        self.assertEqual(room(9.0, 0), 1, "the first needs only the usual 8 GB")
        self.assertEqual(room(30.0, 0), 1, "one at a time, so the second is measured beside the first")
        self.assertEqual(room(15.9, 1), 0)
        self.assertEqual(room(16.0, 1), 1)
        self.assertEqual(room(20.0, 1, fresh=1), 0, "a job just started hasn't used its memory yet")
        self.assertEqual(room(30.0, 2), 0, "never a third")
        self.assertEqual(room(None, 1), 0, "no reading, no second job")
        with mock.patch.dict(hostload.MACS, {"Server": dict(hostload.MACS["Server"], extra_job_gb=None)}):
            self.assertEqual(room(15.9, 1), 1, "only the setting holds it back")

    def test_old_readings_count_as_fine(self):
        mine = mac(1.0, room=0)
        self.assertEqual(hostload.choose_among(mine, {"A": mac(0.2, room=4)}), ("there", "A"))

    def test_refusal_names_the_reason(self):
        mine = mac(1.0, room=0)
        self.assertEqual(hostload.refusal(mine, mac(0.2, room=4, on_battery=True)), "on battery")
        self.assertEqual(hostload.refusal(mine, mac(0.2, room=4, thermal="serious")), "throttling (thermal state serious)")
        refused = hostload.refusals(mac(0.5, room=3, on_battery=True), {"A": mac(0.2, room=4), "B": mac(0.2, room=1)},
                                    "there", "A")
        self.assertNotIn("not needed", refused["B"], "a Mac on battery doesn't keep the job for room to spare")

    def test_per_core_reads_the_higher_of_1_and_5_minute(self):
        # Atlas on 2026-12-08: the burst had just ended (1-minute 25) but the 5-minute load was still 70 on 18 cores.
        self.assertAlmostEqual(hostload.per_core(25, 70, 18), 70 / 18)
        # A burst starting: the 1-minute load leads.
        self.assertAlmostEqual(hostload.per_core(60, 20, 10), 6.0)
        self.assertEqual(hostload.reading(25, 70, 18, "local")["per_core"], round(70 / 18, 2))

    def test_mac_line_names_power(self):
        line = hostload.mac_line("Server", {"per_core": 1.0, "on_battery": True})
        self.assertTrue(line.endswith(", on battery"), line)
        self.assertNotIn("battery", hostload.mac_line("Server", {"per_core": 1.0, "on_battery": False}))

    def test_resources_carry_power_without_ioreg(self):
        # Round 2, finding 1: hooks and probes read nice.py's power.json and run no ioreg.
        with tempfile.TemporaryDirectory() as d, mock.patch.object(hostload, "TICKS", os.path.join(d, "t.json")), \
                mock.patch.object(hostload, "POWER", os.path.join(d, "power.json")), \
                mock.patch.object(hostload, "thermal_state", return_value="nominal"), \
                mock.patch.object(hostload.subprocess, "run", wraps=hostload.subprocess.run) as run:
            # resources() reads the live thermal state, so a throttling Mac read "throttling" here.
            hostload.power_tick({"on_battery": True, "adapter_deficit": None, "thermal": "nominal"})
            r = hostload.resources()
        self.assertFalse([c for c in run.call_args_list if "ioreg" in str(c)], "no ioreg on the hook path")
        for key in ("thermal", "on_battery", "adapter_deficit", "adapter_busy"):
            self.assertIn(key, r)
        self.assertIs(r["on_battery"], True)
        self.assertEqual(hostload.power_busy(r), "on battery")

    def test_missing_power_file_reads_as_unread(self):
        with tempfile.TemporaryDirectory() as d, mock.patch.object(hostload, "TICKS", os.path.join(d, "t.json")), \
                mock.patch.object(hostload, "POWER", os.path.join(d, "power.json")):
            r = hostload.resources()
        self.assertEqual((r["on_battery"], r["adapter_deficit"], r["adapter_busy"]), (None, None, None))
        self.assertIsNone(hostload.power_busy(dict(r, thermal="nominal")))

    def test_slot_count_skips_power(self):
        # Finding 5: heavy's slot count holds take.lock, so it reads no power at all.
        with tempfile.TemporaryDirectory() as d, mock.patch.object(hostload, "TICKS", os.path.join(d, "t.json")), \
                mock.patch.object(hostload, "power_reading", side_effect=AssertionError("power under take.lock")), \
                mock.patch.object(hostload, "thermal_state", side_effect=AssertionError("power under take.lock")):
            r = hostload.resources(None, d, False)
        self.assertNotIn("thermal", r)
        self.assertIn("room", r)


class SpreadOffload(unittest.TestCase):
    """From SPREAD_FLOOR per core, a worker with room sends a run to another of your own workers at most
    CLEAR_RATIO of its load too (user, 2026-12-19: "why aren't they automatically balancing"), never to a spare Mac or
    the daily one."""

    def setUp(self):
        patcher = mock.patch.dict(hostload.MACS, {
            "Own": {"name": "the Studio", "role": "worker"}, "Spare": {"name": "the spare", "role": "worker", "spare": True},
            "Day": {"name": "the daily Mac", "role": "daily"},
            "Rented": {"name": "the rented Mac", "role": "worker", "rented": True}})
        patcher.start()
        self.addCleanup(patcher.stop)

    def test_a_loaded_worker_with_room_sends_to_a_clear_one(self):
        # Atlas in the night of 2026-12-18: 4.5 per core, its CPU at 84%, 2 of 4 slots free, so it wasn't overloaded and
        # kept runs of 20 to 90 minutes while Forge had room.
        mine = mac(4.5, room=2, cpu_busy=0.84, cpu_saturated=False)
        self.assertEqual(hostload.choose_among(mine, {"Own": mac(2.2, room=3)}), ("there", "Own"))
        self.assertEqual(hostload.choose_among(mine, {"Own": mac(2.3, room=3)}), ("here", None), "over half its load")
        self.assertEqual(hostload.refusals(mine, {"Own": mac(2.3, room=3)}, "here", None)["Own"],
                         "not needed: this Mac has room for 2 more, and it is over 0.5 of this Mac's 4.5 per core")

    def test_only_from_the_floor(self):
        clear = {"Own": mac(0.1, room=4)}
        self.assertEqual(hostload.choose_among(mac(1.9, room=2), clear), ("here", None))
        self.assertEqual(hostload.refusals(mac(1.9, room=2), clear, "here", None)["Own"],
                         "not needed: this Mac has room for 2 more, under 2 per core")
        self.assertEqual(hostload.choose_among(mac(2.0, room=2), {"Own": mac(1.0, room=4)}), ("there", "Own"))

    def test_never_to_the_spare_or_the_daily_mac(self):
        for name in ("Spare", "Day"):
            self.assertEqual(hostload.choose_among(mac(4.5, room=2), {name: mac(0.2, room=4)}), ("here", None), name)
            self.assertEqual(hostload.refusals(mac(4.5, room=2), {name: mac(0.2, room=4)}, "here", None)[name],
                             "not needed: this Mac has room for 2 more")

    def test_never_to_a_loaded_or_full_one(self):
        # Forge the same night, with an iPhone simulator starting: 20 per core.
        mine = mac(4.5, room=2)
        for why, r in {"overloaded": mac(20.0, room=0, cpu_saturated=True), "full": mac(0.5, room=0), "silent": None}.items():
            self.assertEqual(hostload.choose_among(mine, {"Own": r}), ("here", None), why)

    def test_ranks_with_the_rented_mac(self):
        theirs = {"Own": mac(0.5, room=4, free_gb=40.0), "Rented": mac(0.5, room=4, free_gb=20.0)}
        with mock.patch.object(hostload, "ALLOWED", {"Rented"}):
            self.assertEqual(hostload.choose_among(mac(3.0, room=2), theirs), ("there", "Own"), "more free memory")
            self.assertEqual(hostload.refusals(mac(3.0, room=2), theirs, "there", "Own")["Rented"],
                             "the Studio has more free memory")
            self.assertEqual(hostload.choose_among(mac(1.5, room=2), theirs), ("there", "Rented"), "under the own Macs' floor")
        with mock.patch.object(hostload, "ALLOWED", set()):
            self.assertEqual(hostload.choose_among(mac(3.0, room=2), theirs), ("there", "Own"), "off the rented Mac's list")


class LossyLink(unittest.TestCase):
    """The daily Mac sends runs to a worker on a clean link before one whose link loses packets (user, 2026-12-19, with
    the home line losing 18 to 28% and the rented Mac's none)."""

    def setUp(self):
        patcher = mock.patch.dict(hostload.MACS, {
            "Own": {"name": "the Studio", "role": "worker", "ssh": "own"},
            "Rented": {"name": "the rented Mac", "role": "worker", "rented": True, "ssh": "rented"},
            "Day": {"name": "the daily Mac", "role": "daily", "ssh": "day"}}, clear=True)
        patcher.start()
        self.addCleanup(patcher.stop)
        self.dir = tempfile.TemporaryDirectory()
        self.addCleanup(self.dir.cleanup)
        self.path = os.path.join(self.dir.name, "link-loss.json")

    def test_a_lossy_mac_ranks_after_a_clean_one(self):
        mine = mac(4.5, room=0)
        theirs = {"Own": mac(0.5, room=4, free_gb=40.0, link_loss=0.18), "Rented": mac(0.5, room=4, free_gb=20.0, link_loss=0.0)}
        with mock.patch.object(hostload, "ALLOWED", {"Rented"}):
            self.assertEqual(hostload.choose_among(mine, theirs, daily=True), ("there", "Rented"))
            self.assertEqual(hostload.refusals(mine, theirs, "there", "Rented", daily=True)["Own"],
                             "its link is losing 18% of packets")
            theirs["Own"]["link_loss"] = 0.02
            self.assertEqual(hostload.choose_among(mine, theirs, daily=True), ("there", "Own"), "back once the link recovers")

    def test_a_lossy_mac_still_takes_what_fits_nowhere_else(self):
        theirs = {"Own": mac(0.5, room=4, link_loss=0.3), "Rented": mac(0.5, room=4, link_loss=0.0)}
        with mock.patch.object(hostload, "ALLOWED", set()):
            self.assertEqual(hostload.choose_among(mac(0.5, room=2), theirs, daily=True), ("there", "Own"),
                             "off the rented Mac's list, and before the daily Mac itself")

    def test_ping_counts(self):
        self.assertEqual(hostload.ping_counts("20 packets transmitted, 16 packets received, 20.0% packet loss"), (20, 16))
        self.assertIsNone(hostload.ping_counts("20 packets transmitted, 0 packets received, 100.0% packet loss"))
        self.assertIsNone(hostload.ping_counts(""))

    def test_a_mac_with_a_proxy_command_is_still_read(self):
        # Atlas, Forge and Ember each have one, so skipping those would leave only the rented Mac with a reading.
        def run(cmd, **_):
            asked.append((cmd[0], cmd[-1]))
            return mock.Mock(stdout=config if cmd[0] == "ssh" else "20 packets transmitted, 16 packets received, 20.0% packet loss")
        asked, config = [], "hostname atlas\nproxyusefdpass no\nproxycommand /bin/sh -c 'exec nc -G 15 atlas 22'\n"
        self.assertEqual(hostload.ping_link("atlas", run), (20, 16))
        self.assertEqual(asked, [("ssh", "atlas"), ("/sbin/ping", "atlas")])
        asked, config = [], ""
        self.assertIsNone(hostload.ping_link("atlas", run))

    def test_overlapping_ticks_keep_both_readings(self):
        with mock.patch.object(hostload, "this_mac", return_value="Day"):
            ticks = [threading.Thread(target=hostload.link_tick, args=(self.path, 1000.0 + i, {"own": (20, 16)}.get)) for i in range(8)]
            for t in ticks:
                t.start()
            for t in ticks:
                t.join()
        self.assertEqual(len(hostload.read_links(self.path)["Own"]), 8)

    def test_the_tick_keeps_the_last_minutes_and_only_on_the_daily_mac(self):
        ping = {"own": (20, 16), "rented": (20, 20)}.get
        with mock.patch.object(hostload, "this_mac", return_value="Own"):
            hostload.link_tick(self.path, 1000.0, ping)
        self.assertFalse(os.path.exists(self.path))
        with mock.patch.object(hostload, "this_mac", return_value="Day"):
            for i in range(2):
                hostload.link_tick(self.path, 1000.0 + 60 * i, ping)
            self.assertEqual(hostload.link_losses(self.path, 1070.0), {}, "40 pings are no reading")
            for i in range(2, 10):
                hostload.link_tick(self.path, 1000.0 + 60 * i, ping)
        losses = hostload.link_losses(self.path, 1545.0)
        self.assertAlmostEqual(losses["Own"], 0.2)
        self.assertEqual(losses["Rented"], 0.0)
        self.assertEqual(len(hostload.read_links(self.path)["Own"]), 6)
        self.assertEqual(hostload.link_losses(self.path, 3000.0), {}, "an old reading is no reading")


class RentedOffload(unittest.TestCase):
    """A worker with room sends a run to a rented Mac at most CLEAR_RATIO of its load per core, from RENTED_FLOOR
    per core (user, 2026-12-18), and never to the spare one; the daily, held and saver paths stay as they were."""

    def setUp(self):
        patcher = mock.patch.dict(hostload.MACS, {"Rented": {"name": "the rented Mac", "role": "worker", "rented": True}})
        patcher.start()
        self.addCleanup(patcher.stop)
        # As heavy's main fills it for a command on the rented Macs' lists (allow_rented).
        allowed = mock.patch.object(hostload, "ALLOWED", {"Rented", "Rented2"})
        allowed.start()
        self.addCleanup(allowed.stop)

    def test_a_worker_with_room_sends_to_a_clear_rented_mac(self):
        mine = mac(3.0, room=2)
        self.assertTrue(hostload.rented("Rented"))
        self.assertFalse(hostload.rented("Server"))
        self.assertEqual(hostload.choose_among(mine, {"Rented": mac(1.5, room=4)}), ("there", "Rented"))
        self.assertEqual(hostload.choose_among(mine, {"Rented": mac(1.6, room=4)}), ("here", None),
                         "over half this Mac's load")
        refused = hostload.refusals(mine, {"Rented": mac(1.6, room=4)}, "here", None)
        self.assertEqual(refused["Rented"], "not needed: this Mac has room for 2 more, and it is over 0.5 of this "
                                            "Mac's 3.0 per core")

    def test_only_from_the_floor(self):
        clear = {"Rented": mac(0.1, room=4)}
        self.assertEqual(hostload.choose_among(mac(0.8, room=2), clear), ("here", None), "under 1.0 per core")
        self.assertEqual(hostload.refusals(mac(0.8, room=2), clear, "here", None)["Rented"],
                         "not needed: this Mac has room for 2 more, under 1 per core")
        self.assertEqual(hostload.choose_among(mac(1.0, room=2), {"Rented": mac(0.5, room=4)}), ("there", "Rented"))

    def test_never_to_the_spare_mac(self):
        mine = mac(3.0, room=2)
        self.assertEqual(hostload.choose_among(mine, {"Server": mac(0.2, room=4)}), ("here", None))
        theirs = {"Server": mac(0.2, room=4, free_gb=60.0), "Rented": mac(1.0, room=4, free_gb=20.0)}
        self.assertEqual(hostload.choose_among(mine, theirs), ("there", "Rented"), "the rented Mac, not the emptier one")
        self.assertEqual(hostload.refusals(mine, theirs, "there", "Rented")["Server"],
                         "not needed: this Mac has room for 2 more")

    def test_never_to_one_that_cant_take_it(self):
        mine = mac(3.0, room=2)
        sick = {"stopping": {"disk": ["builds"]}, "stops": ["builds"], "failing": ["disk"]}
        for why, r in {"silent": None, "gated": mac(0.2, room=0, mem_gate="swap over 25% of RAM"),
                       "full": mac(0.2, room=0), "failing health": mac(0.2, room=4, health=sick),
                       "held": mac(0.2, room=4, held=[{"what": "x", "exclusive": True}]),
                       "in a saver mode": mac(0.2, room=4, saver="out"), "on battery": mac(0.2, room=4, on_battery=True),
                       }.items():
            self.assertEqual(hostload.choose_among(mine, {"Rented": r}), ("here", None), why)
        # A sender whose cores aren't saturated isn't overloaded at 9 per core; a rented Mac at 4.5 with its cores
        # saturated is, though it reads half the sender's load.
        self.assertEqual(hostload.choose_among(mac(9.0, room=2), {"Rented": mac(4.5, room=4, cpu_saturated=True)}),
                         ("here", None), "overloaded")
        self.assertEqual(hostload.choose_among(mac(9.0, room=2), {"Rented": mac(4.5, room=4)}), ("there", "Rented"))

    def test_never_to_one_off_its_allowlist(self):
        # A rented Mac takes only a command its patterns take (allow_rented, ALLOWED); off them, a worker with room
        # keeps the run, and a full one waits for a slot of its own.
        off = {"name": "a rented Mac", "role": "worker", "rented": True, "ssh": "off",
               "projects": {"fleet": ["scripts/mac\\.sh test(?!\\S)"]}}
        with mock.patch.dict(hostload.MACS, {"Off": off}):
            self.assertTrue(hostload.rented("Off"))
            self.assertFalse(hostload.takes_builds("Off"))
            self.assertEqual(hostload.choose_among(mac(3.0, room=2), {"Off": mac(0.2, room=4)}), ("here", None))
            self.assertEqual(hostload.choose_among(mac(3.0, room=0), {"Off": mac(0.2, room=4)}), ("here", None),
                             "a full worker queues here")
            self.assertEqual(hostload.refusals(mac(3.0, room=0), {"Off": mac(0.2, room=4)}, "here", None)["Off"],
                             "runs only the commands its hosts.json lists")
            hostload.allow_rented("fleet", ["xcodebuild", "-scheme", "Fleet"])
            self.assertNotIn("Off", hostload.ALLOWED)
            hostload.allow_rented("planner", ["scripts/mac.sh", "test"])
            self.assertNotIn("Off", hostload.ALLOWED)
            hostload.allow_rented("fleet", ["scripts/mac.sh", "test"])
            self.assertIn("Off", hostload.ALLOWED)
            self.assertTrue(hostload.takes_builds("Off"))
            self.assertEqual(hostload.choose_among(mac(3.0, room=2), {"Off": mac(0.2, room=4)}), ("there", "Off"))

    def test_an_off_list_run_on_the_rented_mac_itself_goes_elsewhere(self):
        # The lead's call 1: as from a held Mac, to the best Mac that fits, else busy; never here.
        mine = mac(0.2, room=4, off_list=True)
        theirs = {"Atlas": mac(2.0, room=1), "Server": mac(0.5, room=1)}
        self.assertEqual(hostload.choose_among(mine, theirs), ("there", "Atlas"))
        self.assertEqual(hostload.choose_among(mine, {"Atlas": mac(2.0, room=0)}), ("busy", None))
        self.assertEqual(hostload.choose_among(mac(0.2, room=4), {"Atlas": mac(2.0, room=0)}), ("here", None))
        refused = hostload.refusals(mine, {"Atlas": mac(2.0, room=1), "Server": mac(0.5, room=1)}, "there", "Atlas")
        self.assertFalse(refused["Server"].startswith("not needed"), refused)

    def test_a_forced_offload_takes_a_free_slot_before_a_low_load(self):
        # 2026-12-19: 71 of Atlas's 91 --there runs in two days went to the daily Mac, the lowest load but few slots,
        # and one waited 18 minutes there while VForge had three free.
        def target(**macs):
            snap = {"here": "Atlas", "other": "Laptop", "theirs": macs.get("Laptop"), "choice": "here",
                    "mine": mac(3.0, room=1), "macs": macs}
            found = hostload.forced_target(snap)
            self.assertEqual(found["theirs"], macs[found["other"]])
            return found["other"]
        daily = next(m for m in hostload.MACS if hostload.is_daily(m))
        self.assertEqual(daily, "Laptop")
        self.assertEqual(target(Laptop=mac(0.5, room=0), Server=mac(2.0, room=1)), "Server", "a free slot first")
        self.assertEqual(target(Laptop=mac(0.5, room=1), Server=mac(2.0, room=1)), "Server", "the daily Mac last")
        self.assertEqual(target(Laptop=mac(0.5, room=1), Server=mac(2.0, room=0)), "Laptop", "it has the only slot")
        self.assertEqual(target(Laptop=mac(0.5, room=0), Server=mac(2.0, room=0)), "Server", "wait at a worker")
        self.assertEqual(target(Laptop=mac(0.5, room=0), Server=None), "Laptop", "the only one that answered")
        self.assertEqual(target(Laptop=mac(0.5, room=0), Server=mac(2.0, room=1, free_gb=10.0),
                                Rented=mac(0.2, room=4, free_gb=60.0)), "Rented", "then by rank")
        # The land review: a Mac that can't start the run even once it has a slot is no place to wait.
        self.assertEqual(target(Laptop=mac(0.5, room=0), Server=mac(1.0, room=0, on_battery=True),
                                Rented=mac(3.0, room=0)), "Rented", "not on battery")

    def test_a_forced_offload_keeps_a_choice_already_made(self):
        for snap in ({"here": "Atlas", "other": "Server", "choice": "there", "mine": mac(5.0, room=0),
                      "macs": {"Server": mac(2.0, room=1), "Rented": mac(0.1, room=4)}},
                     {"here": "Atlas", "other": "Laptop", "choice": "busy", "mine": mac(5.0, room=0), "macs": {}},
                     {"here": "Atlas", "other": "Laptop", "choice": "busy", "mine": mac(5.0, room=0),
                      "macs": {"Server": None}}):
            self.assertEqual(hostload.forced_target(snap), snap)

    def test_other_mac_never_names_one_off_its_list(self):
        # The slice 3 deep review: --there sends to other_mac(), and Forge's first other Mac is the rented one.
        macs = {"A": {"role": "worker"}, "R": {"role": "worker", "rented": True}, "B": {"role": "worker"}}
        with mock.patch.dict(hostload.MACS, macs, clear=True):
            with mock.patch.object(hostload, "ALLOWED", set()):
                self.assertEqual(hostload.other_mac("A"), "B")
            with mock.patch.object(hostload, "ALLOWED", {"R"}):
                self.assertEqual(hostload.other_mac("A"), "R")

    def test_snapshot_marks_an_off_list_run_on_the_rented_mac(self):
        # A fresh copy of hostload: heavy's tests swap the shared module's snapshot for fakes.
        import importlib.util
        spec = importlib.util.spec_from_file_location("hostload_snapshot_test", hostload.__file__)
        h = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(h)
        h.MACS["Rented"] = {"name": "the rented Mac", "role": "worker", "rented": True}
        with mock.patch.object(h, "this_mac", return_value="Rented"), \
                mock.patch.object(h, "local_load", return_value=mac(0.2, room=4)), \
                mock.patch.object(h, "remote_load", return_value=None), \
                mock.patch.object(h, "ALLOWED", set()):
            snap = h.snapshot()
            self.assertTrue(snap["mine"].get("off_list"))
            self.assertEqual(snap["choice"], "busy")
        with mock.patch.object(h, "this_mac", return_value="Rented"), \
                mock.patch.object(h, "local_load", return_value=mac(0.2, room=4)), \
                mock.patch.object(h, "remote_load", return_value=None), \
                mock.patch.object(h, "ALLOWED", {"Rented"}):
            snap = h.snapshot()
            self.assertFalse(snap["mine"].get("off_list"))
            self.assertEqual(snap["choice"], "here")

    def test_a_signed_build_stays_off_a_rented_mac_that_cant_sign(self):
        with mock.patch.dict(hostload.MACS, {"Rented": dict(hostload.MACS["Rented"], signs=False)}), \
                mock.patch.dict(os.environ, {"HEAVY_SIGNS": "1"}):
            self.assertEqual(hostload.choose_among(mac(3.0, room=2), {"Rented": mac(0.2, room=4)}), ("here", None))

    def test_a_signed_build_never_falls_back_to_a_mac_that_cant_sign(self):
        # No Mac takes the build (the signing one didn't answer): the fallback still skips "signs": false.
        macs = {"Rented": dict(hostload.MACS["Rented"], signs=False, builds=False)}
        with mock.patch.dict(hostload.MACS, macs), mock.patch.dict(os.environ, {"HEAVY_SIGNS": "1"}):
            self.assertTrue(hostload.cant_sign("Rented"))
            self.assertNotEqual(hostload.other_mac(), "Rented")
        with mock.patch.dict(hostload.MACS, macs):
            self.assertFalse(hostload.cant_sign("Rented"))

    def test_refusals_name_the_load_cutoff(self):
        mine = mac(3.0, room=2)
        with mock.patch.dict(hostload.MACS, {"Rented2": {"name": "another rented Mac", "role": "worker", "rented": True}}):
            theirs = {"Rented": mac(1.0, room=1), "Rented2": mac(1.6, room=4, free_gb=60.0)}
            self.assertEqual(hostload.choose_among(mine, theirs), ("there", "Rented"))
            self.assertEqual(hostload.refusals(mine, theirs, "there", "Rented")["Rented2"],
                             "at 1.6 per core, over 0.5 of this Mac's 3.0")
        # The daily Mac sends a run by rank, whatever its own room: the rank explanation stays.
        theirs = {"Server": mac(0.2, room=1, free_gb=10.0), "Rented": mac(0.2, room=4, free_gb=40.0)}
        self.assertEqual(hostload.choose_among(mac(1.0, room=1), theirs, daily=True), ("there", "Rented"))
        self.assertEqual(hostload.refusals(mac(1.0, room=1), theirs, "there", "Rented", daily=True)["Server"],
                         "the rented Mac has more free memory")

    def test_daily_held_and_saver_choices_are_unchanged(self):
        theirs = {"Atlas": mac(2.0, room=1, free_gb=40.0), "Rented": mac(0.2, room=4, free_gb=20.0)}
        self.assertEqual(hostload.choose_among(mac(3.0, room=1), theirs, daily=True), ("there", "Atlas"),
                         "the daily Mac ranks by free memory, rented or not")
        self.assertEqual(hostload.choose_among(mac(3.0, room=1), {"Rented": mac(2.9, room=4)}, daily=True),
                         ("there", "Rented"), "and has no CLEAR_RATIO")
        held = mac(3.0, room=2, held=[{"what": "x", "exclusive": True}])
        self.assertEqual(hostload.choose_among(held, theirs), ("there", "Atlas"))
        self.assertEqual(hostload.choose_among(mac(3.0, room=2, saver="out"), theirs), ("there", "Atlas"))
        self.assertEqual(hostload.choose_among(mac(3.0, room=0), theirs), ("there", "Atlas"),
                         "a full worker picks by rank, as before")


class PowerTick(unittest.TestCase):
    """Round 2, findings 1 to 3: nice.py writes power.json every 15 s with the adapter's two-tick hysteresis;
    readers take it while under POWER_MAX_AGE old; thermal trusts macOS's current level."""

    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        self.path = os.path.join(self.dir.name, "power.json")
        self.t = 1000.0

    def tearDown(self):
        self.dir.cleanup()

    def tick(self, gap=15.0, **raw):
        self.t += gap
        r = dict({"thermal": "nominal", "on_battery": False, "adapter_deficit": 0.0}, **raw)
        return hostload.power_tick(r, self.path, self.t)

    def read(self, after=0.0):
        r = hostload.power_reading(self.path, self.t + after)
        return dict(r, thermal="nominal")

    def test_adapter_needs_two_ticks_on_and_off(self):
        self.assertFalse(self.tick(adapter_deficit=8.0)["adapter_busy"], "one spike")
        self.assertIsNone(hostload.power_busy(self.read()))
        self.tick(adapter_deficit=0.5)
        self.tick(adapter_deficit=8.0)
        self.assertTrue(self.tick(adapter_deficit=9.0)["adapter_busy"])
        self.assertEqual(hostload.power_busy(self.read()), "drawing 9 W more than its adapter gives")
        self.tick(adapter_deficit=0.5)
        self.assertEqual(hostload.power_busy(self.read()), "drawing more than its adapter gives", "one dip")
        self.tick(adapter_deficit=0.5)
        self.assertIsNone(hostload.power_busy(self.read()))

    def test_spare_battery_stops_at_30_and_comes_back_at_35(self):
        def spare(pct, on_battery=False):
            return self.tick(adapter_deficit=0.0, battery_pct=pct, on_battery=on_battery)["spare"]
        self.assertIs(spare(31), True)
        self.assertIs(spare(31, on_battery=True), False)
        self.assertIs(spare(31), True, "a short unplug isn't a stop")
        self.assertIs(spare(30), False)
        self.assertIs(spare(34), False, "it doesn't flip around 30")
        spare(33, on_battery=True)
        spare(None)
        self.t += 3600
        self.assertIs(spare(34), False, "nor after an unplug, an unread percent or an hour asleep")
        self.assertIs(spare(35), True)
        self.assertIs(spare(31), True)
        self.assertIs(spare(None), False)
        self.assertIs(spare(29, on_battery=True), False)
        self.assertIs(spare(31), False, "down to 30 on battery alone counts too")

    def test_a_daily_mac_spending_its_battery_keeps_its_own_builds_and_takes_no_others(self):
        mine = {"per_core": 1.8, "room": 1, "held": [], "adapter_busy": True, "adapter_deficit": 30.0, "thermal": "nominal"}
        free = {"per_core": 0.2, "room": 4, "held": []}
        with mock.patch.object(hostload, "takes_builds", return_value=True):
            def choose(**kw):
                return hostload.choose_among(dict(mine, **kw), {"Atlas": free}, daily=True)
            self.assertEqual(choose(), ("there", "Atlas"), "the usual routing")
            self.assertEqual(choose(burn=True), ("here", None))
            for full in ({"room": 0}, {"on_battery": True}, {"thermal": "serious"}, {"per_core": 60.0}, {"saver": "out"}):
                self.assertEqual(choose(burn=True, **full), ("there", "Atlas"), full)
            self.assertFalse(hostload.takes_now("Laptop", dict(free, burn=True)))
            self.assertFalse(hostload.worth_waiting("Laptop", dict(free, burn=True)))
            self.assertIn("only its own builds", hostload.refusal(free, dict(free, burn=True)))
        self.assertEqual((hostload.daily_under({}), hostload.daily_under({"burn": True})), (1.5, 2.5))

    def test_close_ticks_change_nothing_and_old_ones_start_over(self):
        self.tick(adapter_deficit=8.0)
        self.assertFalse(self.tick(gap=0.5, adapter_deficit=8.0)["adapter_busy"], "0.5 s later isn't a new tick")
        self.assertTrue(self.tick(gap=5, adapter_deficit=8.0)["adapter_busy"])
        self.assertFalse(self.tick(gap=hostload.POWER_MAX_AGE + 1, adapter_deficit=8.0)["adapter_busy"],
                         "after a long gap, one tick isn't enough")

    def test_thermal_counts_at_once(self):
        # Round 2, finding 2: no hysteresis, so samples far apart still flag a throttling Mac.
        self.assertEqual(hostload.power_busy({"thermal": "serious"}), "throttling (thermal state serious)")
        self.assertIsNone(hostload.power_busy({"thermal": "fair"}))

    def test_battery_counts_after_one_tick(self):
        self.tick(on_battery=True, adapter_deficit=None)
        self.assertEqual(hostload.power_busy(self.read()), "on battery")

    def test_stale_or_missing_file_reads_as_unread(self):
        self.tick(on_battery=True, adapter_deficit=None)
        self.assertTrue(self.read(after=hostload.POWER_MAX_AGE - 1)["on_battery"])
        r = self.read(after=hostload.POWER_MAX_AGE + 1)
        self.assertEqual((r["on_battery"], r["adapter_deficit"], r["adapter_busy"]), (None, None, None))
        self.assertIsNone(hostload.power_busy(r))
        os.remove(self.path)
        self.assertIsNone(hostload.power_busy(self.read()))
        with open(self.path, "w") as f:
            f.write("not json")
        self.assertIsNone(hostload.power_busy(self.read()))

    def test_unread_shortfall_turns_the_flag_off(self):
        self.tick(adapter_deficit=8.0)
        self.tick(adapter_deficit=8.0)
        self.assertFalse(self.tick(adapter_deficit=None)["adapter_busy"])

    def test_cpu_sample_leaves_power_alone(self):
        # Round 2, finding 3: power lives in its own file, so a CPU tick can't write back an old copy.
        self.tick(adapter_deficit=8.0)
        ticks = os.path.join(self.dir.name, "cpu-ticks.json")
        hostload.cpu_sample(0.01, ticks, ticks_now=lambda: [1, 1, 1, 1])
        with open(ticks) as f:
            self.assertNotIn("power", json.load(f))
        self.assertTrue(self.tick(adapter_deficit=8.0)["adapter_busy"])




class CollectPowerFacts(unittest.TestCase):
    """Fleet's reads take power.json while fresh and fall back to a live ioreg read when it is stale."""

    def test_fresh_file_skips_ioreg(self):
        with tempfile.TemporaryDirectory() as d:
            path = os.path.join(d, "power.json")
            hostload.power_tick(dict(collect.parse_smart_battery(SMART_BATT), thermal="nominal"), path, 1000.0)
            live = mock.Mock(side_effect=AssertionError("ioreg"))
            got = collect.power_facts(path, 1030.0, live)
            self.assertEqual((got["on_battery"], got["battery_pct"]), (True, 62))
            fallback = {"on_battery": False}
            self.assertIs(collect.power_facts(path, 1000.0 + collect.POWER_MAX_AGE + 1, lambda: fallback), fallback)
            self.assertIs(collect.power_facts(os.path.join(d, "none.json"), 1000.0, lambda: fallback), fallback)


class ThermalReads(unittest.TestCase):
    def check(self, mod):
        calls = []

        def register(name, token):
            calls.append(name)
            return 0

        def get_state(token, state):
            state._obj.value = 7  # a value this macOS doesn't define
            return 0
        with mock.patch.object(mod, "_thermal_token", None), \
                mock.patch.object(mod._libc, "notify_register_check", register), \
                mock.patch.object(mod._libc, "notify_get_state", get_state):
            self.assertIsNone(mod.thermal_state(), "finding 6: an unknown value reads as unread, not critical")
            mod.thermal_state()
            mod.thermal_state()
        self.assertEqual(len(calls), 1, "finding 5: one notify registration per process")

    def test_hostload(self):
        self.check(hostload)

    def test_collect(self):
        self.check(collect)

    def test_unknown_reads_fine(self):
        self.assertIsNone(hostload.power_busy({"thermal": None, "on_battery": False}))


class SharedConnection(unittest.TestCase):
    """A read that finds no shared connection opens one, and only a caller that can wait reads again (2026-12-17)."""
    OUT = "{ 1.0 2.0 3.0 }\n18\n"

    def setUp(self):
        self.dir = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, self.dir)
        self.up, self.opens, self.probes = False, 0, 0
        for target, name, value in ((hostload, "STATE", self.dir), (hostload, "CACHE", os.path.join(self.dir, "c")),
                                    (hostload, "CONNECT_WAIT", [0.0]), (hostload.subprocess, "run", self.run_ssh),
                                    (hostload, "connect", self.connect), (hostload.time, "sleep", self.sleep)):
            p = mock.patch.object(target, name, value)
            p.start()
            self.addCleanup(p.stop)
        p = mock.patch.dict(hostload.MACS, {"b": {"ssh": "b"}})
        p.start()
        self.addCleanup(p.stop)
        self.opens_after = 2

    def run_ssh(self, argv, **_):
        if "check" in argv:
            return mock.Mock(returncode=0 if self.up else 255)
        self.probes += 1
        if not self.up:
            raise subprocess.TimeoutExpired(argv, 3)
        return mock.Mock(returncode=0, stdout=self.OUT)

    def connect(self, mac):
        self.opens += 1

    def sleep(self, _):
        self.opens_after -= 1
        self.up = self.opens_after <= 0

    def test_a_hook_opens_a_connection_and_does_not_wait(self):
        self.assertIsNone(hostload.remote_load("b", use_cache=False))
        self.assertEqual((self.opens, self.probes, self.opens_after), (1, 1, 2))

    def test_heavy_waits_for_the_connection_and_reads_again(self):
        hostload.CONNECT_WAIT[0] = 5.0
        self.assertEqual(hostload.remote_load("b", use_cache=False)["cores"], 18)
        self.assertEqual((self.opens, self.probes), (1, 2))

    def test_a_mac_that_stayed_silent_gets_no_second_wait(self):
        hostload.CONNECT_WAIT[0], self.opens_after = 0.01, 10**9
        self.assertIsNone(hostload.remote_load("b", use_cache=False))
        self.assertTrue(os.path.exists(os.path.join(self.dir, "silent-b")))
        hostload.CONNECT_WAIT[0] = 60.0
        with mock.patch.object(hostload.time, "sleep", side_effect=AssertionError("waited again")):
            self.assertIsNone(hostload.remote_load("b", use_cache=False))

    def test_a_connection_that_closes_before_the_read_is_opened_again(self):
        hostload.CONNECT_WAIT[0] = 5.0
        checks = []

        def run_ssh(argv, **kw):
            if "check" in argv:
                checks.append(1)
                return mock.Mock(returncode=0 if len(checks) == 1 or self.up else 255)
            return self.run_ssh(argv, **kw)
        with mock.patch.object(hostload.subprocess, "run", run_ssh):
            self.assertEqual(hostload.remote_load("b", use_cache=False)["cores"], 18)
        self.assertEqual((self.opens, self.probes), (1, 2))

    def test_an_open_connection_is_left_alone(self):
        self.up = True
        self.assertEqual(hostload.remote_load("b", use_cache=False)["cores"], 18)
        self.assertEqual((self.opens, self.probes), (0, 1))


if __name__ == "__main__":
    unittest.main()


class SwapGrowth(unittest.TestCase):
    def test_growth_from_the_minute_log(self):
        import json as _json
        import tempfile as _tempfile
        now = time.time()
        with _tempfile.TemporaryDirectory() as d:
            path = os.path.join(d, time.strftime("%Y-%m-%d", time.localtime(now)) + ".jsonl")
            with open(path, "w") as f:
                f.write("partial line\n")
                for ago, gb in ((900, 2.0), (600, 3.0), (300, 4.0), (60, 5.0)):
                    f.write(_json.dumps({"ts": now - ago, "swap_gb": gb}) + "\n")
            g = collect.swap_growth(6 * GIB, now=now, folder=d)
            self.assertEqual((g["swap_5m"], g["swap_15m"]), (2 * GIB, 4 * GIB))
            self.assertEqual(collect.swap_growth(6 * GIB, now=now + 3600, folder=d), {"swap_5m": None, "swap_15m": None})

    def test_no_log(self):
        self.assertEqual(collect.swap_growth(GIB, folder="/nonexistent"), {"swap_5m": None, "swap_15m": None})


# The far Mac's side of a remote read: a script that sleeps far past any deadline with a child beside it, as a stuck
# collect.py does with macmon, and writes both pids where the test can see them.
SLOW = """import os, subprocess, sys, time
child = subprocess.Popen(["/bin/sleep", "60"])
with open(%r, "w") as f:
    f.write("%%d %%d" %% (os.getpid(), child.pid))
time.sleep(60)
"""


def alive(pid):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    return True


class RemoteDeadline(unittest.TestCase):
    """A remote read the caller gave up on stops on the far Mac too. Killing the local ssh, multiplexed or not,
    doesn't stop the command there: sshd signals nothing to a command without a pty, so it ran until it ended. On
    2026-12-15 about 760 Macs-item reads on the daily Mac, each up to ~35 minutes, used up its pipe memory."""

    def setUp(self):
        self.dir = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, self.dir, True)
        self.pids = os.path.join(self.dir, "pids")
        self.targets = []
        p = mock.patch.object(hostload, "CONNECT_WAIT", [0.0])  # heavy's main() in an earlier test leaves it at 12
        p.start()
        self.addCleanup(p.stop)

    def tearDown(self):
        for p in self.targets:
            try:
                os.killpg(p.pid, 9)
            except OSError:
                pass
            p.wait()
        try:
            with open(self.pids) as f:
                for pid in map(int, f.read().split()):
                    try:
                        os.kill(pid, 9)
                    except OSError:
                        pass
        except (OSError, ValueError):
            pass

    def sent(self, argv, alias):
        """The command the far Mac's shell runs: ssh joins the words after the alias with spaces."""
        return " ".join(argv[argv.index(alias) + 1:])

    def run_there(self, command, stdin=b"", home=None):
        """Runs command as sshd runs one without a pty: its own session, pipes for stdin, stdout and stderr. The
        caller has given up, so nothing reads the output."""
        env = dict(os.environ, HOME=home) if home else None
        p = subprocess.Popen(["/bin/zsh", "-fc", command], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                             stderr=subprocess.PIPE, start_new_session=True, env=env)
        self.targets.append(p)
        p.stdin.write(stdin)
        p.stdin.close()
        return p

    def started_pids(self, target):
        """The far side's pids once it wrote them, or [] when the watchdog stopped it first (on a loaded Mac
        python's start can take longer than the deadline): then nothing of it is left."""
        until = time.time() + 60
        while time.time() < until:
            try:
                with open(self.pids) as f:
                    pids = [int(x) for x in f.read().split()]
                if len(pids) == 2:
                    return pids
            except (OSError, ValueError):
                pass
            if target.poll() is not None:
                self.assertEqual(target.returncode, 124, "the far side ended before it started, not at its deadline")
                return []
            time.sleep(0.05)
        self.fail("the far side never started")

    def assert_stops_by(self, secs, target):
        pids = self.started_pids(target)
        until = time.time() + secs + 3
        while time.time() < until and any(map(alive, pids)):
            time.sleep(0.1)
        self.assertEqual([p for p in pids if alive(p)], [], "the read and its child outlived the caller")

    def test_a_macs_read_stops_at_its_deadline(self):
        with mock.patch.object(menu, "REMOTE_TIMEOUT", 2.0), mock.patch.object(menu.subprocess, "Popen") as popen:
            menu.remote_collect("b")
        target = self.run_there(self.sent(popen.call_args[0][0], "b"), (SLOW % self.pids).encode())
        self.assert_stops_by(hostload.remote_deadline(2.0), target)

    def test_a_worker_read_stops_at_its_deadline(self):
        with mock.patch.object(menu, "WORKER_TIMEOUT", 2.0), mock.patch.object(menu.subprocess, "Popen") as popen:
            menu.worker_collect()
        target = self.run_there(self.sent(popen.call_args[0][0], menu.WORKER), (SLOW % self.pids).encode())
        self.assert_stops_by(hostload.remote_deadline(2.0), target)

    def test_a_probe_stops_at_its_deadline(self):
        home = os.path.join(self.dir, "home")
        os.makedirs(os.path.join(home, hostload.MACLOAD_REL))
        with open(os.path.join(home, hostload.MACLOAD_REL, "hostload.py"), "w") as f:
            f.write(SLOW % self.pids)
        run = mock.Mock(return_value=mock.Mock(stdout="", returncode=0))
        with mock.patch.object(hostload, "SSH_TIMEOUT", 2.0), mock.patch.object(hostload.subprocess, "run", run), \
                mock.patch.dict(hostload.MACS, {"b": {"ssh": "b"}}):
            hostload.remote_load("b", use_cache=False)
        target = self.run_there(self.sent(run.call_args[0][0], "b"), home=home)
        self.assert_stops_by(hostload.remote_deadline(2.0), target)

    @mock.patch.object(hostload, "connect", mock.Mock())
    def test_a_probe_that_failed_is_no_reading(self):
        out = "{ 1.0 2.0 3.0 }\n18\n"
        with mock.patch.object(hostload.subprocess, "run", return_value=mock.Mock(stdout=out, returncode=124)), \
                mock.patch.dict(hostload.MACS, {"b": {"ssh": "b"}}):
            self.assertIsNone(hostload.remote_load("b", use_cache=False))
        with mock.patch.object(hostload.subprocess, "run", return_value=mock.Mock(stdout=out, returncode=0)), \
                mock.patch.dict(hostload.MACS, {"b": {"ssh": "b"}}), mock.patch.object(hostload, "CACHE", self.pids):
            self.assertEqual(hostload.remote_load("b", use_cache=False)["cores"], 18)

    def test_every_macs_read_stops_at_its_own_wait(self):
        with mock.patch.object(menu, "remote_collect", return_value=mock.Mock()) as start, \
                mock.patch.object(menu, "worker_result", return_value=({}, None)):
            menu.read_macs([dict(MAC, key="B", ssh="b", here=False)], timeout=20)
        self.assertEqual(start.call_args, mock.call("b", wait=20))

    def test_a_read_in_time_passes_through(self):
        p = self.run_there(hostload.bounded(30, "/usr/bin/python3 - a 'b c'"),
                           b"import sys; print(sys.argv[1:]); sys.exit(3)\n")
        out = p.stdout.read()
        self.assertEqual((out.decode().strip(), p.wait(timeout=30)), ("['a', 'b c']", 3))

    def test_a_helper_left_behind_stops_with_its_read(self):
        script = (SLOW % self.pids).replace("time.sleep(60)", "os._exit(0)")
        p = self.run_there(hostload.bounded(30, "/usr/bin/python3 -"), script.encode())
        self.assertEqual(p.wait(timeout=30), 0)
        self.assert_stops_by(0, p)

    def test_the_deadline_outlasts_the_callers_wait(self):
        self.assertGreater(hostload.remote_deadline(menu.REMOTE_TIMEOUT), menu.REMOTE_TIMEOUT)
        self.assertGreater(hostload.remote_deadline(4.5), 4.5)
