"""Tests for heavy. Run: /usr/bin/python3 -m unittest discover -s ~/.local/share/fleet/mac-load/tests -p 'test_heavy*.py'"""
import gzip
import importlib.machinery
import importlib.util
import json
import os
import shlex
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest import mock

ROOT = os.path.dirname(os.path.dirname(os.path.realpath(__file__)))
# A run through heavy on another Mac sets MAC_LOAD_OFFLOADED for the whole suite, which turns off the cloud lane and
# every move in main(); the tests that want it set it themselves. Since 2026-12-08 Laptop sends this suite to Atlas.
os.environ.pop("MAC_LOAD_OFFLOADED", None)
# heavy's UI route log goes to a scratch file, here and in every heavy these tests start, never the live
# ~/.local/state/mac-load/ui-route.jsonl.
os.environ["MAC_LOAD_UI_LOG"] = os.path.join(tempfile.mkdtemp(), "ui-route.jsonl")
os.environ["MAC_LOAD_UI_KILL"] = os.path.join(tempfile.mkdtemp(), "ui-kill.json")  # never this Mac's own switch
loader = importlib.machinery.SourceFileLoader("heavy", os.path.join(ROOT, "heavy"))
spec = importlib.util.spec_from_loader("heavy", loader)
heavy = importlib.util.module_from_spec(spec)
loader.exec_module(heavy)
sys.path.insert(0, ROOT)
import projects  # noqa: E402

# The live battery saver mode never reaches these tests, so they pass on the daily Mac in Out or Check-in mode too.
# The Saver tests below fake a mode, and HostloadSaver calls the real reader through REAL_SAVER_STATE.
REAL_SAVER_STATE = heavy.hostload.saver_state
REAL_SNAPSHOT = heavy.hostload.snapshot
REAL_LOCAL_SNAPSHOT = heavy.local_snapshot
heavy.hostload.saver_state = lambda mac=None, **_kw: None
# The reader's memory of the last clean mode goes to a scratch file, never ~/.local/state/mac-load.
heavy.hostload.SAVER_LAST = os.path.join(tempfile.mkdtemp(), "saver-last.json")
# The shared process table and saver read go to scratch files too, and so do those of every heavy these tests start.
heavy.hostload.PROCS = os.environ["MAC_LOAD_PROCS"] = os.path.join(tempfile.mkdtemp(), "process-table.json")
heavy.hostload.SAVER_NOW = os.environ["MAC_LOAD_SAVER_NOW"] = os.path.join(tempfile.mkdtemp(), "saver-now.json")
# This Mac's battery and the presence file too: the suite passes on the daily Mac on battery at night.
heavy.hostload.POWER = os.environ["MAC_LOAD_POWER"] = os.path.join(tempfile.mkdtemp(), "power.json")
heavy.hostload.PRESENCE = os.environ["MAC_LOAD_PRESENCE"] = os.path.join(tempfile.mkdtemp(), "presence.json")
heavy.EXPRESS_DIR = tempfile.mkdtemp()  # the express slot's history: a scratch folder, never ~/.local/state/mac-load
# A test that calls main() arms the wait marker: its files go to a scratch folder, never this Mac's heavy-slots.
heavy.WAIT.folder = tempfile.mkdtemp()


def snap(choice, mine=5.2, theirs=0.4, here="Server"):
    other = {"Server": "Laptop", "Laptop": "Server"}[here]
    return {"here": here, "other": other, "choice": choice,
            "mine": {"per_core": mine}, "theirs": None if theirs is None else {"per_core": theirs}}


class Alone(unittest.TestCase):
    """A test that takes a slot or calls main(), with its own wait marker and express history. Tests share a process, so one
    that left the marker live gave the next one's runs its arrival and signal handler, and enough quick runs of a command
    sent the next one's to the express slot, which ran it for real (2026-12-29)."""

    def run(self, result=None):
        own = tempfile.mkdtemp()
        wait = heavy.WaitMarker(own)
        with mock.patch.object(heavy, "WAIT", wait), mock.patch.object(heavy, "EXPRESS_DIR", os.path.join(own, "express")):
            try:
                return super().run(result)
            finally:
                wait.end()
                shutil.rmtree(own, ignore_errors=True)


class DiskShort(unittest.TestCase):
    """A Mac under 30 GB of free disk sends its builds away and takes none (2026-12-27, Atlas at 1 GiB)."""

    def mac(self, free, per_core=1.0, room=2):
        return {"per_core": per_core, "room": room, "held": [], "cores": 14, "free_gb": 40.0, "disk_free_gib": free}

    def test_a_short_mac_sends_its_build_to_one_with_disk(self):
        hl = heavy.hostload
        self.assertEqual(hl.choose_among(self.mac(12.0), {"Ember": self.mac(49.0, 2.0)}), ("there", "Ember"))
        self.assertEqual(hl.choose_among(self.mac(31.0), {"Ember": self.mac(49.0, 2.0)}), ("here", None))

    def test_no_mac_sends_a_build_to_a_short_one(self):
        hl = heavy.hostload
        theirs = {"Forge": self.mac(14.0, 0.5), "Ember": self.mac(49.0, 2.0)}
        self.assertEqual(hl.choose_among(self.mac(12.0), theirs), ("there", "Ember"))
        self.assertIn("14 GB of free disk", hl.refusal(self.mac(12.0), theirs["Forge"]))

    def test_with_every_mac_short_the_build_still_runs(self):
        self.assertEqual(heavy.hostload.choose_among(self.mac(12.0), {"Ember": self.mac(9.0)}), ("here", None))

    def test_the_daily_mac_in_out_mode_sends_it_away_too(self):
        hl, there = heavy.hostload, {"Ember": self.mac(49.0, 2.0)}
        for free, want in ((12.0, ("there", "Ember")), (200.0, ("here", None))):
            self.assertEqual(hl.choose_among(dict(self.mac(free), burn=True), there, daily=True), want)
        # Over its adapter with every worker full, it builds here as it does with disk to spare, and never waits for one.
        full = {"Ember": self.mac(49.0, 2.0, room=0)}
        for free in (12.0, 200.0):
            mine = dict(self.mac(free), burn=True, adapter_busy=True)
            self.assertEqual(hl.choose_among(mine, full, daily=True), ("here", None))

    def test_just_under_the_floor_never_rounds_up_to_it(self):
        usage = mock.Mock(free=int(29.96 * (1 << 30)))
        with mock.patch.object(heavy.hostload.shutil, "disk_usage", return_value=usage):
            free = heavy.hostload.disk_free_gib()
        self.assertEqual(free, 29.9)
        self.assertIn("29 GB", heavy.hostload.disk_short({"disk_free_gib": free}))

    def test_a_reading_without_the_field_is_fine(self):
        old = self.mac(1.0)
        del old["disk_free_gib"]
        self.assertIsNone(heavy.hostload.disk_short(old))
        self.assertTrue(heavy.hostload.takes_now("Ember", old))

    def test_the_floor_is_the_one_a_receiving_mac_checks(self):
        self.assertEqual(heavy.hostload.DISK_MIN_GIB << 30, heavy.MIN_FREE)


class Arguments(unittest.TestCase):
    def test_modes_and_command(self):
        self.assertEqual(heavy.parse_args(["npm", "run", "x"]), ("auto", None, ["npm", "run", "x"]))
        self.assertEqual(heavy.parse_args(["--there", "--", "ls", "-la"]), ("there", None, ["ls", "-la"]))
        self.assertEqual(heavy.parse_args(["--here", "make", "-j4"]), ("here", None, ["make", "-j4"]))
        self.assertEqual(heavy.parse_args(["--", "--weird"]), ("auto", None, ["--weird"]))
        with self.assertRaises(ValueError):
            heavy.parse_args(["--nope", "ls"])

    def test_serve_payload(self):
        mode, serve, command = heavy.parse_args(["--here", "--serve", '{"proto": 1}', "--", "true"])
        self.assertEqual((mode, serve, command), ("here", {"proto": 1}, ["true"]))




class HealthRefusal(unittest.TestCase):
    def test_a_mac_with_nobody_logged_in_to_its_screen_takes_no_builds(self):
        h = heavy.hostload.with_screen(None, console_uid=0)
        self.assertEqual(heavy.hostload.health_stops({"health": h}, "builds"), ["screen"])
        kept = heavy.hostload.with_screen({"stops": ["ui"], "failing": ["disk (5 GB)"], "stopping": {"disk": ["ui"]}},
                                          console_uid=0)
        self.assertEqual((kept["failing"], kept["stops"]), (["disk (5 GB)", "screen (nobody is logged in)"],
                                                            ["builds", "ui"]))
        self.assertIsNone(heavy.hostload.with_screen(None, console_uid=501))

    def test_a_mac_whose_health_stops_builds_is_refused(self):
        sick = {"per_core": 0.2, "held": [], "room": 4,
                "health": {"stops": ["builds"], "stopping": {"Disk": ["builds"]}}}
        self.assertEqual(heavy.hostload.refusal({"per_core": 5.0}, sick), "failing its health check: Disk")
        self.assertIsNone(heavy.hostload.choose_among({"per_core": 0.1, "room": 0, "held": []}, {"Atlas": sick})[1])

    def test_a_failure_that_stops_only_sessions_still_takes_builds(self):
        r = {"per_core": 0.2, "held": [], "room": 4, "health": {"stops": ["sessions"], "stopping": {"Claude login": ["sessions"]}}}
        self.assertIsNone(heavy.hostload.refusal({"per_core": 5.0}, r))


class FakeSlots:
    def __init__(self, free_after=0, count=2):
        self.tries, self.free_after, self.count = 0, free_after, count

    def take(self):
        self.tries += 1
        return 1 if self.tries > self.free_after else None


class Clock:
    def __init__(self):
        self.now = 0.0
        self.sleeps = []

    def sleep(self, seconds):
        self.sleeps.append(seconds)
        self.now += seconds

    def __call__(self):
        return self.now


def run_place(mode, snaps, slots):
    clock, said = Clock(), []
    queue = list(snaps)
    calls = []

    def snapshot(use_cache):
        calls.append(use_cache)
        return queue.pop(0) if len(queue) > 1 else queue[0]

    where, found = heavy.place(mode, snapshot, slots, sleep=clock.sleep, clock=clock, jitter=lambda: 2.0,
                               out=said.append)
    return where, found, said, clock, calls


class Placing(Alone):
    def setUp(self):
        heavy.PLACED.clear()

    def tearDown(self):
        heavy.PLACED.clear()

    def test_here_takes_a_slot_without_waiting(self):
        where, found, said, clock, _ = run_place("auto", [snap("here", mine=0.5, theirs=9.0)], FakeSlots())
        self.assertEqual((where, found), ("here", 1))
        self.assertEqual(clock.sleeps, [])
        self.assertIn("running here on the worker (0.5 per core; Laptop is at 9.0)", said[0])

    def test_there_moves_at_once(self):
        where, found, said, _, _ = run_place("auto", [snap("there", mine=15.0, theirs=0.4)], FakeSlots())
        self.assertEqual(where, "there")
        self.assertEqual(found["other"], "Laptop")
        self.assertIn("so this worktree runs on Laptop", said[0])

    def test_there_for_power_says_why(self):
        # Round 2, finding 5: a move at a low load names the power reason, so it doesn't read as a misroute.
        s = snap("there", mine=1.2, theirs=2.0, here="Laptop")
        s["mine"]["on_battery"] = True
        _, _, said, _, _ = run_place("auto", [s], FakeSlots())
        self.assertIn("Laptop is at 1.2 per core and the worker is at 2.0, and Laptop is on battery, "
                      "so this worktree runs on the worker.", said[0])
        _, _, said, _, _ = run_place("auto", [snap("there", mine=15.0, theirs=0.4)], FakeSlots())
        self.assertNotIn("battery", said[0])

    def test_busy_waits_then_moves_when_there_clears(self):
        snaps = [snap("busy", 9.0, 8.0), snap("busy", 9.0, 8.0), snap("there", 9.0, 2.0), snap("there", 9.0, 2.0)]
        slots = FakeSlots(free_after=99)
        where, _, said, clock, _ = run_place("auto", snaps, slots)
        self.assertEqual(where, "there")
        self.assertIn(2.0, clock.sleeps)  # the jitter before moving
        self.assertIn("moves to Laptop", said[-1])

    def test_busy_dip_that_closes_during_jitter_keeps_waiting(self):
        snaps = [snap("busy"), snap("there"), snap("busy"), snap("busy")]
        slots = FakeSlots(free_after=3)
        where, found, _, _, _ = run_place("auto", snaps, slots)
        self.assertEqual((where, found), ("here", 1))

    def test_busy_takes_a_freed_slot_after_jitter(self):
        where, found, said, clock, _ = run_place("auto", [snap("busy")], FakeSlots(free_after=2))
        self.assertEqual((where, found), ("here", 1))
        self.assertEqual(clock.sleeps[-1], 2.0)
        self.assertTrue(any("waiting" in line for line in said))

    def pinned(self, movable, slots, announce=True):
        clock, said = Clock(), []
        heavy.place("here", lambda _c: snap("here"), slots, sleep=clock.sleep, clock=clock, jitter=lambda: 0.0,
                    out=said.append, announce=announce, movable=movable)
        return said

    def test_a_pinned_run_that_waits_is_told_it_could_move(self):
        said = self.pinned(lambda: True, FakeSlots(free_after=30))
        self.assertEqual(said.count(heavy.PIN_HINT), 1)
        self.assertIn("without --here", [line for line in said if line.startswith("still waiting")][-1])

    def test_no_hint_for_a_pin_that_starts_at_once_or_that_the_run_needs(self):
        self.assertNotIn(heavy.PIN_HINT, self.pinned(lambda: self.fail("asked before a wait"), FakeSlots()))
        for movable in (None, lambda: False):
            self.assertFalse(any("without --here" in line for line in self.pinned(movable, FakeSlots(free_after=30))))
        said = self.pinned(lambda: True, FakeSlots(free_after=30), announce=False)
        self.assertFalse(any("without --here" in line for line in said))

    def test_waiting_line_every_minute(self):
        _, _, said, _, _ = run_place("auto", [snap("busy")], FakeSlots(free_after=30))
        waits = [line for line in said if line.startswith("still waiting")]
        self.assertGreaterEqual(len(waits), 2)
        self.assertLessEqual(len(waits), 4)

    def test_here_mode_never_moves(self):
        local = dict(snap("there"), theirs=None)
        where, found, _, _, calls = run_place("here", [local], FakeSlots(free_after=5))
        self.assertEqual((where, found), ("here", 1))
        self.assertEqual(calls, [True])  # read once, never again while waiting

    def test_there_mode_moves_whatever_the_load(self):
        where, _, _, _, _ = run_place("there", [snap("here", mine=0.1, theirs=12.0)], FakeSlots())
        self.assertEqual(where, "there")

    def test_unknown_mac_stays_here(self):
        unknown = {"here": None, "other": None, "choice": "there", "mine": {"per_core": 9.0}, "theirs": None}
        where, _, _, _, _ = run_place("auto", [unknown], FakeSlots())
        self.assertEqual(where, "here")

    def daily(self, choice="wait", theirs=0.8):
        return snap(choice, mine=0.5, theirs=theirs, here="Laptop")

    def test_wait_takes_no_slot_here_and_moves_once_a_worker_has_room(self):
        # user, 2026-12-08: Laptop doesn't build while a worker answers.
        slots = FakeSlots()
        snaps = [self.daily(), self.daily(), self.daily("there"), self.daily("there")]
        where, found, said, _, _ = run_place("auto", snaps, slots)
        self.assertEqual((where, found["choice"], slots.tries), ("there", "there", 0))
        self.assertIn("Laptop has no room either (it builds under 1.5 per core, 2 jobs at most, past its memory "
                      "gates), so this waits up to 10 minutes for a worker slot, then runs here at nice 10.", said[0])

    def test_wait_runs_here_after_ten_minutes(self):
        slots = FakeSlots()
        where, found, said, clock, _ = run_place("auto", [self.daily()], slots)
        self.assertEqual((where, found), ("here", 1))
        self.assertGreaterEqual(clock.now, heavy.hostload.DAILY_WAIT)
        self.assertLess(clock.now, heavy.hostload.DAILY_WAIT + 3 * heavy.POLL)
        self.assertIn("no worker had room for 10 minutes, so this runs on Laptop at nice 10 once a slot is free.", said)
        self.assertTrue(any(line.startswith("still waiting for a worker after") for line in said), said)

    def test_wait_ends_when_the_daily_mac_has_room(self):
        slots = FakeSlots()
        where, found, said, clock, _ = run_place("auto", [self.daily(), self.daily("here", theirs=None)], slots)
        self.assertEqual((where, found), ("here", 1))
        self.assertLess(clock.now, 60)
        self.assertTrue(any(line.startswith("Laptop has room now") for line in said), said)

    def test_a_worker_missing_one_read_doesnt_end_the_wait(self):
        # 2026-12-10: a worker's SSH read timing out (busy) ended waits at once, and Swift builds ran on Laptop
        # at 5 to 6 per core.
        slots = FakeSlots()
        snaps = [self.daily(), self.daily("busy", theirs=None), self.daily(), self.daily("there"), self.daily("there")]
        where, found, _, _, _ = run_place("auto", snaps, slots)
        self.assertEqual((where, found["choice"], slots.tries), ("there", "there", 0))

    def test_a_wait_through_busy_reads_still_runs_here_after_ten_minutes(self):
        slots = FakeSlots()
        where, found, _, clock, _ = run_place("auto", [self.daily(), self.daily("busy", theirs=None)], slots)
        self.assertEqual((where, found), ("here", 1))
        self.assertGreaterEqual(clock.now, heavy.hostload.DAILY_WAIT)
        self.assertEqual(heavy.PLACED.get("why"), "waited for a worker")
        heavy.PLACED.clear()

    def test_the_log_says_why_a_run_went_where_it_did(self):
        heavy.PLACED.clear()
        run_place("auto", [snap("here", mine=0.5, theirs=9.0)], FakeSlots())
        self.assertEqual(heavy.PLACED.get("why"), "choice here")
        heavy.PLACED.clear()
        heavy.PLACED.update(where="here", why="--here")
        self.assertEqual(heavy.placement(["--here", "--", "npm", "test"], 0, 9, 1, "Laptop", None)["why"], "--here")
        heavy.PLACED.clear()
        self.assertEqual(heavy.local_kind(["xcodebuild", "-scheme", "X"]), "raw xcodebuild")

    def test_a_command_that_cant_move_doesnt_wait(self):
        clock, said = Clock(), []
        where, found = heavy.place("auto", lambda _c: self.daily(), FakeSlots(), sleep=clock.sleep, clock=clock,
                                   jitter=lambda: 2.0, out=said.append, movable=lambda: False)
        self.assertEqual((where, found, clock.now), ("here", 1, 0.0))
        self.assertIn("this can't move to another Mac, so it runs on Laptop.", said)

    def test_offloaded_there_is_refused(self):
        os.environ["MAC_LOAD_OFFLOADED"] = "1"
        try:
            self.assertEqual(heavy.main(["--there", "--", "true"]), 3)
        finally:
            del os.environ["MAC_LOAD_OFFLOADED"]


class SlotCount(unittest.TestCase):
    def test_the_old_override_wins(self):
        self.assertEqual(heavy.slot_count("Laptop", {"HEAVY_SLOTS": "3"}), 3)
        self.assertEqual(heavy.slot_count("Server", {"HEAVY_SLOTS": "5"}), 5)
        self.assertTrue(callable(heavy.slot_count("Server", {})), "no override: the slot math at each try")
        self.assertTrue(callable(heavy.slot_count("Server", {"HEAVY_SLOTS": "0"})))
        self.assertTrue(callable(heavy.slot_count(None, {"HEAVY_SLOTS": "x"})))

    def test_computed_count_falls_back(self):
        saved = heavy.hostload.resources
        heavy.hostload.resources = lambda *_a, **_k: 1 / 0
        try:
            self.assertEqual(heavy.slot_count("Server", {})(), heavy.DEFAULT_SLOTS)
        finally:
            heavy.hostload.resources = saved


def proc(pid, ppid, command, cpu=0.0, secs=60):
    return {"pid": pid, "ppid": ppid, "command": command, "cpu": cpu, "secs": secs}


class Untracked(unittest.TestCase):
    """Builds and test runs heavy didn't start count as slots in use (2026-11-20: Planner's suite ran
    its Swift tests on the worker over its own ssh, load 111 on 10 cores, while heavy read 0 running)."""

    SUITE = [
        proc(100, 1, "sshd-session: me@notty"),
        proc(101, 100, "/usr/bin/python3 -c import os, select ... 1800 120 suite-tree npm run test:swift", 1.0),
        proc(102, 101, "npm run test:swift -- --no-parallel", 0.5),
        proc(103, 102, "bash scripts/local-backend.sh test-swift --no-parallel", 0.1),
        proc(104, 103, "/Users/x/suite-tree/.convex/backend-bin/convex-local-backend", 150.0),
        proc(105, 103, "/Applications/Xcode.app/Contents/Developer/usr/bin/swift-build --build-tests", 30.0),
        proc(106, 105, "/Applications/Xcode.app/.../swift-frontend -frontend -c", 400.0),
    ]

    def test_suite_tree_over_its_own_ssh_is_one_job(self):
        jobs = heavy.hostload.untracked_jobs(self.SUITE)
        self.assertEqual([j["pid"] for j in jobs], [102], "npm run test:swift is the tree's root")
        self.assertEqual(jobs[0]["cpu"], 581)

    def test_heavys_own_jobs_are_not_counted_again(self):
        rows = [proc(200, 1, "/usr/bin/python3 /Users/x/.local/bin/heavy -- npm run typecheck", 0.2),
                proc(201, 200, "nice -n 10 npm run typecheck", 0.1),
                proc(202, 201, "node /x/node_modules/.bin/tsc --noEmit", 300.0),
                proc(210, 1, "heavy --here -- xcodebuild -scheme Planner build", 0.1),
                proc(211, 210, "xcodebuild -scheme Planner build", 500.0),
                proc(220, 1, "/Applications/Xcode.app/Contents/Developer/Library/Frameworks/Python3.framework/"
                             "Versions/3.9/Resources/Python.app/Contents/MacOS/Python /Users/x/.local/bin/heavy "
                             "--here -- /tmp/inc.sh", 0.1),
                proc(221, 220, "/bin/bash /tmp/inc.sh", 0.0),
                proc(222, 221, "npm run mac:build", 0.2),
                proc(223, 222, "xcodebuild -scheme Planner build", 400.0)]
        self.assertEqual(heavy.hostload.untracked_jobs(rows), [])

    def test_idle_trees_and_mentions_take_no_slot(self):
        rows = [proc(300, 1, "npm run mac:suite", 0.5),  # waits on ssh to the worker
                proc(301, 300, "ssh -o BatchMode=yes worker zsh -lc 'npm run test:swift'", 2.0),
                proc(310, 1, "claude --effort high Run npm run typecheck and fix it", 90.0),
                proc(320, 1, "bash -c npm run typecheck 2>&1 | tail -8", 0.0),
                proc(321, 320, "npm run typecheck", 0.1),
                proc(322, 321, "node /x/node_modules/.bin/tsc --noEmit", 180.0),
                proc(330, 1, "npm run dev", 120.0)]
        jobs = heavy.hostload.untracked_jobs(rows)
        self.assertEqual([j["pid"] for j in jobs], [321], "only the busy typecheck; not the shell around it")

    @mock.patch.dict(heavy.hostload.MACS, {"Server": dict(heavy.hostload.MACS["Server"], min_slots=2, max_slots=5, extra_job_gb=None)})  # its slots before 2026-11-30
    def test_slot_math_counts_untracked(self):
        r = heavy.hostload.slot_math({"cores": 10, "free_cores": 0.0, "free_gb": 25.0, "slots_used": 0,
                                      "slots_untracked": 1}, "Server")
        self.assertEqual((r["slots"], r["room"]), (2, 1))
        r = heavy.hostload.slot_math({"cores": 10, "free_cores": 0.0, "free_gb": 25.0, "slots_used": 1,
                                      "slots_untracked": 1}, "Server")
        self.assertEqual(r["room"], 0, "a heavy job and an untracked one fill the worker's two slots")
        r = heavy.hostload.slot_math({"cores": 10, "free_cores": 0.0, "free_gb": 25.0, "slots_used": 0}, "Server")
        self.assertEqual((r["slots"], r["room"]), (2, 2), "a reading without the key, from an older copy")

    def test_an_overloaded_mac_takes_no_new_job(self):
        # Laptop on 2026-11-21: 11 per core, 7 jobs stalled on memory using 5 cores, room read as 1. Read on Atlas
        # since 2026-12-10, since Laptop now has no room at all from 2.0 per core (PortableBuildsAgain).
        r = heavy.hostload.slot_math({"cores": 18, "free_cores": 5.0, "free_gb": 38.0, "slots_used": 5,
                                      "slot_weights": [0.25] * 5, "per_core": 11.3}, "Atlas")
        self.assertEqual((r["room"], r["overloaded"]), (0, True))
        r = heavy.hostload.slot_math({"cores": 18, "free_cores": 5.0, "free_gb": 38.0, "slots_used": 0,
                                      "per_core": 11.3}, "Atlas")
        self.assertEqual(r["room"], 1, "a Mac running no heavy job still takes one, so work never stalls")
        r = heavy.hostload.slot_math({"cores": 18, "free_cores": 5.0, "free_gb": 38.0, "slots_used": 2,
                                      "slot_weights": [0.25] * 2, "per_core": 3.9}, "Atlas")
        self.assertGreaterEqual(r["room"], 1)
        self.assertIn("no room for more while over 4 per core",
                      heavy.hostload.mac_line("Atlas", dict(heavy.hostload.slot_math(
                          {"cores": 18, "free_cores": 5.0, "free_gb": 38.0, "slots_used": 5,
                           "slot_weights": [0.25] * 5, "per_core": 11.3}, "Atlas"), per_core=11.3)))

    @mock.patch.object(heavy.hostload, "takes_builds", lambda mac: True)  # "Server" stands in for any worker here
    def test_busy_waits_here_while_overloaded_and_moves_when_the_worker_clears(self):
        mine = heavy.hostload.slot_math({"cores": 18, "free_cores": 5.0, "free_gb": 38.0, "slots_used": 5,
                                         "slot_weights": [0.25] * 5, "per_core": 11.3}, "Laptop")
        mine["held"] = []
        worker = {"per_core": 1.0, "room": 2, "held": [{"pid": 1, "what": "quick-add-bench"}]}
        self.assertEqual(heavy.hostload.choose_among(mine, {"Server": worker}), ("busy", None))
        self.assertEqual(mine["room"], 0, "busy queues here: no slot opens on the overloaded Mac")
        worker["held"] = []
        self.assertEqual(heavy.hostload.choose_among(mine, {"Server": worker}), ("there", "Server"))

    def test_heavy_leaves_untracked_their_slots_but_at_least_one(self):
        saved = heavy.hostload.resources
        try:
            heavy.hostload.resources = lambda *_a, **_k: {"slots": 3, "slots_untracked": 1}
            self.assertEqual(heavy.slot_count("Laptop", {})(), 2)
            heavy.hostload.resources = lambda *_a, **_k: {"slots": 2, "slots_untracked": 4}
            self.assertEqual(heavy.slot_count("Server", {})(), 1)
        finally:
            heavy.hostload.resources = saved

    def test_brief_names_untracked(self):
        line = heavy.hostload.mac_line("Server", {"per_core": 5.5, "free_cores": 6, "free_gb": 25, "slots": 2,
                                                  "slots_used": 0, "slots_untracked": 1})
        self.assertIn("1 heavy job (1 not started by heavy), room for 1 more", line)
        line = heavy.hostload.mac_line("Server", {"per_core": 1.0, "free_cores": 6, "free_gb": 25, "slots": 2,
                                                  "slots_used": 1, "room": 1, "max_slots": 5, "heavy_cores": 0.9})
        self.assertIn("1 heavy job on 0.9 cores, room for 1 more (up to 5 slots)", line)
        line = heavy.hostload.mac_line("Laptop", {"per_core": 3.4, "free_cores": 0, "free_gb": 40, "slots": 4,
                                                    "slots_used": 3, "slots_untracked": 2, "room": 0,
                                                    "untracked": [{"cpu": 95}] * 8, "jobs": 11})
        self.assertIn("11 heavy jobs (8 not started by heavy), no room for more", line)

    def test_untracked_fill_slots_by_cpu(self):
        slots = heavy.hostload.untracked_slots
        self.assertEqual(slots([]), 0)
        self.assertEqual(slots([{"cpu": 60}]), 1, "any untracked job takes at least one")
        self.assertEqual(slots([{"cpu": 581}]), 1, "the suite's Swift tests: 5.8 cores")
        self.assertEqual(slots([{"cpu": 95}] * 8), 2, "eight typechecks at a core each")


class RealUse(unittest.TestCase):
    """Slots by the CPU each job's tree uses (2026-11-20)."""

    def setUp(self):
        self.saved = dict(heavy.hostload.MACS)
        heavy.hostload.MACS.clear()
        heavy.hostload.MACS.update({
            "Laptop": {"name": "Laptop", "ssh": "p", "min_slots": 3},
            "Server": {"name": "the worker", "ssh": "w", "min_slots": 2, "max_slots": 5, "ui": True}})

    def tearDown(self):
        heavy.hostload.MACS.clear()
        heavy.hostload.MACS.update(self.saved)

    def math(self, mac="Server", **kw):
        r = dict({"cores": 10, "free_cores": 6.0, "free_gb": 23.0, "slots_used": 0, "slots_recent": 0}, **kw)
        return heavy.hostload.slot_math(r, mac)

    def test_light_jobs_leave_room_on_the_worker(self):
        old = self.math(slots_used=2)
        self.assertEqual(old["room"], 1, "a reading without weights counts each slot as a job")
        light = self.math(slots_used=2, slot_weights=[0.25, 0.25])
        self.assertEqual((light["room"], light["max_slots"]), (1, 5),
                         "13:15: two Notes checks at a core each, 6 cores free")
        idle = self.math(slots_used=3, slot_weights=[0.25] * 3, free_cores=10.0)
        self.assertEqual(idle["room"], 2, "three light jobs fill 0.75, and 10 free cores add 2.5")
        wide = self.math(slots_used=1, slot_weights=[0.25], free_cores=24.0, cores=32, free_gb=80.0)
        self.assertEqual(wide["room"], 4, "never past max_slots, whatever the cores")

    def test_heavy_jobs_fill_more_than_one(self):
        r = self.math(slots_used=1, slot_weights=[2.0], free_cores=0.0)
        self.assertEqual(r["room"], 0, "an eight-core build fills both of the worker's floor slots")
        r = self.math(mac="Laptop", cores=18, slots_used=2, slot_weights=[0.25, 0.25], free_cores=0.0, free_gb=40.0)
        self.assertEqual(r["room"], 2, "the floor counts light jobs by what they use")

    def test_memory_and_limits_still_brake(self):
        self.assertEqual(self.math(slots_used=1, slot_weights=[0.25], free_gb=9.0)["room"], 1)
        self.assertEqual(self.math(slots_used=1, slot_weights=[0.25], free_gb=4.0)["room"], 0)
        self.assertEqual(self.math(slots_used=0, free_gb=1.0)["room"], 1, "a Mac running nothing takes one")
        crowd = self.math(slots_used=10, slot_weights=[0.25] * 10, free_cores=10.0, free_gb=200.0)
        self.assertEqual(crowd["room"], 0, "at most JOB_LIMIT times max_slots jobs")
        fresh = self.math(slots_used=1, slots_recent=1, slot_weights=[1.0], free_cores=10.0)
        self.assertEqual(fresh["room"], 1, "a new job's cores count as spent: 1 + (10 - 4) / 4 = 2.5")
        settled = self.math(slots_used=1, slot_weights=[0.25], free_cores=10.0)
        self.assertEqual(settled["room"], 2, "once its load shows: 0.25 + 10 / 4 = 2.75")

    def test_job_weight(self):
        w = heavy.hostload.job_weight
        self.assertEqual(w(0.0), 0.25)
        self.assertEqual(w(100.0), 0.25)
        self.assertEqual(w(800.0), 2.0)
        self.assertEqual(w(5.0, fresh=True), 1.0)

    def test_a_gui_run_jobs_work_counts_for_the_run_that_waits_for_it(self):
        job = "/bin/zsh -f /Users/a b/.local/state/fleet/gui-run.z3WPcj/run.zsh"
        def rows(command, parent=1, zsh="/bin/zsh"):
            return [{"pid": 10, "ppid": 1, "cpu": 0.1, "secs": 9, "command": "heavy -- scripts/mac.sh test"},
                    {"pid": 11, "ppid": 10, "cpu": 0.4, "secs": 9, "command": zsh + " shell/gui-run.sh scripts/mac.sh test"},
                    {"pid": 20, "ppid": parent, "cpu": 0.5, "secs": 9, "command": command},
                    {"pid": 21, "ppid": 20, "cpu": 900.0, "secs": 9, "command": "bash scripts/mac.sh test"}]
        def cpu(*a):
            return round(heavy.hostload.tree_cpu(heavy.hostload.under_caller(rows(*a)), 10), 1)
        for zsh in ("/bin/zsh", "/opt/homebrew/bin/zsh", "zsh"):
            self.assertEqual(cpu(job + " 11", 1, zsh), 901.0)
        # One whose caller is gone, one whose caller's pid is another process's now, one from an older gui-run.sh, one that isn't launchd's, and a command that names one.
        for a in ((job + " 99",), (job + " 10",), (job,), (job + " 11", 5), ("grep " + job + " 11",), (job + " 11 x",)):
            self.assertEqual(cpu(*a), 0.5, a)

    def test_tree_cpu_and_slot_holders(self):
        rows = [proc(10, 1, "heavy --here -- node scripts/check-buttons.mjs", 0.1),
                proc(11, 10, "node scripts/check-buttons.mjs", 30.0),
                proc(12, 11, "Electron", 70.0), proc(13, 1, "other", 99.0)]
        self.assertAlmostEqual(heavy.hostload.tree_cpu(rows, 10), 100.1)
        folder = tempfile.mkdtemp()
        lock = heavy.FileLock(os.path.join(folder, "slot1.lock"))
        self.assertTrue(lock.take())
        with open(os.path.join(folder, "slot2.lock"), "w") as f:
            f.write("999")  # free: nobody holds its flock
        try:
            self.assertEqual(heavy.hostload.slot_holders(folder), [(os.getpid(), True)])
        finally:
            lock.release()
        self.assertEqual(heavy.hostload.slot_holders(folder), [])

    def test_slot_count_uses_room(self):
        saved = heavy.hostload.resources
        try:
            heavy.hostload.resources = lambda *_a, **_k: {"slots": 5, "slots_used": 3, "room": 2, "slots_untracked": 0}
            self.assertEqual(heavy.slot_count("Server", {})(), 5)
            heavy.hostload.resources = lambda *_a, **_k: {"slots": 1, "slots_used": 0, "room": 0, "slots_untracked": 3}
            self.assertEqual(heavy.slot_count("Server", {})(), 1)
        finally:
            heavy.hostload.resources = saved




class Patched(Alone):
    """Runs heavy.main with the Mac, the load, placing, and running replaced, recording what it did."""
    mac = "Server"
    choice = "there"

    def setUp(self):
        self.saved = {name: getattr(heavy, name) for name in ("place", "run_here", "offload", "repo_info")}
        self.saved_mac, self.saved_snapshot = heavy.hostload.this_mac, heavy.hostload.snapshot
        heavy.hostload.this_mac = lambda: self.mac
        heavy.hostload.snapshot = lambda use_cache=True: {
            "here": self.mac, "other": {"Server": "Laptop", "Laptop": "Server"}[self.mac],
            "choice": self.choice, "mine": {"per_core": 9.0}, "theirs": {"per_core": 0.5}}
        self.modes, self.ran, self.moved = [], [], []

        def place(mode, snapshot, slots, **kw):
            self.modes.append(mode)
            snap = snapshot(True)
            if mode == "here" or (mode == "auto" and snap["choice"] != "there"):
                return "here", 1
            return "there", snap

        heavy.place = place
        heavy.run_here = lambda command, slot, slots, mac: self.ran.append(command) or 0
        heavy.offload = lambda info, there, command: self.moved.append((info, command)) or 0
        heavy.repo_info = lambda cwd: {"cwd": "."}

    def tearDown(self):
        for name, value in self.saved.items():
            setattr(heavy, name, value)
        heavy.hostload.this_mac, heavy.hostload.snapshot = self.saved_mac, self.saved_snapshot



class UnknownProjects(Patched):
    def setUp(self):
        super().setUp()
        heavy.offload = self.saved["offload"]  # the real ones; offload stops before any ssh
        heavy.repo_info = self.saved["repo_info"]
        self.assertNotIn("lambda", heavy.offload.__name__)
        self.repo = tempfile.mkdtemp()
        git(self.repo, "init", "-q", "-b", "main")
        git(self.repo, "remote", "add", "origin", "git@github.com:someone/elsewhere.git")
        self.cwd = os.getcwd()
        os.chdir(self.repo)

    def tearDown(self):
        os.chdir(self.cwd)
        shutil.rmtree(self.repo, ignore_errors=True)
        super().tearDown()

    def test_an_unknown_project_runs_here(self):
        self.assertEqual(heavy.main(["--", "npm", "test"]), 0)
        self.assertEqual(self.ran, [["npm", "test"]])

    def test_there_exits_3_for_an_unknown_project(self):
        self.assertEqual(heavy.main(["--there", "--", "npm", "test"]), 3)
        self.assertEqual(self.ran, [])


