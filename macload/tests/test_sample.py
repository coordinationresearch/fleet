"""Tests for sample.py, the per-minute load record. Run: /usr/bin/python3 -m unittest discover -s ~/.local/share/fleet/mac-load/tests -p 'test_sample*.py'"""
import base64
import datetime
import json
import os
import socket
import struct
import sys
import tempfile
import threading
import time
import unittest
from unittest import mock

ROOT = os.path.dirname(os.path.dirname(os.path.realpath(__file__)))
sys.path.insert(0, ROOT)
import sample  # noqa: E402
# The shared process table and saver read go to scratch files, here and in every script these tests start, never
# ~/.local/state/mac-load.
os.environ["MAC_LOAD_PROCS"] = os.path.join(tempfile.mkdtemp(), "process-table.json")
os.environ["MAC_LOAD_SAVER_NOW"] = os.path.join(tempfile.mkdtemp(), "saver-now.json")
sample.hostload.PROCS, sample.hostload.SAVER_NOW = os.environ["MAC_LOAD_PROCS"], os.environ["MAC_LOAD_SAVER_NOW"]


def ts(day, hour, minute=0):
    return datetime.datetime(2026, 11, day, hour, minute).timestamp()


def rec(t, per_core=1.0, busy=0.5, nice=0.1, swap=0.0, used=0, untracked=0):
    return {"ts": t, "per_core": per_core, "busy": busy, "nice": nice, "swap_gb": swap, "slots_used": used,
            "slots_untracked": untracked}


