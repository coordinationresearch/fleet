"""Tests for heavy. Run: /usr/bin/python3 -m unittest discover -s ~/.local/share/fleet/mac-load/tests -p 'test_heavy*.py'"""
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
heavy.hostload.saver_state = lambda mac=None: None
# The reader's memory of the last clean mode goes to a scratch file, never ~/.local/state/mac-load.
heavy.hostload.SAVER_LAST = os.path.join(tempfile.mkdtemp(), "saver-last.json")


def snap(choice, mine=5.2, theirs=0.4, here="Server"):
    other = {"Server": "Laptop", "Laptop": "Server"}[here]
    return {"here": here, "other": other, "choice": choice,
            "mine": {"per_core": mine}, "theirs": None if theirs is None else {"per_core": theirs}}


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


class Placing(unittest.TestCase):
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
        heavy.hostload.resources = lambda *_a: 1 / 0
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
            heavy.hostload.resources = lambda *_a: {"slots": 3, "slots_untracked": 1}
            self.assertEqual(heavy.slot_count("Laptop", {})(), 2)
            heavy.hostload.resources = lambda *_a: {"slots": 2, "slots_untracked": 4}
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
            heavy.hostload.resources = lambda *_a: {"slots": 5, "slots_used": 3, "room": 2, "slots_untracked": 0}
            self.assertEqual(heavy.slot_count("Server", {})(), 5)
            heavy.hostload.resources = lambda *_a: {"slots": 1, "slots_used": 0, "room": 0, "slots_untracked": 3}
            self.assertEqual(heavy.slot_count("Server", {})(), 1)
        finally:
            heavy.hostload.resources = saved




class Patched(unittest.TestCase):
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


class Locks(unittest.TestCase):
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


class LandQueue(unittest.TestCase):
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
        heavy.hostload.resources = lambda *_a: {"slots_used": 2, "land_free": False, "room_any": 0}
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




def gone(pattern, within=5.0):
    deadline = time.monotonic() + within
    while time.monotonic() < deadline:
        if subprocess.run(["pgrep", "-f", pattern], capture_output=True).returncode != 0:
            return True
        time.sleep(0.2)
    return False



class BusyByCpu(unittest.TestCase):
    """#5761: a Mac counts as overloaded when its cores are really busy, not when its load average is high.
    Every reading here is invented."""

    def worker(self, **kw):
        r = {"cores": 10, "free_cores": 2.4, "free_gb": 20.0, "slots_used": 1, "slot_weights": [0.5],
             "per_core": 6.4, "cpu_busy": 0.76, "pressure": 1}
        r.update(kw)
        return heavy.hostload.slot_math(r, "Server")

    @mock.patch.dict(heavy.hostload.MACS, {"Server": dict(heavy.hostload.MACS["Server"], min_slots=2, max_slots=5, extra_job_gb=None)})  # its slots before 2026-11-30
    def test_high_load_with_idle_cpu_has_room(self):
        r = self.worker()
        self.assertFalse(r["overloaded"])
        self.assertGreaterEqual(r["room"], 1)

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
        r = self.worker(free_gb=6.0)
        self.assertEqual((r["overloaded"], r["room"]), (False, 0))

    def test_a_reading_without_cpu_busy_reads_load_as_before(self):
        r = self.worker(cpu_busy=None)
        self.assertEqual((r["overloaded"], r["room"]), (True, 0))
        self.assertFalse(heavy.hostload.overloaded({"per_core": 3.9}))

    @mock.patch.object(heavy.hostload, "takes_builds", lambda mac: True)  # "Server" stands in for any worker here
    @mock.patch.dict(heavy.hostload.MACS, {"Server": dict(heavy.hostload.MACS["Server"], min_slots=2, max_slots=5, extra_job_gb=None)})  # its slots before 2026-11-30
    def test_routing_sends_work_to_a_mac_whose_cores_are_free(self):
        mine = heavy.hostload.slot_math({"cores": 18, "free_cores": 0.0, "free_gb": 30.0, "slots_used": 4,
                                         "slot_weights": [1.0] * 4, "per_core": 5.2, "cpu_busy": 1.0}, "Laptop")
        mine["held"] = []
        worker = dict(self.worker(), held=[])
        self.assertEqual(heavy.hostload.choose_among(mine, {"Server": worker}), ("there", "Server"),
                         "the worker at 6.4 per core with a quarter of its CPU idle takes the run")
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
        r = self.worker(cpu_busy=0.85, cpu_saturated=True)
        self.assertTrue(r["overloaded"], "85% after 90% still counts as saturated")
        self.assertFalse(self.worker(cpu_busy=0.85, cpu_saturated=False)["overloaded"])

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
        logs = tempfile.mkdtemp()  # a real heavy run logs its placement; keep it out of the real archive
        self.addCleanup(shutil.rmtree, logs, True)
        runner = subprocess.Popen([sys.executable, os.path.join(ROOT, "heavy"), "--here", "--", "sh", "-c",
                                   f"{mark} & {mark}.5; wait"], stderr=subprocess.PIPE, text=True,
                                  env=dict(os.environ, HEAVY_SLOTS="9", MAC_LOAD_PLACEMENTS=logs))
        for line in runner.stderr:
            if "slot" in line:
                break
        time.sleep(0.5)
        self.assertFalse(gone(mark, within=0.1))
        runner.send_signal(signal.SIGTERM)
        runner.wait(timeout=10)
        self.assertTrue(gone(mark))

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




class WhyRefused(unittest.TestCase):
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


    def test_logs_the_wait_before_the_command_started(self):
        heavy.PLACED["where"] = "here"
        self.assertEqual(heavy.placement(["--", "npm", "test"], 0, 90, 1, "Laptop", None, waited=42.6)["waited"], 43)
        heavy.PLACED["where"] = "cloud"
        self.assertIsNone(heavy.placement(["--", "npm", "test"], 0, 90, 1, "Laptop", None)["waited"])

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


class MemoryGates(unittest.TestCase):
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
            self.hostload.resources = lambda *_a: dict(math("Atlas", swap_gb=30.0), slots_used=0)
            heavy.GATE_OPEN[0] = False
            self.assertEqual(heavy.slot_count("Atlas", {})(), 0, "a gated Mac starts nothing new")
            heavy.GATE_OPEN[0] = True
            self.assertEqual(heavy.slot_count("Atlas", {})(), 1, "one at a time when the run has nowhere else to go")
            self.hostload.resources = lambda *_a: math("Atlas", free_gb=40.0)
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