class Folders(unittest.TestCase):
    def setUp(self):
        self.top = tempfile.mkdtemp()
        os.makedirs(os.path.join(self.top, "apple", "Shared"))

    def tearDown(self):
        shutil.rmtree(self.top, ignore_errors=True)

    def test_cwd_relative_to_the_top(self):
        self.assertEqual(heavy.folder_in(self.top, self.top), ".")
        self.assertEqual(heavy.folder_in(os.path.join(self.top, "apple", "Shared"), self.top), "apple/Shared")

    def test_work_folder_in_the_mirror(self):
        self.assertEqual(heavy.work_folder(self.top, "."), self.top)
        self.assertEqual(heavy.work_folder(self.top, "apple/Shared"), os.path.join(self.top, "apple/Shared"))
        with self.assertRaises(heavy.OffloadError):
            heavy.work_folder(self.top, "apple/Missing")
        with self.assertRaises(heavy.OffloadError):
            heavy.work_folder(self.top, "../outside")

    def test_detached_head_gets_one_mirror_per_worktree(self):
        a = heavy.mirror_slug("detached-abc1234567", "/x/wt/one")
        self.assertEqual(a, heavy.mirror_slug("detached-def7654321", "/x/wt/one"))
        self.assertNotEqual(a, heavy.mirror_slug("detached-abc1234567", "/y/wt/one"))
        self.assertTrue(a.startswith("wt-one-"))
        self.assertEqual(heavy.mirror_slug("feature/x", "/x"), "feature-x")


class Pruning(unittest.TestCase):
    def setUp(self):
        self.folder = tempfile.mkdtemp()
        self.now = time.time()

    def tearDown(self):
        shutil.rmtree(self.folder, ignore_errors=True)

    def mirror(self, name, days_ago):
        path = os.path.join(self.folder, name)
        os.makedirs(os.path.join(path, "node_modules"))
        with open(path + ".used", "w"):
            pass
        then = self.now - days_ago * 86400
        os.utime(path + ".used", (then, then))
        return path

    def test_old_mirrors_go_and_recent_ones_stay(self):
        self.mirror("mine", 10)
        self.mirror("fresh", 1)
        self.mirror("stale", 4)
        removed = heavy.prune_mirrors(self.folder, self.folder, "mine", now=self.now)
        self.assertEqual(removed, ["stale"])
        self.assertTrue(os.path.isdir(os.path.join(self.folder, "mine")))
        self.assertTrue(os.path.isdir(os.path.join(self.folder, "fresh")))
        self.assertFalse(os.path.exists(os.path.join(self.folder, "stale.used")))

    def test_only_the_newest_eight_stay_counting_this_one(self):
        self.mirror("mine", 0)
        for i in range(10):
            self.mirror(f"m{i}", i * 0.1)
        removed = heavy.prune_mirrors(self.folder, self.folder, "mine", now=self.now)
        self.assertEqual(sorted(removed), ["m7", "m8", "m9"])

    def test_a_kept_mirror_is_outside_the_newest_eight(self):
        # Notes's land queue mirror went cold on most runs while each worker used 19 to 24 mirrors an hour.
        self.mirror("mine", 0)
        for i in range(10):
            self.mirror(f"m{i}", i * 0.1)
        land = self.mirror("land", 2)
        with open(land + ".kept", "w"):
            pass
        removed = heavy.prune_mirrors(self.folder, self.folder, "mine", now=self.now)
        self.assertEqual(sorted(removed), ["m7", "m8", "m9"])
        self.assertTrue(os.path.isdir(land))

    def test_a_kept_mirror_still_goes_after_three_days_unused(self):
        self.mirror("mine", 0)
        land = self.mirror("land", 4)
        with open(land + ".kept", "w"):
            pass
        self.assertEqual(heavy.prune_mirrors(self.folder, self.folder, "mine", now=self.now), ["land"])
        self.assertFalse(os.path.exists(land + ".kept"))
        self.assertFalse(os.path.exists(land + ".used"))

    def test_kept_mirrors_names_only_the_land_queue_checkout(self):
        config = {"kept_mirrors": r"/notes-land-tree/[0-9a-f]{16}$"}
        self.assertTrue(heavy.projects.kept_mirror(config, "/private/var/folders/j9/x/T/notes-land-tree/fd9e2bc2c5601057"))
        self.assertFalse(heavy.projects.kept_mirror(config, "/Users/me/.paradev/worktrees/Notes/land-queue-overlap"))
        self.assertFalse(heavy.projects.kept_mirror(config, "/private/var/folders/j9/x/T/notes-land-typing-tree/fd9e2bc2c5601057"))
        self.assertFalse(heavy.projects.kept_mirror({}, "/T/notes-land-tree/fd9e2bc2c5601057"))

    def test_a_locked_mirror_stays(self):
        self.mirror("mine", 0)
        self.mirror("busy", 9)
        lock = heavy.FileLock(os.path.join(self.folder, "busy.flock"))
        self.assertTrue(lock.take())
        try:
            # Another process holds it: flock locks conflict across descriptors, even in one process.
            self.assertEqual(heavy.prune_mirrors(self.folder, self.folder, "mine", now=self.now), [])
        finally:
            lock.release()
        self.assertEqual(heavy.prune_mirrors(self.folder, self.folder, "mine", now=self.now), ["busy"])

    def test_space_problem_under_30_gib(self):
        usage = lambda free: (lambda path: shutil._ntuple_diskusage(0, 0, free))
        self.assertIsNone(heavy.space_problem("/", usage=usage(31 << 30)))
        self.assertIn("29 GiB free", heavy.space_problem("/", usage=usage(29 << 30)))


class Locks(Alone):
    def setUp(self):
        self.folder = tempfile.mkdtemp()

    def tearDown(self):
        shutil.rmtree(self.folder, ignore_errors=True)

    def test_slots_fill_and_free(self):
        a, b, c = heavy.Slots(2, self.folder, held=list), heavy.Slots(2, self.folder, held=list), heavy.Slots(2, self.folder, held=list)
        self.assertEqual(a.take(), 1)
        self.assertEqual(b.take(), 2)
        self.assertIsNone(c.take())
        a.release()
        self.assertEqual(c.take(), 1)

    def test_a_count_that_changes_between_tries(self):
        count = [1]
        a, b = heavy.Slots(lambda: count[0], self.folder, held=list), heavy.Slots(lambda: count[0], self.folder, held=list)
        self.assertEqual(a.take(), 1)
        self.assertIsNone(b.take(), "one slot while the Mac has room for one")
        count[0] = 3
        self.assertEqual(b.take(), 2)
        self.assertEqual(b.count, 3)
        count[0] = 1
        c = heavy.Slots(lambda: count[0], self.folder, held=list)
        self.assertIsNone(c.take(), "a shrunken count counts the slots above it that are still held")
        a.release()
        b.release()
        self.assertEqual(c.take(), 1)

    def test_a_killed_holder_frees_its_slot_by_itself(self):
        path = os.path.join(self.folder, "slot1.lock")
        holder = subprocess.Popen([sys.executable, "-c", (
            "import fcntl, os, sys, time\n"
            f"fd = os.open({path!r}, os.O_RDWR | os.O_CREAT)\n"
            "fcntl.flock(fd, fcntl.LOCK_EX)\nprint('held', flush=True)\ntime.sleep(60)\n")],
            stdout=subprocess.PIPE, text=True)
        self.assertEqual(holder.stdout.readline().strip(), "held")
        self.assertIsNone(heavy.Slots(1, self.folder, held=list).take())
        self.assertTrue(heavy.is_locked(path))
        holder.kill()
        holder.wait()
        self.assertEqual(heavy.Slots(1, self.folder, held=list).take(), 1)

    def test_a_lock_file_that_is_a_symlink_is_refused_and_its_target_kept(self):
        target = os.path.join(self.folder, "owners-file")
        with open(target, "w") as f:
            f.write("keep")
        os.symlink(target, os.path.join(self.folder, "take.lock"))
        with self.assertRaises(OSError):
            heavy.FileLock(os.path.join(self.folder, "take.lock")).take()
        self.assertEqual(read(target), "keep")

    def test_slot_locks_live_in_the_owners_home_not_shared_tmp(self):
        home = os.path.expanduser("~") + os.sep
        self.assertTrue(heavy.hostload.SLOT_DIR.startswith(home), heavy.hostload.SLOT_DIR)
        self.assertEqual(heavy.SLOT_DIR, heavy.hostload.SLOT_DIR)
        sys.path.insert(0, ROOT)
        import collect
        self.assertEqual(collect.HEAVY_SLOTS, heavy.hostload.SLOT_DIR)

    def test_the_lock_file_names_its_holder(self):
        lock = heavy.FileLock(os.path.join(self.folder, "x.lock"))
        self.assertTrue(lock.take())
        self.assertEqual(read(lock.path), str(os.getpid()))
        lock.release()
        self.assertFalse(heavy.is_locked(lock.path))


class LandQueue(Alone):
    """A land queue's check goes first in line, and may take one reserved slot."""

    def setUp(self):
        self.folder = tempfile.mkdtemp()
        self.said = []
        heavy.hostload.LAND[0] = False

    def tearDown(self):
        heavy.hostload.LAND[0] = False
        shutil.rmtree(self.folder, ignore_errors=True)

    def slots(self, count=1, land=False):
        return heavy.Slots(count, self.folder, held=list, saver=lambda: None, out=self.said.append, land=land)

    def markers(self):
        return sorted(n for n in os.listdir(self.folder) if n.endswith(".wait"))

    def test_a_land_job_takes_the_reserved_slot_when_every_slot_is_held(self):
        self.assertEqual(self.slots().take(), 1)
        land = self.slots(land=True)
        self.assertEqual(land.take(), 2)
        self.assertTrue(land.reserved)
        self.assertEqual(heavy.shown_count(land), 2)
        self.assertTrue(heavy.is_locked(os.path.join(self.folder, heavy.hostload.LAND_SLOT)))
        self.assertIn("reserved land-queue slot", self.said[-1])
        self.assertEqual(self.markers(), [])

    def test_a_land_job_with_a_free_slot_takes_it_quietly(self):
        land = self.slots(count=2, land=True)
        self.assertEqual(land.take(), 1)
        self.assertFalse(land.reserved)
        self.assertEqual(self.said, [])

    def test_a_regular_job_never_takes_the_reserved_slot(self):
        held = self.slots()
        self.assertEqual(held.take(), 1)
        regular = self.slots()
        self.assertIsNone(regular.take())
        self.assertFalse(heavy.is_locked(os.path.join(self.folder, heavy.hostload.LAND_SLOT)))
        held.release()
        self.assertEqual(regular.take(), 1)

    def test_only_one_land_job_holds_the_reserved_slot(self):
        self.slots().take()
        first, second = self.slots(land=True), self.slots(land=True)
        self.assertEqual(first.take(), 2)
        self.assertIsNone(second.take())
        self.assertIn("land-queue slot are held", second.why)
        self.assertEqual(len(self.markers()), 1, "the second waits with a marker")
        first.release()
        self.assertEqual(second.take(), 2)
        self.assertEqual(self.markers(), [])

    def test_a_regular_job_yields_to_a_live_land_marker(self):
        held, land_held = self.slots(), self.slots(land=True)
        held.take()
        land_held.take()  # the reserved slot
        waiting = self.slots(land=True)
        self.assertIsNone(waiting.take())
        held.release()
        regular = self.slots()
        self.assertIsNone(regular.take(), "slot 1 is free, but a land job waits for it")
        self.assertIn("yielding to a land-queue job", regular.why)
        self.assertIn(f"pid {os.getpid()}", regular.why)
        self.assertEqual(waiting.take(), 1)
        self.assertIn("goes ahead of every other job waiting here, into slot 1", self.said[-1])
        land_held.release()
        self.assertIsNone(regular.take(), "both numbered slots... the one slot is the land job's now")
        waiting.release()
        self.assertEqual(regular.take(), 1)

    def test_a_land_marker_leaves_spare_slots_to_others(self):
        held = [self.slots(count=3), self.slots(count=3), self.slots(count=3), self.slots(count=3, land=True)]
        for slots in held:
            self.assertIsNotNone(slots.take())
        waiting = self.slots(count=3, land=True)
        self.assertIsNone(waiting.take())
        held[0].release()
        held[1].release()
        regular = self.slots(count=3)
        self.assertIsNotNone(regular.take(), "two slots free and one land job waiting: one is left for others")
        self.assertIsNone(self.slots(count=3).take(), "the last free slot is the land job's")
        self.assertIsNotNone(waiting.take())

    def test_a_land_job_keeps_its_place_through_an_exclusive_hold(self):
        hold = [{"pid": 1, "what": "quick-add-bench", "exclusive": True}]
        self.assertTrue(heavy.hostload.exclusive(hold[0]))
        land = heavy.Slots(1, self.folder, held=lambda: hold, saver=lambda: None, out=self.said.append, land=True)
        self.assertIsNone(land.take())
        self.assertEqual(len(self.markers()), 1)
        hold.clear()
        regular = self.slots()
        self.assertIsNone(regular.take(), "the hold ended, and the land job that waited through it goes first")
        self.assertEqual(land.take(), 1)

    def test_a_ui_checks_own_run_passes_a_land_job_its_hold_stops(self):
        # 2026-12-29: Notes's screen checks held Atlas, their own run yielded to a waiting land job, and the land
        # job waited for the hold.
        hold = [{"pid": os.getpid(), "what": "Screen checks", "exclusive": True}]
        land = heavy.Slots(1, self.folder, held=lambda: hold, saver=lambda: None, out=self.said.append, land=True)
        self.assertIsNone(land.take())
        own = self.slots()  # its held leaves its own hold out, as local_load does
        with mock.patch.object(heavy.hostload, "holds", return_value=[dict(hold[0], pid=1)]), \
                mock.patch.object(heavy.hostload, "ancestors", return_value={os.getpid()}):
            self.assertIsNone(own.take(), "another's hold changes nothing")
        with mock.patch.object(heavy.hostload, "holds", return_value=hold):
            self.assertEqual(own.take(), 1)
            own.release()
            hold.clear()
        self.assertEqual(land.take(), 1)

    def test_a_ui_checks_own_run_yields_to_a_land_job_no_hold_stops(self):
        busy, reserved = self.slots(), self.slots(land=True)
        busy.take()
        reserved.take()
        land = self.slots(land=True)
        self.assertIsNone(land.take())
        busy.release()
        with mock.patch.object(heavy.hostload, "holds", return_value=[{"pid": os.getpid(), "what": "mac:smoke"}]):
            self.assertIsNone(self.slots().take())
        self.assertEqual(land.take(), 1)

    def test_a_memory_gate_keeps_the_land_slot_shut(self):
        self.slots().take()
        count = lambda: 1  # noqa: E731
        count.gate = "swap at 37 GB, over 25% of its 64 GB of RAM"
        land = heavy.Slots(count, self.folder, held=list, saver=lambda: None, out=self.said.append, land=True)
        self.assertIsNone(land.take())
        self.assertIn("memory gate", land.why)
        self.assertEqual(len(self.markers()), 1, "it still goes first once a slot frees")
        count.gate = None
        self.assertEqual(land.take(), 2)

    def test_a_reading_counts_the_land_slot_in_one_pass(self):
        self.slots().take()
        self.slots(land=True).take()
        names = []
        self.assertEqual(len(heavy.hostload.slot_holders(self.folder, names=names)), 2)
        self.assertEqual(sorted(names), ["slot1.lock", heavy.hostload.LAND_SLOT])

    def test_a_regular_job_ignores_a_stale_marker(self):
        stale = os.path.join(self.folder, f"land-{time.time_ns():020d}-99999.wait")
        with open(stale, "w") as f:
            f.write("99999")
        regular = self.slots()
        self.assertEqual(regular.take(), 1)
        self.assertFalse(os.path.exists(stale), "a marker whose job is gone is removed")

    def test_a_killed_land_job_leaves_a_stale_marker(self):
        path = os.path.join(self.folder, f"land-{time.time_ns():020d}-1.wait")
        holder = subprocess.Popen([sys.executable, "-c", (
            "import fcntl, os, time\n"
            f"fd = os.open({path!r}, os.O_RDWR | os.O_CREAT)\n"
            "fcntl.flock(fd, fcntl.LOCK_EX)\nprint('held', flush=True)\ntime.sleep(60)\n")],
            stdout=subprocess.PIPE, text=True)
        self.assertEqual(holder.stdout.readline().strip(), "held")
        regular = self.slots()
        self.assertIsNone(regular.take())
        holder.kill()
        holder.wait()
        holder.stdout.close()
        self.assertEqual(regular.take(), 1)

    def test_two_land_jobs_go_in_marker_order(self):
        held, reserved = self.slots(), self.slots(land=True)
        held.take()
        reserved.take()
        first, second = self.slots(land=True), self.slots(land=True)
        self.assertIsNone(first.take())
        self.assertIsNone(second.take())
        self.assertEqual(len(self.markers()), 2)
        held.release()
        self.assertIsNone(second.take(), "the later land job waits for the earlier one")
        self.assertIn("1 earlier land-queue job go first", second.why)
        self.assertEqual(first.take(), 1)
        reserved.release()
        self.assertEqual(second.take(), 2)
        self.assertTrue(second.reserved)

    def test_a_land_job_that_moves_leaves_the_line(self):
        self.slots().take()
        self.slots(land=True).take()
        land = self.slots(land=True)
        self.assertIsNone(land.take())
        self.assertEqual(len(self.markers()), 1)
        where, _found, _said, _clock, _calls = run_place("auto", [snap("there", mine=15.0, theirs=0.4)], land)
        self.assertEqual(where, "there")
        self.assertEqual(self.markers(), [])

    def test_the_count_leaves_out_the_land_slot(self):
        saved = heavy.hostload.resources
        heavy.hostload.resources = lambda *_a, **_k: {"slots_used": 2, "land_free": False, "room_any": 0}
        try:
            self.assertEqual(heavy.slot_count("Server", {})(), 1, "one numbered slot held, one land job")
        finally:
            heavy.hostload.resources = saved

    def test_routing_counts_a_free_land_slot_for_a_land_job(self):
        full = {"per_core": 1.0, "room": 0, "land_free": True}
        self.assertEqual(heavy.hostload.room(full), 0)
        heavy.hostload.LAND[0] = True
        self.assertEqual(heavy.hostload.room(full), 1)
        self.assertEqual(heavy.hostload.room(dict(full, land_free=False)), 0)
        self.assertEqual(heavy.hostload.room(dict(full, daily_busy=True)), 0)
        self.assertEqual(heavy.hostload.room({"per_core": 1.0, "room": 0}), 0, "a copy without the reading")


def dead_pid():
    """A pid no process has now: a child that already exited and was reaped."""
    child = subprocess.Popen(["true"])
    child.wait()
    return child.pid


class WaitMarkers(Alone):
    """A run that waits to start keeps a run-<ns>-<pid>.wait marker in the slot folder (WaitMarker), which
    hostload.waiting_runs reads for a watcher of long waits."""

    def setUp(self):
        self.folder = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, self.folder, True)
        self.marker = heavy.WaitMarker(self.folder)
        self.marker.command = "npm run build"
        self.addCleanup(self.marker.end)

    def runs(self):
        return sorted(n for n in os.listdir(self.folder) if n.startswith("run-"))

    def test_inert_until_armed(self):
        idle = heavy.WaitMarker(self.folder)
        idle.begin("a slot on this Mac")
        self.assertFalse(idle.live)
        self.assertEqual(self.runs(), [])

    def test_a_wait_leaves_one_marker_and_its_end_none(self):
        before = time.time()
        self.marker.begin("a slot on this Mac: all 2 slots are held")
        names = self.runs()
        self.assertEqual(len(names), 1)
        self.assertRegex(names[0], rf"^run-\d{{20}}-{os.getpid()}\.wait$")
        with open(os.path.join(self.folder, names[0])) as f:
            body = json.load(f)
        self.assertEqual(body["v"], 1)
        self.assertEqual(body["pid"], os.getpid())
        self.assertEqual(body["cmd"], "npm run build")
        self.assertEqual(body["where"], "a slot on this Mac: all 2 slots are held")
        self.assertGreaterEqual(body["since"], before - 1)
        self.assertFalse(body["land"])
        self.assertTrue(heavy.held_elsewhere(os.path.join(self.folder, names[0])) or self.marker.live)
        self.marker.end()
        self.assertEqual(self.runs(), [])
        self.assertFalse(self.marker.live)

    def test_a_here_pin_is_on_the_marker(self):
        """`heavy --here` arms the marker pinned, so the conductor's W row leaves the live wait out (2026-12-21)."""
        self.marker.begin("a slot on this Mac")
        self.assertEqual([w["pinned"] for w in heavy.hostload.waiting_runs(self.folder)], [False])
        self.marker.end()
        pinned = heavy.WaitMarker(self.folder)
        pinned.arm("npm run ui:check", pinned=True)
        self.addCleanup(pinned.end)
        pinned.begin("a slot on this Mac")
        self.assertEqual([w["pinned"] for w in heavy.hostload.waiting_runs(self.folder)], [True])

    def test_a_rewrite_never_leaves_the_marker_short(self):
        """A rewrite writes over the old body in place, padded, never truncating first: a reader between the two
        never finds an empty marker that would read as unpinned."""
        pinned = heavy.WaitMarker(self.folder)
        pinned.arm("npm run ui:check", pinned=True)
        self.addCleanup(pinned.end)
        pinned.begin("a slot on this Mac: all 4 slots are held by a long list of other sessions' runs")
        with mock.patch.object(heavy.os, "ftruncate", side_effect=AssertionError("truncated")):
            pinned.begin("a slot on this Mac")
        found = heavy.hostload.waiting_runs(self.folder)
        self.assertEqual([(w["where"], w["pinned"]) for w in found], [("a slot on this Mac", True)])

    def test_a_later_wait_rewrites_the_same_marker(self):
        self.marker.begin("a slot on this Mac")
        first = self.runs()
        since = heavy.hostload.waiting_runs(self.folder)[0]["since"]
        self.marker.begin("the worker, sent there")
        self.assertEqual(self.runs(), first, "one marker per run, its name and start kept")
        found = heavy.hostload.waiting_runs(self.folder)
        self.assertEqual([(w["where"], w["since"]) for w in found], [("the worker, sent there", since)])

    def test_the_reader_counts_a_live_marker_past_its_age(self):
        self.marker.begin("a slot on this Mac")
        now = time.time()
        self.assertEqual(len(heavy.hostload.waiting_runs(self.folder, now=now)), 1)
        self.assertEqual(heavy.hostload.waiting_runs(self.folder, now=now, over=300), [], "under 300 s")
        found = heavy.hostload.waiting_runs(self.folder, now=now + 400, over=300)
        self.assertEqual(len(found), 1)
        self.assertEqual(found[0]["pid"], os.getpid())
        self.assertGreaterEqual(found[0]["secs"], 399)
        self.assertEqual(found[0]["cmd"], "npm run build")

    def test_the_reader_skips_a_dead_pid_and_a_free_flock(self):
        old = time.time_ns() - 600 * 10**9
        dead = os.path.join(self.folder, f"run-{old:020d}-{dead_pid()}.wait")
        lock = heavy.FileLock(dead)
        self.assertTrue(lock.take(), "even with its flock held, a dead pid doesn't count")
        self.addCleanup(lock.release)
        free = os.path.join(self.folder, f"run-{old:020d}-{os.getppid()}.wait")
        with open(free, "w") as f:
            f.write("{}")  # a live pid, but nobody holds the flock: a killed heavy's pid reused
        self.assertEqual(heavy.hostload.waiting_runs(self.folder, over=300), [])
        self.assertTrue(os.path.exists(dead) and os.path.exists(free), "the reader deletes nothing")

    def test_an_unreadable_folder_is_an_error_and_an_absent_one_is_no_runs(self):
        self.assertEqual(heavy.hostload.waiting_runs(os.path.join(self.folder, "absent")), [])
        blocked = os.path.join(self.folder, "a-file")
        open(blocked, "w").close()
        with self.assertRaises(OSError):
            heavy.hostload.waiting_runs(blocked)
        # The CLI the fleet conductor runs over ssh says so with a nonzero exit, never an empty list.
        home = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, home, True)
        state = os.path.join(home, ".local/state/mac-load")
        os.makedirs(state)
        script = os.path.join(os.path.dirname(heavy.hostload.__file__), "hostload.py")
        env = dict(os.environ, HOME=home)
        p = subprocess.run(["/usr/bin/python3", script, "--waits", "--over", "300"], capture_output=True, text=True,
                           env=env, timeout=60)
        self.assertEqual((p.returncode, json.loads(p.stdout)["waiting"]), (0, []), p.stderr)
        open(os.path.join(state, "heavy-slots"), "w").close()
        p = subprocess.run(["/usr/bin/python3", script, "--waits", "--over", "300"], capture_output=True, text=True,
                           env=env, timeout=60)
        self.assertEqual(p.returncode, 1, p.stdout)
        got = json.loads(p.stdout)
        self.assertIsNone(got["waiting"])
        self.assertIn("NotADirectoryError", got["error"])

    def test_a_marker_mid_rewrite_still_counts_by_its_name(self):
        self.marker.begin("a slot on this Mac")
        os.ftruncate(self.marker.lock.fd, 0)
        found = heavy.hostload.waiting_runs(self.folder)
        self.assertEqual([(w["pid"], w["where"]) for w in found], [(os.getpid(), None)])

    def test_a_new_marker_prunes_old_dead_ones_only(self):
        old = time.time_ns() - 600 * 10**9
        stale = os.path.join(self.folder, f"run-{old:020d}-{dead_pid()}.wait")
        fresh = os.path.join(self.folder, f"run-{time.time_ns():020d}-{dead_pid()}.wait")
        land = os.path.join(self.folder, f"land-{old:020d}-{dead_pid()}.wait")
        for path in (stale, fresh, land):
            with open(path, "w") as f:
                f.write("1")
        self.marker.begin("a slot on this Mac")
        self.assertFalse(os.path.exists(stale))
        self.assertTrue(os.path.exists(fresh), "a marker under a minute old may be mid-creation")
        self.assertTrue(os.path.exists(land), "land markers are land_waiting's to clear")

    def test_pruning_spares_a_held_marker_it_cannot_open(self):
        # Another heavy's marker, past STALE and under its flock. This heavy can't open it (out of descriptors, say).
        old = time.time_ns() - 600 * 10**9
        held = os.path.join(self.folder, f"run-{old:020d}-{os.getppid()}.wait")
        lock = heavy.FileLock(held)
        self.assertTrue(lock.take())
        self.addCleanup(lock.release)
        real_open = os.open

        def no_fds(path, *args, **kwargs):
            if path == held:
                raise OSError(24, "Too many open files")
            return real_open(path, *args, **kwargs)
        with mock.patch.object(heavy.os, "open", no_fds):
            self.marker.begin("a slot on this Mac")
        self.assertTrue(os.path.exists(held), "only a marker whose flock this heavy took is deleted")
        self.assertEqual(len(self.runs()), 2)

    def test_an_ended_marker_stays_ended(self):
        # express_watch tries for a slot while the command runs; a wait on take.lock then is no wait to start.
        self.marker.begin("a slot on this Mac")
        self.marker.end()
        self.marker.begin("a slot on this Mac: another heavy holds take.lock")
        self.assertEqual(self.runs(), [])
        self.assertFalse(self.marker.live)

    def blocked_on_take_lock(self, attempt):
        """Runs attempt in a thread while this test holds take.lock, and returns the run markers seen meanwhile."""
        turn = heavy.FileLock(os.path.join(self.folder, "take.lock"))
        self.assertTrue(turn.take())
        result = {}
        with mock.patch.object(heavy, "WAIT", self.marker):
            worker = threading.Thread(target=lambda: result.setdefault("value", attempt()))
            worker.start()
            deadline = time.monotonic() + 5
            # The marker is ready once the reader sees it whole: named, locked and written.
            seen = []
            while time.monotonic() < deadline and not (seen and seen[0].get("where")):
                time.sleep(0.02)
                seen = heavy.hostload.waiting_runs(self.folder)
            turn.release()
            worker.join(10)
        self.assertFalse(worker.is_alive())
        return seen, result.get("value")

    def test_pruning_leaves_an_old_fifo_and_never_hangs(self):
        # Land review: a blocking open of an old FIFO stalled every new waiter.
        path = os.path.join(self.folder, "run-%020d-%d.wait" % (int((time.time() - 600) * 1e9), 1))
        os.mkfifo(path)
        self.addCleanup(os.unlink, path)
        done = []
        pruner = threading.Thread(target=lambda: done.append(heavy.unlink_if_free(path)))
        pruner.start()
        pruner.join(5)
        self.assertFalse(pruner.is_alive(), "pruning hung on a FIFO")
        self.assertEqual(done, [False])
        self.assertTrue(os.path.exists(path))

    def test_a_fifo_named_like_a_marker_doesnt_hang_the_reader(self):
        # Land review: a blocking open of a FIFO with no writer never returned.
        path = os.path.join(self.folder, "run-%020d-%d.wait" % (int((time.time() - 600) * 1e9), os.getpid()))
        os.mkfifo(path)
        self.addCleanup(os.unlink, path)
        done = []
        reader = threading.Thread(target=lambda: done.append(heavy.hostload.waiting_runs(self.folder, over=300)))
        reader.start()
        reader.join(5)
        self.assertFalse(reader.is_alive(), "the reader hung on a FIFO")
        self.assertEqual(done, [[]])

    def test_a_try_blocked_on_take_lock_marks_its_wait(self):
        slots = heavy.Slots(1, self.folder, held=list, saver=lambda: None, out=lambda _t: None)
        self.addCleanup(slots.release)
        seen, number = self.blocked_on_take_lock(slots.take)
        self.assertEqual([w["pid"] for w in seen], [os.getpid()])
        self.assertIn("take.lock", seen[0]["where"] or "")
        self.assertEqual(number, 1, "the try goes on as before once take.lock is free")

    def test_a_land_job_blocked_on_take_lock_marks_its_wait(self):
        slots = heavy.Slots(1, self.folder, held=list, saver=lambda: None, out=lambda _t: None, land=True)
        self.addCleanup(slots.unqueue)
        seen, _ = self.blocked_on_take_lock(slots.queue_in_turn)
        self.assertEqual([w["pid"] for w in seen], [os.getpid()])
        self.assertIsNotNone(slots.marker, "queued once take.lock is free")

    def test_land_jobs_queue_as_before_beside_a_run_marker(self):
        self.marker.begin("a slot on this Mac")
        self.assertEqual(heavy.land_waiting(self.folder), [], "a run marker is no place in the land queue")
        regular = heavy.Slots(1, self.folder, held=list, saver=lambda: None, out=lambda _t: None)
        self.assertEqual(regular.take(), 1, "no job yields to a run marker")
        land = heavy.Slots(1, self.folder, held=list, saver=lambda: None, out=lambda _t: None, land=True)
        land.take()  # the reserved slot
        queued = heavy.Slots(1, self.folder, held=list, saver=lambda: None, out=lambda _t: None, land=True)
        self.assertIsNone(queued.take())
        self.assertEqual(len([n for n in os.listdir(self.folder) if n.startswith("land-")]), 1)
        self.assertEqual(len(self.runs()), 1, "the run marker is untouched by the land queue")
        regular.release()
        self.assertEqual(queued.take(), 1)
        self.assertEqual([n for n in os.listdir(self.folder) if n.startswith("land-")], [])
        land.release()
        queued.release()

    def test_a_signal_removes_the_marker_then_does_what_it_did(self):
        # A shell starts a background job with SIGINT ignored, which the marker leaves alone, so this starts from the default.
        self.addCleanup(signal.signal, signal.SIGINT, signal.signal(signal.SIGINT, signal.default_int_handler))
        # An earlier test's main() may have left the module's WAIT in front: this marker passes the signal to it.
        before = {sig: signal.getsignal(sig) for sig in heavy.WaitMarker.SIGNALS}
        self.marker.begin("a slot on this Mac")
        self.assertEqual(signal.getsignal(signal.SIGINT), self.marker.on_signal)
        with self.assertRaises(KeyboardInterrupt):
            os.kill(os.getpid(), signal.SIGINT)
            time.sleep(1)
        self.assertEqual(self.runs(), [])
        self.marker.end()
        self.assertEqual({sig: signal.getsignal(sig) for sig in before}, before, "handlers given back")

    def test_a_signal_as_the_file_is_made_leaves_none(self):
        self.addCleanup(signal.signal, signal.SIGINT, signal.signal(signal.SIGINT, signal.default_int_handler))
        real = heavy.FileLock.take

        def take(lock):
            real(lock)
            os.kill(os.getpid(), signal.SIGINT)
            time.sleep(1)
        with mock.patch.object(heavy.FileLock, "take", take), self.assertRaises(KeyboardInterrupt):
            self.marker.begin("a slot on this Mac")
        self.assertEqual(self.runs(), [])

    def test_an_ignored_signal_stays_ignored(self):
        saved = signal.signal(signal.SIGHUP, signal.SIG_IGN)
        self.addCleanup(signal.signal, signal.SIGHUP, saved)
        self.marker.begin("a slot on this Mac")
        self.assertEqual(signal.getsignal(signal.SIGHUP), signal.SIG_IGN)
        os.kill(os.getpid(), signal.SIGHUP)
        time.sleep(0.1)
        self.assertEqual(len(self.runs()), 1, "heavy goes on waiting, so the marker stays")

    def test_end_leaves_a_handler_set_since_in_place(self):
        self.marker.begin("the worker, sent there")
        mine = lambda _s, _f: None  # noqa: E731 - stream()'s stop, say
        saved = signal.signal(signal.SIGTERM, mine)
        try:
            self.marker.end()
            self.assertIs(signal.getsignal(signal.SIGTERM), mine)
        finally:
            signal.signal(signal.SIGTERM, saved)

    def test_place_marks_a_wait_and_a_free_slot_marks_none(self):
        self.addCleanup(heavy.PLACED.clear)
        with mock.patch.object(heavy, "WAIT", self.marker):
            run_place("here", [snap("here")], FakeSlots(0))
            self.assertEqual(self.runs(), [], "a slot at the first try is no wait")
            seen, clock = [], Clock()

            def sleep(seconds):
                seen.append(self.runs())
                clock.sleep(seconds)
            heavy.place("here", lambda _c: snap("here"), FakeSlots(2), sleep=sleep, clock=clock, jitter=lambda: 0.0,
                        out=lambda _t: None)
        self.assertEqual(len(seen[0]), 1, "a marker while it waits")
        where = heavy.hostload.waiting_runs(self.folder)[0]["where"]
        self.assertTrue(where.startswith("a slot on "), where)

    def test_an_exception_after_a_wait_leaves_none(self):
        def fails(_argv):
            heavy.WAIT.begin("a slot on this Mac")
            self.assertEqual(len(self.runs()), 1)
            raise RuntimeError("boom")
        with mock.patch.object(heavy, "WAIT", self.marker), mock.patch.object(heavy, "main", fails):
            with self.assertRaises(RuntimeError):
                heavy.run_main(["true"])
        self.assertEqual(self.runs(), [])

    def test_an_offload_ends_its_marker_at_the_started_line(self):
        self.addCleanup(heavy.PLACED.clear)
        heavy.PLACED.pop("started_there", None)
        self.marker.begin("Atlas, sent there")
        script = (f"test -n \"$(ls {shlex.quote(self.folder)} | grep '^run-')\" || exit 3; "
                  "printf 'heavy: started on Atlas in ~/m, in its mirror from before.\\n' >&2; sleep 0.3; "
                  f"test -z \"$(ls {shlex.quote(self.folder)} | grep '^run-')\" || exit 4; exit 0")
        with mock.patch.object(heavy, "WAIT", self.marker), mock.patch.object(heavy, "say"):
            self.assertEqual(heavy.stream(["sh", "-c", script], b"{}\n", "Atlas", "m"), 0,
                             "a marker before the started line, none after")
        self.assertFalse(self.marker.live)

    def test_the_started_line_counts_with_more_than_4_kb_after_it_in_one_read(self):
        scan = heavy.StartedScan()
        self.assertFalse(scan.feed(b"copying\n" * 10))
        chunk = b"heavy: started on Atlas in ~/m, in its mirror from before.\n" + b"x" * 5000 + b"\n"
        self.assertTrue(scan.feed(chunk), "the chunk with the marker starts the run")
        self.assertTrue(scan.started)
        self.assertEqual(scan.line, b"heavy: started on Atlas in ~/m, in its mirror from before.")
        self.assertFalse(scan.feed(b"more output\n"), "only the first marker counts")

    def test_the_started_line_split_across_reads(self):
        scan = heavy.StartedScan()
        self.assertFalse(scan.feed(b"y" * 6000 + b"heavy: star"))
        self.assertTrue(scan.feed(b"ted on Atlas in ~/m"))
        self.assertIsNone(scan.line, "the line isn't whole yet")
        scan.feed(b", fresh.\nnext\n")
        self.assertEqual(scan.line, b"heavy: started on Atlas in ~/m, fresh.")

    def test_an_offload_with_long_output_after_its_started_line_ends_its_marker(self):
        self.addCleanup(heavy.PLACED.clear)
        heavy.PLACED.pop("started_there", None)
        self.marker.begin("Atlas, sent there")
        script = ("import os, time; os.write(2, b'heavy: started on Atlas in ~/m, in its mirror from before.\\n' "
                  "+ b'x' * 5120 + b'\\n'); time.sleep(0.3)")
        with mock.patch.object(heavy, "WAIT", self.marker), mock.patch.object(heavy, "say"), \
                mock.patch.object(heavy.sys, "stderr", mock.Mock()):
            self.assertEqual(heavy.stream([sys.executable, "-c", script], b"{}\n", "Atlas", "m"), 0)
        self.assertFalse(self.marker.live)
        self.assertIn("started_there", heavy.PLACED)