class BusyShare(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        self.path = os.path.join(self.dir.name, "ticks.json")

    def tearDown(self):
        self.dir.cleanup()

    def test_first_reading_has_no_share_but_saves_ticks(self):
        self.assertEqual(sample.busy_share([10, 10, 80, 0], path=self.path, now=1000), (None, None))
        with open(self.path) as f:
            self.assertEqual(json.load(f)["ticks"], [10, 10, 80, 0])

    def test_share_since_the_last_reading(self):
        sample.busy_share([0, 0, 0, 0], path=self.path, now=1000)
        busy, nice = sample.busy_share([30, 20, 40, 10], path=self.path, now=1060)
        self.assertEqual((busy, nice), (0.5, 0.1))

    def test_stale_or_too_recent_reading_gives_none(self):
        sample.busy_share([0, 0, 0, 0], path=self.path, now=1000)
        self.assertEqual(sample.busy_share([1, 1, 1, 1], path=self.path, now=1005), (None, None))
        self.assertEqual(sample.busy_share([2, 2, 2, 2], path=self.path, now=2000), (None, None))

    def test_counters_going_backwards_gives_none(self):
        # After a reboot the kernel's counters restart from zero.
        sample.busy_share([100, 100, 100, 100], path=self.path, now=1000)
        self.assertEqual(sample.busy_share([1, 1, 1, 1], path=self.path, now=1060), (None, None))


class Files(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()

    def tearDown(self):
        self.dir.cleanup()

    def test_records_cross_midnight_and_skip_older(self):
        for t in (ts(19, 21), ts(19, 23, 30), ts(20, 0, 30), ts(20, 1)):
            sample.record({"ts": t, "per_core": 1}, folder=self.dir.name)
        self.assertEqual(sorted(os.listdir(self.dir.name)), ["2026-11-19.jsonl", "2026-11-20.jsonl"])
        got = sample.records(2, folder=self.dir.name, now=ts(20, 1, 15))
        self.assertEqual([r["ts"] for r in got], [ts(19, 23, 30), ts(20, 0, 30), ts(20, 1)])

    def test_bad_lines_are_skipped(self):
        path = os.path.join(self.dir.name, "2026-11-20.jsonl")
        with open(path, "w") as f:
            f.write('{"ts": %f}\nnot json\n' % ts(20, 1))
        self.assertEqual(len(sample.records(1, folder=self.dir.name, now=ts(20, 1, 30))), 1)


class Table(unittest.TestCase):
    def test_hourly_summary(self):
        rs = [rec(ts(20, 2, 0), per_core=1.0, busy=0.4, nice=0.2, swap=1.0, used=1),
              rec(ts(20, 2, 30), per_core=3.0, busy=0.6, nice=0.0, swap=2.5, used=1, untracked=2),
              rec(ts(20, 2, 59), per_core=2.0, busy=0.5, nice=0.1),
              rec(ts(20, 3, 0), per_core=9.0)]
        h = sample.hourly(rs)
        two = h["2026-11-20 02"]
        self.assertEqual((two["n"], two["pc_med"], two["pc_max"], two["swap"], two["heavy"]), (3, 2.0, 3.0, 2.5, 3))
        self.assertAlmostEqual(two["busy"], 0.6)
        self.assertEqual(h["2026-11-20 03"]["pc_max"], 9.0)

    def test_history_names_each_mac_and_a_missing_one(self):
        with mock.patch.object(sample.hostload, "this_mac", return_value="Laptop"):
            text = sample.history(2, [rec(ts(20, 2))], [("the worker", None)])
        self.assertIn("Laptop", text)
        self.assertIn("The worker", text)
        self.assertIn("2026-11-20 02", text)
        self.assertIn("couldn't read its records", text)

    def test_history_with_both_macs(self):
        with mock.patch.object(sample.hostload, "this_mac", return_value="Laptop"):
            text = sample.history(2, [rec(ts(20, 2), per_core=1.5)], [("the worker", [rec(ts(20, 2), per_core=7.3)])])
        row = [line for line in text.splitlines() if line.startswith("2026-11-20 02")][0]
        self.assertIn("1.5", row)
        self.assertIn("7.3", row)


class Rates(unittest.TestCase):
    def test_rates_since_the_last_reading(self):
        with tempfile.TemporaryDirectory() as d:
            path = os.path.join(d, "r.json")
            self.assertEqual(sample.rates({"net_rx": 1000, "disk_w": 50}, path=path, now=100), {})
            self.assertEqual(sample.rates({"net_rx": 7000, "disk_w": 20, "net_tx": 5}, path=path, now=160),
                             {"net_rx": 100})

    def test_stale_reading_gives_nothing(self):
        with tempfile.TemporaryDirectory() as d:
            path = os.path.join(d, "r.json")
            sample.rates({"net_rx": 1000}, path=path, now=100)
            self.assertEqual(sample.rates({"net_rx": 9000}, path=path, now=1000), {})


class Macmon(unittest.TestCase):
    def test_fields_from_a_pipe_line(self):
        line = json.dumps({"cpu_power": 87.43, "gpu_power": 2.71, "ane_power": 0.0, "sys_power": 120.04,
                           "temp": {"cpu_temp_avg": 80.12, "gpu_temp_avg": 71.9},
                           "fans": [{"rpm": 5361.4}, {"rpm": 5771.0}]})
        self.assertEqual(sample.macmon_fields("noise\n" + line + "\n"),
                         {"cpu_w": 87.4, "gpu_w": 2.7, "ane_w": 0.0, "sys_w": 120.0, "cpu_temp": 80.1,
                          "gpu_temp": 71.9, "fan_rpm": 5771})


class Lid(unittest.TestCase):
    BATT = {"ExternalConnected": False, "CurrentCapacity": 71, "PowerTelemetryData": {"SystemLoad": 9400}}

    def test_fields_on_battery_with_adrafinil(self):
        self.assertEqual(sample.lid_fields(self.BATT, True, {"held": 3, "awake_helper": True}),
                         {"on_battery": True, "batt_pct": 71, "load_w": 9.4, "lid_closed": True, "held": 3,
                          "awake_helper": True})

    def test_a_mac_studio_keeps_its_watts_and_no_battery_facts(self):
        studio = {"BatteryInstalled": False, "ExternalConnected": True, "CurrentCapacity": 0,
                  "PowerTelemetryData": {"SystemLoad": 12814}}
        self.assertEqual(sample.lid_fields(studio, None, None), {"load_w": 12.8})

    def test_unread_lid_and_no_adrafinil_are_left_out(self):
        self.assertEqual(sample.lid_fields({"ExternalConnected": True}, None, None), {"on_battery": False})

    def test_holds_from_adrafinils_socket_and_none_without_it(self):
        with tempfile.TemporaryDirectory() as d:
            sock = os.path.join(d, "s")
            self.assertIsNone(sample.adrafinil_holds(sys.executable, sock), "no socket")
            status = base64.b64encode(b'{"assertions":[{},{}],"helperConnected":true}').decode()
            body = json.dumps({"ok": True, "statusJSON": status}).encode()
            asked = []
            with socket.socket(socket.AF_UNIX) as s:
                s.bind(sock)
                s.listen(1)

                def answer():
                    c, _ = s.accept()
                    with c:
                        asked.append(c.recv(100))
                        c.sendall(struct.pack(">I", len(body)) + body[:20])
                        time.sleep(0.1)
                        c.sendall(body[20:])
                t = threading.Thread(target=answer, daemon=True)
                t.start()
                self.assertEqual(sample.adrafinil_holds(sys.executable, sock), {"held": 2, "awake_helper": True})
                t.join(5)
            self.assertEqual(asked, [b'\x00\x00\x00\x0f{"op":"status"}'])
            self.assertIsNone(sample.adrafinil_holds(os.path.join(d, "missing"), sock))
        with mock.patch.object(sample.socket, "socket") as made, mock.patch.object(sample, "ADRAFINIL_WAIT", 0.12), \
                mock.patch.object(sample, "adrafinil_linger") as linger:
            recv = made.return_value.__enter__.return_value.recv
            recv.side_effect = lambda n: time.sleep(0.05) or b"\x00"
            sent = time.monotonic()
            self.assertIsNone(sample.adrafinil_holds(sys.executable, "/x"))
            self.assertLess(time.monotonic() - sent, 5, "an answer that trickles in ends too")
            recv.side_effect = [struct.pack(">I", 1 << 21) + body]
            self.assertIsNone(sample.adrafinil_holds(sys.executable, "/x"), "a frame too big to be a status")
            self.assertEqual(linger.call_count, 2)

    def test_a_read_that_gives_up_leaves_a_reader_on_the_connection(self):
        with tempfile.TemporaryDirectory() as d, socket.socket(socket.AF_UNIX) as s:
            s.bind(os.path.join(d, "s"))
            s.listen(1)
            with mock.patch.object(sample, "ADRAFINIL_WAIT", 0.2):
                self.assertIsNone(sample.adrafinil_holds(sys.executable, os.path.join(d, "s")))
            c, _ = s.accept()
            with c:
                c.recv(100)
                time.sleep(0.3)
                c.sendall(b"late" * 1000)  # raises BrokenPipeError where the reader hung up

    def test_closed_stretches_split_on_a_sleep_and_skip_open_minutes(self):
        t = 1_800_000_000
        row = lambda i, **kw: dict({"ts": t + 60 * i, "lid_closed": True, "on_battery": True, "load_w": 8.0 + i,
                                    "cpu_temp": 60 + i, "batt_pct": 80 - i, "held": 2}, **kw)
        recs = [row(0, lid_closed=False), row(1), row(2), row(3, held=0),
                row(20), row(21, on_battery=False)]  # asleep from minute 3 to 20
        got = sample.closed_stretches(recs)
        self.assertEqual([(g["minutes"], g["battery_min"], g["held_min"], g["median_w"], g["max_temp"], g["pct"])
                          for g in got], [(3, 3, 2, 10.0, 63, (79, 77)), (2, 1, 2, 28.5, 81, (60, 59))])
        text = sample.closed_summary(got)
        self.assertIn("for 3 min: 3 on battery, 2 held by Adrafinil, median 10.0 W, CPU up to 63 C, battery 79% to 77% (40%/h)",
                      text)
        self.assertEqual(sample.closed_summary([]), "No minute with the lid closed and the Mac awake.")


class ReadyThreads(unittest.TestCase):
    ROWS = """USER               PID   TT   %CPU STAT PRI     STIME     UTIME COMMAND
root                 1   ??    0.0 S    31T   0:00.45   0:00.00 /sbin/launchd
                     1         7.8 R    37T   0:00.86   0:00.95 
                   110         0.7 R     4T   0:00.03   0:00.02 
_windowserver      168   ??   39.6 Rs   79R 507:33.51 1207:31.97 /System/WindowServer -daemon
someone           3279   ??    0.0 RN    0T   0:00.02   0:00.03 /iOS.simruntime/SetStoreUpdateService
someone           3301   ??    0.0 S     4T   0:00.02   0:00.03 /bin/echo R 31T done
"""

    def test_ordinary_and_background_threads_are_counted_apart(self):
        self.assertEqual((2, 2), sample.ready_threads(self.ROWS))

    def test_no_threads_read_is_unknown_and_not_zero(self):
        self.assertEqual((None, None), sample.ready_threads("USER PID\n"))
        with mock.patch.object(sample.subprocess, "run", side_effect=OSError):
            self.assertEqual((None, None), sample.ready_threads())

    def test_a_failed_ps_is_unknown_whatever_it_printed(self):
        failed = sample.subprocess.CalledProcessError(1, "ps", output=self.ROWS)
        with mock.patch.object(sample.subprocess, "run", side_effect=failed) as run:
            self.assertEqual((None, None), sample.ready_threads())
        self.assertTrue(run.call_args.kwargs["check"])

    def test_a_command_s_words_are_no_thread(self):
        row = "someone           3301   ??    0.0 -     -    0:00.02   0:00.03 /bin/echo R 31T done\n"
        self.assertEqual((2, 2), sample.ready_threads(self.ROWS + row))

    def test_this_mac_reads(self):
        ordinary, background = sample.ready_threads()
        self.assertGreater(ordinary, 0)
        self.assertGreaterEqual(background, 0)


class Reading(unittest.TestCase):
    def test_reading_has_every_field_and_is_quick(self):
        with tempfile.TemporaryDirectory() as d, mock.patch.object(sample, "TICKS", os.path.join(d, "t.json")), \
                mock.patch.object(sample, "RATES", os.path.join(d, "r.json")):
            t0, cpu0 = time.time(), sum(os.times()[:4])
            r = sample.reading()
            # Quick by the processor time it and its commands take: on a full Mac the same reading waited 7.9 s for its
            # turn (ForgeB, 2026-12-24). The wall limit is only for a reading that hangs.
            self.assertLess(sum(os.times()[:4]) - cpu0, 3.0)
            self.assertLess(time.time() - t0, 60.0)
        for key in ("time", "ts", "host", "load", "cores", "per_core", "busy", "nice", "mem_used", "swap_gb",
                    "disk_free_gb", "gpu", "slots", "slots_used", "slots_untracked"):
            self.assertIn(key, r)
        self.assertEqual(len(r["load"]), 3)
        self.assertGreater(r["wired_gb"], 0)
        json.dumps(r)

    def test_wired_memory_is_the_wired_pages_and_none_when_unread(self):
        hostload = sample.hostload
        with mock.patch.object(hostload, "vm_used", return_value=(60 * hostload.GB, 37 * hostload.GB)):
            self.assertEqual(hostload.memory()["wired_gb"], 37.0)
        with mock.patch.object(hostload, "vm_used", return_value=None):
            m = hostload.memory()
            self.assertEqual((m["wired_gb"], m["used_pct"]), (None, None))





if __name__ == "__main__":
    unittest.main()


class Hourly(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        self.logs = os.path.join(self.dir.name, "load")
        self.cache = os.path.join(self.dir.name, "load-hourly")
        os.makedirs(self.logs)

    def tearDown(self):
        self.dir.cleanup()

    def write(self, rows):
        for r in rows:
            sample.record(r, folder=self.logs)

    def test_averages_each_field_by_hour_and_counts_records(self):
        rows = sample.hourly_rows([rec(ts(20, 9, 0), busy=0.2), rec(ts(20, 9, 30), busy=0.4),
                                   dict(rec(ts(20, 10, 5), busy=0.6), lid_closed=True, host="x")])
        self.assertEqual([r["ts"] for r in rows], [ts(20, 9), ts(20, 10)])
        self.assertAlmostEqual(rows[0]["busy"], 0.3)
        self.assertEqual(rows[0]["n"], 2)
        self.assertNotIn("lid_closed", rows[1])
        self.assertNotIn("host", rows[1])

    def test_keeps_a_finished_day_and_reads_it_back(self):
        self.write([rec(ts(20, 9, 0), busy=0.2), rec(ts(21, 9, 0), busy=0.8)])
        now = ts(21, 12)
        got = sample.hourly_kept(48, folder=self.logs, cache=self.cache, now=now)
        self.assertEqual([r["busy"] for r in got], [0.2, 0.8])
        # The 20th is kept, today isn't.
        self.assertEqual(os.listdir(self.cache), ["2026-11-20.jsonl"])
        with open(os.path.join(self.cache, "2026-11-20.jsonl"), "w") as f:
            f.write(json.dumps({"ts": ts(20, 9), "n": 1, "busy": 0.5}) + "\n")
        later = time.time() + 10
        os.utime(os.path.join(self.cache, "2026-11-20.jsonl"), (later, later))
        self.assertEqual([r["busy"] for r in sample.hourly_kept(48, folder=self.logs, cache=self.cache, now=now)], [0.5, 0.8])


class WifiFields(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        self.path = os.path.join(self.dir.name, "seen.json")

    def tearDown(self):
        self.dir.cleanup()

    def test_signal_while_joined(self):
        f = sample.wifi_fields(self.path, link={"joined": True, "rssi": -71, "tx_mbps": 576}, result={})
        self.assertEqual(f, {"wifi_rssi": -71, "wifi_tx": 576})
        self.assertEqual(sample.wifi_fields(self.path, link={"on": False}, result={}), {})

    def test_a_speed_test_lands_in_one_record(self):
        t = {"t": 500.0, "down_bps": 300e6, "up_bps": 100e6}
        first = sample.wifi_fields(self.path, link={}, result=t)
        self.assertEqual((first["speed_down"], first["speed_up"]), (300e6, 100e6))
        self.assertEqual(sample.wifi_fields(self.path, link={}, result=t), {}, "the same test isn't counted twice")
        self.assertIn("speed_down", sample.wifi_fields(self.path, link={}, result=dict(t, t=600.0)))

    def test_a_failed_test_records_nothing(self):
        self.assertEqual(sample.wifi_fields(self.path, link={}, result={"t": 500.0, "error": "timed out"}), {})

    def test_hourly_rows_average_the_signal(self):
        rows = sample.hourly_rows([{"ts": ts(3, 10, 1), "wifi_rssi": -70}, {"ts": ts(3, 10, 2), "wifi_rssi": -60}])
        self.assertEqual(rows[0]["wifi_rssi"], -65)