class WaitMarkersLive(unittest.TestCase):
    """A real heavy whose one slot is held: its marker while it waits, and none once it starts or is stopped."""

    def setUp(self):
        self.folder = tempfile.mkdtemp()
        scratch = [self.folder] + [tempfile.mkdtemp() for _ in range(3)]
        for folder in scratch:
            self.addCleanup(shutil.rmtree, folder, True)
        _, logs, express, holds = scratch
        self.env = dict(os.environ, HEAVY_SLOTS="1", MAC_LOAD_SLOT_DIR=self.folder, MAC_LOAD_PLACEMENTS=logs,
                        MAC_LOAD_EXPRESS=express, MAC_LOAD_HOLD_DIR=holds,
                        MAC_LOAD_SAVER_LAST=heavy.hostload.SAVER_LAST)
        path = os.path.join(self.folder, "slot1.lock")
        self.holder = subprocess.Popen([sys.executable, "-c", (
            "import fcntl, os, time\n"
            f"fd = os.open({path!r}, os.O_RDWR | os.O_CREAT)\n"
            "fcntl.flock(fd, fcntl.LOCK_EX)\nprint('held', flush=True)\ntime.sleep(120)\n")],
            stdout=subprocess.PIPE, text=True)
        self.addCleanup(self.stop, self.holder)
        self.assertEqual(self.holder.stdout.readline().strip(), "held")

    def stop(self, process):
        if process.poll() is None:
            process.kill()
        process.wait()
        for stream in (process.stdout, process.stderr):
            if stream:
                stream.close()

    def start(self, *command):
        runner = subprocess.Popen([sys.executable, os.path.join(ROOT, "heavy"), "--here", "--", *command],
                                  env=self.env, stderr=subprocess.PIPE, text=True,
                                  preexec_fn=lambda: signal.signal(signal.SIGINT, signal.SIG_DFL))
        self.addCleanup(self.stop, runner)
        said = []
        for line in runner.stderr:
            said.append(line)
            if "waiting." in line:
                break
        self.assertIn("waiting.", "".join(said))
        # FileLock.take publishes the file with only a pid before write() fills it in, and waiting_runs counts that
        # state (test_a_marker_mid_rewrite_still_counts_by_its_name), so poll until the record is whole.
        deadline = time.monotonic() + 10
        found = []
        while time.monotonic() < deadline:
            found = heavy.hostload.waiting_runs(self.folder)
            if [w["pid"] for w in found] == [runner.pid] and found[0]["cmd"] and found[0]["where"]:
                break
            time.sleep(0.05)
        self.assertEqual([w["pid"] for w in found], [runner.pid])
        self.assertEqual(found[0]["cmd"], " ".join(command))
        self.assertTrue(found[0]["where"].startswith("a slot on "), found[0])
        return runner

    def runs(self):
        return [n for n in os.listdir(self.folder) if n.startswith("run-")]

    def test_a_run_that_starts_leaves_none(self):
        runner = self.start("true")
        self.stop(self.holder)
        runner.stderr.read()
        self.assertEqual(runner.wait(timeout=30), 0)
        self.assertEqual(self.runs(), [])

    def test_term_leaves_none_and_still_ends_heavy(self):
        runner = self.start("true")
        runner.send_signal(signal.SIGTERM)
        self.assertEqual(runner.wait(timeout=10), -signal.SIGTERM, "the signal still ends heavy as before")
        self.assertEqual(self.runs(), [])

    def test_int_leaves_none(self):
        runner = self.start("true")
        runner.send_signal(signal.SIGINT)
        self.assertEqual(runner.wait(timeout=10), 130)
        self.assertEqual(self.runs(), [])

    def test_a_killed_run_is_not_counted(self):
        runner = self.start("true")
        runner.kill()
        runner.wait(timeout=10)
        self.assertEqual(len(self.runs()), 1, "SIGKILL runs no cleanup")
        self.assertEqual(heavy.hostload.waiting_runs(self.folder), [])


# A real heavy with its waits cut short: argv is POLL, LINE_FRESH, the gate, then heavy's own arguments. With "gated" the
# Mac's memory gate is closed, so its slot math gives one job at a time to runs that can't go elsewhere.
QUICK_HEAVY = """
import importlib.machinery, importlib.util, sys
loader = importlib.machinery.SourceFileLoader("heavy", sys.argv[1])
heavy = importlib.util.module_from_spec(importlib.util.spec_from_loader("heavy", loader))
loader.exec_module(heavy)
heavy.POLL, heavy.LINE_FRESH, heavy.JITTER = float(sys.argv[2]), float(sys.argv[3]), (0.0, 0.0)
heavy.hostload.this_mac = lambda: "Server"
heavy.hostload.saver_state = lambda mac=None, **_kw: None
if sys.argv[4] == "gated":
    heavy.hostload.resources = lambda *_a, **_k: {"slots_used": heavy.hostload.slots_in_use(heavy.SLOT_DIR)[0], "land_free": True,
                                            "mem_gate": "swap at 37 GB", "room": 0}
sys.exit(heavy.run_main(sys.argv[5:]))
"""


class SlotLine(Alone):
    """Runs waiting for a numbered slot here start in the order they came: each keeps a line-<ns>-<pid>.wait file."""

    def setUp(self):
        self.folder = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, self.folder, True)
        self.said = []
        heavy.hostload.LAND[0] = False
        self.addCleanup(heavy.PLACED.clear)

    def slots(self, count=1, **kw):
        kw = dict({"held": list, "saver": lambda: None, "out": self.said.append, "land": False}, **kw)
        slots = heavy.Slots(count, self.folder, **kw)
        self.addCleanup(slots.release)
        return slots

    def line(self):
        return sorted(n for n in os.listdir(self.folder) if n.startswith("line-"))

    def waiter(self, age, pid=None, tried=0.0, body=None):
        """Another run's place: it came age seconds ago and last tried for a slot tried seconds ago."""
        path = os.path.join(self.folder, f"line-{time.time_ns() - int(age * 1e9):020d}-{pid or os.getppid()}.wait")
        lock = heavy.FileLock(path)
        self.assertTrue(lock.take())
        self.addCleanup(lock.release)
        if body is not None:
            os.pwrite(lock.fd, body.encode().ljust(48), 0)
        os.utime(path, (time.time() - tried,) * 2)
        return lock

    # 1: the oldest first

    def test_a_newcomer_yields_the_free_slot_to_an_earlier_run(self):
        earlier = self.waiter(300)
        newcomer = self.slots()
        self.assertIsNone(newcomer.take())
        self.assertEqual(newcomer.why, f"yielding to an earlier run (pid {os.getppid()}) waiting for 5 min, which goes first")
        self.assertEqual(len(self.line()), 2, "and gets in line itself")
        os.unlink(earlier.path)
        earlier.release()
        self.assertEqual(newcomer.take(), 1)
        self.assertEqual(self.line(), [])

    def test_moving_keeps_the_time_already_spent_waiting(self):
        self.waiter(120)
        make = heavy.Slots
        with mock.patch.object(heavy, "slot_count", return_value=1), \
                mock.patch.object(heavy, "Slots", side_effect=lambda n: make(n, self.folder, held=list, saver=lambda: None)):
            moved = heavy.receiving_slots({"waiting_since_ns": time.time_ns() - 300 * 10**9}, "worker")
            self.assertEqual(moved.take(), 1)
            moved.release()
            now = time.time_ns()
            for age in (None, -1, "300000", 1e20, now + 10**12, now - 15 * 10**9):
                with self.subTest(age=age):
                    later = heavy.receiving_slots({"waiting_since_ns": age} if age is not None else {}, "worker")
                    self.assertIsNone(later.take())
                    later.release()

    def test_a_newcomer_takes_a_slot_only_past_one_for_each_earlier_run(self):
        self.waiter(300)
        self.waiter(200)
        two = self.slots(count=2)
        self.assertIsNone(two.take(), "two free slots, two earlier runs")
        self.assertIn("and 1 more) waiting for 5 min, which go first", two.why)
        self.assertEqual(self.slots(count=3).take(), 1, "three free slots, two earlier runs")

    def test_a_later_run_never_holds_back_an_earlier_one(self):
        holder = self.slots()
        self.assertEqual(holder.take(), 1)
        first = self.slots()
        self.assertIsNone(first.take())
        self.assertIsNone(first.why, "a full Mac says its slots are held, as before")
        self.waiter(-1)
        holder.release()
        self.assertEqual(first.take(), 1)

    def test_the_waiting_line_names_the_yield(self):
        self.waiter(120)
        slots, clock, said = self.slots(), Clock(), []
        with mock.patch.object(heavy, "WAIT", heavy.WaitMarker(self.folder)):
            tries = iter([None, None, 1])
            real = slots.take
            slots.take = lambda: real() if next(tries) is None else 1
            heavy.place("here", lambda _c: snap("here"), slots, sleep=clock.sleep, clock=clock, jitter=lambda: 0.0,
                        out=said.append)
        self.assertIn(f"yielding to an earlier run (pid {os.getppid()}) waiting for 2 min, which goes first; waiting.", said)

    def test_a_run_that_first_waited_for_a_worker_keeps_that_wait(self):
        marker = heavy.WaitMarker(self.folder)
        marker.arm("make")
        self.addCleanup(marker.end)
        marker.begin("a worker")
        self.waiter(-1)  # came after that wait began
        with mock.patch.object(heavy, "WAIT", marker):
            time.sleep(1.1)
            self.assertEqual(self.slots().take(), 1)

    # 2: land-queue jobs

    def test_a_land_job_passes_every_waiting_run(self):
        self.waiter(300)
        land = self.slots(land=True)
        self.assertEqual(land.take(), 1)
        self.assertEqual(len(self.line()), 1, "only the waiting run's own place")

    def test_free_slots_go_to_land_jobs_then_to_earlier_runs(self):
        self.waiter(300)
        land = heavy.FileLock(os.path.join(self.folder, f"land-{time.time_ns():020d}-1.wait"))
        self.assertTrue(land.take())
        self.addCleanup(land.release)
        one = self.slots()
        self.assertIsNone(one.take())
        self.assertIn("yielding to a land-queue job (pid 1)", one.why)
        two = self.slots(count=2)
        self.assertIsNone(two.take(), "one is the land job's and one the earlier run's")
        self.assertIn("yielding to an earlier run", two.why)
        self.assertEqual(self.slots(count=3).take(), 1)

    def test_a_waiting_land_job_has_no_place_in_the_other_line(self):
        self.assertEqual(self.slots().take(), 1)
        self.slots(land=True).take()
        land = self.slots(land=True)
        self.assertIsNone(land.take())
        self.assertEqual(self.line(), [])

    # 3: a place that can't be used never holds others back

    def test_a_run_that_stopped_trying_holds_nobody_back(self):
        for tried in (heavy.LINE_FRESH + 5, -heavy.LINE_FRESH - 5):  # -: the clock went back since
            with self.subTest(tried=tried):
                place = self.waiter(300, tried=tried)
                newcomer = self.slots()
                self.assertEqual(newcomer.take(), 1)
                self.assertTrue(os.path.exists(place.path), "its run is alive and may try again")
                newcomer.release()
                os.utime(place.path)
                self.assertIsNone(self.slots().take(), "once it tries again it has its place back")
                os.unlink(place.path)
                place.release()

    def test_the_limit_has_room_for_a_slow_poll(self):
        slowest = heavy.POLL + heavy.hostload.SSH_TIMEOUT * 2 + 3 + heavy.hostload.CONNECT_SECS + heavy.JITTER[1]
        self.assertGreater(heavy.LINE_FRESH, slowest)
        self.assertLessEqual(heavy.LINE_FRESH, 60)

    def test_a_dead_runs_place_is_removed(self):
        place = self.waiter(300)
        place.release()
        self.assertEqual(self.slots().take(), 1)
        self.assertFalse(os.path.exists(place.path))

    def test_a_run_that_cant_start_here_gives_up_its_place_and_gets_it_back(self):
        plain = [{"pid": 1, "what": "a bench"}]
        exclusive = [dict(plain[0], exclusive=True)]
        cases = ["ui hold", "exclusive hold", "elsewhere"]
        for case in cases:
            with self.subTest(case):
                now = {"held": [], "saver": None}
                holder = self.slots()
                self.assertEqual(holder.take(), 1)
                slots = self.slots(held=lambda: now["held"], saver=lambda: now["saver"], ui=case == "ui hold")
                self.assertIsNone(slots.take())
                name = self.line()
                self.assertEqual(len(name), 1)
                if case == "saver":
                    now["saver"] = OUT
                elif case == "elsewhere":
                    slots.elsewhere = "rented"
                else:
                    now["held"] = plain if case == "ui hold" else exclusive
                self.assertIsNone(slots.take())
                self.assertEqual(self.line(), [])
                now.update(held=[], saver=None)
                slots.elsewhere = None
                self.assertIsNone(slots.take())
                self.assertEqual(self.line(), name, "back where it was, by when it came")
                slots.release()
                holder.release()

    def test_a_gated_mac_keeps_no_place_for_a_run_it_wont_start(self):
        reading = {"slots_used": 1, "land_free": True, "mem_gate": "swap at 37 GB", "room": 0}
        saved = heavy.GATE_OPEN[0]
        self.addCleanup(heavy.GATE_OPEN.__setitem__, 0, saved)
        self.assertEqual(self.slots().take(), 1)
        with mock.patch.object(heavy.hostload, "resources", lambda *_a, **_k: reading):
            slots = self.slots(count=heavy.slot_count("Server", {}))
            heavy.GATE_OPEN[0] = True
            self.assertIsNone(slots.take())
            self.assertEqual(len(self.line()), 1, "it runs here once the slot frees")
            heavy.GATE_OPEN[0] = False
            self.assertIsNone(slots.take())
            self.assertEqual(self.line(), [], "it waits for another Mac or the gate, not for a slot")
            reading.pop("mem_gate")
            reading["worker_capped"] = True
            self.assertIsNone(slots.take())
            self.assertEqual(len(self.line()), 1, "the worker load cap still runs one at a time")

    def test_a_run_whose_own_count_is_full_holds_nobody_back(self):
        self.assertEqual(self.slots(count=3).take(), 1)
        self.assertEqual(self.slots(count=3).take(), 2)
        self.waiter(300, body='{"count": 1, "fixed": true}')  # HEAVY_SLOTS=1: the third slot isn't for it
        self.assertEqual(self.slots(count=3).take(), 3)

    def test_the_slot_maths_waiters_count_when_the_mac_grows(self):
        self.assertEqual(self.slots().take(), 1)
        self.waiter(300, body='{"count": 1, "fixed": false}')
        grown = self.slots(count=lambda: 2)
        self.assertIsNone(grown.take(), "the earlier run sees the second slot at its next try too")

    def test_a_wait_for_a_worker_keeps_no_place(self):
        self.assertEqual(self.slots().take(), 1)
        slots = self.slots()
        self.assertIsNone(slots.take())  # main()'s light_here try
        clock, seen = Clock(), []

        def sleep(seconds):
            seen.append(self.line())
            clock.sleep(seconds)
        found = [snap("wait"), snap("there")]
        heavy.place("auto", lambda _c: found.pop(0) if len(found) > 1 else found[0], slots, sleep=sleep, clock=clock,
                    jitter=lambda: 0.0, out=self.said.append)
        self.assertEqual(seen[0], [])

    # 4: no file left behind

    def test_a_run_that_moves_or_goes_express_or_fails_leaves_the_line(self):
        self.assertEqual(self.slots().take(), 1)

        class Free:
            def take(self):
                return True
        for case in ("there", "express", "gave up", "error"):
            with self.subTest(case):
                slots, clock = self.slots(), Clock()
                self.assertIsNone(slots.take())
                self.assertEqual(len(self.line()), 1)
                broken = mock.Mock(side_effect=RuntimeError("boom"))
                try:
                    where, _ = heavy.place("auto" if case == "there" else "here",
                                           broken if case == "error" else lambda _c: snap("there" if case == "there" else "here"),
                                           slots, sleep=clock.sleep, clock=clock, jitter=lambda: 0.0, out=self.said.append,
                                           express=Free() if case == "express" else None,
                                           give_up=(lambda _s, _w: "over") if case == "gave up" else None)
                    self.assertEqual(where, case)
                except RuntimeError:
                    self.assertEqual(case, "error")
                self.assertEqual(self.line(), [])

    def test_a_signal_after_leaving_and_rejoining_is_passed_on_once(self):
        """The place and the wait marker each put a handler in front of INT; one that leaves and comes back under the
        other must not pass the signal round in a ring."""
        # A suite started in the background has INT ignored, and then neither catches it.
        self.addCleanup(signal.signal, signal.SIGINT, signal.signal(signal.SIGINT, signal.default_int_handler))
        held = []
        self.assertEqual(self.slots().take(), 1)
        slots = self.slots(held=lambda: held, ui=True)
        marker = heavy.WaitMarker(self.folder)
        marker.arm("make")
        self.addCleanup(marker.end)
        self.assertIsNone(slots.take())
        marker.begin("a slot on this Mac")
        held.append({"pid": 1, "what": "a bench"})
        self.assertIsNone(slots.take())
        held.clear()
        self.assertIsNone(slots.take())
        self.assertEqual(len(self.line()), 1)
        with self.assertRaises(KeyboardInterrupt):
            os.kill(os.getpid(), signal.SIGINT)
            time.sleep(1)
        self.assertEqual([n for n in os.listdir(self.folder) if n.endswith(".wait")], [])
        marker.end()
        slots.release()
        self.assertEqual(signal.getsignal(signal.SIGINT), signal.default_int_handler)

    # 6: older copies beside this one

    def test_older_readers_pass_the_line_by(self):
        self.waiter(300)
        name = self.line()[0]
        self.assertIsNone(heavy.LAND_WAIT.fullmatch(name))
        self.assertIsNone(heavy.hostload.RUN_WAIT.fullmatch(name))
        self.assertEqual(heavy.land_waiting(self.folder), [])
        self.assertEqual(heavy.hostload.waiting_runs(self.folder), [])
        self.assertEqual(heavy.hostload.slot_holders(self.folder), [])
        marker = heavy.WaitMarker(self.folder)
        marker.arm("make")
        self.addCleanup(marker.end)
        marker.begin("a slot on this Mac")
        self.assertEqual(self.line(), [name], "a new run marker's prune leaves it")

    # 7: an error in the line never stops a run

    def test_an_error_reading_the_line_leaves_the_race(self):
        self.waiter(300)
        with mock.patch.object(heavy, "line_waiting", side_effect=RuntimeError("boom")):
            self.assertEqual(self.slots().take(), 1)

    def test_an_odd_file_in_the_line_stops_nobody(self):
        os.mkfifo(os.path.join(self.folder, f"line-{1:020d}-1.wait"))
        os.symlink("/etc/hosts", os.path.join(self.folder, f"line-{2:020d}-1.wait"))
        os.mkdir(os.path.join(self.folder, f"line-{3:020d}-1.wait"))
        self.assertEqual(self.slots().take(), 1)
        for body in ("[]", "{", '{"count": "x"}', "7"):
            with self.subTest(body):
                place = self.waiter(300, body=body)
                self.assertIsNone(self.slots().take(), "a place it can't read whole still counts")
                os.unlink(place.path)
                place.release()

    def test_a_run_that_cant_write_its_place_still_waits_and_starts(self):
        holder, slots = self.slots(), self.slots()
        self.assertEqual(holder.take(), 1)
        real = os.open

        def full(path, *args, **kw):
            if os.path.basename(str(path)).startswith("line-"):
                raise OSError(28, "No space left on device")
            return real(path, *args, **kw)
        with mock.patch.object(heavy.os, "open", full):
            self.assertIsNone(slots.take())
            self.assertEqual(self.line(), [])
            holder.release()
            self.assertEqual(slots.take(), 1)


class SlotLineLive(Alone):
    """Real heavies in a temporary slot folder whose one slot is held, waiting side by side."""

    def setUp(self):
        self.folder, self.work = tempfile.mkdtemp(), tempfile.mkdtemp()
        scratch = [self.folder, self.work] + [tempfile.mkdtemp() for _ in range(3)]
        for folder in scratch:
            self.addCleanup(shutil.rmtree, folder, True)
        self.env = dict(os.environ, HEAVY_SLOTS="1", MAC_LOAD_SLOT_DIR=self.folder, MAC_LOAD_PLACEMENTS=scratch[2],
                        MAC_LOAD_EXPRESS=scratch[3], MAC_LOAD_HOLD_DIR=scratch[4])
        # Earlier tests in this process leave the run marker live, and a newcomer here would count as waiting since then.
        fresh = mock.patch.object(heavy, "WAIT", heavy.WaitMarker(self.folder))
        fresh.start()
        self.addCleanup(fresh.stop)
        self.log = os.path.join(self.work, "started")
        self.slot = heavy.FileLock(os.path.join(self.folder, "slot1.lock"))
        self.assertTrue(self.slot.take())
        self.addCleanup(self.slot.release)

    def stop(self, runner):
        if runner.poll() is None:
            runner.kill()
        runner.wait()
        runner.stderr.close()

    def start(self, name, poll=0.1, fresh=30.0, gate="open"):
        """A heavy that waits for the slot, then writes name to the log. Returns once it says it waits."""
        env = dict(self.env)
        if gate == "gated":
            env.pop("HEAVY_SLOTS")
        runner = subprocess.Popen([sys.executable, "-c", QUICK_HEAVY, os.path.join(ROOT, "heavy"), str(poll), str(fresh), gate,
                                   "--here", "--", "sh", "-c", f"echo {name} >> {shlex.quote(self.log)}"],
                                  env=env, cwd=self.work, stderr=subprocess.PIPE, stdin=subprocess.DEVNULL, text=True,
                                  # nohup or a background shell starts the suite with these ignored, and a child keeps that
                                  preexec_fn=lambda: [signal.signal(sig, signal.SIG_DFL) for sig in (signal.SIGINT, signal.SIGHUP)])
        self.addCleanup(self.stop, runner)
        said = []
        for line in runner.stderr:
            said.append(line)
            if "waiting." in line:
                break
        self.assertIn("waiting.", "".join(said))
        return runner

    def newcomer(self, count=1):
        slots = heavy.Slots(count, self.folder, held=list, saver=lambda: None, out=lambda _t: None, land=False)
        self.addCleanup(slots.release)
        return slots

    def files(self):
        return sorted(n for n in os.listdir(self.folder) if n.endswith(".wait"))

    def in_order(self, gate):
        # The later a run comes the faster it polls, so a race goes to the last one.
        runners = [self.start(name, poll, gate=gate) for name, poll in (("a", 0.8), ("b", 0.5), ("c", 0.3), ("d", 0.05))]
        self.slot.release()
        for runner in runners:
            self.assertEqual(runner.wait(timeout=60), 0)
        self.assertEqual(read(self.log).split(), ["a", "b", "c", "d"])
        self.assertEqual(self.files(), [])

    def test_waiting_runs_start_in_the_order_they_came(self):
        self.in_order("open")

    def test_a_gated_macs_waiting_runs_start_in_the_order_they_came(self):
        self.in_order("gated")

    def test_newcomers_never_pass_a_waiting_run(self):
        runner = self.start("a", poll=30)
        self.slot.release()
        newcomer = self.newcomer()
        self.assertIsNone(newcomer.take(), "the slot is free, and the run between two tries is first")
        self.assertIn(f"yielding to an earlier run (pid {runner.pid})", newcomer.why)
        self.assertEqual(self.newcomer(count=2).take(), 1, "with a slot to spare it starts")

    def test_a_killed_or_stopped_run_holds_nobody_back_for_long(self):
        killed = self.start("a", poll=30)
        killed.kill()
        killed.wait(timeout=10)
        stopped = self.start("b", poll=0.1)
        self.assertEqual(len([n for n in self.files() if n.startswith("line-")]), 1, "b's try removed the dead run's place")
        turn = heavy.FileLock(os.path.join(self.folder, "take.lock"))
        while not turn.take():
            time.sleep(0.01)
        stopped.send_signal(signal.SIGSTOP)  # never with take.lock in hand, which would stop every try here
        turn.release()
        self.slot.release()
        place, = [os.path.join(self.folder, n) for n in self.files() if n.startswith("line-")]
        os.utime(place)
        newcomer = self.newcomer()
        self.assertIsNone(newcomer.take(), "it tried a moment ago")
        os.utime(place, (time.time() - heavy.LINE_FRESH - 1,) * 2)
        self.assertEqual(newcomer.take(), 1)
        stopped.send_signal(signal.SIGCONT)
        newcomer.release()
        self.assertEqual(stopped.wait(timeout=60), 0, "and it starts later as usual")
        self.assertEqual(read(self.log).split(), ["b"])

    def test_a_signal_ends_a_waiting_run_and_its_place(self):
        for sig, code in ((signal.SIGTERM, -signal.SIGTERM), (signal.SIGHUP, -signal.SIGHUP), (signal.SIGINT, 130)):
            with self.subTest(sig=sig):
                runner = self.start("a", poll=5)
                self.assertEqual(len([n for n in self.files() if n.startswith("line-")]), 1)
                runner.send_signal(sig)
                self.assertEqual(runner.wait(timeout=20), code)
                self.assertEqual(self.files(), [])


class RunsFromOtherMacs(Alone):
    """A run on another Mac asks this one for a slot before it is sent. What it says can arrive late or out of order."""

    def setUp(self):
        self.folder = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, self.folder, True)
        self.addCleanup(heavy.PLACED.pop, "edit", None)

    def says(self, token, how, n, project="shop"):
        slots = heavy.Slots(1, self.folder, held=list, saver=lambda: None, out=lambda _text: None, land=False)
        slots.who, slots.token, slots.arrived = heavy.Who(project), token * 16, heavy.time.time_ns()
        return slots.admit("Desk", how, n)[0]

    def files(self):
        return [name for name in os.listdir(self.folder) if name.startswith("ask-")]

    def test_one_free_slot_is_one_runs(self):
        self.assertEqual([self.says("a", "ask", 1), self.says("b", "ask", 1, "till")], [True, False])
        self.says("a", "leave", 2)
        self.assertTrue(self.says("b", "ask", 2, "till"))

    def test_a_late_word_holds_no_slot(self):
        self.assertTrue(self.says("a", "ask", 1))
        self.says("a", "leave", 3)
        self.assertEqual((self.says("a", "ask", 2), self.files()), (False, []))
        self.assertTrue(self.says("b", "ask", 1, "till"))

    def test_the_first_word_says_when_it_started_waiting(self):
        self.assertTrue(self.says("a", "ask", 1))
        first = self.files()
        self.assertTrue(self.says("a", "ask", 2))
        self.assertEqual(self.files(), first)




def gone(pattern, within=5.0):
    deadline = time.monotonic() + within
    while time.monotonic() < deadline:
        if subprocess.run(["pgrep", "-f", pattern], capture_output=True).returncode != 0:
            return True
        time.sleep(0.2)
    return False



class BusyByCpu(unittest.TestCase):
    """CPU saturation on the daily Mac and load limits on workers."""

    def worker(self, **kw):
        r = {"cores": 10, "free_cores": 2.4, "free_gb": 20.0, "slots_used": 1, "slot_weights": [0.5],
             "per_core": 6.4, "cpu_busy": 0.76, "pressure": 1}
        r.update(kw)
        return heavy.hostload.slot_math(r, "Server")

    @mock.patch.dict(heavy.hostload.MACS, {"Server": dict(heavy.hostload.MACS["Server"], min_slots=2, max_slots=5, extra_job_gb=None)})  # its slots before 2026-11-30
    def test_worker_cap_protects_sessions_even_with_idle_cpu(self):
        r = self.worker()
        self.assertEqual((r["overloaded"], r["room"], r["room_any"]), (True, 0, 0))
        self.assertIn("worker load cap", heavy.hostload.mac_line("Server", r))
        self.assertGreaterEqual(self.worker(per_core=3.99)["room"], 1)
        self.assertEqual(self.worker(per_core=4.0)["room"], 0)

    @mock.patch.dict(heavy.hostload.MACS, {"Server": dict(heavy.hostload.MACS["Server"], min_slots=2, max_slots=5, extra_job_gb=None)})
    def test_a_worker_whose_burst_is_over_takes_one_job_at_a_time(self):
        h = heavy.hostload
        over = dict(per_core=4.8, one_per_core=0.3, cpu_busy=0.09, free_cores=9.0, free_gb=60.0)
        r = self.worker(**over)
        self.assertEqual((r["settled"], r["worker_capped"], r["overloaded"], r["room"]), (True, False, False, 1))
        self.assertTrue(h.takes_now("Server", r))
        self.assertNotIn("load cap", h.mac_line("Server", r))
        self.assertEqual(self.worker(**over, slots_recent=1)["room"], 0, "the job that just started shows no load yet")
        self.assertFalse(self.worker(**dict(over, per_core=11.0))["overloaded"], "the five-minute load alone is still high")
        for still in ({"one_per_core": 2.0}, {"cpu_busy": 0.5}, {"cpu_busy": None}, {"one_per_core": None}):
            r = self.worker(**dict(over, **still))
            self.assertEqual((r["settled"], r["worker_capped"], r["room"]), (False, True, 0), still)
        self.assertEqual(self.worker(**over, ram_gb=400)["room"], 0, "its memory gate still closes it")
        self.assertFalse(self.worker(**dict(over, per_core=3.0))["settled"], "a Mac under the cap keeps all its room")

    @mock.patch.dict(heavy.hostload.MACS, {"Server": dict(heavy.hostload.MACS["Server"], min_slots=2, max_slots=5, extra_job_gb=None)})
    def test_a_load_of_background_work_takes_one_job_at_a_time(self):
        over = dict(per_core=6.4, one_per_core=7.0, cpu_busy=0.76, free_cores=9.0, free_gb=60.0, ordinary_ready=39)
        r = self.worker(**over)
        self.assertEqual((r["gives_way"], r["worker_capped"], r["overloaded"], r["room"]), (True, False, False, 1))
        self.assertEqual(self.worker(**over, slots_recent=1)["room"], 0, "one new job each RECENT seconds")
        self.assertEqual(self.worker(**over, ram_gb=400)["room"], 0, "its memory gate still closes it")
        for shut in ({"ordinary_ready": 40}, {"ordinary_ready": None}, {"cpu_busy": 0.9}, {"cpu_busy": None}, {"per_core": 10.0}):
            r = self.worker(**dict(over, **shut))
            self.assertEqual((r["gives_way"], r["worker_capped"], r["room"]), (False, True, 0), shut)
        del over["ordinary_ready"]
        self.assertTrue(self.worker(**over)["worker_capped"], "a reading without the count keeps the cap")

    def test_the_background_trial_counts_nothing_until_it_is_on(self):
        h = heavy.hostload
        start, end = 1700000000, 1700086400
        cores = os.cpu_count() or 1
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)

        def renew(start, at):
            open(h.trial_lease(start), "w").close()
            os.utime(h.trial_lease(start), (at, at))

        def read(trial, load=6.0, mac="Server"):
            with mock.patch.object(h, "BACKGROUND_TRIAL", trial), mock.patch.object(h, "ordinary_ready", return_value=1) as count, \
                    mock.patch.object(h.os, "getloadavg", return_value=(load * cores,) * 3):
                return h.resources(mac, power=False).get("ordinary_ready"), count.call_count
        with mock.patch.object(h, "STATE", folder.name):
            with mock.patch.object(h, "BACKGROUND_TRIAL", (start, end)):
                for at, on in ((start - 1, False), (start, True), (end - 1, True), (end, False)):
                    renew(start, at)
                    self.assertEqual(h.background_trial(at), on, at)
                self.assertFalse(h.background_trial(end - 1 - h.TRIAL_LEASE), "renewed by a clock far ahead")
            now = time.time()
            self.assertEqual(read(None), (None, 0))
            on = (now - 1, now + 600)
            self.assertEqual(read(on), (None, 0), "nothing has turned it on here")
            renew(on[0] - 5, now)
            self.assertEqual(read(on), (None, 0), "another trial's lease")
            renew(on[0], now - h.TRIAL_LEASE - 1)
            self.assertEqual(read(on), (None, 0), "nobody renewed it")
            renew(on[0], now)
            self.assertEqual(read(on), (1, 1))
            self.assertEqual(read(on, load=1.0), (None, 0), "a Mac under its cap pays for no count")
            self.assertEqual(read(on, mac="Laptop"), (None, 0), "the daily Mac keeps its own rule")
            for other in ((now - 9, now - 1), (now + 60, now + 90)):
                renew(other[0], now)
                self.assertEqual(read(other), (None, 0), "outside its hours")

    def test_ordinary_ready_takes_the_higher_of_two_counts_a_few_seconds_apart(self):
        h = heavy.hostload
        with tempfile.TemporaryDirectory() as d:
            path = os.path.join(d, "ready.json")
            took = []

            def at(now, n):
                return h.ordinary_ready(path, lambda: now, lambda: (took.append(now), (n, 9))[1])
            self.assertIsNone(at(100.0, 50), "one count opens nothing")
            self.assertIsNone(at(102.0, 1), "a shared count is no second one")
            self.assertEqual(at(106.0, 20), 50)
            self.assertEqual(at(108.0, 1), 50)
            self.assertEqual(at(112.0, 30), 30)
            self.assertEqual(took, [100.0, 106.0, 112.0])
            self.assertIsNone(at(118.0, None), "a count that failed is unknown")
            self.assertIsNone(at(200.0, 2), "the count before is too old to pair")
            with open(os.path.join(d, "ready.lock")) as held:
                h.fcntl.flock(held, h.fcntl.LOCK_EX)
                self.assertIsNone(at(206.0, 2), "another is counting")
            with open(path, "w") as f:
                f.write("{broken")
            self.assertIsNone(at(207.0, 3))
            self.assertEqual(at(213.0, 4), 4)

    def test_a_slow_count_is_dated_by_its_end(self):
        h = heavy.hostload
        with tempfile.TemporaryDirectory() as d:
            path, clock = os.path.join(d, "ready.json"), [100.0]

            def slow():
                clock[0] += 8.0
                return 2, 0
            self.assertIsNone(h.ordinary_ready(path, lambda: clock[0], slow))
            clock[0] += 1.0
            self.assertIsNone(h.ordinary_ready(path, lambda: clock[0], self.fail), "one second after the first ended is the same lull")
            clock[0] += 5.0
            self.assertEqual(h.ordinary_ready(path, lambda: clock[0], slow), 2)

    def test_a_count_that_outlasts_the_trial_opens_nothing(self):
        h, cores = heavy.hostload, os.cpu_count() or 1
        with mock.patch.object(h, "background_trial", side_effect=[True, False]), mock.patch.object(h, "ordinary_ready", return_value=1), \
                mock.patch.object(h.os, "getloadavg", return_value=(6.0 * cores,) * 3):
            self.assertNotIn("ordinary_ready", h.resources("Server", power=False))

    def test_what_rises_while_the_threads_are_counted_keeps_the_cap(self):
        h, cores = heavy.hostload, os.cpu_count() or 1
        for load, idle, shut in ((6.0, 0.5, False), (11.0, 0.5, True), (6.0, 0.05, True)):
            live = {"load": 6.0, "idle": 0.5}

            def count():
                live.update(load=load, idle=idle)
                return 1
            with mock.patch.object(h, "background_trial", return_value=True), mock.patch.object(h, "ordinary_ready", count), \
                    mock.patch.object(h, "cpu_sample", lambda: {"idle": live["idle"], "saturated": None}), \
                    mock.patch.object(h.os, "getloadavg", lambda: (live["load"] * cores,) * 3):
                r = h.resources("Server", power=False)
            self.assertEqual((r["gives_way"], r["worker_capped"]), (not shut, shut), (load, idle))

    def test_a_settled_reading_opens_no_daily_mac(self):
        r = heavy.hostload.slot_math({"cores": 18, "free_cores": 12.0, "free_gb": 60.0, "per_core": 4.8, "one_per_core": 0.3,
                                      "cpu_busy": 0.1, "slots_used": 0}, "Laptop")
        self.assertEqual((r["settled"], r["room"]), (False, 0))

    def test_worker_cap_closes_remote_and_reserved_slots(self):
        h = heavy.hostload
        with mock.patch.dict(h.MACS, {"W": {"role": "worker", "min_slots": 4, "max_slots": 4}}), \
                mock.patch.object(h, "LAND", [True]):
            for used, land_free in ((2, True), (1, False), (0, True)):
                r = math("W", per_core=5.1, cpu_busy=0.72, used=used, land_free=land_free)
                self.assertFalse(h.takes_now("W", r))
                self.assertIn("worker load cap", h.refusal({}, r))
                with mock.patch.object(h, "resources", return_value=r):
                    counter = heavy.slot_count("W", {})
                    self.assertEqual(counter(), max(1, used) - int(not land_free))
                    self.assertTrue(counter.gate)
            self.assertTrue(h.takes_now("W", math("W", per_core=3.9, cpu_busy=0.72)))

    def test_saturated_cores_at_busy_load_have_none(self):
        r = self.worker(cpu_busy=0.97, free_cores=0.3)
        self.assertEqual((r["overloaded"], r["room"]), (True, 0))
        self.assertIn("no room for more while over 4 per core with its cores busy",
                      heavy.hostload.mac_line("Server", r))

    def test_saturated_cores_under_busy_load_still_take_work(self):
        self.assertFalse(self.worker(cpu_busy=0.99, per_core=2.5)["overloaded"])

    def test_runaway_load_counts_whatever_the_cpu_reads(self):
        self.assertTrue(self.worker(per_core=12.0, cpu_busy=0.7)["overloaded"])

    def test_short_memory_leaves_no_room_without_counting_as_overloaded(self):
        r = self.worker(free_gb=6.0, per_core=3.0)
        self.assertEqual((r["overloaded"], r["room"]), (False, 0))

    def test_a_reading_without_cpu_busy_reads_load_as_before(self):
        r = self.worker(cpu_busy=None)
        self.assertEqual((r["overloaded"], r["room"]), (True, 0))
        self.assertFalse(heavy.hostload.overloaded({"per_core": 3.9}))

    @mock.patch.object(heavy.hostload, "takes_builds", lambda mac: True)  # "Server" stands in for any worker here
    @mock.patch.dict(heavy.hostload.MACS, {"Server": dict(heavy.hostload.MACS["Server"], min_slots=2, max_slots=5, extra_job_gb=None)})  # its slots before 2026-11-30
    def test_routing_skips_a_capped_worker_even_when_cores_are_free(self):
        mine = heavy.hostload.slot_math({"cores": 18, "free_cores": 0.0, "free_gb": 30.0, "slots_used": 4,
                                         "slot_weights": [1.0] * 4, "per_core": 5.2, "cpu_busy": 1.0}, "Laptop")
        mine["held"] = []
        worker = dict(self.worker(), held=[])
        self.assertEqual(heavy.hostload.choose_among(mine, {"Server": worker}), ("busy", None),
                         "the worker at 6.4 per core has a quarter of its CPU idle but no room")
        worker_old = {"per_core": 6.4, "held": [], "room": 1}
        self.assertEqual(heavy.hostload.choose_among(mine, {"Server": worker_old}), ("busy", None),
                         "a reading from an older copy, with no cpu_busy, still reads its load")

    def test_ranking_across_two_saturated_macs_uses_load(self):
        """Both candidates' cores are saturated under BUSY, so load per core ranks them and CLEAR_RATIO compares
        load with load: the CPU share never stands in for it."""
        def mac(per_core, cpu, flag=None):
            r = {"cores": 10, "free_cores": 0.5, "free_gb": 30.0, "slots_used": 0, "per_core": per_core,
                 "cpu_busy": cpu, "cpu_saturated": flag, "held": []}
            heavy.hostload.slot_math(r, "Server")
            return r
        mine = mac(6.0, 0.97)
        self.assertTrue(heavy.hostload.overloaded(mine))
        # C read 85% after reaching 90%, so it still counts as saturated: its load, 2.5, ranks it behind B's 2.0.
        self.assertEqual(heavy.hostload.choose_among(mine, {"B": mac(2.0, 0.99), "C": mac(2.5, 0.85, True)}),
                         ("there", "B"), "the lower load wins, though B's CPU is busier")
        self.assertEqual(heavy.hostload.choose_among(mine, {"A": mac(3.5, 0.95)}), ("busy", None),
                         "3.5 per core is over half of 6.0, so the run stays queued")
        self.assertEqual(heavy.hostload.choose_among(mine, {"A": mac(3.5, 0.6)}), ("there", "A"),
                         "cores that aren't saturated clear whatever the load average reads")

    def test_saturation_holds_between_80_and_90_percent_after_reaching_90(self):
        still = heavy.hostload.still_saturated
        self.assertFalse(still(0.85, False))
        self.assertTrue(still(0.92, False))
        self.assertTrue(still(0.85, True))
        self.assertFalse(still(0.79, True))
        # The daily Mac keeps the CPU test at 4 per core. Workers cap even with idle cores.
        for saturated in (True, False):
            r = math("Laptop", per_core=5.1, cpu_busy=0.85, cpu_saturated=saturated)
            self.assertEqual(r["overloaded"], saturated)

    def test_cpu_sample_keeps_saturation_with_the_tick_sample(self):
        folder = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, folder, True)
        path = os.path.join(folder, "ticks.json")
        ticks = [[0, 0, 0, 0]]

        def step(busy, idle, age=5.0):
            """Writes the last sample age seconds back, then reads with busy and idle ticks since it."""
            with open(path) as f:
                saved = __import__("json").load(f)
            saved["ts"] = time.time() - age
            with open(path, "w") as f:
                __import__("json").dump(saved, f)
            before = saved["ticks"]
            now = [before[0] + busy, before[1], before[2] + idle, before[3]]
            ticks[0] = now
            result = heavy.hostload.cpu_sample(path=path, ticks_now=lambda: list(ticks[0]))
            # the next step measures from this one
            with open(path) as f:
                saved = __import__("json").load(f)
            saved.update(ts=time.time(), ticks=now)
            with open(path, "w") as f:
                __import__("json").dump(saved, f)
            return result

        with open(path, "w") as f:
            __import__("json").dump({"ts": time.time() - 5, "ticks": [100, 0, 100, 0], "idle": 0.5}, f)
        self.assertEqual(step(85, 15), {"idle": 0.15, "saturated": False})
        self.assertEqual(step(95, 5), {"idle": 0.05, "saturated": True})
        self.assertEqual(step(85, 15), {"idle": 0.15, "saturated": True}, "85% after 90% stays saturated")
        self.assertEqual(step(75, 25), {"idle": 0.25, "saturated": False})

    def test_a_tick_counter_that_went_backwards_gives_no_reading(self):
        folder = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, folder, True)
        path = os.path.join(folder, "ticks.json")
        with open(path, "w") as f:
            __import__("json").dump({"ts": time.time() - 5, "ticks": [4294967000, 10, 4294960000, 0]}, f)
        result = heavy.hostload.cpu_sample(path=path, ticks_now=lambda: [200, 20, 300, 0])
        self.assertEqual(result, {"idle": None, "saturated": None})
        with open(path) as f:
            self.assertEqual(__import__("json").load(f)["ticks"], [200, 20, 300, 0], "the next window starts here")

    def test_status_line_keeps_the_load_for_people(self):
        line = heavy.hostload.mac_line("Server", self.worker())
        self.assertIn("the worker is at 6.4 per core with 76% of its CPU in use", line)



class Groups(unittest.TestCase):
    def test_term_to_heavy_stops_the_whole_group_here(self):
        mark = f"sleep 31{os.getpid() % 1000:03d}"
        # A real heavy logs its placement, keeps an express history and a saver read, and takes a slot: all in scratch
        # folders, never the real archive, ~/.local/state/mac-load or this Mac's slots.
        logs, express, slots = tempfile.mkdtemp(), tempfile.mkdtemp(), tempfile.mkdtemp()
        for folder in (logs, express, slots):
            self.addCleanup(shutil.rmtree, folder, True)
        runner = subprocess.Popen([sys.executable, os.path.join(ROOT, "heavy"), "--here", "--", "sh", "-c",
                                   f"{mark} & {mark}.5; wait"], stderr=subprocess.PIPE, text=True,
                                  env=dict(os.environ, HEAVY_SLOTS="9", MAC_LOAD_PLACEMENTS=logs,
                                           MAC_LOAD_EXPRESS=express, MAC_LOAD_SLOT_DIR=slots,
                                           MAC_LOAD_SAVER_LAST=heavy.hostload.SAVER_LAST))
        for line in runner.stderr:
            if "slot" in line:
                break
        time.sleep(0.5)
        self.assertFalse(gone(mark, within=0.1))
        runner.send_signal(signal.SIGTERM)
        runner.wait(timeout=10)
        self.assertTrue(gone(mark))

    def test_a_command_past_the_limit_is_stopped_with_its_group(self):
        mark = f"sleep 33{os.getpid() % 1000:03d}"  # it ignores TERM, so only the KILL ends it
        self.addCleanup(lambda: subprocess.run(["pkill", "-9", "-f", mark], capture_output=True))
        with mock.patch.object(heavy, "RUN_LIMIT_GRACE", 0.2), mock.patch.object(heavy, "say") as said:
            code = heavy.run_child(["sh", "-c", f"(trap '' TERM; exec {mark}) & wait"], limit=0.5)
        self.assertEqual(code, heavy.TIMED_OUT)
        self.assertTrue(gone(mark, within=2.0))
        self.assertIn("counts as hung", said.call_args[0][0])

    def test_a_worker_gets_the_grace_after_its_shell_has_exited(self):
        folder = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, folder, True)
        saved = os.path.join(folder, "saved")
        worker = f"trap 'sleep 0.5; touch {q(saved)}; exit' TERM; while :; do sleep 0.05; done"
        with mock.patch.object(heavy, "RUN_LIMIT_GRACE", 5.0), mock.patch.object(heavy, "say"):
            code = heavy.run_child(["sh", "-c", f"sh -c {q(worker)} & trap 'exit 0' TERM; wait"], limit=0.5)
        self.assertEqual(code, heavy.TIMED_OUT)
        self.assertTrue(os.path.exists(saved), "the worker finished its cleanup before any KILL")

    def test_a_command_under_the_limit_keeps_its_exit_code(self):
        self.assertEqual(heavy.run_child(["sh", "-c", "exit 7"], limit=30), 7)

    def test_the_limit_passes_the_longest_run_that_passed_and_skips_land_jobs(self):
        self.assertGreater(heavy.RUN_LIMIT, 173 * 60)
        with mock.patch.object(heavy.hostload, "LAND", [False]):
            self.assertEqual(heavy.run_limit(["npm", "test"]), heavy.RUN_LIMIT)
        with mock.patch.object(heavy.hostload, "LAND", [True]):
            self.assertIsNone(heavy.run_limit(["npm", "test"]))

    def test_remote_command_keeps_its_own_limit(self):
        watch = mock.Mock(lost=threading.Event())
        with mock.patch.object(heavy, "run_child", return_value=7) as child, mock.patch.object(heavy, "LONG_RUNS", ("film",)):
            for command, land, expected in [(["npm", "run", "film"], False, heavy.LONG_LIMIT),
                                            (["npm", "run", "film:changed"], False, heavy.RUN_LIMIT),
                                            (["npm", "run", "film"], True, None)]:
                with self.subTest(command=command, land=land), mock.patch.object(heavy.hostload, "LAND", [land]):
                    self.assertEqual(heavy.run_sent({}, command, ".", watch, {}, {"TEST": "1"}), 7)
                    self.assertEqual(child.call_args.kwargs["limit"], expected)

    def test_a_long_run_gets_its_own_limit(self):
        with mock.patch.object(heavy.hostload, "LAND", [False]), mock.patch.object(heavy, "LONG_RUNS", ("film",)):
            for command in (["npm", "run", "film", "--", "--jobs", "2"], ["npm", "run", "-s", "film"],
                            ["env", "LABEL=nightly run", "npm", "run", "film"]):
                self.assertEqual(heavy.run_limit(command), heavy.LONG_LIMIT, command)
            for command in (["npm", "run", "film:changed"], ["npm", "run", "film again"], ["pytest", "-k", "film"], ["npm", "run"],
                            ["npm", "test", "--", "npm", "run", "film"], ["npm", "run", "test", "film"], ["env"]):
                self.assertEqual(heavy.run_limit(command), heavy.RUN_LIMIT, command)
            with mock.patch.object(heavy, "RUN_LIMIT", float("inf")):
                self.assertIsNone(heavy.run_limit(["npm", "run", "film"]))

    def test_a_child_adopted_after_the_link_dropped_is_killed(self):
        read, write = os.pipe()
        watch = heavy.Watch(fd=read, silence=60, grace=0.1)
        os.close(write)
        self.assertTrue(watch.lost.wait(5))
        time.sleep(0.3)  # past the KILL step
        child = subprocess.Popen(["sleep", "30"], start_new_session=True)
        watch.adopt(child)
        self.assertEqual(child.wait(timeout=5), -signal.SIGKILL)
        os.close(read)
        with self.assertRaises(SystemExit):
            watch.check()


def read(path):
    with open(path) as f:
        return f.read()


def git(cwd, *args):
    return subprocess.run(["git", "-C", cwd, *args], capture_output=True, text=True, check=True).stdout.strip()


class Snapshot(unittest.TestCase):
    def setUp(self):
        self.repo = tempfile.mkdtemp()
        git(self.repo, "init", "-q", "-b", "main")
        git(self.repo, "config", "user.email", "t@example.com")
        git(self.repo, "config", "user.name", "t")
        with open(os.path.join(self.repo, ".gitignore"), "w") as f:
            f.write("ignored/\n.env.local\n")
        for name, text in (("a.txt", "one\n"), ("gone.txt", "bye\n")):
            with open(os.path.join(self.repo, name), "w") as f:
                f.write(text)
        git(self.repo, "add", "-A")
        git(self.repo, "commit", "-qm", "first")

    def tearDown(self):
        shutil.rmtree(self.repo, ignore_errors=True)

    def write(self, name, text):
        path = os.path.join(self.repo, name)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w") as f:
            f.write(text)

    def test_the_base_is_where_the_branch_left_main_as_this_mac_sees_main(self):
        first = heavy.git(self.repo, "rev-parse", "HEAD")
        git(self.repo, "checkout", "-qb", "work")
        self.write("b.txt", "two\n")
        git(self.repo, "add", "-A")
        git(self.repo, "commit", "-qm", "second")
        self.write("c.txt", "uncommitted\n")
        commit, changed = heavy.snapshot_commit(self.repo)
        self.assertTrue(changed)
        self.assertEqual(heavy.sender_base(self.repo, commit, "x"), first)

    def test_a_repository_with_no_main_has_no_base(self):
        git(self.repo, "branch", "-m", "main", "trunk")
        commit, _ = heavy.snapshot_commit(self.repo)
        self.assertEqual(heavy.sender_base(self.repo, commit, "x"), "")
        self.assertEqual(heavy.sender_base(os.path.join(self.repo, "missing"), commit, "x"), "")


    def test_a_sent_command_gets_the_senders_base_and_nothing_else_by_that_name(self):
        base = "ab" * 20
        env = heavy.offloaded_env({"base": base}, {"PATH": "/bin", "MAC_LOAD_BASE": "inherited"})
        self.assertEqual(env, {"PATH": "/bin", "MAC_LOAD_OFFLOADED": "1", "MAC_LOAD_BASE": base})
        for bad in ("", "HEAD", "main", base[:39], base + "0" * 25, base.upper(), base + "\n", "$(id)" + base[5:],
                    None, 7, [base], {"base": base}):
            env = heavy.offloaded_env({"base": bad}, {"MAC_LOAD_BASE": "inherited"})
            self.assertEqual(env, {"MAC_LOAD_OFFLOADED": "1"}, repr(bad))
        self.assertEqual(heavy.offloaded_env({}, {"MAC_LOAD_BASE": "inherited"}), {"MAC_LOAD_OFFLOADED": "1"})
        self.assertEqual(heavy.offloaded_env({"base": "cd" * 32}, {})["MAC_LOAD_BASE"], "cd" * 32)  # a SHA-256 repo

    def test_captures_the_worktree_and_leaves_index_head_and_stash(self):
        self.write("a.txt", "two\n")                  # unstaged change
        self.write("staged.txt", "staged\n")
        git(self.repo, "add", "staged.txt")           # staged new file
        self.write("new/untracked.txt", "new\n")      # untracked, not ignored
        self.write("ignored/big.bin", "x")            # ignored
        self.write(".env.local", "SECRET=1\n")        # ignored local file
        os.remove(os.path.join(self.repo, "gone.txt"))  # deleted, unstaged
        head = git(self.repo, "rev-parse", "HEAD")
        index = git(self.repo, "ls-files", "--stage")
        status = git(self.repo, "status", "--porcelain")
        commit, changed = heavy.snapshot_commit(self.repo, "test")
        self.assertTrue(changed)
        self.assertEqual(git(self.repo, "rev-parse", "HEAD"), head)
        self.assertEqual(git(self.repo, "ls-files", "--stage"), index)
        self.assertEqual(git(self.repo, "status", "--porcelain"), status)
        self.assertEqual(git(self.repo, "stash", "list"), "")
        self.assertEqual(git(self.repo, "rev-parse", f"{commit}^"), head)
        files = set(git(self.repo, "ls-tree", "-r", "--name-only", commit).splitlines())
        self.assertEqual(files, {".gitignore", "a.txt", "staged.txt", "new/untracked.txt"})
        self.assertEqual(git(self.repo, "show", f"{commit}:a.txt"), "two")

    def test_the_same_worktree_gives_the_same_commit(self):
        self.write("a.txt", "three\n")
        first, _ = heavy.snapshot_commit(self.repo, "m")
        time.sleep(1.1)
        second, _ = heavy.snapshot_commit(self.repo, "m")
        self.assertEqual(first, second)

    def tree(self):
        return git(self.repo, "rev-parse", f"{heavy.snapshot_commit(self.repo)[0]}^{{tree}}")

    def test_only_changed_files_are_hashed(self):
        ran, real = [], heavy.git

        def spy(top, *args, **kw):
            if args[0] == "add":
                ran.append(real(top, "diff-files", "--name-only", env=kw["env"]).splitlines())
            return real(top, *args, **kw)
        self.write("a.txt", "changed\n")
        with mock.patch.object(heavy, "git", spy):
            heavy.snapshot_commit(self.repo)
        self.assertEqual(ran, [["a.txt"]], "with no file times in the index, diff-files names every file")

    def test_the_index_it_starts_from_never_changes_what_is_sent(self):
        def from_head(top, path, env):
            heavy.git(top, "read-tree", "HEAD", env=env)

        def same(why):
            sent = self.tree()
            with mock.patch.object(heavy, "start_index", from_head):
                self.assertEqual(sent, self.tree(), why)
            return sent
        self.write("a.txt", "staged\n")
        git(self.repo, "add", "a.txt")
        self.write("a.txt", "later\n")
        self.assertEqual(git(self.repo, "show", f"{same('staged, then changed')}:a.txt"), "later")
        for flag in ("--assume-unchanged", "--skip-worktree"):
            git(self.repo, "update-index", flag, "a.txt")
            self.write("a.txt", f"hidden by {flag}\n")
            self.assertEqual(git(self.repo, "show", f"{same(flag)}:a.txt"), f"hidden by {flag}")
            git(self.repo, "update-index", flag.replace("--", "--no-"), "a.txt")
        git(self.repo, "rm", "-qf", "--cached", "a.txt")
        self.assertEqual(git(self.repo, "show", f"{same('untracked again')}:a.txt"), "hidden by --skip-worktree")
        # Found in review: a staged ignored file, removal or mode went with it.
        self.write(".env.local", "SECRET=1\n")
        git(self.repo, "add", "-f", ".env.local")
        self.assertNotIn(".env.local", git(self.repo, "ls-tree", "-r", "--name-only", same("a staged ignored file")))
        git(self.repo, "config", "core.fileMode", "false")
        git(self.repo, "update-index", "--chmod=+x", "gone.txt")
        self.assertIn("100644", git(self.repo, "ls-tree", same("a staged mode"), "gone.txt"))
        git(self.repo, "rm", "-qf", "--cached", "gone.txt")
        self.write(".gitignore", "ignored/\n.env.local\ngone.txt\n")
        self.assertIn("gone.txt", git(self.repo, "ls-tree", "-r", "--name-only", same("a tracked file now ignored")))

    def test_a_merge_in_progress_sends_the_files_as_they_are(self):
        git(self.repo, "checkout", "-qb", "side")
        self.write("a.txt", "side\n")
        git(self.repo, "commit", "-qam", "side")
        git(self.repo, "checkout", "-q", "main")
        self.write("a.txt", "main\n")
        git(self.repo, "commit", "-qam", "main")
        subprocess.run(["git", "-C", self.repo, "merge", "side"], capture_output=True)
        self.assertIn("a.txt", git(self.repo, "ls-files", "-u"))
        self.write("a.txt", "resolved\n")
        self.assertEqual(git(self.repo, "show", f"{self.tree()}:a.txt"), "resolved")

    def test_a_file_changed_as_the_index_was_written_is_sent(self):
        # Same size and time as its entry, which git trusts only when the index is newer than the file.
        path, index = os.path.join(self.repo, "a.txt"), os.path.join(self.repo, ".git", "index")
        self.write("a.txt", "AAA\n")
        when = 1_700_000_000_000_000_000
        os.utime(path, ns=(when, when))
        git(self.repo, "-c", "core.trustctime=false", "add", "a.txt")
        git(self.repo, "config", "core.trustctime", "false")
        with open(path, "r+") as f:  # in place, so the inode stays
            f.write("BBB\n")
        os.utime(path, ns=(when, when))
        os.utime(index, ns=(when, when))
        self.assertEqual(git(self.repo, "show", f"{self.tree()}:a.txt"), "BBB")

    def test_an_edit_that_puts_its_time_back_is_sent(self):
        # Codex.
        path = os.path.join(self.repo, "a.txt")
        when = 1_700_000_000_000_000_000
        os.utime(path, ns=(when, when))
        for key, value in (("core.trustctime", "false"), ("core.checkStat", "minimal")):
            git(self.repo, "config", key, value)
        git(self.repo, "add", "a.txt")
        time.sleep(1.1)
        with open(path, "r+") as f:
            f.write("two\n")
        os.utime(path, ns=(when, when))
        self.assertEqual(git(self.repo, "status", "--porcelain"), "", "git itself misses it here")
        self.assertEqual(git(self.repo, "show", f"{self.tree()}:a.txt"), "two")

    def test_a_changed_gitattributes_is_applied_to_files_left_alone(self):
        # Codex.
        with open(os.path.join(self.repo, "crlf.txt"), "wb") as f:
            f.write(b"one\r\n")
        self.write("sub/.gitattributes", "*.x -text\n")
        git(self.repo, "-c", "core.autocrlf=false", "add", "-A")
        git(self.repo, "commit", "-qm", "crlf")
        size = lambda: git(self.repo, "cat-file", "-s", f"{self.tree()}:crlf.txt")  # noqa: E731
        self.assertEqual(size(), "5")
        self.write(".gitattributes", "*.txt text\n")
        self.assertEqual(size(), "4", "a new one")
        git(self.repo, "add", ".gitattributes")
        self.assertEqual(size(), "4", "a staged one")

    def test_with_no_index_to_copy_it_starts_from_head(self):
        os.remove(os.path.join(self.repo, ".git", "index"))
        self.assertEqual(self.tree(), git(self.repo, "rev-parse", "HEAD^{tree}"))

    def test_a_clean_tree_is_unchanged(self):
        commit, changed = heavy.snapshot_commit(self.repo)
        self.assertFalse(changed)
        self.assertEqual(git(self.repo, "rev-parse", f"{commit}^{{tree}}"), git(self.repo, "rev-parse", "HEAD^{tree}"))


class Quoting(unittest.TestCase):
    def test_arguments_survive_both_shells(self):
        """The remote script runs through `zsh -lc <quoted>` from the remote login shell. Running it
        through two shells here, with printf in heavy's place, must give back the exact arguments."""
        command = ["npm", "run", "test:swift", "--", "--filter", "it's a \"test\" $HOME `x` ;|&*?"]
        serve = {"mirror": "Library/Caches/mac-load/offload/x/br'anch", "files": {"a": "$(rm -rf ~)"}}
        script = heavy.remote_script(command, serve, node="", heavy="printf '%s\\n'")
        outer = "zsh -c " + shlex.quote(script.replace("/usr/bin/python3 ", ""))
        out = subprocess.run(["zsh", "-c", outer], capture_output=True, text=True, check=True).stdout
        parts = out.split("\n")[:-1]
        self.assertEqual(parts[:2], ["--here", "--serve"])
        self.assertEqual(heavy.json.loads(parts[2]), serve)
        self.assertEqual(parts[3], "--")
        self.assertEqual(parts[4:], command)

    def test_node_prefix_names_the_major(self):
        self.assertIn("node@24", heavy.node_prefix("24"))
        self.assertEqual(heavy.node_prefix(""), "")

    def test_ssh_command_quotes_the_script(self):
        argv = heavy.ssh_command("host", "echo 'a b'", shared=False)
        self.assertEqual(argv[-2], "host")
        self.assertEqual(shlex.split(argv[-1]), ["zsh", "-lc", "echo 'a b'"])
        self.assertIn("ControlPath=none", argv)




class LocalFiles(unittest.TestCase):
    def test_main_clone_first_then_sent_then_removed(self):
        main, mirror = tempfile.mkdtemp(), tempfile.mkdtemp()
        try:
            with open(os.path.join(main, "a.env"), "w") as f:
                f.write("main")
            with open(os.path.join(mirror, "c.env"), "w") as f:
                f.write("stale")
            serve = {"main_clone": main, "local_files": ["a.env", "sub/b.env", "c.env", "../x"], "has": ["a.env"]}
            sent = {"a.env": heavy.base64.b64encode(b"sender").decode(),
                    "sub/b.env": heavy.base64.b64encode(b"sent").decode()}
            heavy.place_local_files(serve, mirror, sent)
            self.assertEqual(read(os.path.join(mirror, "a.env")), "main")
            self.assertEqual(read(os.path.join(mirror, "sub/b.env")), "sent")
            self.assertEqual(os.stat(os.path.join(mirror, "sub/b.env")).st_mode & 0o777, 0o600)
            self.assertFalse(os.path.exists(os.path.join(mirror, "c.env")))
        finally:
            shutil.rmtree(main)
            shutil.rmtree(mirror)


class FakeWatch:
    def __init__(self):
        self.lost, self.child = heavy.threading.Event(), None

    def check(self):
        pass

    def adopt(self, child):
        self.child = child


class Prepare(unittest.TestCase):
    """A copy readies node_modules with the repository's own setup script when it has one."""

    def setUp(self):
        self.mirror = tempfile.mkdtemp()
        self.ran, self.code = [], 0
        self.real = heavy.run_child

        def run_child(argv, cwd=None, stdout=None, **_):
            self.ran.append((argv, cwd))
            if isinstance(stdout, int) and stdout != sys.stderr.fileno():
                os.write(stdout, b"workspace-setup: said this\n")
            return self.code
        heavy.run_child = run_child
        # The npm ci path asks Node its version; a plain ssh shell on the worker has no node on PATH.
        self.real_run = heavy.subprocess.run
        heavy.subprocess.run = lambda *_, **__: subprocess.CompletedProcess([], 0, "v24.0.0\n", "")
        with open(os.path.join(self.mirror, "package-lock.json"), "w") as f:
            f.write("{}")
        os.makedirs(os.path.join(self.mirror, "node_modules"))  # where npm ci's stamp goes

    def tearDown(self):
        heavy.run_child = self.real
        heavy.subprocess.run = self.real_run
        shutil.rmtree(self.mirror)

    def script(self):
        os.makedirs(os.path.join(self.mirror, "scripts"))
        with open(os.path.join(self.mirror, "scripts", "setup.mjs"), "w") as f:
            f.write("")

    def test_the_setup_script_runs_in_place_of_npm_ci(self):
        self.script()
        heavy.prepare({"npm_ci": ["."], "node_setup": "scripts/setup.mjs"}, self.mirror, FakeWatch())
        self.assertEqual(self.ran, [(["nice", "-n", "10", "node", "scripts/setup.mjs"], self.mirror)])

    def test_a_checkout_without_the_script_gets_npm_ci(self):
        heavy.prepare({"npm_ci": ["."], "node_setup": "scripts/setup.mjs"}, self.mirror, FakeWatch())
        self.assertEqual([argv[3:5] for argv, _ in self.ran], [["npm", "ci"]])

    def test_it_says_so_before_any_of_the_projects_scripts(self):
        for serve in ({"npm_ci": ["."]}, {"npm_ci": ["."], "node_setup": "scripts/setup.mjs"}):
            if "node_setup" in serve:
                self.script()
            self.ran.clear()
            heavy.prepare(serve, self.mirror, FakeWatch(), lambda: self.ran.append("begin"))
            self.assertEqual((self.ran[0], len(self.ran)), ("begin", 2))
        self.ran.clear()
        heavy.prepare({"npm_ci": []}, self.mirror, FakeWatch(), lambda: self.ran.append("begin"))
        self.assertEqual(self.ran, [], "nothing to ready, so nothing began")

    def test_npm_ci_runs_inside_the_folder_without_prefix(self):
        heavy.prepare({"npm_ci": ["."]}, self.mirror, FakeWatch())
        argv, cwd = self.ran[0]
        self.assertNotIn("--prefix", argv)
        self.assertEqual(cwd, os.path.normpath(self.mirror))

    def test_a_nested_folders_npm_ci_keeps_its_prefix(self):
        os.makedirs(os.path.join(self.mirror, "app", "node_modules"))
        with open(os.path.join(self.mirror, "app", "package-lock.json"), "w") as f:
            f.write("{}")
        heavy.prepare({"npm_ci": ["app"]}, self.mirror, FakeWatch())
        argv, cwd = self.ran[0]
        self.assertEqual(argv[-2:], ["--prefix", os.path.join(self.mirror, "app")])
        self.assertIsNone(cwd)

    def test_a_sender_that_names_no_script_gets_npm_ci(self):
        self.script()
        heavy.prepare({"npm_ci": ["."]}, self.mirror, FakeWatch())
        self.assertEqual([argv[3:5] for argv, _ in self.ran], [["npm", "ci"]])

    def test_a_script_outside_the_copy_never_runs(self):
        outside = os.path.join(os.path.dirname(self.mirror), "outside-setup.mjs")
        with open(outside, "w") as f:
            f.write("")
        try:
            for name in ("../outside-setup.mjs", outside):
                self.ran.clear()
                heavy.prepare({"npm_ci": [], "node_setup": name}, self.mirror, FakeWatch())
                self.assertEqual(self.ran, [])
        finally:
            os.unlink(outside)

    def test_a_failed_setup_stops_the_run(self):
        self.script()
        self.code = 1
        with self.assertRaises(heavy.OffloadError) as raised:
            heavy.prepare({"npm_ci": ["."], "node_setup": "scripts/setup.mjs"}, self.mirror, FakeWatch())
        self.assertIn("scripts/setup.mjs failed (exit 1)", str(raised.exception))
        self.assertEqual(len(self.ran), 1, "no npm ci after a failed setup")



class ShimSdk(unittest.TestCase):
    CLT = "/Library/Developer/CommandLineTools/SDKs/MacOSX.sdk"
    XCODE = "/Applications/Xcode.app/Contents/Developer"

    def shim_env(self):
        return {"SDKROOT": self.CLT, "CPATH": "/usr/local/include", "LIBRARY_PATH": "/usr/local/lib",
                "MANPATH": "/usr/share/man", "PATH": "/usr/bin"}

    def test_drops_the_shims_sdk_when_xcode_is_chosen(self):
        env = self.shim_env()
        heavy.drop_shim_sdk(env, self.XCODE)
        self.assertEqual(env, {"PATH": "/usr/bin"})

    def test_keeps_it_when_command_line_tools_are_chosen(self):
        env = self.shim_env()
        heavy.drop_shim_sdk(env, "/Library/Developer/CommandLineTools")
        self.assertEqual(env, self.shim_env())

    def test_keeps_an_sdk_the_shell_chose(self):
        env = {"SDKROOT": self.XCODE + "/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk", "CPATH": "/x"}
        before = dict(env)
        heavy.drop_shim_sdk(env, self.XCODE)
        self.assertEqual(env, before)


if __name__ == "__main__":
    unittest.main()




class WhyRefused(Alone):
    """hostload.refusal and the status lines that name it (Planner's factory-speed issue 09, 2026-11-23)."""

    def mac(self, per_core=1.0, room=2, **kw):
        return dict({"per_core": per_core, "room": room, "held": [], "cpu_busy": 0.5, "cpu_saturated": False}, **kw)

    def test_each_reason(self):
        why = heavy.hostload.refusal
        mine = self.mac(5.0, 0, cpu_busy=0.97, cpu_saturated=True)
        self.assertEqual(why(mine, None), "didn't answer over SSH")
        held = self.mac(held=[{"pid": 42, "what": "mac:smoke", "since": 1000.0}])
        self.assertIsNone(why(mine, held), "builds run beside a plain hold (user, 2026-12-08)")
        self.assertIsNone(why(mine, dict(held, jobs=3)), "however many jobs run there")
        marked = self.mac(held=[{"pid": 42, "what": "mac:smoke", "since": 1000.0, "exclusive": True}])
        self.assertEqual(why(mine, marked, now=1000.0 + 12 * 60),
                         "held by a UI check (mac:smoke, pid 42) for 12 min, an exclusive hold")
        bench = self.mac(jobs=0, held=[{"pid": 7, "what": "phone-shot", "since": 900.0},
                                       {"pid": 42, "what": "quick-add-bench", "since": 1000.0}])
        self.assertEqual(why(mine, bench, now=1000.0 + 60),
                         "held by a UI check (quick-add-bench, pid 42) for 1 min, an exclusive hold",
                         "the exclusive hold is the one named")
        self.assertEqual(why(mine, self.mac(6.0, 0, cpu_busy=0.95, cpu_saturated=True)),
                         "overloaded (6.0 per core, 95% of its CPU in use)")
        self.assertEqual(why(mine, self.mac(1.0, 0, free_gb=5.0, slots=5, jobs=5)),
                         "only 5 GB of memory free (8 GB per job)")
        self.assertEqual(why(mine, self.mac(1.0, 0, free_gb=40.0, slots=5, jobs=5)),
                         "0 of 5 slots free (5 heavy jobs running)")
        self.assertEqual(why(mine, self.mac(3.0, 2, cpu_busy=0.93, cpu_saturated=True)),
                         "busy too (3.0 per core with 93% of its CPU in use), over 0.5 of this Mac's 5.0")
        self.assertIsNone(why(mine, self.mac(1.0, 2)))

    @mock.patch.object(heavy.hostload, "takes_builds", lambda mac: True)  # "Server" stands in for any worker here
    def test_refusals_match_the_choice(self):
        hl = heavy.hostload
        mine = self.mac(1.0, 2)
        theirs = {"Server": self.mac(0.2, 5)}
        choice, target = hl.choose_among(mine, theirs)
        self.assertEqual(hl.refusals(mine, theirs, choice, target),
                         {"Server": "not needed: this Mac has room for 2 more"})
        full = {"Server": self.mac(1.0, 0, free_gb=40.0, slots=5, jobs=5)}
        mine = self.mac(1.0, 0)
        choice, target = hl.choose_among(mine, full)
        self.assertEqual(choice, "here")
        self.assertEqual(hl.refused_text(hl.refusals(mine, full, choice, target)),
                         "the worker refused: 0 of 5 slots free (5 heavy jobs running)")
        free = {"Server": self.mac(0.2, 5)}
        choice, target = hl.choose_among(mine, free)
        self.assertEqual((choice, hl.refusals(mine, free, choice, target)), ("there", {}))

















class PlacementLog(unittest.TestCase):
    """Each placed run is one line in placements.jsonl, for Fleet's last-hour row (2026-11-23)."""

    def setUp(self):
        heavy.PLACED.clear()
        os.environ.pop("MAC_LOAD_OFFLOADED", None)

    def tearDown(self):
        heavy.PLACED.clear()


    def test_log_keeps_a_trimmed_file_and_a_permanent_day_file(self):
        with tempfile.TemporaryDirectory() as d:
            path, archive = os.path.join(d, "placements.jsonl"), os.path.join(d, "archive")
            kept, heavy.PLACEMENT_LINES = heavy.PLACEMENT_LINES, 2
            try:
                for i in range(1000):
                    heavy.log_placement({"i": i, "pad": "x" * 300}, path=path, archive=archive)
            finally:
                heavy.PLACEMENT_LINES = kept
            with open(path) as f:
                self.assertEqual(len(f.readlines()), 2)
            (day,) = os.listdir(archive)
            with open(os.path.join(archive, day)) as f:
                self.assertEqual(len(f.readlines()), 1000)



    def test_a_row_always_counts_the_slots_taken_back_and_apart_from_the_rest(self):
        ask = heavy.Ask(["npm", "test"])
        row = lambda: heavy.placement(["--", "npm", "test"], 0, 9, 1, "Laptop", None)
        with mock.patch.object(heavy, "ASK", ask), mock.patch.object(heavy, "RUN", heavy.Run()) as run:
            for where in ("here", "there", "cloud"):
                heavy.PLACED["where"] = where
                self.assertEqual(row()["withdrawn"], {}, "a counted none: a row without the field is an older heavy's")
            heavy.PLACED.update(where="there", gave_back=["Atlas"], refusals={"Atlas": {"no free slot": 4}})
            for broken in (False, True, False):
                error = heavy.Withdrawn("it took its slot back")
                error.broken = broken
                ask.withdrew("Atlas", error)
            self.assertEqual({k: row()[k] for k in ("withdrawn", "gave_back", "refused")},
                             {"withdrawn": {"Atlas": {"returned": 2, "broken": 1}}, "gave_back": ["Atlas"],
                              "refused": {"Atlas": {"no free slot": 4}}})
            self.assertEqual(row()["unstarted"], "unplaced")
            run.told.add(None)  # A worker without receipts got the command. The earlier returns say nothing about that attempt.
            self.assertNotIn("unstarted", row())
            self.assertEqual(row()["withdrawn"], {"Atlas": {"returned": 2, "broken": 1}})

    def test_logs_the_wait_before_the_command_started(self):
        heavy.PLACED["where"] = "here"
        self.assertEqual(heavy.placement(["--", "npm", "test"], 0, 90, 1, "Laptop", None, waited=42.6)["waited"], 43)
        heavy.PLACED["where"] = "cloud"
        self.assertIsNone(heavy.placement(["--", "npm", "test"], 0, 90, 1, "Laptop", None)["waited"])

    def test_names_the_workspace_that_ran_it(self):
        heavy.PLACED["where"] = "here"
        with mock.patch.dict(os.environ, {"SUPERSET_WORKSPACE_ID": "aaaaaaaa-0000"}):
            self.assertEqual(heavy.placement(["--", "npm", "test"], 0, 90, 1, "Laptop", None)["workspace"], "aaaaaaaa-0000")
        with mock.patch.dict(os.environ):
            os.environ.pop("SUPERSET_WORKSPACE_ID", None)
            self.assertNotIn("workspace", heavy.placement(["--", "npm", "test"], 0, 90, 1, "Laptop", None))

    def test_run_main_measures_the_wait_from_its_start_to_the_command(self):
        logged = []
        def fake_main(_argv):
            heavy.PLACED.update(where="here", at=time.monotonic() + 30)
            return 0
        with mock.patch.object(heavy, "main", fake_main), \
                mock.patch.object(heavy, "log_placement", logged.append), \
                mock.patch.object(heavy, "safe_repo_info", lambda _cwd: None), \
                mock.patch.object(heavy.hostload, "this_mac", lambda: "Laptop"):
            heavy.run_main(["--", "npm", "test"])
        self.assertEqual(logged[0]["waited"], 30)

    def test_a_blocked_line_is_no_part_of_a_run_here(self):
        """The line that names the slot can block on whoever reads it. The command hasn't begun by then."""
        class Now:
            awake = 100.0

            def __getattr__(self, name):
                return getattr(time, name)

            def monotonic(self):
                return self.awake

            def clock_gettime(self, _clock):
                return self.awake + 5000
        now, logged, ran = Now(), [], []

        def takes(seconds):
            now.awake += seconds

        def main(argv):
            takes(3)
            return heavy.run_here(argv[1:], 1, mock.MagicMock(), "Desk")

        def run_child(argv, on_start=None, **_kw):
            ran.append(argv)
            if on_start:
                on_start(None)
            takes(10)
            return 0
        with mock.patch.object(heavy, "time", now), mock.patch.object(heavy, "main", main), \
                mock.patch.object(heavy, "say", lambda text: takes(30 if text.startswith("slot ") else 0)), \
                mock.patch.object(heavy, "run_child", run_child), \
                mock.patch.object(heavy, "log_placement", logged.append), \
                mock.patch.object(heavy, "safe_repo_info", lambda _cwd: None), \
                mock.patch.object(heavy.hostload, "this_mac", lambda: "Desk"):
            heavy.run_main(["--", "make", "check"])
        (row,) = logged
        self.assertEqual({k: row.get(k) for k in ("waited", "age", "secs", "launched")}, {"waited": 3, "age": 3.0, "secs": 43, "launched": 33.0})
        self.assertEqual({k: row["elapsed"][k] for k in ("sent", "started", "ended")}, {"sent": None, "started": 33.0, "ended": 43.0})
        self.assertEqual(ran, [["nice", "-n", "10", "make", "check"]])

    def test_a_slow_git_moves_no_finish(self):
        """git names the repository after the run, and can take any time. The wall clock is read before it for the finish, and again
        after it for "t", the time of logging."""
        class Now:
            passed = 0.0

            def __getattr__(self, name):
                return getattr(time, name)

            def monotonic(self):
                return 100.0 + self.passed

            def clock_gettime(self, _clock):
                return 5000.0 + self.passed

            def time(self):
                return 1798600000.0 + self.passed
        for code in (0, 1):
            now, logged = Now(), []

            def takes(seconds):
                now.passed += seconds

            def main(_argv):
                takes(3)
                heavy.PLACED.update(where="here", at=now.monotonic())
                takes(10)
                return code
            heavy.PLACED.clear()
            with self.subTest(code=code), mock.patch.object(heavy, "time", now), mock.patch.object(heavy, "main", main), \
                    mock.patch.object(heavy, "log_placement", logged.append), \
                    mock.patch.object(heavy, "safe_repo_info", lambda _cwd: takes(9)), \
                    mock.patch.object(heavy.hostload, "this_mac", lambda: "Desk"):
                self.assertEqual(heavy.run_main(["--", "make", "check"]), code)
                (row,) = logged
                self.assertEqual({k: row.get(k) for k in ("code", "secs", "waited", "t", "finished", "elapsed")},
                                 {"code": code, "secs": 13, "waited": 3, "t": 1798600022, "finished": 1798600013.0,
                                  "elapsed": {"asked": 1798600000.0, "sent": None, "started": None, "ended": 13.0}})

    def test_nothing_placed_or_the_receiving_side_logs_nothing(self):
        self.assertIsNone(heavy.placement(["--", "npm", "test"], 2, 0, 0, "Laptop", None))
        heavy.PLACED["where"] = "here"
        self.assertIsNone(heavy.placement(["--here", "--serve", "{}", "--", "npm", "test"], 0, 1, 1, "worker", None))
        os.environ["MAC_LOAD_OFFLOADED"] = "1"
        try:
            self.assertIsNone(heavy.placement(["--here", "--", "npm", "test"], 0, 1, 1, "worker", None))
        finally:
            os.environ.pop("MAC_LOAD_OFFLOADED")

    def test_log_keeps_its_last_lines(self):
        with tempfile.TemporaryDirectory() as d:
            path = os.path.join(d, "p.jsonl")
            saved, heavy.PLACEMENT_LINES = heavy.PLACEMENT_LINES, 3
            try:
                for i in range(10):
                    heavy.log_placement({"i": i, "pad": "x" * 400}, path)
            finally:
                heavy.PLACEMENT_LINES = saved
            with open(path) as f:
                kept = [json.loads(line)["i"] for line in f]
            self.assertEqual(kept[-1], 9)
            self.assertLessEqual(len(kept), 4)

    def test_the_row_carries_ran_lane_verdict_and_moved(self):
        heavy.PLACED.update(where="here", ran=25.37, lane="express", verdict="short", moved=20.04, why="express")
        entry = heavy.placement(["--", "make", "check"], 0, 26, 1, "Laptop", None, waited=0.2)
        self.assertEqual({k: entry[k] for k in ("ran", "lane", "verdict", "moved", "why", "waited")},
                         {"ran": 25.4, "lane": "express", "verdict": "short", "moved": 20.0, "why": "express",
                          "waited": 0})

    def test_a_run_outside_express_adds_only_ran(self):
        heavy.PLACED.update(where="here", ran=3.21)
        entry = heavy.placement(["--", "make", "check"], 0, 9, 1, "Laptop", None)
        self.assertEqual(entry["ran"], 3.2)
        self.assertFalse({"lane", "verdict", "moved"} & set(entry))
        heavy.PLACED.clear()
        heavy.PLACED["where"] = "there"
        self.assertNotIn("ran", heavy.placement(["--", "make", "check"], 0, 9, 1, "Laptop", None))

    def test_an_offload_records_its_mac_mirror_and_whether_the_mirror_was_new(self):
        heavy.PLACED.update(where="there", to="Atlas", slug="fix-bar-1a2b", mirror="new")
        entry = heavy.placement(["--", "scripts/mac.sh", "test"], 0, 600, 1, "Laptop", {"project": "fleet"})
        self.assertEqual({k: entry[k] for k in ("to", "slug", "mirror")},
                         {"to": "Atlas", "slug": "fix-bar-1a2b", "mirror": "new"})
        # An offload that never started and ran here instead carries no mirror.
        heavy.PLACED.update(where="here", to="Atlas", slug="fix-bar-1a2b", mirror="new")
        self.assertFalse({"to", "slug", "mirror"} & set(heavy.placement(["--", "make", "check"], 0, 9, 1, "Laptop", None)))


class MirrorState(unittest.TestCase):
    """A run on another Mac says whether its mirror was new (a cold build) or reused, so the placement log can
    price the cold builds (2026-12-14)."""

    def setUp(self):
        heavy.PLACED.clear()
        self.dir = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, self.dir, True)
        self.addCleanup(heavy.PLACED.clear)

    def git(self, *args, cwd=None):
        return subprocess.run(["git", *args], cwd=cwd or self.dir, check=True, capture_output=True,
                              text=True).stdout.strip()

    def test_check_out_says_new_then_reused(self):
        src = os.path.join(self.dir, "src")
        os.makedirs(src)
        self.git("init", "-q", cwd=src)
        self.git("-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "a", cwd=src)
        commit = self.git("rev-parse", "HEAD", cwd=src)
        self.git("clone", "-q", "--bare", src, os.path.join(self.dir, "cache.git"))
        home = os.path.expanduser("~")
        serve = {"cache": os.path.relpath(os.path.join(self.dir, "cache.git"), home), "commit": commit}
        mirror = os.path.join(self.dir, "mirror")
        self.assertEqual(heavy.check_out(serve, mirror), "new")
        self.assertEqual(heavy.check_out(serve, mirror), "reused")

    def test_started_mirror_reads_the_started_line(self):
        self.assertEqual(heavy.started_mirror(b"heavy: started on Atlas in ~/x, slot 1 of 2, at nice 10 "
                                              b"(Atlas is at 2.0 per core), in a new mirror."), "new")
        self.assertEqual(heavy.started_mirror(b"heavy: started on Atlas in ~/x, in its mirror from before."),
                         "reused")
        self.assertIsNone(heavy.started_mirror(b"heavy: started on Atlas in ~/x, slot 1 of 2, at nice 10."))
        # A folder named like the suffix doesn't decide: only how the line ends does.
        self.assertEqual(heavy.started_mirror(b"heavy: started on Atlas in ~/x/, in a new mirror./y, "
                                              b"in its mirror from before.\n"), "reused")

    def test_stream_reads_a_started_line_split_across_writes(self):
        script = ("printf 'heavy: started on Atlas in ~/m, ' >&2; sleep 0.2; "
                  "printf 'in its mirror from before.\\n' >&2; exit 0")
        with mock.patch.object(heavy, "say"):
            self.assertEqual(heavy.stream(["sh", "-c", script], b"{}\n", "Atlas", "m"), 0)
        self.assertEqual(heavy.PLACED.get("mirror"), "reused")


TEST_MACS = {
    "Laptop": {"name": "Laptop", "label": "Nova", "role": "daily", "ssh": "daily-mac"},
    "Atlas": {"name": "Atlas", "label": "Atlas", "role": "worker", "ssh": "atlas", "ui": True},
    "Server": {"name": "the worker", "label": "Ember", "role": "worker", "ssh": "ember"},
}
OUT = {"mode": "out", "why": "Low Power Mode is on"}
CHECK_IN = {"mode": "check-in", "why": "Check-in is on and the Mac is on the move"}
















DESK = {"mode": "desk", "why": "a key or the mouse moved 4 s ago"}










def reading(per_core=1.0, free_gb=40.0, swap_gb=0.0, ram_gb=64.0, cores=18, free_cores=10.0, used=0, **extra):
    """A Mac's reading through the real slot math, as resources() builds it."""
    return dict({"per_core": per_core, "free_gb": free_gb, "swap_gb": swap_gb, "ram_gb": ram_gb, "cores": cores,
                 "free_cores": free_cores, "slots_used": used, "slot_weights": [1.0] * used, "held": []}, **extra)


def math(mac, **kw):
    return heavy.hostload.slot_math(reading(**kw), mac)


class MemoryGates(Alone):
    """user, 2026-12-10: no new job on a Mac with swap over 25% of its RAM or free memory under 20% of it, unless every
    Mac is over. Atlas (64 GB) sat at 24 to 37 GB of swap that day while heavy kept sending it builds."""
    hostload = heavy.hostload

    def test_the_two_gates(self):
        self.assertIsNone(self.hostload.mem_gate({"ram_gb": 64, "swap_gb": 16.0, "free_gb": 12.8}))
        self.assertEqual(self.hostload.mem_gate({"ram_gb": 64, "swap_gb": 37.1, "free_gb": 30.0}),
                         "swap at 37 GB, over 25% of its 64 GB of RAM")
        self.assertEqual(self.hostload.mem_gate({"ram_gb": 64, "swap_gb": 2.0, "free_gb": 12.7}),
                         "only 13 GB free, under 20% of its 64 GB of RAM")
        self.assertIsNotNone(self.hostload.mem_gate({"ram_gb": 64, "swap_gb": 0, "free_gb": 20.0}, fresh=1),
                             "a job started in the last 30 s counts its 8 GB as spent")
        self.assertIsNone(self.hostload.mem_gate({"swap_gb": 40.0, "free_gb": 1.0}), "an older copy's reading passes")

    def test_gated_mac_has_no_room_whatever_its_slots_say(self):
        swapping = math("Atlas", swap_gb=24.0, free_gb=40.0)
        self.assertEqual((swapping["room"], swapping["room_any"]), (0, 4))
        self.assertIn("swap at 24 GB", swapping["mem_gate"])
        short = math("Atlas", free_gb=12.0)
        self.assertEqual(short["room"], 0, "a Mac running none no longer always has room for one")
        self.assertEqual(short["room_any"], 1, "it keeps room for one, for a run with nowhere else to go")
        self.assertEqual(math("Atlas", free_gb=40.0)["room"], 4)

    def test_no_mac_sends_to_a_gated_mac(self):
        mine = reading(per_core=3.0, room=0, jobs=2, ram_gb=128.0, free_gb=90.0)
        theirs = {"Atlas": math("Atlas", swap_gb=30.0), "Server": math("Server", ram_gb=32.0, free_gb=5.0, cores=10)}
        self.assertEqual(self.hostload.choose_among(mine, theirs), ("here", None), "full here, but the others are gated")
        refused = self.hostload.refusals(mine, theirs, "here", None)
        self.assertEqual(refused["Atlas"], "memory gate: swap at 30 GB, over 25% of its 64 GB of RAM")
        self.assertEqual(refused["Server"], "memory gate: only 5 GB free, under 20% of its 32 GB of RAM")

    def test_a_gated_worker_waits_for_another_mac_rather_than_start_here(self):
        mine = math("Atlas", swap_gb=30.0)
        self.assertEqual(self.hostload.choose_among(mine, {"Server": math("Server", ram_gb=32.0, free_gb=20.0, cores=10)}),
                         ("there", "Server"))
        self.assertEqual(self.hostload.choose_among(mine, {"Server": math("Server", ram_gb=32.0, free_gb=20.0, cores=10,
                                                                         used=2)}), ("busy", None))

    def test_only_when_every_mac_is_over_does_an_idle_gated_mac_take_one(self):
        mine = math("Atlas", swap_gb=30.0, free_gb=20.0)
        theirs = {"Server": math("Server", ram_gb=32.0, free_gb=4.0, cores=10)}
        self.assertTrue(self.hostload.all_over(mine, theirs))
        self.assertEqual(self.hostload.choose_among(mine, theirs), ("here", None), "Atlas has more free memory")
        busy_here = math("Atlas", swap_gb=30.0, free_gb=20.0, used=1)
        self.assertEqual(self.hostload.choose_among(busy_here, theirs), ("there", "Server"),
                         "Ember runs none, so it gets the one job")
        theirs["Laptop"] = math("Laptop", ram_gb=128.0, free_gb=90.0, per_core=1.0)
        self.assertFalse(self.hostload.all_over(mine, theirs), "one Mac past its gates is enough")
        self.assertEqual(self.hostload.choose_among(mine, theirs), ("there", "Laptop"))

    def test_free_memory_first_then_speed(self):
        mine = reading(per_core=1.0, room=0, jobs=4)
        atlas = math("Atlas", free_gb=26.0)
        ember = math("Server", ram_gb=32.0, free_gb=11.0, cores=10)
        self.assertEqual(self.hostload.choose_among(mine, {"Atlas": atlas, "Server": ember}), ("there", "Atlas"))
        self.assertEqual(self.hostload.choose_among(mine, {"Atlas": math("Atlas", free_gb=17.0),
                                                           "Server": math("Server", ram_gb=32.0, free_gb=31.0, cores=10)}),
                         ("there", "Server"), "Ember has more free memory")
        self.assertEqual(self.hostload.choose_among(mine, {"Atlas": math("Atlas", free_gb=17.0),
                                                           "Server": math("Server", ram_gb=32.0, free_gb=20.0, cores=10)}),
                         ("there", "Atlas"), "2 jobs' worth each, so the faster Mac")
        refused = self.hostload.refusals(mine, {"Atlas": math("Atlas", free_gb=17.0),
                                                "Server": math("Server", ram_gb=32.0, free_gb=31.0, cores=10)},
                                         "there", "Server")
        self.assertEqual(refused["Atlas"], "the worker has more free memory")

    def test_slot_count_honors_the_gate(self):
        saved, gate = self.hostload.resources, heavy.GATE_OPEN[0]
        try:
            self.hostload.resources = lambda *_a, **_k: dict(math("Atlas", swap_gb=30.0), slots_used=0)
            heavy.GATE_OPEN[0] = False
            self.assertEqual(heavy.slot_count("Atlas", {})(), 0, "a gated Mac starts nothing new")
            heavy.GATE_OPEN[0] = True
            self.assertEqual(heavy.slot_count("Atlas", {})(), 1, "one at a time when the run has nowhere else to go")
            self.hostload.resources = lambda *_a, **_k: math("Atlas", free_gb=40.0)
            heavy.GATE_OPEN[0] = False
            self.assertEqual(heavy.slot_count("Atlas", {})(), 4)
        finally:
            self.hostload.resources, heavy.GATE_OPEN[0] = saved, gate

    def test_place_opens_the_gate_only_when_every_mac_is_over(self):
        gate = heavy.GATE_OPEN[0]
        try:
            run_place("auto", [dict(snap("busy"), all_over=False)], FakeSlots())
            self.assertFalse(heavy.GATE_OPEN[0])
            run_place("auto", [dict(snap("busy"), all_over=True)], FakeSlots())
            self.assertTrue(heavy.GATE_OPEN[0])
            self.assertTrue(heavy.local_snapshot()["all_over"], "--here has nowhere else to go")
        finally:
            heavy.GATE_OPEN[0] = gate

    def test_brief_names_the_gate(self):
        line = self.hostload.mac_line("Atlas", math("Atlas", swap_gb=30.0))
        self.assertIn("closed by its memory gate (swap at 30 GB, over 25% of its 64 GB of RAM)", line)


class PortableBuildsAgain(unittest.TestCase):
    """user, 2026-12-10: Laptop takes Mac-only builds again at nice 10, up to 2 jobs, under 1.5 per core and past
    the memory gates, and only as the last resort, after every worker with room."""
    hostload = heavy.hostload

    def portable(self, **kw):
        return math("Laptop", **dict({"ram_gb": 128.0, "free_gb": 90.0, "per_core": 1.2}, **kw))

    def test_a_worker_with_room_wins_over_portables_free_memory(self):
        theirs = {"Atlas": math("Atlas", free_gb=26.0, per_core=1.0), "Server": math("Server", ram_gb=32.0, free_gb=11.0, cores=10)}
        self.assertEqual(self.hostload.choose_among(self.portable(), theirs, daily=True), ("there", "Atlas"))

    def test_portable_runs_it_when_no_worker_has_room(self):
        theirs = {"Atlas": math("Atlas", free_gb=26.0, used=4), "Server": math("Server", ram_gb=32.0, swap_gb=9.0, cores=10)}
        self.assertEqual(self.hostload.choose_among(self.portable(), theirs, daily=True), ("here", None))

    def test_portable_closes_at_1_5_per_core(self):
        busy = self.portable(per_core=1.5)
        self.assertEqual(busy["room"], 0)
        self.assertTrue(busy["daily_busy"])
        self.assertGreaterEqual(busy["room_any"], 1, "after the 10-minute wait it still runs here")
        theirs = {"Atlas": math("Atlas", free_gb=26.0, used=4)}
        self.assertEqual(self.hostload.choose_among(busy, theirs, daily=True), ("wait", None))
        self.assertEqual(self.hostload.refusal(reading(), busy),
                         "at 1.5 per core, and the daily Mac takes builds only under 1.5")

    def test_at_most_2_jobs(self):
        self.assertEqual(self.portable(used=1, free_cores=17.0)["room"], 1)
        self.assertEqual(self.portable(used=2, free_cores=17.0)["room"], 0)
        self.assertEqual(self.portable(used=2, free_cores=17.0)["room_any"], 0)
        untracked = self.portable(free_cores=17.0, untracked=[{"cpu": 400.0}] * 2, untracked_load=2.0, slots_untracked=2)
        self.assertEqual(untracked["room"], 0, "untracked builds count toward the 2")

    def test_portable_gated_takes_nothing(self):
        swapping = self.portable(swap_gb=33.0)
        self.assertEqual(swapping["room"], 0)
        self.assertEqual(self.hostload.choose_among(swapping, {"Atlas": math("Atlas", free_gb=26.0, used=4)}, daily=True),
                         ("wait", None))

    def test_a_worker_sends_to_portable_by_the_same_rule(self):
        theirs = {"Laptop": self.portable(), "Server": math("Server", ram_gb=32.0, free_gb=11.0, cores=10)}
        self.assertEqual(self.hostload.choose_among(reading(per_core=9.0, room=0, jobs=4), theirs), ("there", "Server"),
                         "a worker with room before Laptop")
        theirs["Server"] = math("Server", ram_gb=32.0, swap_gb=9.0, cores=10)
        self.assertEqual(self.hostload.choose_among(reading(per_core=9.0, room=0, jobs=4), theirs), ("there", "Laptop"))
        theirs["Server"] = math("Server", ram_gb=32.0, free_gb=11.0, cores=10)
        theirs["Laptop"] = self.portable(per_core=2.5)
        self.assertEqual(self.hostload.choose_among(reading(per_core=9.0, room=0, jobs=4), theirs), ("there", "Server"))


PS_AX = ("    1     0   0.1 01:00:00 /sbin/launchd\n"
         "  500     1  80.0      00:10 npm run typecheck\n"
         "  501   500  90.0      00:09 node tsc --noEmit\n")


class FakePs:
    """subprocess.run for hostload's two ps reads: canned rows, each call recorded. ax or x set to an exception
    makes that ps fail; delay makes ps -ax take that long."""

    def __init__(self, ax=None, x=None, delay=0.0):
        self.calls, self.ax, self.x, self.delay = [], ax, x, delay

    def __call__(self, argv, **kw):
        self.calls.append(list(argv))
        if argv[:2] == ["/bin/ps", "-ax"]:
            if self.ax:
                raise self.ax
            time.sleep(self.delay)
            return subprocess.CompletedProcess(argv, 0, PS_AX, "")
        if argv[:2] == ["/bin/ps", "-x"]:
            if self.x:
                raise self.x
            return subprocess.CompletedProcess(argv, 0, "", "")
        raise AssertionError(f"unexpected command {argv}")

    def count(self):
        return len(self.calls)


class SharedProcessTable(unittest.TestCase):
    """One process table for every heavy waiting on this Mac (docs/plans/heavy-express.md, D18 to D22): with 38
    waiters each running its own two ps every 7 s, heavy's polling took 0.75 of 18 cores on 2026-12-14."""
    hostload = heavy.hostload

    def setUp(self):
        self.dir = tempfile.mkdtemp()
        self.path = os.path.join(self.dir, "process-table.json")
        self.lock = os.path.join(self.dir, "process-table.lock")

    def tearDown(self):
        os.chmod(self.dir, 0o700)
        shutil.rmtree(self.dir, ignore_errors=True)

    def write(self, ts, rows=((7, 1, 12.5),), **extra):
        table = dict({"v": 1, "ts": ts, "rows": [list(r) for r in rows], "untracked": [], "sims": []}, **extra)
        with open(self.path, "w") as f:
            json.dump(table, f)
        return table

    def table(self, ps, **kw):
        with mock.patch.object(self.hostload.subprocess, "run", ps):
            return self.hostload.process_table(path=self.path, **kw)

    def on_disk(self):
        with open(self.path) as f:
            return json.load(f)

    def hold_lock(self):
        fd = os.open(self.lock, os.O_RDWR | os.O_CREAT, 0o600)
        import fcntl
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        return fd

    def test_a_fresh_table_is_reused_without_running_ps(self):
        self.write(time.time() - 1)
        ps = FakePs()
        found = self.table(ps)
        self.assertEqual((ps.count(), found["rows"]), (0, [[7, 1, 12.5]]))

    def test_a_table_older_than_the_limit_is_read_again(self):
        old = time.time() - self.hostload.PROCS_MAX_AGE - 1
        self.write(old)
        ps = FakePs()
        found = self.table(ps)
        self.assertEqual(ps.count(), 2, "ps -ax and ps -x")
        self.assertEqual([r[0] for r in found["rows"]], [1, 500, 501])
        self.assertEqual([j["pid"] for j in found["untracked"]], [500])
        self.assertGreater(self.on_disk()["ts"], old)
        self.assertEqual(self.on_disk()["rows"], found["rows"])

    def test_the_table_carries_the_ssh_count_and_one_without_it_still_reads(self):
        self.assertEqual(self.table(FakePs())["ssh"], 0)
        self.assertEqual(self.on_disk()["ssh"], 0)
        old = self.write(time.time() - 1)  # an older copy's table
        self.assertIsNone(self.hostload._table_math(self.table(FakePs()), [])["ssh"])
        self.assertNotIn("ssh", old)
        self.write(time.time() - 1, ssh=41)
        self.assertEqual(self.hostload._table_math(self.table(FakePs()), [])["ssh"], 41)
        self.write(time.time() - 1, ssh="many")
        ps = FakePs()
        self.table(ps)
        self.assertEqual(ps.count(), 2, "a count that isn't a number is read again")

    def test_the_age_counts_from_before_the_read(self):
        before = time.time()
        found = self.table(FakePs(delay=0.3))
        self.assertLess(found["ts"] - before, 0.1, "stamped before ps -ax ran")
        self.assertEqual(self.on_disk()["ts"], found["ts"])

    def test_a_table_from_the_future_is_not_used(self):
        self.write(time.time() + 3)
        ps = FakePs()
        self.table(ps)
        self.assertEqual(ps.count(), 2)

    def test_an_unreadable_or_half_written_file_is_read_again(self):
        now = time.time()
        bad = ["garbage", '{"v": 1, "ts": ', json.dumps({"v": 2, "ts": now, "rows": [], "untracked": [], "sims": []}),
               json.dumps({"v": 1, "ts": now, "rows": "x", "untracked": [], "sims": []}),
               json.dumps({"v": 1, "ts": now, "rows": [[1, 2]], "untracked": [], "sims": []}),
               json.dumps({"v": 1, "ts": "now", "rows": [], "untracked": [], "sims": []}),
               json.dumps({"v": 1, "ts": now, "rows": [], "untracked": {}, "sims": []}),
               json.dumps([1, 2, 3])]
        for text in bad:
            with open(self.path, "w") as f:
                f.write(text)
            ps = FakePs()
            found = self.table(ps)
            self.assertEqual(ps.count(), 2, text)
            self.assertEqual([r[0] for r in found["rows"]], [1, 500, 501], text)
            self.assertEqual(self.on_disk()["v"], 1, text)
        os.remove(self.path)
        os.mkdir(self.path)
        ps = FakePs()
        found = self.table(ps)
        self.assertEqual((ps.count(), [r[0] for r in found["rows"]]), (2, [1, 500, 501]), "a folder at the path")

    def test_a_table_with_a_malformed_entry_is_read_again(self):
        job = {"pid": 500, "cmd": "npm run typecheck", "cpu": 170.0, "secs": 10}
        sim = {"udid": "0A1B2C3D-0000-4000-8000-00000000ABCD", "name": "iPhone 17", "hours": 1.5, "pid": 77}
        self.write(time.time(), untracked=[job, dict(job, secs=None)], sims=[sim])
        ps = FakePs()
        self.assertEqual(self.table(ps)["untracked"][0], job)
        self.assertEqual(ps.count(), 0, "whole entries are reused")
        bad = [{"untracked": [{}]}, {"untracked": [dict(job, cpu="170")]}, {"untracked": [dict(job, cpu=None)]},
               {"untracked": [dict(job, pid="500")]}, {"untracked": [dict(job, cmd=None)]},
               {"untracked": [dict(job, secs="10")]}, {"sims": [dict(sim, hours="1")]},
               {"sims": [{k: v for k, v in sim.items() if k != "name"}]}, {"sims": [dict(sim, pid=None)]},
               {"sims": [dict(sim, udid=7)]}]
        for extra in bad:
            self.write(time.time(), **extra)
            ps = FakePs()
            found = self.table(ps)
            self.assertEqual(ps.count(), 2, extra)
            self.assertEqual([j["pid"] for j in found["untracked"]], [500], extra)
            self.assertEqual(self.on_disk()["rows"], found["rows"], extra)

    def test_a_malformed_shared_table_never_opens_the_memory_gate(self):
        self.write(time.time(), untracked=[{"pid": 500}])
        slots = os.path.join(self.dir, "slots")
        os.mkdir(slots)
        gated = {"ram_gb": 64.0, "swap_gb": 30.0, "free_gb": 30.0}
        with mock.patch.object(self.hostload, "PROCS", self.path), \
                mock.patch.object(self.hostload, "TICKS", os.path.join(self.dir, "ticks.json")), \
                mock.patch.object(self.hostload, "memory", return_value=gated), \
                mock.patch.object(self.hostload.subprocess, "run", FakePs()), \
                mock.patch.object(heavy, "SLOT_DIR", slots):
            count = heavy.slot_count("NoSuchMac", env={})
            count()
        self.assertIn("swap", count.gate or "")

    def out_of_range_tables(self):
        """Raw texts of tables whose only fault is a number json reads but no reader can use: infinity, NaN, an
        integer too big for a float, a boolean, and an infinite cpu in a row."""
        job = '{"pid": 500, "cmd": "npm run typecheck", "cpu": %s, "secs": 10}'
        table = '{"v": 1, "ts": %r, "rows": [%s], "untracked": [%s], "sims": []}'
        now = time.time()
        return [table % (now, "[7, 1, 12.5]", job % value) for value in ("1e999", "-1e999", "NaN", "9" * 400, "true")] \
            + [table % (now, "[7, 1, 1e999]", ""), table % (now, "[7, 1, 12.5], [8, true, 3.0]", "")]

    def test_a_table_with_a_number_out_of_range_is_read_again(self):
        for text in self.out_of_range_tables():
            with open(self.path, "w") as f:
                f.write(text)
            ps = FakePs()
            found = self.table(ps)
            self.assertEqual(ps.count(), 2, text[:120])
            self.assertEqual([r[0] for r in found["rows"]], [1, 500, 501], text[:120])

    def test_a_table_stamped_with_an_integer_too_big_for_a_float_is_read_again(self):
        with open(self.path, "w") as f:
            f.write('{"v": 1, "ts": %s, "rows": [[7, 1, 12.5]], "untracked": [], "sims": []}' % ("9" * 400))
        ps = FakePs()
        found = self.table(ps)
        self.assertEqual((ps.count(), [r[0] for r in found["rows"]]), (2, [1, 500, 501]))
        self.assertLess(abs(self.on_disk()["ts"] - time.time()), 60)

    def test_a_table_with_a_number_out_of_range_never_opens_the_memory_gate(self):
        slots = os.path.join(self.dir, "slots")
        os.mkdir(slots)
        gated = {"ram_gb": 64.0, "swap_gb": 30.0, "free_gb": 30.0}
        for text in self.out_of_range_tables():
            with open(self.path, "w") as f:
                f.write(text)
            with mock.patch.object(self.hostload, "PROCS", self.path), \
                    mock.patch.object(self.hostload, "TICKS", os.path.join(self.dir, "ticks.json")), \
                    mock.patch.object(self.hostload, "memory", return_value=gated), \
                    mock.patch.object(self.hostload.subprocess, "run", FakePs()), \
                    mock.patch.object(heavy, "SLOT_DIR", slots):
                count = heavy.slot_count("NoSuchMac", env={})
                count()
            self.assertIn("swap", count.gate or "", text[:120])

    def test_resources_falls_back_to_its_own_reading_when_the_shared_one_fails(self):
        slots = os.path.join(self.dir, "slots")
        os.mkdir(slots)
        poisoned = {"v": 1, "ts": time.time(), "rows": [[7, 1, 12.5]], "sims": [],
                    "untracked": [{"pid": 9, "cmd": "x", "cpu": float("inf"), "secs": None}]}
        ps = FakePs()
        with mock.patch.object(self.hostload, "PROCS", self.path), \
                mock.patch.object(self.hostload, "TICKS", os.path.join(self.dir, "ticks.json")), \
                mock.patch.object(self.hostload, "_table_file", return_value=poisoned), \
                mock.patch.object(self.hostload, "memory", return_value={"free_gb": 12.3}) as memory, \
                mock.patch.object(self.hostload.subprocess, "run", ps):
            r = self.hostload.resources(next(iter(self.hostload.MACS)), slots, False)
        self.assertEqual(ps.count(), 2, "this call's own ps")
        self.assertEqual([j["pid"] for j in r["untracked"]], [500])
        self.assertEqual((memory.call_count, r["free_gb"]), (1, 12.3))
        self.assertFalse(os.path.exists(self.path), "its own reading is never written")

    def test_a_dead_refresher_leaves_the_old_file_and_no_lock(self):
        old = self.write(time.time() - 60)
        holder = subprocess.Popen([sys.executable, "-c", (
            "import fcntl, os, sys, time\n"
            "fd = os.open(sys.argv[1], os.O_RDWR | os.O_CREAT, 0o600)\n"
            "fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)\n"
            "open(sys.argv[2], 'w').write('{\"v\": 1, \"ts\": ')\n"
            "print('locked', flush=True)\n"
            "time.sleep(60)\n"), self.lock, self.path + ".tmp"], stdout=subprocess.PIPE, text=True)
        try:
            self.assertEqual(holder.stdout.readline().strip(), "locked")
            holder.kill()
            holder.wait()
        finally:
            holder.stdout.close()
        self.assertEqual(self.on_disk(), old, "a refresher that dies mid-write never touches the table")
        import fcntl
        fd = os.open(self.lock, os.O_RDWR)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)  # raises if the dead refresher still held it
        finally:
            os.close(fd)
        ps = FakePs()
        started = time.monotonic()
        found = self.table(ps)
        self.assertLess(time.monotonic() - started, 0.5, "no wait for a dead refresher")
        self.assertEqual((ps.count(), self.on_disk()["rows"]), (2, found["rows"]))

    def test_a_reader_waits_for_a_live_refresher_then_reads_for_itself(self):
        old = self.write(time.time() - 60)
        fd = self.hold_lock()
        try:
            ps = FakePs()
            started = time.monotonic()
            with mock.patch.object(self.hostload, "PROCS_WAIT", 0.3):
                found = self.table(ps)
            self.assertGreaterEqual(time.monotonic() - started, 0.3)
        finally:
            os.close(fd)
        self.assertEqual((ps.count(), [r[0] for r in found["rows"]]), (2, [1, 500, 501]))
        self.assertEqual(self.on_disk(), old, "a reader without the lock writes nothing")

    def test_a_reader_uses_what_a_refresher_finished_while_it_waited(self):
        self.write(time.time() - 60)
        fd = self.hold_lock()

        def refresh():
            time.sleep(0.15)
            self.write(time.time(), rows=((9, 1, 40.0),))
            os.close(fd)
        import threading
        thread = threading.Thread(target=refresh)
        thread.start()
        ps = FakePs()
        found = self.table(ps)
        thread.join()
        self.assertEqual((ps.count(), found["rows"]), (0, [[9, 1, 40.0]]))

    def test_a_failed_ps_is_not_shared(self):
        ps = FakePs(ax=subprocess.TimeoutExpired("ps", 3))
        found = self.table(ps)
        self.assertEqual((found["rows"], found["untracked"]), (None, []))
        self.assertFalse(os.path.exists(self.path))
        ps = FakePs(ax=OSError("fork"))
        self.assertIsNone(self.table(ps)["rows"])
        self.assertFalse(os.path.exists(self.path))
        ps = FakePs(x=subprocess.TimeoutExpired("ps", 3))
        found = self.table(ps)
        self.assertEqual(([r[0] for r in found["rows"]], found["sims"]), ([1, 500, 501], []))
        self.assertFalse(os.path.exists(self.path), "a table without its simulators isn't shared either")

    def test_a_ps_that_exits_nonzero_or_lists_nothing_is_not_shared(self):
        sim_line = "  77 01:30:00 /Library/Developer/CoreSimulator/launchd_sim /x/CoreSimulator/Devices/" \
                   "0A1B2C3D-0000-4000-8000-00000000ABCD/data/launchd_sim.plist\n"

        def ps(ax=(0, PS_AX), x=(0, sim_line)):
            def run(argv, **_kw):
                code, out = ax if argv[:2] == ["/bin/ps", "-ax"] else x
                return subprocess.CompletedProcess(argv, code, out, "")
            return run
        for ax in ((1, PS_AX), (1, ""), (0, ""), (0, "garbage\n")):
            found = self.table(ps(ax=ax))
            self.assertEqual((found["rows"], found["untracked"]), (None, []), ax)
            self.assertFalse(os.path.exists(self.path), ax)
        found = self.table(ps(x=(1, sim_line)))
        self.assertEqual([r[0] for r in found["rows"]], [1, 500, 501])
        self.assertFalse(os.path.exists(self.path), "a ps -x that failed isn't shared either")
        self.assertEqual(len(self.table(ps())["sims"]), 1)
        self.assertTrue(os.path.exists(self.path), "a clean read is")
        with mock.patch.object(self.hostload.subprocess, "run", ps(ax=(1, PS_AX), x=(1, sim_line))):
            self.assertEqual([r["pid"] for r in self.hostload.process_rows()], [1, 500, 501],
                             "process_rows keeps what it gave its other callers")
            self.assertEqual(len(self.hostload.booted_simulators()), 1, "and so does booted_simulators")

    def test_a_write_that_fails_still_returns_the_reading(self):
        open(self.lock, "w").close()
        os.chmod(self.dir, 0o500)
        found = self.table(FakePs())
        self.assertEqual([r[0] for r in found["rows"]], [1, 500, 501])
        os.chmod(self.dir, 0o700)
        self.assertFalse(os.path.exists(self.path))
        blocked = os.path.join(self.dir, "file")
        open(blocked, "w").close()
        with mock.patch.object(self.hostload.subprocess, "run", FakePs()):
            found = self.hostload.process_table(path=os.path.join(blocked, "process-table.json"))
        self.assertEqual([r[0] for r in found["rows"]], [1, 500, 501], "no folder for the lock")

    def test_resources_reads_slots_and_memory_live(self):
        self.write(time.time(), rows=())
        slots = os.path.join(self.dir, "slots")
        os.mkdir(slots)
        lock = heavy.FileLock(os.path.join(slots, "slot1.lock"))
        self.assertTrue(lock.take())
        ps = FakePs()
        try:
            with mock.patch.object(self.hostload, "PROCS", self.path), \
                    mock.patch.object(self.hostload, "TICKS", os.path.join(self.dir, "ticks.json")), \
                    mock.patch.object(self.hostload, "memory", return_value={"free_gb": 12.3}) as memory, \
                    mock.patch.object(self.hostload.subprocess, "run", ps):
                r = self.hostload.resources(next(iter(self.hostload.MACS)), slots, False)
        finally:
            lock.release()
        self.assertEqual(ps.count(), 0)
        self.assertEqual((r["slots_used"], r["slot_weights"]), (1, [1.0]),
                         "a slot taken after the table was read counts as a whole job")
        self.assertEqual((memory.call_count, r["free_gb"]), (1, 12.3))

    def test_twenty_readings_run_ps_twice(self):
        slots = os.path.join(self.dir, "slots")
        os.mkdir(slots)
        real = subprocess.run
        with mock.patch.object(self.hostload, "PROCS", self.path), \
                mock.patch.object(self.hostload, "TICKS", os.path.join(self.dir, "ticks.json")), \
                mock.patch.object(self.hostload.subprocess, "run", wraps=real) as run:
            # The first reading's table stands for all twenty, however long they take: 16 s on a full Mac.
            table = self.hostload.process_table
            with mock.patch.object(self.hostload, "process_table", lambda *a, **k: table(600.0, *a[1:], **k)):
                for _ in range(20):
                    self.hostload.resources(None, slots, False)
        ps = [c[0][0][:2] for c in run.call_args_list if c[0][0][0] == "/bin/ps"]
        self.assertEqual(sorted(ps), [["/bin/ps", "-ax"], ["/bin/ps", "-x"]])

    def look(self, ps, **kw):
        with mock.patch.object(self.hostload, "PROCS", self.path), mock.patch.object(self.hostload.subprocess, "run", ps):
            return self.hostload.look("Server", **kw)

    def test_a_look_takes_an_older_table_while_another_reads(self):
        self.write(time.time() - 12)
        fd = self.hold_lock()
        try:
            ps, started = FakePs(), time.monotonic()
            found = self.look(ps, patient=True)
            self.assertLess(time.monotonic() - started, 0.5, "no wait")
            self.assertEqual((ps.count(), found["table"]["rows"]), (0, [[7, 1, 12.5]]))
            self.assertEqual(self.table(ps)["rows"][0][0], 1, "every other reader still wants a new one")
            self.write(time.time() - self.hostload.LOOK_KEPT - 1)
            with mock.patch.object(self.hostload, "LOOK_SOON", 0.1):
                self.assertEqual(self.look(FakePs())["table"]["rows"][0][0], 1, "too old for a look too")
        finally:
            os.close(fd)

    def test_a_look_whose_ps_fails_takes_the_older_table(self):
        self.write(time.time() - 12)
        ps = FakePs(ax=subprocess.TimeoutExpired("ps", 3))
        self.assertEqual(self.look(ps)["table"]["rows"], [[7, 1, 12.5]])
        self.assertIsNone(self.table(FakePs(ax=OSError("fork")))["rows"], "no other reader does")
        self.write(time.time() - self.hostload.LOOK_KEPT - 1)
        self.assertIsNone(self.look(ps)["table"]["rows"])

    def test_twenty_looks_during_a_slow_read_start_one(self):
        import threading
        ps, found = FakePs(delay=1.5), []  # longer than PROCS_WAIT, after which each used to read for itself
        with mock.patch.object(self.hostload, "PROCS", self.path), mock.patch.object(self.hostload.subprocess, "run", ps):
            threads = [threading.Thread(target=lambda own=i % 2: found.append(self.hostload.look("Server", bool(own)))) for i in range(20)]
            for thread in threads:
                thread.start()
            for thread in threads:
                thread.join()
        self.assertEqual((ps.count(), len(found)), (2, 20))
        self.assertEqual({len(f["table"]["rows"]) for f in found}, {3})

    def test_what_a_look_saw_stands_for_ps_until_it_is_old(self):
        slots = os.path.join(self.dir, "slots")
        os.mkdir(slots)
        lock = heavy.FileLock(os.path.join(slots, "slot1.lock"))
        self.assertTrue(lock.take())
        now, kept = time.time(), self.hostload.LOOK_KEPT

        def read(age, ready=1):
            ps = FakePs()
            seen = {"at": now - age, "ready": ready, "table": {"v": 1, "ts": now - age, "rows": [], "untracked": [], "sims": []}}
            with mock.patch.object(self.hostload, "PROCS", self.path), \
                    mock.patch.object(self.hostload, "TICKS", os.path.join(self.dir, "ticks.json")), \
                    mock.patch.object(self.hostload, "background_trial", return_value=True), \
                    mock.patch.object(self.hostload, "ordinary_ready", side_effect=AssertionError("counted under the lock")), \
                    mock.patch.object(self.hostload, "memory", return_value={"free_gb": 12.3}), \
                    mock.patch.object(self.hostload.subprocess, "run", ps):
                return self.hostload.resources("Server", slots, False, seen=seen), ps.count()
        try:
            r, ran = read(kept - 5)
            self.assertEqual((ran, r["slot_weights"], r["free_gb"]), (0, [1.0], 12.3), "a slot taken after the look counts as a whole job")
            self.assertEqual(r.get("ordinary_ready"), None, "a thread count from before a long wait for the lock opens nothing")
            self.assertEqual(read(1)[0]["ordinary_ready"], 1)
            self.write(now - 2, untracked=[{"pid": 9, "cmd": "npm run build", "cpu": 400.0, "secs": 3}])
            r, ran = read(kept - 5)
            self.assertEqual((ran, r["slots_untracked"]), (0, 1), "a build another run has seen since counts")
            self.assertEqual(read(1)[0]["slots_untracked"], 0, "this look is the newer one")
            r, ran = read(kept + 5)
            self.assertEqual((ran, r.get("ordinary_ready")), (0, None), "another run's newer table, and no old thread count")
            os.remove(self.path)
            self.assertEqual(read(kept + 5)[1], 2)
        finally:
            lock.release()

    def test_each_try_reads_again_whose_hold_it_is_under(self):
        slots = heavy.Slots(lambda: 1, folder=self.dir, out=lambda _text: None, saver=lambda: None, land=False)
        holds = os.path.join(self.dir, "holds")
        os.mkdir(holds)
        open(os.path.join(holds, "77"), "w").close()
        hold = {"pid": 77, "what": "glass", "since": 1.0}
        with mock.patch.object(self.hostload, "HOLD_DIR", holds), mock.patch.object(self.hostload, "holds", return_value=[hold]), \
                mock.patch.object(self.hostload, "ancestors", side_effect=[{1, 77}, {1}, {1}]) as above:
            slots.look()
            self.assertEqual((above.call_count, slots.above), (0, None), "nobody is in line to go by")
            open(os.path.join(self.dir, f"land-{1:020d}-5.wait"), "w").close()
            slots.look()
            self.assertEqual(slots.under_own_hold(slots.above), [hold])
            slots.look()
            self.assertEqual(slots.under_own_hold(slots.above), [], "its parent ended, so that hold isn't its own any more")
            self.assertEqual(slots.under_own_hold(), [], "outside a try it is read live")

    def test_a_long_wait_for_the_lock_reads_again_whose_hold_it_is_under(self):
        slots = heavy.Slots(lambda: 2, folder=self.dir, out=lambda _text: None, saver=lambda: None, land=False)
        slots.arrive()
        landing = heavy.FileLock(os.path.join(self.dir, f"land-{1:020d}-{os.getpid()}.wait"))
        self.assertTrue(landing.take())
        try:
            for waited, asked in ((1.0, {1, 77}), (60.0, None)):
                slots.above, slots.above_at = {1, 77}, time.monotonic() - waited
                with mock.patch.object(slots, "under_own_hold", return_value=[]) as own:
                    slots.clear(slots.place())
                own.assert_called_once_with(asked)
        finally:
            landing.release()

    def test_no_try_runs_ps_while_it_holds_take_lock(self):
        slots, holds = os.path.join(self.dir, "slots"), os.path.join(self.dir, "holds")
        os.mkdir(slots)
        os.mkdir(holds)
        real, wrong, tables = subprocess.run, [], []

        def run(argv, **kw):
            if argv[:2] == ["/bin/ps", "-ax"]:
                tables.append(argv)
                if heavy.held_elsewhere(os.path.join(slots, "take.lock")):
                    wrong.append(argv)
            return real(argv, **kw)
        with open(os.path.join(holds, str(os.getpid())), "w") as f:
            json.dump({"what": "glass", "since": time.time(), "start": self.hostload.process_start(os.getpid())}, f)
        landing = heavy.FileLock(os.path.join(slots, f"land-{1:020d}-{os.getpid()}.wait"))
        self.assertTrue(landing.take())
        try:
            for trial in (False, True):
                self.write(time.time() - 60)
                with mock.patch.object(self.hostload, "PROCS", self.path), mock.patch.object(self.hostload, "HOLD_DIR", holds), \
                        mock.patch.object(self.hostload, "READY", os.path.join(self.dir, f"ready-{trial}.json")), \
                        mock.patch.object(self.hostload, "background_trial", return_value=trial), \
                        mock.patch.object(self.hostload.os, "getloadavg", return_value=(6.0 * (os.cpu_count() or 1),) * 3), \
                        mock.patch.object(self.hostload.subprocess, "run", run), mock.patch.object(heavy, "SLOT_DIR", slots):
                    tries = heavy.Slots(heavy.slot_count("Server", {}), folder=slots, out=lambda _text: None, saver=lambda: None, land=False)
                    tries.take()
                    tries.release()
                    self.write(time.time() - 60)
                    tries = heavy.Slots(heavy.slot_count("Server", {}), folder=slots, out=lambda _text: None, saver=lambda: None, land=False)
                    tries.token = "ab" * 8
                    tries.arrive()
                    tries.admit("Atlas", "ask", 1)
                    tries.release()
        finally:
            landing.release()
        self.assertGreaterEqual(len(tables), 4)
        self.assertEqual(wrong, [])

    def test_max_age_zero_always_reads(self):
        fresh = self.write(time.time())
        ps = FakePs()
        found = self.table(ps, max_age=0)
        self.assertEqual((ps.count(), [r[0] for r in found["rows"]]), (2, [1, 500, 501]))
        self.assertEqual(self.on_disk(), fresh, "and never writes")
        os.remove(self.path)
        self.table(FakePs(), max_age=0)
        self.assertFalse(os.path.exists(self.path))


class SharedSaver(Alone):
    """The battery saver read on the daily Mac: heavy's polls reuse a clean read up to SAVER_SHARED old (D23), and
    this_mac's scutil runs once a process (D18)."""
    hostload = heavy.hostload

    def setUp(self):
        self.dir = tempfile.mkdtemp()

    def tearDown(self):
        self.hostload.DESK[0] = None
        shutil.rmtree(self.dir, ignore_errors=True)

    def test_this_mac_runs_scutil_once_a_process(self):
        calls = []

        def run(argv, **kw):
            calls.append(argv)
            return subprocess.CompletedProcess(argv, 0, "NoSuchMac-1\n", "")
        saved = list(self.hostload._LOCAL_NAME)
        self.hostload._LOCAL_NAME.clear()
        try:
            with mock.patch.object(self.hostload.subprocess, "run", run):
                found = [self.hostload.this_mac() for _ in range(3)]
            self.assertEqual(len(found), 3)
            self.assertEqual(len([c for c in calls if "scutil" in c[0]]), 1)
        finally:
            self.hostload._LOCAL_NAME[:] = saved

    def test_a_shared_stamp_too_big_for_a_float_is_nothing_usable_and_is_written_over(self):
        path = os.path.join(self.dir, "saver-now.json")
        with mock.patch.object(self.hostload, "SAVER_NOW", path):
            with open(path, "w") as f:
                f.write('{"ts": %s, "state": null}' % ("9" * 400))
            self.assertIsNone(self.hostload.shared_saver(time.time(), self.hostload.SAVER_SHARED))
            began = time.time()
            self.hostload.share_saver(None, began)
            with open(path) as f:
                self.assertEqual(json.load(f), {"ts": began, "state": None})

    def test_a_remembered_stamp_too_big_for_a_float_is_nothing_remembered(self):
        path = os.path.join(self.dir, "saver-last.json")
        with mock.patch.object(self.hostload, "SAVER_LAST", path):
            with open(path, "w") as f:
                f.write('{"ts": %s, "mode": "%s"}' % ("9" * 400, sorted(self.hostload.SAVER_MODES)[0]))
            self.assertIsNone(self.hostload.recall_saver(time.time()))

    def test_a_newer_read_waits_a_moment_for_a_writer_to_finish(self):
        import fcntl
        import threading
        path = os.path.join(self.dir, "saver-now.json")
        now = time.time()
        with mock.patch.object(self.hostload, "SAVER_NOW", path):
            self.hostload.share_saver(None, now)
            fd = os.open(os.path.join(self.dir, "saver-now.lock"), os.O_RDWR)
            self.addCleanup(os.close, fd)
            fcntl.flock(fd, fcntl.LOCK_EX)  # another read is being written
            releaser = threading.Timer(0.05, fcntl.flock, (fd, fcntl.LOCK_UN))
            releaser.start()
            self.addCleanup(releaser.cancel)
            self.hostload.share_saver({"mode": "out"}, now + 1)
            with open(path) as f:
                self.assertEqual(json.load(f), {"ts": now + 1, "state": {"mode": "out"}}, "shared once it let go")
            fcntl.flock(fd, fcntl.LOCK_EX)  # a writer that stopped mid-write
            began = time.monotonic()
            self.hostload.share_saver(None, now + 2)
            self.assertLess(time.monotonic() - began, self.hostload.SAVER_LOCK_WAIT + 0.15, "it gives up")
            with open(path) as f:
                self.assertEqual(json.load(f)["ts"], now + 1, "and shares nothing")


# ---------------------------------------------------------------- the express slot

import io  # noqa: E402

REAL_MEMORY = heavy.hostload.memory
REAL_EXPRESS_LOAD = heavy.express_load
q = shlex.quote


def runs(*secs, t0=1000.0, code=0, peak=100):
    """Runs of the given lengths, one second apart from t0."""
    return [[t0 + i, s, code, peak] for i, s in enumerate(secs)]


def history(shape_runs=(), files=None, marks=(), shape=("/scratch/repo/.git", ".", "make check")):
    return {"v": 1, "key": list(shape), "runs": [list(r) for r in shape_runs],
            "files": {name: [list(r) for r in entries] for name, entries in (files or {}).items()},
            "open": [list(m) for m in marks]}


def seed(key, n=3, secs=0.05, folder=None):
    """n passing runs of key in the store, the newest a second ago."""
    for i in range(n):
        heavy.express_note(key, [time.time() - n + i, secs, 0, 50], folder=folder)


def open_gates(test, memory=None, load=1.0):
    """Express's memory, load and UI hold gates, which read the live Mac otherwise, set for one test."""
    for target, name, value in ((heavy.hostload, "memory", lambda: dict(memory or {})),
                                (heavy.hostload, "holds", lambda *a, **k: []),
                                (heavy, "express_load", lambda: load)):
        patcher = mock.patch.object(target, name, value)
        patcher.start()
        test.addCleanup(patcher.stop)


class GateSlots:
    """What Express reads from a run's Slots: the battery saver mode and the UI holds."""

    def __init__(self, saving=None, held=()):
        self.saver = lambda: saving
        self.held = lambda: list(held)


class ExpressKey(unittest.TestCase):
    """A command's history is kept per repository, folder and shape, shared by every worktree."""

    def setUp(self):
        self.root = os.path.realpath(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.root, True)
        self.repo = os.path.join(self.root, "repo")
        os.makedirs(os.path.join(self.repo, "pkg"))
        git(self.repo, "init", "-q", "-b", "main")
        with open(os.path.join(self.repo, "README"), "w") as f:
            f.write("x\n")
        git(self.repo, "add", "README")
        git(self.repo, "-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-q", "-m", "one")
        self.tree = os.path.join(self.root, "tree")
        git(self.repo, "worktree", "add", "-q", "-b", "side", self.tree)

    def key(self, command, cwd=None):
        return heavy.express_key(command, cwd or self.repo)

    def test_two_worktrees_of_one_repo_share_a_key(self):
        command = ["node", "--test", os.path.join(self.repo, "scripts", "a.test.mjs"), "--out", self.repo + "/out"]
        no_process = AssertionError("express_key ran a process")
        with mock.patch.object(heavy.subprocess, "run", side_effect=no_process), \
                mock.patch.object(heavy.subprocess, "Popen", side_effect=no_process):
            main = self.key(command)
            side = self.key([word.replace(self.repo, self.tree) for word in command], self.tree)
        self.assertEqual(main, side)
        self.assertEqual(main["shape"], [os.path.join(self.repo, ".git"), ".", "node --test <files> --out <top>/out"])
        self.assertEqual(main["files"], ["scripts/a.test.mjs"])
        self.assertEqual(heavy.git_folders(self.tree), (self.tree, os.path.join(self.repo, ".git")))

    def test_the_text_keeps_where_one_word_ends_and_the_next_begins(self):
        three = self.key('python3 -c "import time; time.sleep(60)"')
        four = self.key('python3 -c "import time;" "time.sleep(60)"')
        self.assertNotEqual(three["shape"], four["shape"])
        self.assertNotEqual(heavy.express_path(three), heavy.express_path(four))
        self.assertNotEqual(self.key(["tool", "a b"])["shape"], self.key(["tool", "a", "b"])["shape"])
        self.assertNotEqual(self.key(["tool", ""])["shape"], self.key(["tool"])["shape"])
        self.assertNotEqual(self.key(["tool", "a'b"])["shape"], self.key(["tool", "'a'\"'\"'b'"])["shape"])
        self.assertEqual(self.key(["make", "check"])["shape"][2], "make check")

    def test_a_test_file_has_one_name_however_it_is_spelled(self):
        full = os.path.join(self.repo, "tests", "a.test.ts")
        for word in ("tests/a.test.ts", "./tests/a.test.ts", full):
            self.assertEqual(self.key(["npx", "tsx", "--test", word])["files"], ["tests/a.test.ts"], word)
        pkg = os.path.join(self.repo, "pkg")
        for word in ("x.test.ts", "./x.test.ts", os.path.join(pkg, "x.test.ts")):
            self.assertEqual(self.key(["npx", "tsx", "--test", word], pkg)["files"], ["pkg/x.test.ts"], word)
        self.assertEqual(self.key(["runner", "/elsewhere/b.test.ts"])["files"], ["/elsewhere/b.test.ts"])
        self.assertEqual(self.key(["pytest", full[:-len("a.test.ts")] + "test_c.py::C::test_one"])["files"],
                         ["tests/test_c.py::C::test_one"])
        outside = os.path.join(self.root, "loose")
        os.makedirs(outside)
        self.assertEqual(heavy.express_key(["runner", "./sub/../a.test.ts"], outside)["files"], ["a.test.ts"])

    def test_test_files_collapse_in_the_shape_and_are_listed(self):
        two = self.key(["npx", "tsx", "--test", "tests/b.test.ts", "./tests/a.test.ts", "--reporter", "dot"])
        self.assertEqual(two["shape"][2], "npx tsx --test <files> --reporter dot")
        self.assertEqual(two["files"], ["tests/a.test.ts", "tests/b.test.ts"])
        one = self.key(["npx", "tsx", "--test", "tests/c.spec.mjs", "--reporter", "dot"])
        self.assertEqual(one["shape"], two["shape"])
        self.assertEqual(one["files"], ["tests/c.spec.mjs"])
        python = self.key(["python3", "-m", "pytest", "tests/test_alpha.py::Alpha::test_one", "lib/beta_test.py", "-q"])
        self.assertEqual(python["shape"][2], "python3 -m pytest <files> -q")
        self.assertEqual(python["files"], ["lib/beta_test.py", "tests/test_alpha.py::Alpha::test_one"])
        self.assertEqual(self.key(["runner", "Tests/KitTests/ParserTests.swift"])["files"],
                         ["Tests/KitTests/ParserTests.swift"])
        self.assertEqual(self.key(["make", "check"]), {"shape": [os.path.join(self.repo, ".git"), ".", "make check"],
                                                      "files": []})

    def test_name_patterns_collapse(self):
        one = self.key(["npm", "test", "--", "--test-name-pattern", "alpha"])
        self.assertEqual(one, self.key(["npm", "test", "--", "--test-name-pattern", "beta gamma"]))
        self.assertEqual(one["shape"][2], "npm test -- --test-name-pattern <pat>")
        for flag in ("--grep", "--testNamePattern"):
            self.assertEqual(self.key(["runner", flag, "some name", "x.test.ts"])["shape"][2],
                             f"runner {flag} <pat> <files>")
        self.assertEqual(self.key(["runner", "--grep=only this"])["shape"][2], "runner --grep=<pat>")
        for runner, flag in (("pytest", "-k"), ("/usr/bin/py.test", "-k"), ("jest", "-t"), ("vitest", "-t"),
                             ("swift", "--filter"), ("dotnet", "--filter")):
            self.assertEqual(self.key([runner, "run", flag, "some name", "x.test.ts"])["shape"][2],
                             f"{runner} run {flag} <pat> <files>")

    def test_a_short_flag_is_a_pattern_only_after_its_runner(self):
        self.assertNotEqual(self.key("make -k lint")["shape"], self.key("make -k build")["shape"])
        self.assertNotEqual(self.key("pnpm --filter web build")["shape"], self.key("pnpm --filter api build")["shape"])
        self.assertEqual(self.key("make -k pytest")["shape"][2], "make -k pytest", "the runner comes after the flag")
        one = self.key('python3 -m pytest -k "a or b" -q')
        self.assertEqual(one, self.key("python3 -m pytest -k c -q"))
        self.assertEqual(one["shape"][2], "python3 -m pytest -k <pat> -q")
        self.assertEqual(self.key("npx jest -t x")["shape"][2], "npx jest -t <pat>")
        self.assertEqual(self.key("xcrun swift test --filter X")["shape"][2], "xcrun swift test --filter <pat>")
        self.assertEqual(self.key("swift test --filter A")["shape"][2], "swift test --filter <pat>")
        self.assertEqual(self.key("swift test --filter=B")["shape"][2], "swift test --filter=<pat>")
        self.assertEqual(self.key("/usr/bin/swift test --filter=X")["shape"][2], "/usr/bin/swift test --filter=<pat>")

    def test_nice_and_the_worktree_path_are_left_out(self):
        plain = self.key(["make", "check"])
        for nice in (["nice"], ["nice", "-n", "10"], ["nice", "-5"], ["nice", "-n10"]):
            self.assertEqual(self.key(nice + ["make", "check"]), plain, nice)
        self.assertEqual(self.key(["make", "-C", self.repo, "check"])["shape"][2], "make -C <top> check")

    def test_another_folder_of_the_repo_is_another_key(self):
        top, pkg = self.key(["make", "check"]), self.key(["make", "check"], os.path.join(self.repo, "pkg"))
        self.assertEqual((top["shape"][1], pkg["shape"][1]), (".", "pkg"))
        self.assertNotEqual(heavy.express_path(top), heavy.express_path(pkg))

    def test_a_folder_outside_any_repo_keys_by_its_path(self):
        outside = os.path.join(self.root, "loose")
        os.makedirs(outside)
        self.assertEqual(heavy.git_folders(outside), (None, None))
        self.assertEqual(heavy.express_key(["make", "check"], outside)["shape"], [outside, ".", "make check"])


class ExpressVerdict(unittest.TestCase):
    """One pass under 60 s lets a command in, and one long run puts it back in the normal queue. A run GitHub Actions
    would take needs three passes under 20 s (EXPRESS_ACTIONS), the rule verdict() reads here."""
    now = 5000.0

    def verdict(self, shape_runs, files=None, marks=(), named=()):
        return heavy.express_verdict(history(shape_runs, files, marks), list(named), self.now, heavy.EXPRESS_ACTIONS)

    def test_the_two_rules(self):
        self.assertEqual((heavy.EXPRESS_RUNS, heavy.EXPRESS_LIMIT, heavy.EXPRESS_ACTIONS), (1, 60.0, (3, 20.0)))

    def test_three_short_passes_make_a_command_short(self):
        self.assertEqual(self.verdict(runs(2, 3, 19.9)), "short")
        self.assertEqual(self.verdict(runs(2, 3)), "new")
        self.assertEqual(heavy.express_verdict(None, [], self.now), "new")

    def test_one_long_run_takes_it_off_and_three_short_runs_bring_it_back(self):
        self.assertEqual(self.verdict(runs(2, 20, 2)), "long")
        self.assertEqual(self.verdict(runs(25, 2, 2)), "long")
        self.assertEqual(self.verdict(runs(25, 2, 2, 2)), "short")
        with tempfile.TemporaryDirectory() as folder:
            key = {"shape": ["/scratch/repo/.git", ".", "make check"], "files": []}
            t = time.time() - 100

            def note(secs):
                nonlocal t
                t += 1
                heavy.express_note(key, [t, secs, 0, 50], folder=folder)
                return heavy.express_verdict(heavy.express_read(key, folder), [], time.time(), heavy.EXPRESS_ACTIONS)
            self.assertEqual([note(s) for s in (2, 2, 2, 25, 2, 2, 2)], ["new", "new", "short", "long", "long", "long",
                                                                        "short"])

    def test_one_run_under_60_s_is_enough(self):
        def verdict(*args, **kw):
            return heavy.express_verdict(history(*args, **kw), [], self.now)
        self.assertEqual(verdict(runs(59)), "short")
        self.assertEqual(verdict(runs(90, 59)), "short", "only the last run counts")
        self.assertEqual(verdict(runs(2, 2, 60)), "long")
        self.assertEqual(verdict(runs(59, peak=heavy.EXPRESS_PEAK_MB)), "big")
        self.assertEqual(verdict([]), "new")
        self.assertEqual(verdict(runs(2) + [[1001.5, 30.0, 1, 100]]), "short", "a failure under its limit is no evidence")
        self.assertEqual(verdict(runs(10) + [[1001.5, 30.0, 1, 2000]]), "big", "but its peak is")
        self.assertNotEqual(verdict(runs(10) + [[1001.5, 20.0, None, None]]), "short", "nor is a run with no outcome short")
        self.assertEqual(self.verdict(runs(2, 2, 59)), "long", "and a run Actions would take keeps its own rule")

    def test_a_run_killed_with_no_outcome_is_long_by_both_rules(self):
        record = history(runs(2))
        record["open"] = [[2 ** 22 + 1, self.now - 5, []]]
        with mock.patch.object(heavy, "pid_alive", return_value=False):
            heavy.express_settle(record, self.now)
        for rule in (None, heavy.EXPRESS_ACTIONS):
            self.assertEqual(heavy.express_verdict(record, [], self.now, rule), "long")

    def test_a_failure_under_the_limit_is_no_evidence(self):
        self.assertIsNone(heavy.express_outcome(5.0, 1))
        self.assertIsNone(heavy.express_outcome(19.9, 128 + signal.SIGTERM))
        failed = [[1001.5, 5.0, 1, 100]]
        self.assertEqual(self.verdict(runs(2, 2) + failed + runs(2, t0=1002)), "short", "it doesn't reset the window")
        self.assertEqual(self.verdict(runs(2) + failed + runs(2, t0=1002)), "new", "nor count in it")

    def test_a_quick_failure_with_a_big_peak_is_kept_and_takes_it_off(self):
        import resource
        big = heavy.EXPRESS_PEAK_MB * 1048576 // (1 if sys.platform == "darwin" else 1024)
        with mock.patch.object(resource, "getrusage", lambda _who: mock.Mock(ru_maxrss=big)):
            entry = heavy.express_outcome(10.0, 1, now=2000.0)
        self.assertEqual(entry, [1990.0, 10.0, 1, heavy.EXPRESS_PEAK_MB])
        for rule in (None, heavy.EXPRESS_ACTIONS):
            self.assertEqual(heavy.express_verdict(history(runs(2, 2, 2) + [entry]), [], self.now, rule), "big")

    def test_a_failure_or_kill_past_the_limit_counts_as_long(self):
        for code in (1, 128 + signal.SIGTERM, 128 + signal.SIGKILL):
            entry = heavy.express_outcome(25.0, code, now=2000.0)
            self.assertEqual(entry[:3], [1975.0, 25.0, code])
            self.assertEqual(self.verdict(runs(2, 2) + [entry]), "long", code)

    def test_a_peak_over_the_line_takes_it_off(self):
        self.assertEqual(self.verdict(runs(2, 2) + runs(2, t0=1500, peak=heavy.EXPRESS_PEAK_MB)), "big")
        self.assertEqual(self.verdict(runs(2, 2) + runs(2, t0=1500, peak=heavy.EXPRESS_PEAK_MB - 1)), "short")
        self.assertIsInstance(heavy.express_outcome(1.0, 0)[3], int)

    def test_a_named_file_with_a_long_run_vetoes_a_short_shape(self):
        files = {"a.test.ts": runs(30, 2, 2), "b.test.ts": runs(2, 2, 2)}
        self.assertEqual(self.verdict(runs(2, 2, 2, t0=2000), files, named=["a.test.ts", "b.test.ts"]), "long")
        self.assertEqual(self.verdict(runs(2, 2, 2, t0=2000), files, named=["b.test.ts"]), "short")

    def test_a_named_file_with_a_big_run_vetoes_a_short_shape(self):
        shape = runs(2, 2, 2, t0=2000)
        files = {"a": runs(10, t0=1000, peak=3000), "b": runs(2, 2, 2)}
        self.assertEqual(self.verdict(shape, files, named=["a"]), "big")
        self.assertEqual(self.verdict(shape, files, named=["a", "b"]), "big")
        self.assertEqual(self.verdict(shape, files, named=["b"]), "short")
        self.assertEqual(self.verdict(shape, files), "short")
        files["a"] += runs(2, 2, 2, t0=3000)
        self.assertEqual(self.verdict(shape, files, named=["a"]), "short", "three later small runs clear it")

    def test_known_short_files_pass_when_the_shape_has_a_long_run(self):
        files = {"a.test.ts": runs(2, 2, 2), "b.test.ts": runs(3, 3, 3)}
        self.assertEqual(self.verdict(runs(2, 90, 2), files, named=["a.test.ts", "b.test.ts"]), "short")
        self.assertEqual(self.verdict(runs(2, 90, 2), files), "long", "a command with no test files goes by its shape")

    def test_one_unknown_file_leaves_it_to_the_shape(self):
        files = {"a.test.ts": runs(2, 2, 2), "c.test.ts": runs(2)}
        self.assertEqual(self.verdict(runs(2, 90, 2), files, named=["a.test.ts", "b.test.ts"]), "long")
        self.assertEqual(self.verdict(runs(2, 2, 2), files, named=["a.test.ts", "b.test.ts"]), "short")
        self.assertEqual(self.verdict(runs(2, 90, 2), files, named=["a.test.ts", "c.test.ts"]), "long")

    def test_an_open_run_past_the_limit_counts_as_long(self):
        young = [4242, self.now - 5, ["a.test.ts"]]
        self.assertEqual(self.verdict(runs(2, 2, 2), marks=[young]), "short", "5 s in says nothing yet")
        old = [4242, self.now - heavy.EXPRESS_ACTIONS[1], ["a.test.ts"]]
        self.assertEqual(self.verdict(runs(2, 2, 2), marks=[old]), "long")
        files = {"a.test.ts": runs(2, 2, 2), "b.test.ts": runs(2, 2, 2)}
        self.assertEqual(self.verdict(runs(2, 2, 2), files, [old], named=["a.test.ts"]), "long")
        self.assertEqual(self.verdict(runs(2, 2, 2), files, [old], named=["b.test.ts"]), "short",
                         "the open run named a.test.ts, and b.test.ts's own runs are short")


class ExpressFinishOrder(unittest.TestCase):
    """A history keeps runs in the order they finished, never by their start times."""

    def setUp(self):
        self.folder = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, self.folder, True)
        self.key = {"shape": ["/scratch/repo/.git", ".", "make check"], "files": ["a.test.ts"]}
        self.now = time.time()

    def note(self, t, secs):
        return heavy.express_note(self.key, [t, secs, 0, 50], folder=self.folder)

    def verdict(self, files=()):
        return heavy.express_verdict(heavy.express_read(self.key, self.folder), list(files), time.time())

    def test_a_long_run_that_started_before_three_short_ones_still_counts(self):
        for i in range(3):
            self.note(self.now - 50 + i, 2)
        self.note(self.now - 80, 75)  # started first, finished last
        self.assertEqual(self.verdict(), "long")
        self.assertEqual(self.verdict(["a.test.ts"]), "long")
        self.assertEqual([e[1] for e in heavy.express_read(self.key, self.folder)["runs"]], [2, 2, 75])

    def test_an_open_mark_counts_after_short_runs_that_started_later(self):
        mark = [os.getpid(), self.now - heavy.EXPRESS_LIMIT - 10, ["a.test.ts"]]
        record = history(runs(2, 2, 2, t0=self.now - 25), {"a.test.ts": runs(2, 2, 2, t0=self.now - 25)}, [mark])
        self.assertEqual(heavy.express_verdict(record, [], self.now), "long")
        self.assertEqual(heavy.express_verdict(record, ["a.test.ts"], self.now), "long")

    def test_a_backward_clock_step_never_drops_a_long_run(self):
        for i in range(3):
            self.note(self.now - 10 + i, 2)
        # The clock stepped back a minute: the long run's start reads before the three short ones.
        self.note(self.now - 7 - 60 - 90, 90)
        self.assertEqual(self.verdict(), "long")

    def test_a_file_is_kept_while_any_of_its_runs_started_recently(self):
        self.note(self.now, 2)  # started today
        self.note(self.now - heavy.EXPRESS_FILE_KEEP - 86400, 90)  # started 15 days ago, finished last
        files = heavy.express_read(self.key, self.folder)["files"]
        self.assertEqual([e[1] for e in files.get("a.test.ts", [])], [2, 90])
        self.assertEqual(self.verdict(["a.test.ts"]), "long", "the file's long run still vetoes express")


class ExpressStore(unittest.TestCase):
    """One JSON file per shape, written under a lock, its open marks settled by the next writer."""

    def setUp(self):
        self.folder = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, self.folder, True)
        self.key = {"shape": ["/scratch/repo/.git", ".", "npx tsx --test <files>"], "files": ["a.test.ts"]}
        self.t = time.time() - 1000

    def note(self, secs, key=None, code=0):
        self.t += 1
        return heavy.express_note(key or self.key, [self.t, secs, code, 50], folder=self.folder)

    def read(self, key=None):
        return heavy.express_read(key or self.key, self.folder)

    def test_update_keeps_three_runs_a_key(self):
        for secs in (1, 2, 3, 4, 5):
            self.note(secs)
        self.assertEqual([e[1] for e in self.read()["runs"]], [3, 4, 5])
        self.assertEqual([e[1] for e in self.read()["files"]["a.test.ts"]], [3, 4, 5])
        self.assertIsNone(self.read(dict(self.key, shape=self.key["shape"][:2] + ["make check"])))
        self.assertEqual([n for n in os.listdir(self.folder) if n.endswith(".json")],
                         [os.path.basename(heavy.express_path(self.key))])

    def test_failures_the_60_s_rule_ignores_never_push_out_its_pass(self):
        self.note(10)
        for _ in range(4):
            self.note(30, code=1)
        self.assertEqual([e[1] for e in self.read()["runs"]], [10, 30, 30, 30])
        for files in ([], ["a.test.ts"]):
            self.assertEqual(heavy.express_verdict(self.read(), files, time.time()), "short")
            self.assertEqual(heavy.express_verdict(self.read(), files, time.time(), heavy.EXPRESS_ACTIONS), "long")
        self.note(90)
        self.assertEqual(heavy.express_verdict(self.read(), [], time.time()), "long")

    def test_a_multi_file_run_marks_every_file(self):
        key = dict(self.key, files=["a.test.ts", "b.test.ts"])
        self.note(2, key)
        self.assertEqual(sorted(self.read(key)["files"]), ["a.test.ts", "b.test.ts"])
        self.assertEqual(len(self.read(key)["runs"]), 1)

    def test_two_writers_lose_no_run(self):
        script = (
            "import importlib.machinery, importlib.util, sys, time\n"
            f"loader = importlib.machinery.SourceFileLoader('heavy', {os.path.join(ROOT, 'heavy')!r})\n"
            "spec = importlib.util.spec_from_loader('heavy', loader)\n"
            "heavy = importlib.util.module_from_spec(spec)\n"
            "loader.exec_module(heavy)\n"
            "tag, folder, shape = sys.argv[1], sys.argv[2], sys.argv[3:]\n"
            "for i in range(15):\n"
            "    key = {'shape': shape, 'files': [f'{tag}{i}.test.ts']}\n"
            "    if heavy.express_note(key, [time.time(), 1.0, 0, 50], folder=folder) is None:\n"
            "        sys.exit('lost a write')\n")
        env = dict(os.environ, MAC_LOAD_EXPRESS=self.folder)
        writers = [subprocess.Popen([sys.executable, "-c", script, tag, self.folder, *self.key["shape"]], env=env)
                   for tag in ("left", "right")]
        self.assertEqual([w.wait(timeout=60) for w in writers], [0, 0])
        files = self.read(dict(self.key, files=[]))["files"]
        self.assertEqual(sorted(files), sorted(f"{tag}{i}.test.ts" for tag in ("left", "right") for i in range(15)))

    def test_a_corrupt_file_reads_as_no_history_and_is_rewritten(self):
        path = heavy.express_path(self.key, self.folder)
        for junk in ("not json", '{"v": 1, "key": ', json.dumps({"v": 2}),
                     json.dumps({"v": 1, "key": self.key["shape"], "runs": "x", "files": {}, "open": []}),
                     json.dumps({"v": 1, "key": ["another", ".", "shape"], "runs": [], "files": {}, "open": []})):
            with open(path, "w") as f:
                f.write(junk)
            self.assertIsNone(self.read(), junk)
            self.assertEqual(heavy.express_verdict(self.read(), [], time.time()), "new")
            self.note(2)
            self.assertEqual(len(self.read()["runs"]), 1, junk)

    def test_old_files_and_file_entries_are_pruned(self):
        now = time.time()
        stale, recent, other = (os.path.join(self.folder, name) for name in ("0" * 20 + ".json", "1" * 20 + ".json",
                                                                             "notes.txt"))
        for path, age in ((stale, heavy.EXPRESS_KEEP + 60), (recent, heavy.EXPRESS_KEEP - 3600),
                          (other, heavy.EXPRESS_KEEP + 60)):
            with open(path, "w") as f:
                f.write("{}")
            os.utime(path, (now - age, now - age))
        old_t = now - heavy.EXPRESS_FILE_KEEP - 60
        with open(heavy.express_path(self.key, self.folder), "w") as f:
            json.dump(history(runs(2, t0=old_t), {"gone.test.ts": runs(2, t0=old_t), "a.test.ts": runs(2, t0=now - 60)},
                              shape=self.key["shape"]), f)
        self.note(2)
        self.assertEqual(sorted(self.read()["files"]), ["a.test.ts"], "an entry unused for 14 days goes")
        self.assertTrue(os.path.exists(stale), "only a writer that makes a new file prunes the folder")
        self.note(2, dict(self.key, shape=["/scratch/other/.git", ".", "make check"]))
        self.assertEqual([os.path.exists(p) for p in (stale, recent, other)], [False, True, True])

    def test_a_prune_removes_only_histories(self):
        now = time.time()
        names = ("a" * 20 + ".json", "notes.json", "settings.json", "a" * 21 + ".json",
                 "a" * 20 + ".json.tmp")
        for name in names:
            path = os.path.join(self.folder, name)
            with open(path, "w") as f:
                f.write("{}")
            os.utime(path, (now - heavy.EXPRESS_KEEP - 60,) * 2)
        heavy.express_prune(self.folder, now)
        self.assertEqual(sorted(os.listdir(self.folder)), sorted(names[1:]), "another's old .json files stay")

    def test_a_dead_runs_open_mark_becomes_a_long_run(self):
        dead = subprocess.Popen(["true"])
        dead.wait()
        now = time.time()
        live = [os.getpid(), now - 2, ["a.test.ts"]]
        marks = [[dead.pid, now - 3, ["a.test.ts"]], live, [os.getpid(), now - heavy.EXPRESS_OPEN_KEEP - 1, []]]
        with open(heavy.express_path(self.key, self.folder), "w") as f:
            json.dump(history(runs(1, t0=now - 100), marks=marks, shape=self.key["shape"]), f)
        after = heavy.express_update(self.key, lambda _record: None, self.folder)
        self.assertEqual(after["open"], [live])
        settled = [e for e in after["runs"] if e[2] is None]
        self.assertEqual(len(settled), 2)
        self.assertTrue(all(e[1] >= heavy.EXPRESS_LIMIT for e in settled))
        self.assertEqual(len(after["files"]["a.test.ts"]), 1)
        self.assertEqual(heavy.express_verdict(after, ["a.test.ts"], now), "long")


DEEP = "[" * 100000 + "]" * 100000


class HostileFiles(unittest.TestCase):
    """A file another process writes reads as nothing usable, whatever it holds, and the next write heals it: four
    rounds of review each found one more kind of content (a wrong type, an infinity, a 400-digit integer, nesting past
    the decoder's recursion limit) that escaped a reader and stopped heavy before it placed its command."""
    hostload = heavy.hostload
    PAYLOADS = {
        "empty": "", "not json": "not json", "null": "null", "list": "[]", "string": '"text"', "object": "{}",
        "ts true": '{"ts": true}', "ts text": '{"ts": "soon"}', "ts NaN": '{"ts": NaN}', "ts 1e999": '{"ts": 1e999}',
        "ts 400 digits": '{"ts": %s}' % ("9" * 400),
        "keys null": json.dumps(dict.fromkeys(("v", "ts", "state", "mode", "why", "rows", "untracked", "sims", "key",
                                               "runs", "files", "open"))),
        "mode with ts text": json.dumps({"mode": sorted(heavy.hostload.SAVER_MODES)[0], "ts": "soon"}),
        "deep": DEEP, "ts deep": '{"ts": %s}' % DEEP}

    def setUp(self):
        self.dir = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, self.dir, True)
        for name, value in (("SAVER_NOW", "saver-now.json"), ("SAVER_LAST", "saver-last.json")):
            patcher = mock.patch.object(self.hostload, name, os.path.join(self.dir, value))
            patcher.start()
            self.addCleanup(patcher.stop)

    def each(self, path):
        """Each payload's name, once its text is written to path."""
        for name, text in self.PAYLOADS.items():
            with open(path, "w") as f:
                f.write(text)
            yield name

    def whole(self, path):
        with open(path) as f:
            return json.load(f)

    def test_the_shared_saver_read(self):
        for name in self.each(self.hostload.SAVER_NOW):
            with self.subTest(payload=name):
                self.assertIsNone(self.hostload.shared_saver(time.time(), self.hostload.SAVER_SHARED))
                began = time.time()
                self.hostload.share_saver(None, began)
                self.assertEqual(self.whole(self.hostload.SAVER_NOW), {"ts": began, "state": None})

    def test_the_remembered_saver_mode(self):
        mode = sorted(self.hostload.SAVER_MODES)[0]
        for name in self.each(self.hostload.SAVER_LAST):
            with self.subTest(payload=name):
                self.assertIsNone(self.hostload.recall_saver(time.time()))
                now = time.time()
                self.hostload.remember_saver({"mode": mode, "why": "w"}, now)
                self.assertEqual(self.whole(self.hostload.SAVER_LAST), {"mode": mode, "why": "w", "ts": now})

    def test_the_shared_process_table(self):
        path = os.path.join(self.dir, "process-table.json")
        for name in self.each(path):
            with self.subTest(payload=name):
                ps = FakePs()
                with mock.patch.object(self.hostload.subprocess, "run", ps):
                    found = self.hostload.process_table(path=path)
                self.assertEqual((ps.count(), [r[0] for r in found["rows"]]), (2, [1, 500, 501]), "read again")
                self.assertIsNotNone(self.hostload._table_file(path, time.time(), self.hostload.PROCS_MAX_AGE))

    def test_the_express_history(self):
        key = {"shape": ["/scratch/repo/.git", ".", "make check"], "files": ["a.test.ts"]}
        for name in self.each(heavy.express_path(key, self.dir)):
            with self.subTest(payload=name):
                self.assertIsNone(heavy.express_read(key, self.dir))
                self.assertIsNotNone(heavy.express_note(key, [time.time(), 1.0, 0, 50], folder=self.dir))
                self.assertEqual(len(heavy.express_read(key, self.dir)["runs"]), 1, "a whole history again")




class ExpressLock(Alone):
    """One job at a time, outside the slot count, shut by the gates a slot honors."""

    def setUp(self):
        self.folder, self.store = tempfile.mkdtemp(), tempfile.mkdtemp()
        for folder in (self.folder, self.store):
            self.addCleanup(shutil.rmtree, folder, True)
        open_gates(self)
        self.key = {"shape": [self.store, ".", "make check"], "files": []}
        seed(self.key, folder=self.store)
        self.lock = os.path.join(self.folder, heavy.EXPRESS_LOCK)

    def express(self, slots=None):
        express = heavy.Express(self.key, folder=self.folder, store=self.store, slots=slots or GateSlots(),
                                out=lambda _text: None)
        self.addCleanup(express.release)
        return express

    def test_one_job_at_a_time(self):
        first, second = self.express(), self.express()
        self.assertTrue(first.take())
        self.assertTrue(first.take(), "a holder taking it again keeps it")
        self.assertFalse(second.take())
        first.close(1.0, 0)
        first.release()
        self.assertTrue(second.take())
        self.assertEqual([m[1] for m in heavy.express_read(self.key, self.store)["open"]], [second.mark[1]])

    def test_a_killed_holder_frees_it(self):
        holder = subprocess.Popen([sys.executable, "-c", (
            "import fcntl, os, time\n"
            f"fd = os.open({self.lock!r}, os.O_RDWR | os.O_CREAT)\n"
            "fcntl.flock(fd, fcntl.LOCK_EX)\nprint('held', flush=True)\ntime.sleep(60)\n")],
            stdout=subprocess.PIPE, text=True)
        self.assertEqual(holder.stdout.readline().strip(), "held")
        self.assertFalse(self.express().take())
        holder.kill()
        holder.wait()
        holder.stdout.close()
        self.assertTrue(self.express().take())

    def test_it_is_not_a_slot(self):
        self.assertTrue(self.express().take())
        self.assertTrue(heavy.held_elsewhere(self.lock))
        self.assertEqual(heavy.hostload.slot_holders(self.folder), [])
        self.assertEqual(heavy.hostload.slots_in_use(self.folder), (0, 0))
        slots = heavy.Slots(1, self.folder, held=list, out=lambda _text: None)
        self.addCleanup(slots.release)
        self.assertEqual(slots.take(), 1)
        slots.release()
        with mock.patch.object(heavy.hostload, "memory", REAL_MEMORY), \
                mock.patch.object(heavy.hostload, "cpu_sample", lambda *_a, **_k: {"idle": 0.5, "saturated": False}):
            self.assertEqual(heavy.hostload.resources(None, self.folder, False)["slots_used"], 0)


    def test_closed_under_an_exclusive_hold_and_open_beside_a_plain_one(self):
        plain = {"pid": 4242, "what": "a screen capture", "since": time.time()}
        closed = self.express(GateSlots(held=[dict(plain, exclusive=True)]))
        self.assertFalse(closed.take())
        self.assertEqual(closed.why, "an exclusive UI hold")
        self.assertTrue(self.express(GateSlots(held=[plain])).take())

    def test_closed_by_the_memory_gate(self):
        with mock.patch.object(heavy.hostload, "memory", lambda: {"ram_gb": 64.0, "swap_gb": 30.0, "free_gb": 30.0}):
            gated = self.express()
            self.assertFalse(gated.take())
        self.assertIn("memory gate", gated.why)
        self.assertTrue(self.express().take())

    def test_closed_at_runaway_load_and_open_at_four_per_core(self):
        with mock.patch.object(heavy, "express_load", lambda: heavy.hostload.RUNAWAY):
            self.assertFalse(self.express().take())
        with mock.patch.object(heavy, "express_load", lambda: 4.0):
            self.assertTrue(self.express().take())

    def test_the_verdict_is_checked_again_under_the_store_lock(self):
        stale = heavy.express_read(self.key, self.store)
        heavy.express_note(self.key, [time.time(), 90.0, 0, 50], folder=self.store)  # a run that ended long since
        with mock.patch.object(heavy, "express_read", lambda _key, _folder=None: stale):
            self.assertFalse(self.express().take())
        self.assertFalse(heavy.held_elsewhere(self.lock))
        self.assertEqual(heavy.express_read(self.key, self.store)["open"], [])

    def test_a_store_that_cannot_be_written_gives_no_express(self):
        os.chmod(self.store, 0o500)
        self.addCleanup(os.chmod, self.store, 0o700)
        express = self.express()
        self.assertEqual(express.verdict(), "short")
        self.assertFalse(express.take())
        self.assertFalse(heavy.held_elsewhere(self.lock))


class FakeExpress:
    def __init__(self, free_after=None):
        self.tries, self.free_after = 0, free_after

    def take(self):
        self.tries += 1
        return self.free_after is not None and self.tries > self.free_after


def run_place_express(mode, snaps, slots, express):
    clock, said, queue = Clock(), [], list(snaps)

    def snapshot(_use_cache):
        return queue.pop(0) if len(queue) > 1 else queue[0]
    result = heavy.place(mode, snapshot, slots, sleep=clock.sleep, clock=clock, jitter=lambda: 2.0, out=said.append,
                         express=express)
    return result, said, clock


class ExpressPlacing(Alone):
    """A waiter stands in both lines: the slot tries go on exactly as before, and express is tried between them."""

    def setUp(self):
        heavy.PLACED.clear()

    def tearDown(self):
        heavy.PLACED.clear()

    def test_a_waiter_takes_express_when_it_frees(self):
        express = FakeExpress(free_after=2)
        (where, found), _said, clock = run_place_express("auto", [snap("busy")], FakeSlots(free_after=99), express)
        self.assertEqual((where, found), ("express", express))
        self.assertEqual(clock.sleeps, [heavy.POLL, heavy.POLL])
        self.assertEqual(heavy.PLACED["why"], "express")

    def test_it_never_waits_past_a_free_slot(self):
        daily = snap("wait", mine=0.5, theirs=0.8, here="Laptop")
        cases = [("auto", [snap("busy")], 3), ("auto", [snap("here", mine=0.5, theirs=9.0)], 0),
                 ("here", [dict(snap("busy"), theirs=None)], 5), ("auto", [snap("busy"), snap("there"), snap("busy")], 4),
                 ("auto", [snap("busy"), snap("busy"), snap("there"), snap("there")], 99), ("auto", [daily], 0)]
        for mode, snaps, free_after in cases:
            heavy.PLACED.clear()
            where, found, said, clock, _calls = run_place(mode, snaps, FakeSlots(free_after=free_after))
            heavy.PLACED.clear()
            express = FakeExpress()
            (where_x, found_x), said_x, clock_x = run_place_express(mode, snaps, FakeSlots(free_after=free_after), express)
            self.assertEqual((where_x, found_x, said_x, clock_x.sleeps), (where, found, said, clock.sleeps), (mode, snaps))
            if clock.sleeps:
                self.assertGreater(express.tries, 0, "express was tried while it waited")

    def test_a_job_waiting_for_a_worker_takes_express(self):
        slots, express = FakeSlots(), FakeExpress(free_after=1)
        (where, _found), _said, clock = run_place_express("auto", [snap("wait", mine=0.5, theirs=0.8, here="Laptop")],
                                                          slots, express)
        self.assertEqual((where, slots.tries, clock.now), ("express", 0, heavy.POLL))

    def test_express_goes_before_a_move_mid_wait(self):
        express = FakeExpress(free_after=1)
        (where, _found), said, _clock = run_place_express("auto", [snap("busy"), snap("there"), snap("there")],
                                                          FakeSlots(free_after=99), express)
        self.assertEqual((where, express.tries), ("express", 2))
        self.assertFalse(any("moves to" in line for line in said), said)

    def test_a_land_job_that_goes_express_leaves_its_marker(self):
        folder = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, folder, True)
        for name in ("slot1.lock", heavy.hostload.LAND_SLOT):
            other = heavy.FileLock(os.path.join(folder, name))
            self.assertTrue(other.take())
            self.addCleanup(other.release)
        slots = heavy.Slots(1, folder, held=list, out=lambda _text: None, land=True)
        seen = []
        express = FakeExpress()
        express.take = lambda: seen.append(sorted(os.listdir(folder))) or True
        local = {"here": None, "other": None, "choice": "here", "mine": {"per_core": 1.0}, "theirs": None,
                 "all_over": True}
        clock = Clock()

        def sleep(seconds):
            self.assertLess(len(clock.sleeps), 100, "express never came")
            clock.sleep(seconds)
        where, _found = heavy.place("here", lambda _c: local, slots, sleep=sleep, clock=clock, jitter=lambda: 0.0,
                                    out=lambda _text: None, announce=False, express=express)
        self.assertEqual(where, "express")
        self.assertTrue(any(heavy.LAND_WAIT.fullmatch(n) for n in seen[0]), seen)
        self.assertFalse(any(heavy.LAND_WAIT.fullmatch(n) for n in os.listdir(folder)))


class ExpressInMain(Patched):
    """main() with a command whose last three runs here were short."""

    def setUp(self):
        super().setUp()
        heavy.PLACED.clear()
        self.addCleanup(heavy.PLACED.clear)
        self.folder, self.work = tempfile.mkdtemp(), tempfile.mkdtemp()
        for folder in (self.folder, self.work):
            self.addCleanup(shutil.rmtree, folder, True)
        self.said = []
        for target, name, value in ((heavy, "SLOT_DIR", self.folder), (heavy, "say", self.said.append)):
            patcher = mock.patch.object(target, name, value)
            patcher.start()
            self.addCleanup(patcher.stop)
        open_gates(self)
        self.file = os.path.join(self.work, "ran")
        self.command = ["sh", "-c", f"echo once >> {q(self.file)}"]
        seed(heavy.express_key(self.command, os.getcwd()))
        self.snapshots = []
        inner = heavy.hostload.snapshot
        heavy.hostload.snapshot = lambda use_cache=True: self.snapshots.append(use_cache) or inner(use_cache)
        real_local = heavy.local_snapshot
        local = mock.patch.object(heavy, "local_snapshot", lambda *a: self.snapshots.append("local") or real_local(*a))
        local.start()
        self.addCleanup(local.stop)

    def test_a_short_command_runs_in_express_before_any_reading(self):
        self.assertEqual(heavy.main(["--", *self.command]), 0)
        self.assertEqual((self.modes, self.ran, self.moved, self.snapshots), ([], [], [], []))
        self.assertEqual(read(self.file), "once\n")
        self.assertEqual((heavy.PLACED["lane"], heavy.PLACED["why"], heavy.PLACED["verdict"]), ("express", "express", "short"))
        self.assertFalse(heavy.held_elsewhere(os.path.join(self.folder, heavy.EXPRESS_LOCK)))
        self.assertFalse(os.path.exists(os.path.join(self.folder, "take.lock")), "it took no take.lock")
        self.assertRegex("heavy: " + self.said[0], r"^heavy: slot \d+ of \d+ \(express\)")

    def test_there_never_uses_express(self):
        heavy.main(["--there", "--", *self.command])
        self.assertEqual(len(self.moved), 1)
        self.assertFalse(os.path.exists(self.file))
        self.assertFalse({"key", "lane"} & set(heavy.PLACED))

    def test_ui_commands_and_desk_tests_never_use_express(self):
        ui = ["npx", "electron", "--smoke", self.file]
        seed(heavy.express_key(ui, os.getcwd()))
        heavy.main(["--here", "--", *ui])
        self.assertEqual(self.ran, [ui])
        self.addCleanup(heavy.hostload.DESK.__setitem__, 0, None)
        heavy.hostload.DESK[0] = lambda: None
        heavy.main(["--here", "--", *self.command])
        self.assertEqual(self.ran, [ui, self.command])
        self.assertFalse(os.path.exists(self.file))
        self.assertFalse({"key", "lane"} & set(heavy.PLACED))

    def test_an_offloaded_or_served_run_never_uses_express(self):
        os.environ["MAC_LOAD_OFFLOADED"] = "1"
        self.addCleanup(os.environ.pop, "MAC_LOAD_OFFLOADED", None)
        heavy.main(["--", *self.command])
        self.assertEqual(self.ran, [self.command])
        self.assertFalse(os.path.exists(self.file))
        self.assertIsNone(heavy.express_for(self.command, "here", {"proto": heavy.PROTOCOL}, False, None))
        self.assertIsNone(heavy.express_for(self.command, "auto", None, True, None))
        self.assertIsNotNone(heavy.express_for(self.command, "auto", None, False, None))

    def test_express_busy_falls_through_to_place_with_express_passed(self):
        holder = heavy.FileLock(os.path.join(self.folder, heavy.EXPRESS_LOCK))
        self.assertTrue(holder.take())
        self.addCleanup(holder.release)
        given, inner = [], heavy.place
        heavy.place = lambda mode, snapshot, slots, **kw: given.append(kw) or inner(mode, snapshot, slots, **kw)
        heavy.main(["--", *self.command])
        self.assertIsInstance(given[0]["express"], heavy.Express)
        self.assertEqual(len(self.moved), 1)
        self.assertEqual(heavy.PLACED["verdict"], "short")
        self.assertNotIn("lane", heavy.PLACED)



class FileLockPidWrite(unittest.TestCase):
    """A FileLock whose pid write fails gives its flock back and raises, as a lock it couldn't open does."""

    def test_a_failed_pid_write_leaves_no_lock_held(self):
        folder = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, folder, True)
        for name in ("write", "ftruncate"):
            path = os.path.join(folder, f"{name}.lock")
            lock = heavy.FileLock(path)
            with mock.patch.object(heavy.os, name, side_effect=OSError(28, "No space left on device")):
                with self.assertRaises(OSError):
                    lock.take()
            self.assertFalse(lock.held, name)
            self.assertFalse(heavy.held_elsewhere(path), name)
            other = heavy.FileLock(path)
            self.assertTrue(other.take(), name)
            other.release()


class ExpressNeverStopsARun(Patched):
    """A bad history file or an error anywhere in express code leaves the run as it was before express: it runs in a
    numbered slot."""

    def setUp(self):
        super().setUp()
        heavy.PLACED.clear()
        self.addCleanup(heavy.PLACED.clear)
        self.folder, self.store = tempfile.mkdtemp(), tempfile.mkdtemp()
        for folder in (self.folder, self.store):
            self.addCleanup(shutil.rmtree, folder, True)
        for target, name, value in ((heavy, "SLOT_DIR", self.folder), (heavy, "EXPRESS_DIR", self.store),
                                    (heavy, "say", lambda _text: None)):
            patcher = mock.patch.object(target, name, value)
            patcher.start()
            self.addCleanup(patcher.stop)
        open_gates(self)
        self.command = ["sh", "-c", "true"]
        self.key = heavy.express_key(self.command, os.getcwd())

    def write(self, entries):
        with open(heavy.express_path(self.key, self.store), "w") as f:
            json.dump(history(entries, shape=self.key["shape"]), f)

    def test_a_string_peak_or_code_reads_as_no_history_and_the_command_runs(self):
        now = time.time()
        for bad in ([[now - 3, 1.0, 0, "big"]] * 3, [[now - 3, 1.0, "0", 50]] * 3, [[now - 3, 1.0, 0.5, 50]] * 3):
            self.write(bad)
            self.assertIsNone(heavy.express_read(self.key, self.store), bad)
            del self.ran[:]
            self.assertEqual(heavy.main(["--here", "--", *self.command]), 0, bad)
            self.assertEqual(self.ran, [self.command], bad)
            self.assertEqual(heavy.PLACED["verdict"], "new")
        self.write([[now - 3, 1.0, None, None], [now - 2, 1.0, 0, 12.5]])
        self.assertIsNotNone(heavy.express_read(self.key, self.store), "None and a float are whole")

    def test_a_boolean_in_a_history_reads_as_no_history_and_the_command_runs(self):
        now = time.time()
        for bad in ([[now - 3, 1.0, False, False]] * 3, [[now - 3, 1.0, 0, False]] * 3,
                    [[now - 3, False, 0, 50]] * 3, [[True, 1.0, 0, 50]] * 3):
            self.write(bad)
            self.assertIsNone(heavy.express_read(self.key, self.store), bad)
            del self.ran[:]
            self.assertEqual(heavy.main(["--here", "--", *self.command]), 0, bad)
            self.assertEqual(self.ran, [self.command], bad)
            self.assertEqual(heavy.PLACED["verdict"], "new", bad)

    def test_a_number_out_of_range_reads_as_no_history_and_the_next_run_writes_it_whole(self):
        now, huge = time.time(), 10 ** 400
        good = [[now - 3, 1.0, 0, 50]] * 3
        bad = [history([[huge, 1.0, 0, 50]] * 3, shape=self.key["shape"]),
               history(good, files={"a.test.ts": [[now - 3, huge, 0, 50]]}, shape=self.key["shape"]),
               history(good, marks=[[4242, huge, []]], shape=self.key["shape"]),
               history(good, marks=[[True, now - 3, []]], shape=self.key["shape"]),
               history(good, marks=[[2 ** 31, now - 3, []]], shape=self.key["shape"]),
               history(good, marks=[[4242, now - 3, [["a.test.ts"]]]], shape=self.key["shape"]),
               history([[now - 3, 1.0, huge, 50]] * 3, shape=self.key["shape"]),
               history([[now - 3, 1.0, 0, float("inf")]] * 3, shape=self.key["shape"])]
        for record in bad:
            with open(heavy.express_path(self.key, self.store), "w") as f:
                json.dump(record, f)
            self.assertIsNone(heavy.express_read(self.key, self.store), record)
            del self.ran[:]
            self.assertEqual(heavy.main(["--here", "--", *self.command]), 0, record)
            self.assertEqual(self.ran, [self.command], record)
            self.assertEqual(heavy.PLACED["verdict"], "new", record)
            self.assertIsNotNone(heavy.express_note(self.key, [time.time(), 1.0, 0, 50], folder=self.store), record)
            whole = heavy.express_read(self.key, self.store)
            self.assertEqual((len(whole["runs"]), whole["open"]), (1, []), record)
        self.write([[-1e11 + 1, 1.0, 0, 50], [1e11 - 1, 1.0, -3, 0.5]])
        self.assertIsNotNone(heavy.express_read(self.key, self.store), "inside the range is whole")

    def test_an_error_in_the_verdict_or_the_gates_runs_the_command_in_a_slot(self):
        seed(self.key, folder=self.store)
        with mock.patch.object(heavy, "express_verdict", side_effect=TypeError("bad history")):
            self.assertEqual(heavy.main(["--here", "--", *self.command]), 0)
        self.assertEqual(self.ran, [self.command])
        self.assertNotIn("key", heavy.PLACED)
        with mock.patch.object(heavy.hostload, "memory", side_effect=RuntimeError("vm_stat")):
            self.assertEqual(heavy.main(["--here", "--", *self.command]), 0)
        self.assertEqual(self.ran, [self.command] * 2)
        self.assertFalse(heavy.held_elsewhere(os.path.join(self.folder, heavy.EXPRESS_LOCK)))

    def test_an_error_after_the_lock_gives_it_back(self):
        seed(self.key, folder=self.store)
        express = heavy.Express(self.key, folder=self.folder, store=self.store, slots=GateSlots(), out=lambda _t: None)
        with mock.patch.object(heavy, "express_update", side_effect=ValueError("odd")):
            self.assertFalse(express.take())
        self.assertFalse(heavy.held_elsewhere(os.path.join(self.folder, heavy.EXPRESS_LOCK)))
        self.assertTrue(express.take())
        express.release()

    def test_a_waiter_whose_express_errs_still_gets_its_slot(self):
        seed(self.key, folder=self.store)
        broken = GateSlots()
        broken.held = mock.Mock(side_effect=RuntimeError("ps"))
        express = heavy.Express(self.key, folder=self.folder, store=self.store, slots=broken, out=lambda _t: None)
        with mock.patch.object(heavy, "place", self.saved["place"]):  # the real place, not Patched's
            (where, found), _said, clock = run_place_express("auto", [snap("busy")], FakeSlots(free_after=2), express)
        self.assertEqual((where, found, clock.sleeps), ("here", 1, [heavy.POLL, heavy.POLL, 2.0]))

    def test_a_history_write_that_errs_after_a_numbered_run_keeps_its_exit_code(self):
        heavy.PLACED["key"] = self.key
        slots = heavy.Slots(1, self.folder, held=list)
        with mock.patch.object(heavy, "express_note", side_effect=TypeError("odd")):
            code = self.saved["run_here"](["sh", "-c", "exit 3"], slots.take(), slots, "Server")
        self.assertEqual(code, 3)
        self.assertFalse(heavy.held_elsewhere(os.path.join(self.folder, "slot1.lock")))


class ExpressRun(Alone):
    """run_express with real sh -c children, EXPRESS_LIMIT at 0.5 s."""
    limit = 0.5

    def setUp(self):
        heavy.PLACED.clear()
        self.addCleanup(heavy.PLACED.clear)
        self.folder, self.store, self.work = tempfile.mkdtemp(), tempfile.mkdtemp(), tempfile.mkdtemp()
        for folder in (self.folder, self.store, self.work):
            self.addCleanup(shutil.rmtree, folder, True)
        self.err = io.StringIO()
        for target, name, value in ((heavy, "EXPRESS_LIMIT", self.limit), (heavy, "POLL", 0.05),
                                    (heavy, "EXPRESS_DIR", self.store), (sys, "stderr", self.err)):
            patcher = mock.patch.object(target, name, value)
            patcher.start()
            self.addCleanup(patcher.stop)
        open_gates(self)
        self.count, self.stop = os.path.join(self.work, "count"), os.path.join(self.work, "stop")
        self.lock, self.slot1 = os.path.join(self.folder, heavy.EXPRESS_LOCK), os.path.join(self.folder, "slot1.lock")
        self.addCleanup(lambda: open(self.stop, "w").close())  # a failed test's waiting child still ends

    def command(self, wait=False):
        # It also ends once the folder is gone: a failed test's cleanup can remove the stop file before the child sees it.
        loop = f"while [ ! -e {q(self.stop)} ] && [ -d {q(self.work)} ]; do sleep 0.02; done; " if wait else ""
        return ["sh", "-c", f"echo run >> {q(self.count)}; {loop}true"]

    def start(self, tag="x"):
        key = {"shape": [self.work, ".", f"sh -c {tag}"], "files": ["a.test.ts"]}
        seed(key, folder=self.store)
        slots = heavy.Slots(1, self.folder, held=list)
        express = heavy.Express(key, folder=self.folder, store=self.store, slots=slots)
        self.assertTrue(express.take())
        return key, slots, express

    def in_thread(self, command, express, slots):
        result = []
        thread = threading.Thread(target=lambda: result.append(heavy.run_express(command, express, slots, "Server")),
                                  daemon=True)
        thread.start()
        return thread, result

    def until(self, check, within=10.0):
        end = time.monotonic() + within
        while not check():
            self.assertLess(time.monotonic(), end, "timed out")
            time.sleep(0.02)

    def lines(self):
        return ["heavy: " + line if not line.startswith("heavy: ") else line for line in self.err.getvalue().splitlines()]

    def test_the_started_line_matches_the_slot_line_callers_wait_for(self):
        _key, slots, express = self.start()
        heavy.run_express(self.command(), express, slots, "Server")
        lines = self.err.getvalue().splitlines()
        self.assertRegex(lines[0], r"^heavy: slot \d+ of \d+ ")
        self.assertEqual(lines[0], f"heavy: slot 1 of 1 (express) on {heavy.mac_name('Server')}, at nice 10: this "
                                   "command's last run took under 0.5 s.")

    def test_a_start_refused_for_changed_inputs_is_marked_and_an_exit_3_is_not(self):
        _key, slots, express = self.start()
        self.assertEqual(heavy.run_express(["sh", "-c", "exit 3"], express, slots, "Server"), 3)
        self.assertNotIn("unstarted", heavy.PLACED)
        heavy.PLACED.clear()
        _key, slots, express = self.start()
        with mock.patch.object(heavy.RUN, "unchanged", lambda: False):
            self.assertEqual(heavy.run_express(self.command(), express, slots, "Server"), 3)
        self.assertEqual(heavy.PLACED, {"unstarted": "inputs"})
        self.assertFalse(os.path.exists(self.count))
        self.assertFalse(heavy.held_elsewhere(self.lock))

    def test_a_30_s_run_lets_the_next_in_until_60_s_but_not_one_actions_would_take(self):
        key = {"shape": [self.work, ".", "sh -c thirty"], "files": []}
        heavy.express_note(key, [time.time() - 60, 30.0, 0, 50], folder=self.store)
        slots = heavy.Slots(1, self.folder, held=list)
        kept = heavy.Express(key, folder=self.folder, store=self.store, slots=slots, rule=heavy.EXPRESS_ACTIONS)
        self.assertFalse(kept.take(), "a run Actions would take needs three under 20 s")
        with mock.patch.object(heavy, "EXPRESS_LIMIT", 60.0):
            express = heavy.Express(key, folder=self.folder, store=self.store, slots=slots)
            self.assertTrue(express.take())
            thread, result = self.in_thread(self.command(wait=True), express, slots)
            self.until(lambda: os.path.exists(self.count))
            time.sleep(self.limit + 0.3)
            self.assertTrue(heavy.held_elsewhere(self.lock) or express.held)
            self.assertNotIn("moved", heavy.PLACED)
            open(self.stop, "w").close()
            thread.join(10)
        self.assertEqual(result, [0])
        self.assertIn("this command's last run took under 60 s.", self.err.getvalue())

    def test_a_short_run_records_itself_and_frees_the_lock(self):
        key, slots, express = self.start()
        with mock.patch.object(heavy, "EXPRESS_LIMIT", 20.0):  # on a full Mac even `true` took 0.5 s
            self.assertEqual(heavy.run_express(self.command(), express, slots, "Server"), 0)
        record = heavy.express_read(key, self.store)
        self.assertEqual(record["open"], [])
        self.assertEqual((len(record["runs"]), record["runs"][-1][2]), (3, 0))
        self.assertLess(record["runs"][-1][1], 20.0)
        self.assertFalse(heavy.held_elsewhere(self.lock))
        self.assertEqual((heavy.PLACED["lane"], heavy.PLACED["where"]), ("express", "here"))
        self.assertNotIn("moved", heavy.PLACED)
        self.assertLess(heavy.PLACED["ran"], 20.0)

    def test_a_run_past_the_limit_takes_a_numbered_slot_and_frees_express(self):
        key, slots, express = self.start()
        thread, result = self.in_thread(self.command(wait=True), express, slots)
        self.until(lambda: "moved" in heavy.PLACED)
        self.assertTrue(heavy.held_elsewhere(self.slot1))
        self.assertEqual(read(self.slot1), str(os.getpid()))
        self.assertFalse(heavy.held_elsewhere(self.lock))
        open(self.stop, "w").close()
        thread.join(10)
        self.assertEqual(result, [0])
        self.assertFalse(heavy.held_elsewhere(self.slot1) or heavy.held_elsewhere(self.lock))
        last = heavy.express_read(key, self.store)["runs"][-1]
        self.assertGreaterEqual(last[1], self.limit)
        self.assertGreaterEqual(heavy.PLACED["moved"], self.limit)
        moved = [line for line in self.err.getvalue().splitlines() if "express slot is free" in line]
        self.assertEqual(moved, ["heavy: past 0.5 s, so this run is now in slot 1 of 1 and the express slot is free."])
        self.assertNotRegex(moved[0], r"^heavy: slot")
        self.assertEqual(heavy.express_verdict(heavy.express_read(key, self.store), key["files"], time.time()), "long")

    def test_past_the_limit_with_no_free_slot_it_keeps_express_to_the_end(self):
        other = heavy.FileLock(self.slot1)
        self.assertTrue(other.take())
        self.addCleanup(other.release)
        key, slots, express = self.start()
        thread, result = self.in_thread(self.command(wait=True), express, slots)
        self.until(lambda: "keeps the express slot" in self.err.getvalue())
        time.sleep(0.3)  # a few more tries for a slot
        self.assertTrue(heavy.held_elsewhere(self.lock))
        open(self.stop, "w").close()
        thread.join(10)
        self.assertEqual(result, [0])
        self.assertFalse(heavy.held_elsewhere(self.lock))
        self.assertNotIn("moved", heavy.PLACED)
        self.assertGreaterEqual(heavy.express_read(key, self.store)["runs"][-1][1], self.limit)
        self.assertFalse(any(line.startswith("heavy: slot") for line in self.err.getvalue().splitlines()[1:]))

    def test_the_command_runs_once(self):
        for case in ("short", "moved", "kept"):
            for path in (self.count, self.stop):
                if os.path.exists(path):
                    os.unlink(path)
            heavy.PLACED.clear()
            other = heavy.FileLock(self.slot1)
            if case == "kept":
                self.assertTrue(other.take())
            _key, slots, express = self.start(case)
            thread, result = self.in_thread(self.command(wait=case != "short"), express, slots)
            if case != "short":
                self.until(lambda: "moved" in heavy.PLACED if case == "moved" else
                           self.err.getvalue().count("keeps the express slot") == 1)
                open(self.stop, "w").close()
            thread.join(10)
            other.release()
            self.assertEqual((case, result, read(self.count)), (case, [0], "run\n"))

    def test_a_term_signal_ends_the_child_and_closes_the_mark(self):
        key, slots, express = self.start()
        began = os.path.join(self.work, "began")

        def term():
            self.until(lambda: os.path.exists(began))
            time.sleep(self.limit + 0.2)
            os.kill(os.getpid(), signal.SIGTERM)
        threading.Thread(target=term, daemon=True).start()
        code = heavy.run_express(["sh", "-c", f"touch {q(began)}; sleep 30; true"], express, slots, "Server")
        self.assertEqual(code, 128 + signal.SIGTERM)
        record = heavy.express_read(key, self.store)
        self.assertEqual(record["open"], [])
        self.assertEqual(record["runs"][-1][2], 128 + signal.SIGTERM)
        self.assertGreaterEqual(record["runs"][-1][1], self.limit)
        self.assertFalse(heavy.held_elsewhere(self.lock))

    def test_a_killed_heavy_leaves_an_open_mark_that_reads_long(self):
        gate = heavy.hostload.mem_gate(REAL_MEMORY())
        if gate or REAL_EXPRESS_LOAD() >= heavy.hostload.RUNAWAY:
            self.skipTest(f"express is shut on this Mac now: {gate or 'runaway load'}")
        logs, holds, pidfile = tempfile.mkdtemp(), tempfile.mkdtemp(), os.path.join(self.work, "pid")
        for folder in (logs, holds):
            self.addCleanup(shutil.rmtree, folder, True)
        command = ["sh", "-c", f"echo $$ > {q(pidfile)}; exec sleep 30"]
        key = heavy.express_key(command, self.work)
        seed(key, folder=self.store)
        env = dict(os.environ, MAC_LOAD_EXPRESS=self.store, MAC_LOAD_SLOT_DIR=self.folder, MAC_LOAD_PLACEMENTS=logs,
                   MAC_LOAD_HOLD_DIR=holds, HEAVY_SLOTS="9", MAC_LOAD_SAVER_LAST=heavy.hostload.SAVER_LAST)
        runner = subprocess.Popen([sys.executable, os.path.join(ROOT, "heavy"), "--here", "--", *command],
                                  cwd=self.work, env=env, stderr=subprocess.PIPE, text=True)
        self.addCleanup(lambda: runner.poll() is None and runner.kill())
        said = []
        for line in runner.stderr:
            said.append(line)
            if "slot" in line:
                break
        self.assertIn("(express)", said[-1], said)
        self.until(lambda: os.path.exists(pidfile) and read(pidfile).strip())
        child = int(read(pidfile))
        self.addCleanup(lambda: subprocess.run(["kill", "-9", str(child)], capture_output=True))
        runner.kill()
        runner.wait()
        self.assertFalse(heavy.held_elsewhere(self.lock), "the kernel frees a killed holder's lock")
        record = heavy.express_read(key, self.store)
        self.assertEqual([m[0] for m in record["open"]], [runner.pid])
        t = record["open"][0][1]
        with mock.patch.object(heavy, "EXPRESS_LIMIT", 20.0):
            self.assertEqual(heavy.express_verdict(record, key["files"], t + 20.0), "long")
            settled = heavy.express_update(key, lambda _record: None, self.store)
            self.assertEqual(settled["open"], [])
            self.assertEqual(heavy.express_verdict(settled, key["files"], time.time()), "long",
                             "the next writer turns a dead run's mark into a long run")

    def test_a_watcher_that_cannot_start_leaves_the_run_in_express_to_its_end(self):
        key, slots, express = self.start()

        class NoThread(threading.Thread):
            def start(self):
                raise RuntimeError("can't start new thread")
        began = time.monotonic()
        with mock.patch.object(heavy.threading, "Thread", NoThread):
            code = heavy.run_express(["sh", "-c", f"echo run >> {q(self.count)}; sleep 0.8; exit 4"], express, slots,
                                     "Server")
        self.assertEqual(code, 4, "the command's own exit code, not 127")
        self.assertGreaterEqual(time.monotonic() - began, 0.8, "heavy waited for the command")
        self.assertEqual(read(self.count), "run\n")
        self.assertNotIn("moved", heavy.PLACED)
        self.assertEqual(heavy.express_read(key, self.store)["runs"][-1][2], 4)
        self.assertFalse(heavy.held_elsewhere(self.lock) or heavy.held_elsewhere(self.slot1))

    def test_a_slot_try_that_fails_after_taking_a_slot_counts_as_moved(self):
        key = {"shape": [self.work, ".", "sh -c land"], "files": ["a.test.ts"]}
        seed(key, folder=self.store)

        def out(_line):
            raise OSError("stderr closed")
        slots = heavy.Slots(1, self.folder, held=list, out=out, land=True)
        slots.queue()  # a land-queue job waiting here, so its take announces the slot it took
        self.assertIsNotNone(slots.marker)
        express = heavy.Express(key, folder=self.folder, store=self.store, slots=slots)
        self.assertTrue(express.take())
        thread, result = self.in_thread(self.command(wait=True), express, slots)
        self.until(lambda: "moved" in heavy.PLACED)
        time.sleep(0.3)  # a watcher that missed the move would try again every POLL
        land = os.path.join(self.folder, heavy.hostload.LAND_SLOT)
        self.assertEqual((heavy.held_elsewhere(self.slot1), heavy.held_elsewhere(land)), (True, False),
                         "exactly one slot lock is held")
        self.assertFalse(heavy.held_elsewhere(self.lock), "express is free")
        open(self.stop, "w").close()
        thread.join(10)
        self.assertEqual(result, [0])
        self.assertFalse(heavy.held_elsewhere(self.slot1) or heavy.held_elsewhere(land), "run_express gave it back")

    def test_run_child_waits_for_the_command_when_on_start_fails(self):
        done = os.path.join(self.work, "done")

        def on_start(_child):
            raise RuntimeError("can't start new thread")
        with self.assertRaises(RuntimeError):
            heavy.run_child(["sh", "-c", f"sleep 0.3; touch {q(done)}"], on_start=on_start)
        self.assertTrue(os.path.exists(done), "the command ended before run_child gave up")

    def test_run_child_cleans_up_the_group_when_on_start_fails(self):
        pidfile = os.path.join(self.work, "left")
        mark = f"sleep 32{os.getpid() % 1000:03d}"  # a descendant that ignores TERM, left in the group

        def on_start(_child):
            raise RuntimeError("can't start new thread")

        def term():
            self.until(lambda: os.path.exists(pidfile) and read(pidfile).strip())
            os.kill(os.getpid(), signal.SIGTERM)  # run_child forwards it to the group
        threading.Thread(target=term, daemon=True).start()
        self.addCleanup(lambda: subprocess.run(["pkill", "-9", "-f", mark], capture_output=True))
        with self.assertRaises(RuntimeError):
            heavy.run_child(["sh", "-c", f"(trap '' TERM; exec {mark}) & echo $! > {q(pidfile)}; "
                                         f"while [ -d {q(self.work)} ]; do sleep 0.02; done"], on_start=on_start)
        self.assertTrue(gone(mark, within=2.0), "the group got its SIGKILL before the error came out")

    def test_the_end_of_a_run_never_waits_on_a_watcher_stuck_taking_a_slot(self):
        turn = heavy.FileLock(os.path.join(self.folder, "take.lock"))
        self.assertTrue(turn.take())  # another heavy's slot try holds take.lock
        self.addCleanup(turn.release)
        _key, slots, express = self.start()
        thread, result = self.in_thread(self.command(wait=True), express, slots)
        self.until(lambda: [t for t in threading.enumerate() if getattr(t, "_target", None) is heavy.express_watch])
        watcher = [t for t in threading.enumerate() if getattr(t, "_target", None) is heavy.express_watch][0]
        time.sleep(self.limit + 0.3)  # the watcher is in Slots.take, waiting for take.lock
        ended = time.monotonic()
        open(self.stop, "w").close()
        thread.join(10)
        self.assertEqual(result, [0])
        self.assertLess(time.monotonic() - ended, 2.0, "the exit code came within about a second")
        self.assertFalse(heavy.held_elsewhere(self.lock), "express is free")
        self.assertTrue(watcher.is_alive())
        turn.release()  # the watcher's try goes on, takes slot 1, sees the run ended, and gives it back
        watcher.join(10)
        self.assertFalse(watcher.is_alive())
        self.assertFalse(heavy.held_elsewhere(self.slot1), "the watcher gave back the slot it took after the end")
        self.assertFalse(heavy.held_elsewhere(self.lock))
        self.assertNotIn("moved", heavy.PLACED)

    def line(self):
        return [n for n in os.listdir(self.folder) if n.startswith("line-")]

    def test_past_the_limit_it_waits_in_line_behind_an_earlier_run(self):
        other = heavy.FileLock(self.slot1)
        self.assertTrue(other.take())
        self.addCleanup(other.release)
        earlier = heavy.FileLock(os.path.join(self.folder, f"line-{time.time_ns():020d}-{os.getppid()}.wait"))
        self.assertTrue(earlier.take())
        self.addCleanup(earlier.release)
        _key, slots, express = self.start()
        slots.arrived = 1  # a wait before it got express is over: its command runs
        thread, result = self.in_thread(self.command(wait=True), express, slots)
        self.until(lambda: len(self.line()) == 2)
        other.release()
        time.sleep(0.3)  # a few more tries for the free slot
        self.assertNotIn("moved", heavy.PLACED, "the run that has waited longer goes first")
        self.assertTrue(heavy.held_elsewhere(self.lock))
        os.unlink(earlier.path)
        earlier.release()
        self.until(lambda: "moved" in heavy.PLACED)
        self.assertEqual(self.line(), [])
        open(self.stop, "w").close()
        thread.join(10)
        self.assertEqual(result, [0])

    def test_the_end_of_a_run_gives_up_its_place_with_a_try_still_under_way(self):
        other = heavy.FileLock(self.slot1)
        self.assertTrue(other.take())
        self.addCleanup(other.release)
        _key, slots, express = self.start()
        thread, result = self.in_thread(self.command(wait=True), express, slots)
        self.until(lambda: len(self.line()) == 1)
        turn = heavy.FileLock(os.path.join(self.folder, "take.lock"))
        self.until(turn.take)
        self.addCleanup(turn.release)
        self.until(lambda: express.taking)
        open(self.stop, "w").close()
        thread.join(10)
        self.assertEqual(result, [0])
        self.assertEqual(self.line(), [], "heavy exits now, with its watcher still waiting for take.lock")
        turn.release()
        self.until(lambda: not express.taking)
        self.assertEqual(self.line(), [], "and that try gets in no line")

    def test_a_normal_run_records_its_length_for_the_next_verdict(self):
        key = {"shape": [self.work, ".", "npx tsx --test <files>"], "files": ["a.test.ts"]}
        heavy.PLACED["key"] = key

        def run(command):
            slots = heavy.Slots(1, self.folder, held=list)
            code = heavy.run_here(command, slots.take(), slots, "Server")
            return heavy.express_verdict(heavy.express_read(key, self.store), key["files"], time.time()), code
        with mock.patch.object(heavy, "EXPRESS_LIMIT", 20.0):  # on a full Mac even `true` took 0.5 s
            self.assertEqual([run(["sh", "-c", "true"]) for _ in range(3)], [("short", 0)] * 3)
            self.assertEqual(run(["sh", "-c", "exit 3"]), ("short", 3), "a quick failure says nothing")
        self.assertEqual(run(["sh", "-c", "sleep 0.6"]), ("long", 0))
        self.assertEqual(sorted(heavy.express_read(key, self.store)["files"]), ["a.test.ts"])
        self.assertGreaterEqual(heavy.PLACED["ran"], 0.6)




class PushSnapshotTests(unittest.TestCase):
    """Runs sent from one worktree at once push to the same refs in the other Mac's cache (2026-12-21)."""

    def test_pushes_sent_together_all_land(self):
        with tempfile.TemporaryDirectory() as tmp:
            cache, src = os.path.join(tmp, "cache.git"), os.path.join(tmp, "src")
            subprocess.run(["git", "init", "-q", "--bare", cache], check=True)
            subprocess.run(["git", "init", "-q", src], check=True)
            git = ["git", "-C", src, "-c", "user.name=t", "-c", "user.email=t@t"]
            subprocess.run([*git, "commit", "-q", "--allow-empty", "-m", "a"], check=True)
            commits = [subprocess.run([*git, "commit-tree", "-m", f"s{i}", "HEAD^{tree}"], check=True,
                                      capture_output=True, text=True).stdout.strip() for i in range(4)]
            results = [None] * len(commits)

            def push(i):
                results[i] = heavy.push_snapshot(["git", "-C", src, "push", "--force", "--quiet", cache,
                                                  f"{commits[i]}:refs/offload/slug",
                                                  "+HEAD:refs/remotes/origin/main"], dict(os.environ))
            threads = [threading.Thread(target=push, args=(i,)) for i in range(len(commits))]
            for t in threads:
                t.start()
            for t in threads:
                t.join()
            self.assertEqual([r.returncode for r in results], [0] * len(commits), [r.stderr for r in results])

    def test_a_retry_never_forces_origin_main_again(self):
        calls = []

        def run(argv, **_kw):
            calls.append(list(argv))
            if len(calls) == 1:
                return subprocess.CompletedProcess(argv, 1, "", "remote: error: cannot lock ref 'refs/remotes/origin/main'")
            return subprocess.CompletedProcess(argv, 0, "", "")
        argv = ["git", "push", "--force", "c", "abc:refs/offload/s", "+refs/remotes/origin/main:refs/remotes/origin/main"]
        with mock.patch.object(heavy.subprocess, "run", run), mock.patch.object(heavy.time, "sleep"):
            self.assertEqual(heavy.push_snapshot(argv, {}).returncode, 0)
        self.assertEqual(calls, [argv, argv[:-1]])

    def test_only_a_lost_lock_is_tried_again(self):
        calls = []

        def run(argv, **_kw):
            calls.append(argv)
            return subprocess.CompletedProcess(argv, 128, "", "fatal: Could not read from remote repository.")
        with mock.patch.object(heavy.subprocess, "run", run), mock.patch.object(heavy.time, "sleep") as sleep:
            self.assertEqual(heavy.push_snapshot(["git", "push"], {}).returncode, 128)
        self.assertEqual((len(calls), sleep.call_count), (1, 0))

    def test_a_lock_still_lost_after_every_try_fails(self):
        def run(argv, **_kw):
            return subprocess.CompletedProcess(argv, 1, "", "remote: error: cannot lock ref 'refs/offload/x'")
        with mock.patch.object(heavy.subprocess, "run", run), mock.patch.object(heavy.time, "sleep") as sleep:
            self.assertEqual(heavy.push_snapshot(["git", "push"], {}).returncode, 1)
        self.assertEqual(sleep.call_count, heavy.PUSH_TRIES - 1)


class GiveBack(Alone):
    """A sent run that waits GIVE_BACK_AFTER on its worker for a slot goes back to the sender while another Mac takes
    it now, and the sender places it again without that worker, at most GIVE_BACKS times (2026-12-22)."""

    MACS = {"Laptop": {"name": "Laptop", "role": "daily"}, "Server": {"name": "Server"},
            "Spare": {"name": "Spare"}, "Third": {"name": "Third"}}
    FREE = {"per_core": 1.1, "room": 4, "held": []}
    FULL = {"per_core": 7.4, "room": 0, "held": []}

    def setUp(self):
        saved = dict(heavy.hostload.MACS)
        self.addCleanup(lambda: (heavy.hostload.MACS.clear(), heavy.hostload.MACS.update(saved)))
        heavy.hostload.MACS.clear()
        heavy.hostload.MACS.update({mac: dict(facts) for mac, facts in self.MACS.items()})
        saved_allowed = set(heavy.hostload.ALLOWED)
        self.addCleanup(lambda: (heavy.hostload.ALLOWED.clear(), heavy.hostload.ALLOWED.update(saved_allowed)))
        saved_land = heavy.hostload.LAND[0]
        self.addCleanup(lambda: heavy.hostload.LAND.__setitem__(0, saved_land))
        heavy.hostload.LAND[0] = False
        self.ran = []

    # ---- the worker's side

    def test_no_offer_or_a_land_job_never_gives_back(self):
        self.assertIsNone(heavy.give_back_check({}, ["npm", "test"], "Server"))
        # A worker's own test of the landing decides (hostload.LAND, sent_landing): until 2026-12-28 the sender's word did.
        offer = {"give_back": {"sender": "Laptop"}, "land": True}
        self.assertIsNotNone(heavy.give_back_check(offer, ["npm", "test"], "Server"))
        heavy.hostload.LAND[0] = True
        self.assertIsNone(heavy.give_back_check(offer, ["npm", "test"], "Server"))

    def test_it_gives_back_only_after_the_wait_and_only_when_another_mac_takes_it(self):
        clock, reads = Clock(), []
        loads = {"Spare": self.FULL, "Third": self.FULL}

        def read(mac):
            reads.append(mac)
            return loads.get(mac)
        check = heavy.give_back_check({"give_back": {"sender": "Laptop"}, "cache": "c/fleet.git"},
                                      ["npm", "test"], "Server", clock=clock, read=read)
        clock.now = heavy.GIVE_BACK_AFTER - 1
        self.assertIsNone(check("a slot", clock.now))
        self.assertEqual(reads, [], "nothing read before GIVE_BACK_AFTER")
        clock.now = heavy.GIVE_BACK_AFTER
        self.assertIsNone(check("a slot", clock.now), "a fleet-wide busy period keeps it where it is")
        self.assertEqual(sorted(reads), ["Spare", "Third"], "never this Mac or the sender")
        loads["Third"] = self.FREE
        clock.now += heavy.GIVE_BACK_EVERY - 1
        self.assertIsNone(check("a slot", clock.now), "the other Macs are read at most every GIVE_BACK_EVERY")
        self.assertEqual(len(reads), 2)
        clock.now += 1
        why = check("a slot", clock.now)
        self.assertIn("on Server for a slot, and Third takes it now", why)


    def test_the_sender_reads_which_give_back_it_was(self):
        for code, actions in ((heavy.GIVE_BACK, False), (heavy.GIVE_BACK_ACTIONS, True)):
            with mock.patch.object(heavy, "say"), self.assertRaises(heavy.GaveBack) as raised:
                heavy.stream(["sh", "-c", f"exit {code}"], b"{}\n", "Server", "m")
            self.assertEqual(raised.exception.actions, actions)

    def test_only_time_spent_waiting_counts_never_the_setup_before_it(self):
        # Codex: the clock started at serve_run's start, so a 5-minute checkout gave a
        # run back on its first slot poll.
        clock = Clock()
        check = heavy.give_back_check({"give_back": {"sender": "Laptop"}, "cache": "c/fleet.git"},
                                      ["npm", "test"], "Server", clock=clock, read=lambda mac: self.FREE)
        clock.now = 10 * heavy.GIVE_BACK_AFTER  # checkout, local files and npm ci took this long
        self.assertIsNone(check("a slot", heavy.POLL), "the first poll of the slot wait")
        check.ended(heavy.GIVE_BACK_AFTER / 2)  # the mirror's wait before
        self.assertIsNone(check("a slot", heavy.GIVE_BACK_AFTER / 2 - 1))
        self.assertIn("waited 5m00s on Server for a slot", check("a slot", heavy.GIVE_BACK_AFTER / 2))

    def test_a_slot_freed_during_the_reads_is_taken_not_given_back(self):
        # Codex: the reads take seconds, and a slot freed meanwhile still went back.
        tries, asked = iter([False, True]), []

        class Back:
            def __call__(self, what, waited):
                asked.append(what)
                return "Third takes it now"

            def ended(self, waited):
                pass
        with mock.patch.object(heavy, "POLL", 0), mock.patch.object(heavy, "JITTER", (0, 0)):
            heavy.wait_for(lambda: next(tries), "a slot", FakeWatch(), give_back=Back())
            self.assertEqual(asked, ["a slot"])
            with self.assertRaises(heavy.GivingBack):
                heavy.wait_for(lambda: False, "a slot", FakeWatch(), give_back=Back())

    def test_the_sender_macs_that_gave_it_back_and_off_list_macs_never_count(self):
        free = lambda mac: self.FREE  # noqa: E731
        back = {"sender": "Laptop", "skip": ["Spare"]}
        self.assertEqual(heavy.taker_now("Server", back, "fleet", ["npm", "test"], read=free), "Third")
        back["skip"].append("Third")
        self.assertIsNone(heavy.taker_now("Server", back, "fleet", ["npm", "test"], read=free))
        heavy.hostload.MACS["Third"]["signs"] = False
        self.assertIsNone(heavy.taker_now("Server", {"sender": "Laptop", "skip": ["Spare"], "signs": True},
                                          "fleet", ["npm", "test"], read=free), "a run that signs skips it")
        heavy.hostload.MACS["Third"].pop("signs")
        heavy.hostload.MACS["Third"].update(rented=True, projects={"fleet": [r"scripts/mac\.sh test"]})
        heavy.hostload.ALLOWED.clear()
        self.assertIsNone(heavy.taker_now("Server", {"sender": "Laptop", "skip": ["Spare"]}, "fleet",
                                          ["npm", "run", "mac:build"], read=free), "off its list")
        self.assertEqual(heavy.taker_now("Server", {"sender": "Laptop", "skip": ["Spare"]}, "fleet",
                                         ["scripts/mac.sh", "test"], read=free), "Third", "on its list")

    def serve(self, took, taker, offer=True, ssh=5):
        """serve_run with took() standing for each try for a slot, taker for taker_now and ssh for the Mac's open SSH
        connections: (exit, commands run, stderr)."""
        import contextlib
        import io
        folder = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, folder, True)
        serve = {"proto": heavy.PROTOCOL, "mirror": os.path.join(folder, "m"), "cache": os.path.join(folder, "x.git"),
                 "cwd": ".", "from": "Laptop"}
        if offer:
            serve["give_back"] = {"sender": "Laptop", "skip": []}
        ran, held = [], []

        class Slots:
            count, number, why, offscreen, ui, saving = 1, 1, None, None, False, None

            def __init__(self, *_a, **_kw):
                pass

            def take(self):
                if took():
                    held.append(1)
                    return 1
                return None

            def release(self):
                held.clear()
        with mock.patch.object(heavy.hostload, "this_mac", return_value="Server"), \
                mock.patch.object(heavy.hostload, "local_load", return_value={"per_core": 7.4}), \
                mock.patch.object(heavy, "read_line", return_value='{"files": {}}'), \
                mock.patch.object(heavy, "Watch", FakeWatch), \
                mock.patch.object(heavy, "slot_count", return_value=1), \
                mock.patch.object(heavy, "Slots", Slots), \
                mock.patch.object(heavy, "taker_now", taker), \
                mock.patch.object(heavy.hostload, "process_table", return_value={"ssh": ssh}), \
                mock.patch.object(heavy, "prune_mirrors", return_value=[]), \
                mock.patch.object(heavy, "space_problem", return_value=None), \
                mock.patch.multiple(heavy, check_out=mock.DEFAULT, place_local_files=mock.DEFAULT, own_main=mock.DEFAULT), \
                mock.patch.object(heavy, "work_folder", return_value=folder), \
                mock.patch.object(heavy, "prepare"), \
                mock.patch.object(heavy, "GIVE_BACK_AFTER", 0), mock.patch.object(heavy, "GIVE_BACK_EVERY", 0), \
                mock.patch.object(heavy, "POLL", 0), mock.patch.object(heavy, "JITTER", (0, 0)), \
                mock.patch.object(heavy, "run_child", side_effect=lambda argv, **kw: ran.append(argv) or 0), \
                contextlib.redirect_stderr(io.StringIO()) as err:
            code = heavy.serve_run(serve, ["npm", "test"])
        self.assertEqual(held, [], "no slot held once it ends")
        return code, ran, err.getvalue()

    def test_a_run_past_the_ssh_limit_goes_back_at_once(self):
        """Senders that all read room at once can't fill Remote Login: each arrival counts itself."""
        most = heavy.hostload.SSH_TURN_BACK
        self.assertLess(heavy.hostload.SSH_GATE, most)
        self.assertLess(most, heavy.hostload.SSH_CAP)
        code, ran, said = self.serve(lambda: True, lambda *a, **k: None, ssh=most + 1)
        self.assertEqual((code, ran), (heavy.GIVE_BACK, []))
        self.assertIn(f"has {most + 1} SSH connections open", said)
        for offer, ssh in ((True, most), (True, None), (False, most + 1)):
            self.assertEqual(self.serve(lambda: True, lambda *a, **k: None, offer, ssh)[:1], (0,), (offer, ssh))

    def test_a_waiting_run_goes_back_before_it_starts(self):
        code, ran, said = self.serve(lambda: False, lambda *a, **k: "Third")
        self.assertEqual((code, ran), (heavy.GIVE_BACK, []))
        self.assertIn("and Third takes it now, so it goes back to Laptop to be placed again.", said)
        self.assertNotIn("heavy: started on", said)

    def test_no_other_mac_taking_it_keeps_it_waiting(self):
        tries = iter([False, False, False, True])
        code, ran, said = self.serve(lambda: next(tries), lambda *a, **k: None)
        self.assertEqual((code, len(ran)), (0, 1))
        self.assertIn("heavy: started on Server", said)

    def test_a_run_with_a_free_slot_or_no_offer_never_asks(self):
        never = lambda *a, **k: self.fail("taker_now")  # noqa: E731
        self.assertEqual(self.serve(lambda: True, never)[:2], (0, [["nice", "-n", "10", "npm", "test"]]))
        tries = iter([False, False, True])
        self.assertEqual(self.serve(lambda: next(tries), never, offer=False)[0], 0)

    # ---- the link

    def test_a_give_back_before_the_started_line_is_its_own_error(self):
        with mock.patch.object(heavy, "say"):
            with self.assertRaises(heavy.GaveBack):
                heavy.stream(["sh", "-c", f"exit {heavy.GIVE_BACK}"], b"{}\n", "Server", "m")
            with self.assertRaises(heavy.OffloadError) as other:
                heavy.stream(["sh", "-c", "exit 4"], b"{}\n", "Server", "m")
            self.assertNotIsInstance(other.exception, heavy.GaveBack)

    def test_a_started_run_never_moves(self):
        self.addCleanup(heavy.PLACED.clear)
        script = f"printf 'heavy: started on Server in ~/m, in its mirror from before.\\n' >&2; exit {heavy.GIVE_BACK}"
        with mock.patch.object(heavy, "say"):
            self.assertEqual(heavy.stream(["sh", "-c", script], b"{}\n", "Server", "m"), heavy.GIVE_BACK,
                             "the command's own exit 6")

    # ---- the sender's side

    def sender(self, argv, give_back_from=("Server", "Spare", "Third"), env=None, repo_info=None, fails=()):
        """main() on Laptop with offload faked: each Mac in give_back_from gives the run back when offered.
        (exit, [(target, offer)], [skip of each snapshot], stderr)."""
        import contextlib
        import io
        sent, skips = [], []
        order = ["Server", "Spare", "Third"]

        def snapshot(use_cache=True, skip=()):
            skips.append(tuple(skip))
            other = next((m for m in order if m not in skip), None)
            return {"here": "Laptop", "other": other, "choice": "there" if other else "busy",
                    "mine": {"per_core": 3.0}, "theirs": self.FREE if other else None,
                    "macs": {m: self.FREE for m in order if m not in skip}, "refused": {}}

        def place(mode, snap, slots, **kw):
            if mode == "here":
                return "here", 1
            found = snap(True)
            if mode == "there":
                found = heavy.hostload.forced_target(found)
            return ("there", found) if found.get("other") else ("here", 1)

        def offload(info, there, command):
            sent.append((there, info.get("give_back")))
            if len(sent) <= len(fails) and fails[len(sent) - 1]:
                raise fails[len(sent) - 1]
            if info.get("give_back") and there in give_back_from:
                raise heavy.GaveBack(f"{there} gave it back before it started")
            return 0
        with mock.patch.object(heavy.hostload, "this_mac", return_value="Laptop"), \
                mock.patch.object(heavy.hostload, "snapshot", snapshot), \
                mock.patch.object(heavy, "place", place), mock.patch.object(heavy, "offload", offload), \
                mock.patch.object(heavy, "repo_info", repo_info or (lambda cwd: {"cwd": "."})), \
                mock.patch.object(heavy, "run_here", lambda command, slot, slots, mac: self.ran.append(command) or 0), \
                mock.patch.dict(os.environ, env or {}), \
                contextlib.redirect_stderr(io.StringIO()) as err:
            code = heavy.main(argv)
        return code, sent, skips, err.getvalue()

    def test_the_sender_places_it_again_without_the_worker(self):
        self.addCleanup(heavy.PLACED.clear)
        code, sent, skips, said = self.sender(["--", "npm", "run", "mac:build"], give_back_from=("Server",))
        self.assertEqual(code, 0)
        self.assertEqual([t for t, _ in sent], ["Server", "Spare"])
        self.assertEqual(sent[0][1], {"sender": "Laptop", "skip": [], "signs": False})
        self.assertEqual(sent[1][1]["skip"], ["Server"])
        self.assertEqual(skips, [(), ("Server",)])
        self.assertIn("Server gave it back before it started", said)
        self.assertIn("placed again without Server (move 1 of 2)", said)
        self.assertEqual(heavy.PLACED.get("gave_back"), [heavy.hostload.mac_label("Server")])

    def test_a_run_a_mac_takes_back_is_placed_again_with_that_mac(self):
        """Seven returns of one Mac left it out for good, and with it the only one that could sign."""
        self.addCleanup(heavy.PLACED.clear)
        back = [heavy.Withdrawn("Server took its slot back during the copy")] * 7
        for flags in ([], ["--there"]):
            code, sent, skips, said = self.sender([*flags, "--", "npm", "run", "mac:build"], give_back_from=(), fails=back)
            self.assertEqual((code, [mac for mac, _offer in sent]), (0, ["Server"] * 8), said)
            self.assertEqual(set(skips), {()}, "no snapshot leaves it out, which would read as a fleet that is all short of memory")
            self.assertEqual(self.ran, [])

    def test_only_a_pin_the_run_could_drop_gets_the_hint(self):
        asked = []

        def place(mode, snap, slots, movable=None, **kw):
            asked.append(movable is not None)
            return "here", 1
        real, info = heavy.main, {"cwd": ".", "config": {"name": "x"}}
        for argv, env, hint in ((["--here", "--", "npm", "run", "typecheck"], {}, True),
                                (["--here", "--", "npm", "run", "typecheck"], {"MAC_LOAD_OFFLOADED": "1"}, False)):
            asked.clear()
            with mock.patch.object(heavy.hostload, "this_mac", return_value="Laptop"), \
                    mock.patch.object(heavy, "place", place), mock.patch.object(heavy, "repo_info", lambda cwd: info), \
                    mock.patch.object(heavy, "run_here", lambda *a: 0), mock.patch.dict(os.environ, env):
                real(argv)
            heavy.hostload.LAND[0] = False
            self.assertEqual(asked, [hint], (argv, env))

    def test_a_send_that_timed_out_here_is_placed_again_on_any_mac(self):
        # 2026-12-24: `git add -A` passed 2 minutes on a busy Atlas, and the run then waited there for over an hour.
        slow = subprocess.TimeoutExpired(["git", "add", "-A"], 120)
        code, sent, skips, said = self.sender(["--", "npm", "run", "mac:build"], give_back_from=(), fails=(slow,))
        self.assertEqual((code, [t for t, _ in sent], self.ran), (0, ["Server", "Server"], []))
        self.assertEqual(skips, [(), ()], "the slow disk is this Mac's, so no other Mac is left out")
        self.assertIn("so it's placed again (try 1 of 2)", said)

    def test_a_mac_that_never_started_it_is_left_out(self):
        lost = heavy.NotStarted("Server didn't start the command (exit 255)")
        code, sent, skips, _ = self.sender(["--", "npm", "run", "mac:build"], give_back_from=(), fails=(lost,))
        self.assertEqual((code, [t for t, _ in sent], self.ran), (0, ["Server", "Spare"], []))
        self.assertEqual(skips, [(), ("Server",)])

    def test_a_send_that_keeps_failing_runs_here(self):
        slow = subprocess.TimeoutExpired(["git", "add", "-A"], 120)
        code, sent, _, said = self.sender(["--", "npm", "run", "mac:build"], give_back_from=(), fails=(slow,) * 9)
        self.assertEqual((code, len(sent), self.ran), (0, heavy.RESENDS + 1, [["npm", "run", "mac:build"]]))
        self.assertIn("so it runs here instead", said)

    def test_there_runs_are_placed_again_without_the_worker_too(self):
        code, sent, skips, _ = self.sender(["--there", "--", "npm", "run", "mac:build"], give_back_from=("Server",))
        self.assertEqual((code, [t for t, _ in sent]), (0, ["Server", "Spare"]))
        self.assertEqual(skips[-1], ("Server",))

    def test_a_run_moves_at_most_twice(self):
        code, sent, _, said = self.sender(["--", "npm", "run", "mac:build"])
        self.assertEqual(code, 0)
        self.assertEqual([t for t, _ in sent], ["Server", "Spare", "Third"])
        self.assertIsNotNone(sent[1][1])
        self.assertIsNone(sent[2][1], "after GIVE_BACKS moves the worker isn't offered a give-back")
        self.assertIn("(move 2 of 2)", said)


    def test_the_snapshot_leaves_out_the_macs_that_gave_it_back(self):
        with mock.patch.object(heavy.hostload, "this_mac", return_value="Laptop"), \
                mock.patch.object(heavy.hostload, "remote_load", lambda mac, use_cache=True: dict(self.FREE)), \
                mock.patch.object(heavy.hostload, "local_load", lambda *a, **k: dict(self.FULL)), \
                mock.patch.object(heavy.hostload, "link_losses", lambda *a, **k: {}):
            snap = REAL_SNAPSHOT(skip=("Server", "Spare"))
            self.assertEqual(sorted(snap["macs"]), ["Third"])
            self.assertEqual(snap["other"], "Third")
            snap = REAL_SNAPSHOT(skip=("Server", "Spare", "Third"))
            self.assertEqual((snap["macs"], snap["other"]), ({}, None))

    def test_a_worktree_that_went_away_takes_the_old_fallback(self):
        # Codex: repo_info outside the try aborted heavy instead of running it here, or
        # trying the next Mac under --there.
        def gone(cwd):
            raise FileNotFoundError(2, "No such file or directory")
        code, sent, _, said = self.sender(["--", "npm", "run", "mac:build"], repo_info=gone)
        self.assertEqual((code, sent, self.ran), (0, [], [["npm", "run", "mac:build"]]))
        self.assertIn("couldn't run it on Server", said)
        self.assertIn("so it runs here instead", said)
        calls = []

        def first_gone(cwd):
            calls.append(cwd)
            if len(calls) == 1:
                raise FileNotFoundError(2, "No such file or directory")
            return {"cwd": "."}
        self.ran.clear()
        code, sent, _, said = self.sender(["--there", "--", "npm", "run", "mac:build"], give_back_from=(),
                                          repo_info=first_gone)
        self.assertEqual((code, [t for t, _ in sent], self.ran), (0, ["Spare"], []))
