"""Tests for scripts/blockers.py. Run: python3 -m unittest scripts/tests/test_blockers.py"""
import datetime as dt
import importlib.util
import json
import os
import subprocess
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location("blockers", os.path.join(HERE, "..", "..", "Mac", "Resources", "blockers.py"))
blockers = importlib.util.module_from_spec(spec)
spec.loader.exec_module(blockers)

DAY = dt.datetime(2026, 12, 9, 10, 0)
T0 = DAY.timestamp()


def line(minutes, ws, event, state):
    t = (DAY + dt.timedelta(minutes=minutes)).strftime("%Y-%m-%d %H:%M:%S")
    return f"{t} {ws} {event} -> ✋ {state} | name | changed | text"


class Ledger(unittest.TestCase):
    def run_ledger(self, lines, **kw):
        events, seen = blockers.stage_events(lines)
        return blockers.ledger(events, start=T0, end=T0 + 3600, seen=seen, **kw)["2026-12-09"]

    def test_a_width_keys_the_ledger_by_bin(self):
        # Working from 10:00 to 10:30 lands in the 10:00-10:10, 10:10-10:20 and 10:20-10:30 slots.
        events, seen = blockers.stage_events([line(0, "aaaaaaaa", "submit", "Running"), line(30, "aaaaaaaa", "stop", "Done")])
        got = blockers.ledger(events, start=T0, end=T0 + 3600, all_hours=True, seen=seen, width=600)
        self.assertEqual(sorted(got), [T0, T0 + 600, T0 + 1200])
        self.assertAlmostEqual(sum(c["working"] for c in got.values()), 0.5)

    def test_owner_wait_then_working(self):
        c = self.run_ledger([
            line(0, "aaaaaaaa", "stop", "Quick"),
            line(30, "aaaaaaaa", "submit", "Running"),
            line(40, "aaaaaaaa", "stop", "Done"),
        ])
        self.assertAlmostEqual(c["owner"], 0.5)
        self.assertAlmostEqual(c["working"], 10 / 60)

    def test_running_stop_counts_as_working_and_dialogs_as_systems(self):
        c = self.run_ledger([
            line(0, "bbbbbbbb", "stop", "Running"),
            line(20, "bbbbbbbb", "blocked", "Quick"),
            line(25, "bbbbbbbb", "submit", "Running"),
            line(30, "cccccccc", "stop", "Grill"),
            line(35, "cccccccc", "submit", "Running"),
        ], all_hours=True)
        self.assertAlmostEqual(c["systems"], 5 / 60)
        self.assertAlmostEqual(c["owner"], 5 / 60)

    def test_limit_between_scans_ends_on_the_next_turn(self):
        c = self.run_ledger([
            line(0, "dddddddd", "failed", "Quick").replace("text", "usage_limit_reached"),
            line(10, "dddddddd", "submit", "Running"),
            line(15, "dddddddd", "failed", "Quick"),
            line(20, "dddddddd", "stop", "Done"),
        ], all_hours=True)
        self.assertAlmostEqual(c["tokens"], 10 / 60)
        self.assertAlmostEqual(c["systems"], 5 / 60)
        self.assertAlmostEqual(c["working"], 5 / 60)

    def test_scan_after_failure_in_same_tick_does_not_label_previous_stop(self):
        lines = [line(0, "dddddddd", "failed", "Quick"), line(6, "dddddddd", "failed", "Quick"),
                 line(13, "dddddddd", "submit", "Running")]
        limits, _ = blockers.limit_ticks([{"t": T0 + 7 * 60, "stops": [{"ws": "dddddddd", "kind": "limit"}]}])
        c = self.run_ledger(lines, limits=limits, all_hours=True)
        self.assertAlmostEqual(c["tokens"], 5 / 60)
        self.assertAlmostEqual(c["systems"], 5 / 60)

    def test_limit_ticks_turn_a_failed_stop_into_tokens(self):
        lines = [line(0, "dddddddd", "failed", "Quick"), line(15, "dddddddd", "stop", "Done")]
        rows = [{"t": T0 + 300 * k, "stops": [{"ws": "dddddddd-full-id", "kind": "limit"}]} for k in range(1, 4)]
        limits, down = blockers.limit_ticks(rows)
        c = self.run_ledger(lines, limits=limits, down=down, all_hours=True)
        self.assertAlmostEqual(c["tokens"], 0.25)
        self.assertEqual(c["systems"], 0)

    def test_only_hours_he_answered_count_unless_all_hours(self):
        lines = [line(0, "eeeeeeee", "stop", "Running"), line(30, "eeeeeeee", "stop", "Done")]
        self.assertEqual(self.run_ledger(lines)["working"], 0)
        self.assertAlmostEqual(self.run_ledger(lines, all_hours=True)["working"], 0.5)

    def test_a_session_left_over_a_day_is_parked(self):
        events, seen = blockers.stage_events([line(0, "aaaaaaaa", "stop", "Quick")])
        got = blockers.ledger(events, start=T0, end=T0 + 3 * 86400, all_hours=True, seen={"aaaaaaaa": T0 + 3 * 86400})
        self.assertAlmostEqual(sum(c["owner"] for c in got.values()), 24, delta=0.2)

    def test_a_second_stop_doesnt_start_the_day_over(self):
        events, seen = blockers.stage_events([line(0, "aaaaaaaa", "stop", "Quick"), line(12 * 60, "aaaaaaaa", "stop", "Review")])
        got = blockers.ledger(events, start=T0, end=T0 + 3 * 86400, all_hours=True, seen={"aaaaaaaa": T0 + 3 * 86400})
        self.assertAlmostEqual(sum(c["owner"] for c in got.values()), 24, delta=0.2)

    def test_a_deleted_workspace_waits_until_its_last_line(self):
        lines = [line(0, "ffffffff", "stop", "Review"), f"{line(20, 'ffffffff', 'x', 'y')[:28]} redrawn | name"]
        self.assertAlmostEqual(self.run_ledger(lines, all_hours=True, live=set())["owner"], 20 / 60)
        self.assertAlmostEqual(self.run_ledger(lines, all_hours=True, live={"ffffffff"})["owner"], 1)

    def test_working_counts_six_hours_at_most(self):
        events, _ = blockers.stage_events([line(0, "abababab", "stop", "Running")])
        days = blockers.ledger(events, start=T0, end=T0 + 86400, all_hours=True)
        self.assertAlmostEqual(sum(c["working"] for c in days.values()), 6)

    def closing(self, minutes, text, state="Running", event="stop", name="Example project"):
        until = "Running" if state == "Running" else "Peek"
        return line(minutes, "abababab", event, state).replace("name | changed | text",
                                                               f"{name} | changed | {until} until 17:30: {text}")

    def test_a_stop_waiting_in_the_land_queue_counts_as_systems(self):
        real = ("2026-12-22 14:39:49 abababab stop -> 🏃 Running | Example project 🟢 3h | changed | "
                "Running until 17:30: both changes wait in the land queue, then the deploy.")
        waits = [real, real.replace("changed", "same"), self.closing(0, "waiting for the merge queue.").replace("until 17:30", "until 5:30 PM, done ~6:00 PM")]
        waits += [self.closing(0, text, state) for state in ("Running", "Peek") for text in (
            "waiting for the merge queue",
            "waiting in the land queue",
            "both PRs are in the land queue",
            "the fix is queued for the next land batch",
            "waiting on the land",
            "three lands in the queue, then the deploy",
            "123 is in the land queue. Nothing needed from you.",
            "the land is queued behind about 20 PRs; I'll check then",
            "the land is in the queue, then I deploy to the Mac",
            "the PR is waiting in Worker's land queue; then deploy.",
            "waiting for the two PRs to land. Nothing needed",
            "slice 7 in the land queue",
            "waiting for the PR to merge, then the deploy",
            "waiting in the land queue with the search PR, then deploy",
            "the build review PR (123) waiting to land.",
            "waiting for the merge, then I install it.",
            "merge queue, then deploying.",
            "waiting for the land queue to merge the fix.",
            "waiting for the next batch to land.",
            "the PR is queued to merge.",
        )]
        for text in waits:
            with self.subTest(text):
                events, _ = blockers.stage_events([text])
                es = events["abababab"]
                self.assertEqual(blockers.bucket(*es[0][1:]), "systems")

    def test_a_stop_that_only_mentions_a_queue_or_a_land_is_working(self):
        for text in (
            "fixing the land queue",
            "fixing a bug in the merge queue, then the deploy",
            "the bug is in the land queue",
            "waiting on the land queue fix",
            "waiting on the land queue tests, then landing",
            "both PRs already landed, and the deploy is running",
            "the fix left the land queue, then the deploy",
            "the fix is not in the land queue",
            "the tests run, then both PRs wait in the land queue",
            "I'll check the land queue at 5:30",
            "both PRs will wait in the land queue",
            "waiting on the test run, then landing",
            "the land queue and the captures, then deploy",
            "waiting on the land and the three retakes",
            "both PRs are in the land queue, and the builder writes slice 3",
            "both PRs are in the land queue while I fix the tests",
            "waiting on the land. I'm fixing the next slice",
            "Waiting in the land queue. I'll fix the tests now.",
            "waiting on the merge. I'll check the build now.",
            "waiting in the land queue. Nothing needed, tests are running.",
            "waiting in the land queue. Nothing needed, tests run.",
            "the agents rebase two PRs in the land queue",
            "the reviewer checks both PRs in the land queue",
            "merge queue, then deploy, and the builder writes slice 3",
            "waiting on the land, then the deploy; meanwhile the tests run",
            "both PRs are in the land queue, and the rebuild ",
            "waiting for the test queue",
            "waiting in the queue",
            "waiting for the merge conflict tests",
            "waiting for the land queue to merge the fix and testing it",
            "not waiting on the land queue",
            "the tests are queued on Worker",
            "three builds in the queue, then the deploy",
        ):
            with self.subTest(text):
                events, _ = blockers.stage_events([self.closing(0, text)])
                self.assertEqual(blockers.bucket(*events["abababab"][0][1:]), "working")

    def test_a_wait_cut_off_by_the_logs_80_characters_is_working(self):
        said = "Running until 17:30, done ~18:30: the new backend fix is waiting in the land queue"
        suffix = "Running until 17:30: the new backend fix is waiting in the land queue, then the deploy. Tests are running."
        period = said.replace("backend", "sync") + "."
        self.assertEqual(len(period), 80)
        for text, want in ((said, "working"), (period, "working"), (suffix[:80], "working")):
            events, _ = blockers.stage_events([line(0, "abababab", "stop", "Running").replace("text", text)])
            self.assertEqual(blockers.bucket(*events["abababab"][0][1:]), want, text)

    def test_only_the_closing_text_of_a_running_or_peek_stop_is_a_land_wait(self):
        wait = "waiting in the land queue"
        for text, want in ((self.closing(0, "fixing the tests", name=wait), "working"),
                           (self.closing(0, "fixing the tests", name=f"Running until 17:30: {wait}"), "working"),
                           (self.closing(0, wait, event="submit"), "working"),
                           (self.closing(0, wait, event="resume"), "working"),
                           (self.closing(0, wait, state="Review"), "owner"),
                           (self.closing(0, wait, state="Done"), None)):
            with self.subTest(text):
                events, _ = blockers.stage_events([text])
                self.assertEqual(blockers.bucket(*events["abababab"][0][1:]), want)

    def test_a_land_wait_keeps_the_six_hours_and_ends_on_the_next_turn(self):
        wait = self.closing(0, "waiting in the land queue")
        events, _ = blockers.stage_events([wait])
        days = blockers.ledger(events, start=T0, end=T0 + 86400, all_hours=True)
        self.assertAlmostEqual(sum(c["systems"] for c in days.values()), 6)
        self.assertEqual(sum(c["working"] for c in days.values()), 0)
        c = self.run_ledger([wait, line(30, "abababab", "submit", "Running"), line(40, "abababab", "stop", "Done")], all_hours=True)
        self.assertAlmostEqual(c["systems"], 0.5)
        self.assertAlmostEqual(c["working"], 10 / 60)

    def test_a_land_wait_is_never_tokens_and_a_failed_stop_still_is(self):
        rows = [{"t": T0 + 300 * k, "api_down": True, "stops": [{"ws": "abababab", "kind": "limit"}]} for k in range(13)]
        limits, down = blockers.limit_ticks(rows)
        c = self.run_ledger([self.closing(0, "waiting in the land queue")], limits=limits, down=down, all_hours=True)
        self.assertAlmostEqual(c["systems"], 1)
        self.assertEqual(c["tokens"], 0)
        c = self.run_ledger([line(0, "abababab", "failed", "Quick")], down=down, all_hours=True)
        self.assertAlmostEqual(c["tokens"], 1)

    def test_the_sessions_now_count_a_land_wait_as_the_ledger_does(self):
        events, _ = blockers.stage_events([self.closing(0, "waiting in the land queue"), line(0, "cccccccc", "stop", "Running")])
        self.assertEqual(blockers.now_counts(events, {"abababab", "cccccccc"}), {"working": 1, "owner": 0, "systems": 1})
        events, _ = blockers.stage_events([line(0, "aaaaaaaa", "submit", "Running"), line(0, "bbbbbbbb", "stop", "Quick"),
                                           line(0, "cccccccc", "stop", "Peek")])
        self.assertEqual(blockers.now_counts(events, set(events), set(events)), {"working": 1, "owner": 1, "systems": 1},
                         "a PR in the queue holds only the one between turns")

    def test_heavy_waits_add_to_compute(self):
        busy = [line(0, "aaaaaaaa", "submit", "Running")]
        c = self.run_ledger(busy, waits=[(T0 + 60, 1800), (T0 - 900, 600)], all_hours=True)
        self.assertAlmostEqual(c["compute"], 0.5)
        c = self.run_ledger(busy, waits=[(T0 - 600, 1200), (T0 + 3000, 1200)], all_hours=True)
        self.assertAlmostEqual(c["compute"], 1200 / 3600, msg="only the parts inside the window")
        self.assertEqual(self.run_ledger(busy, waits=[(T0, 60)])["compute"], 0, "he answered nothing then")

    def test_compute_is_at_most_the_sessions_working(self):
        lines = [line(0, "aaaaaaaa", "submit", "Running"), line(30, "aaaaaaaa", "stop", "Done")]
        c = self.run_ledger(lines, waits=[(T0, 3600), (T0, 1200)], all_hours=True)
        self.assertAlmostEqual(c["working"], 0.5)
        self.assertAlmostEqual(c["compute"], 0.5, msg="two waits at once hold one session, and none after it stopped")

    def test_a_session_is_held_up_once_and_only_while_it_works(self):
        lines = [line(0, "aaaaaaaa", "submit", "Running"), line(0, "bbbbbbbb", "submit", "Running"),
                 line(30, "aaaaaaaa", "stop", "Done")]
        c = self.run_ledger(lines, waits=[(T0, 300, "aaaaaaaa"), (T0, 300, "aaaaaaaa")], all_hours=True)
        self.assertAlmostEqual(c["compute"], 300 / 3600, msg="a build queued while the cap held a command")
        c = self.run_ledger(lines, waits=[(T0, 3600, "aaaaaaaa")], all_hours=True)
        self.assertAlmostEqual(c["compute"], 0.5, msg="none of b's working time after a stopped")
        c = self.run_ledger(lines, waits=[(T0, 300, "aaaaaaaa"), (T0, 300), (T0, 300)], all_hours=True)
        self.assertAlmostEqual(c["compute"], 600 / 3600, msg="waits with no workspace take what the known ones leave")
        self.assertEqual(self.run_ledger(lines, waits=[(T0, 300, "cccccccc")], all_hours=True)["compute"], 0)

    def test_a_row_that_isnt_an_object_is_skipped(self):
        with tempfile.NamedTemporaryFile("w", suffix=".jsonl") as f:
            f.write('null\n[1]\n{"t": 1}\nhalf {\n"x"\n')
            f.flush()
            self.assertEqual(list(blockers.read_jsonl([f.name])), [{"t": 1}])

    def test_a_long_wait_counts_in_each_hour_it_spans(self):
        events, _ = blockers.stage_events([line(0, "aaaaaaaa", "submit", "Running")])
        hour = (T0 // 3600 + 1) * 3600  # a whole epoch hour in any time zone
        got = blockers.ledger(events, waits=[(hour + 1800, 7200)], start=hour, end=hour + 4 * 3600, all_hours=True, width=3600)
        self.assertEqual([round(got[hour + 3600 * i]["compute"], 3) for i in range(4)], [0.5, 1, 0.5, 0])

    def test_build_waits_count_both_macs_and_start_with_the_run(self):
        rows = [{"t": T0 + 8774, "secs": 8774, "waited": 336, "queued": 8405}, {"t": T0 + 100, "secs": 100, "waited": 40},
                {"t": T0 + 100, "secs": 100, "waited": 0, "queued": 30}, {"t": T0, "secs": 9, "waited": None}]
        self.assertEqual(blockers.build_waits(rows), [(T0, 8741, None), (T0, 40, None), (T0, 30, None)])
        named = {"t": T0 + 100, "secs": 100, "waited": 40, "workspace": "aaaaaaaa-0000"}
        self.assertEqual(blockers.build_waits([named]), [(T0, 40, "aaaaaaaa")])



class Causes(unittest.TestCase):
    """ledger_causes: what makes up the systems and compute hours."""
    QUEUED = "Running until 17:30: waiting in the land queue"

    def split(self, lines, end=3600, key="2026-12-09", **kw):
        events, seen = blockers.stage_events(lines)
        days, causes = blockers.ledger_causes(events, start=T0, end=T0 + end, seen=seen, **dict({"all_hours": True}, **kw))
        self.assertEqual(days, blockers.ledger(events, start=T0, end=T0 + end, seen=seen, **dict({"all_hours": True}, **kw)))
        for at, c in days.items():
            self.assertAlmostEqual(c["systems"], sum(causes[at][k] for k in ("queue", "failures", "dialogs", "loadcap")))
            self.assertAlmostEqual(c["compute"], causes[at]["build"])
            self.assertGreaterEqual(c["working"], c["compute"] - 1e-9, "compute is inside working")
        return (days, causes) if key is None else (days[key], dict(causes[key]))

    def near(self, got, **want):
        self.assertEqual(sorted(got), sorted(want))
        for k, minutes in want.items():
            self.assertAlmostEqual(got[k], minutes / 60, msg=k)

    def test_systems_hours_split_by_what_the_session_waited_on(self):
        _, causes = self.split([line(0, "aaaaaaaa", "stop", "Running").replace("text", self.QUEUED),
                                line(0, "bbbbbbbb", "failed", "Quick"), line(20, "bbbbbbbb", "submit", "Running"),
                                line(30, "bbbbbbbb", "blocked", "Quick"), line(40, "bbbbbbbb", "stop", "Done")])
        self.near(causes, queue=60, failures=20, dialogs=10)

    def test_a_failure_that_was_a_limit_or_an_outage_has_no_cause(self):
        lines = [line(0, "aaaaaaaa", "failed", "Quick"), line(0, "bbbbbbbb", "failed", "Quick"),
                 line(0, "cccccccc", "stop", "Running").replace("text", self.QUEUED)]
        down = {int(T0 // blockers.TICK) + k for k in range(1, 7)}
        c, causes = self.split(lines, limits={"aaaaaaaa": [T0 + 60]}, down=down)
        self.near(causes, queue=60, failures=30)
        self.assertAlmostEqual(c["tokens"], 1.5)

    def test_only_the_hours_he_answered_have_causes(self):
        lines = [line(0, "aaaaaaaa", "failed", "Quick"), line(0, "bbbbbbbb", "submit", "Running")]
        self.assertEqual(self.split(lines, waits=[(T0, 600, "bbbbbbbb")], all_hours=False)[1], {})

    def test_an_hour_a_build_and_the_cap_both_held_is_the_builds(self):
        busy = [line(0, "aaaaaaaa", "submit", "Running")]
        cap = lambda at, secs, ws="aaaaaaaa": (T0 + at, secs, ws, "cap")  # noqa: E731
        self.near(self.split(busy, waits=[cap(0, 1800), (T0 + 600, 600, "aaaaaaaa")])[1], build=10, loadcap=20)
        self.near(self.split(busy, waits=[cap(610, 200), (T0 + 600, 600, "aaaaaaaa")])[1], build=10)
        self.near(self.split(busy, waits=[cap(0, 600), (T0 + 60, 60, "aaaaaaaa"), (T0 + 90, 90, "aaaaaaaa")])[1], build=2, loadcap=8)
        self.near(self.split(busy, waits=[cap(0, 600)])[1], loadcap=10)

    def test_the_caps_hours_move_from_working_to_systems_once(self):
        busy = [line(0, "aaaaaaaa", "submit", "Running")]
        c, _ = self.split(busy, waits=[(T0, 1200, "aaaaaaaa", "cap"), (T0 + 600, 1200, "aaaaaaaa")])
        self.assertEqual({k: round(c[k] * 60) for k in ("working", "compute", "systems")}, {"working": 50, "compute": 20, "systems": 10})

    def test_a_land_holds_a_session_only_between_turns(self):
        lines = [line(0, "aaaaaaaa", "submit", "Running"), line(20, "aaaaaaaa", "stop", "Peek"), line(40, "aaaaaaaa", "stop", "Quick")]
        land = lambda at, secs: (T0 + at, secs, "aaaaaaaa", "queue")  # noqa: E731
        c, causes = self.split(lines, waits=[land(0, 3600), land(600, 1800)])
        self.near(causes, queue=20)
        self.assertEqual({k: round(c[k] * 60) for k in ("working", "owner", "systems")}, {"working": 20, "owner": 20, "systems": 20})
        cap = (T0 + 1200, 300, "aaaaaaaa", "cap")
        self.near(self.split(lines, waits=[land(0, 3600), cap, (T0 + 1500, 300, "aaaaaaaa")])[1], build=5, loadcap=5, queue=10)

    def test_a_land_and_the_closing_line_that_names_it_count_once(self):
        lines = [line(0, "aaaaaaaa", "stop", "Running").replace("text", self.QUEUED)]
        c, causes = self.split(lines, waits=[(T0, 3600, "aaaaaaaa", "queue")])
        self.near(causes, queue=60)
        self.assertEqual(c["working"], 0)

    def test_waits_with_no_workspace_fill_what_is_left_builds_first(self):
        busy = [line(0, "aaaaaaaa", "submit", "Running")]
        self.near(self.split(busy, waits=[(T0, 200), (T0, 250, None, "cap")])[1], build=200 / 60, loadcap=100 / 60)
        self.near(self.split(busy, waits=[(T0, 300, "aaaaaaaa", "cap"), (T0, 120)])[1], build=2, loadcap=3)
        self.near(self.split(busy, waits=[(T0, 300), (T0, 300), (T0, 300, None, "cap")])[1], build=5)

    def test_causes_stop_with_the_session_and_the_window_and_fall_in_their_bins(self):
        busy = [line(0, "aaaaaaaa", "submit", "Running"), line(30, "aaaaaaaa", "stop", "Done")]
        waits = [(T0 - 600, 900, "aaaaaaaa"), (T0 + 900, 3600, "aaaaaaaa", "cap"), (T0, 3600, "cccccccc")]
        self.near(self.split(busy, waits=waits)[1], build=5, loadcap=15)
        _, causes = self.split(busy, key=None, waits=waits, width=600)
        self.assertEqual({int(at - T0) // 60: {k: round(v * 60) for k, v in c.items()} for at, c in causes.items() if c},
                         {0: {"build": 5}, 10: {"loadcap": 5}, 20: {"loadcap": 10}})

    def test_a_wait_over_midnight_counts_in_both_days(self):
        midnight = (dt.datetime(2026, 12, 10).timestamp() - T0) / 60
        busy = [line(midnight - 60, "aaaaaaaa", "submit", "Running")]
        days, causes = self.split(busy, key=None, end=(midnight + 60) * 60, waits=[(T0 + (midnight - 20) * 60, 50 * 60, "aaaaaaaa")])
        # A day counts a tick where it ends, so the 5 minutes before midnight are the next day's.
        self.near(causes["2026-12-09"], build=15)
        self.near(causes["2026-12-10"], build=35)



class WorkerWaits(unittest.TestCase):
    """The build waits other Macs logged."""

    def setUp(self):
        from unittest import mock
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.home = folder.name
        self.logs = os.path.join(self.home, "logs/placements")
        self.sent = []
        for name, value in (("HOME", self.home), ("PLACEMENTS", self.logs), ("tracked", self.there)):
            patch = mock.patch.object(blockers, name, value)
            patch.start()
            self.addCleanup(patch.stop)

    def there(self, cmd, text=True, timeout=None):
        self.assertTrue(timeout)
        r = subprocess.run(["/bin/zsh", "-fc", cmd[-1]], capture_output=True, env={"HOME": self.home, "PATH": "/usr/bin:/bin"})
        self.sent.append(r.stdout)
        return r

    def write(self, day, *rows):
        os.makedirs(self.logs, exist_ok=True)
        with open(f"{self.logs}/{day}.jsonl", "a") as f:
            f.writelines((r if isinstance(r, str) else json.dumps(r)) + "\n" for r in rows)

    def test_reads_named_waits_since_a_time_and_sends_no_command(self):
        import gzip
        run = lambda at, **more: dict({"t": T0 + at, "secs": 100, "waited": 40, "cmd": "secret", "workspace": "aaaaaaaa-0000"}, **more)  # noqa: E731
        self.write("2026-12-01", run(50, waited=99))  # a file from before, never opened
        self.write("2026-12-09", run(100), run(200, waited=None, queued=30), run(-50), run(300, workspace=None), run(300, workspace=7),
                   run(300, secs=10**400), run(300, waited=10**400, queued=1.5),
                   run(300, waited=0), run(300, waited="9"), run(300, secs="9"), dict(run(300), t=None), "null", "[1]", "half {")
        self.assertEqual(blockers.remote_waits("atlas", T0), [(T0, 40, "aaaaaaaa"), (T0 + 100, 30, "aaaaaaaa")])
        self.assertEqual(json.loads(gzip.decompress(self.sent[0]))[0], [T0 + 100, 100, 40, None, "aaaaaaaa"])
        self.assertNotIn(b"secret", gzip.decompress(self.sent[0]))

    def test_no_waits_is_a_reading_and_no_archive_isnt(self):
        self.assertIsNone(blockers.remote_waits("atlas", T0), "no folder there")
        self.write("2026-12-09")
        self.assertEqual(blockers.remote_waits("atlas", T0), [])

    def test_a_reply_cut_short_or_late_is_no_reading(self):
        import gzip
        from unittest import mock
        whole = gzip.compress(b"[]")
        for out in (b"", whole[:-9], b"junk", gzip.compress(b"[[1]]"), gzip.compress(b"3")):
            with mock.patch.object(blockers, "tracked", lambda *a, **k: subprocess.CompletedProcess(a, 0, out, b"")):
                self.assertIsNone(blockers.remote_waits("atlas", T0), out)
        with mock.patch.object(blockers, "tracked", lambda *a, **k: subprocess.CompletedProcess(a, 255, whole, b"")):
            self.assertIsNone(blockers.remote_waits("atlas", T0))
        with mock.patch.object(blockers, "tracked", side_effect=subprocess.TimeoutExpired("ssh", 30)):
            self.assertIsNone(blockers.remote_waits("atlas", T0))

    def test_the_macs_are_read_at_once_and_a_silent_one_is_named(self):
        import threading
        both = threading.Barrier(2, timeout=10)

        def read(alias, since):
            both.wait()
            return {"atlas": [(since, 60, "aaaaaaaa")]}.get(alias)
        self.assertEqual(blockers.worker_waits(T0, [("Atlas", "atlas"), ("Ember", "ember")], read),
                         ([(T0, 60, "aaaaaaaa")], ["Ember build waits"]))
        self.assertEqual(blockers.worker_waits(T0, []), ([], []))

    def reading(self, more, lines, missing=(), lands=((), (), ())):
        import sys
        import types
        from unittest import mock
        rates = types.SimpleNamespace(collect=lambda days: [], rates=lambda rows: None)
        stubs = {"replies": rates, "rhythm": types.SimpleNamespace(reading=lambda day: None),
                 "responses": types.SimpleNamespace(reading=lambda: None),
                 "friction": types.SimpleNamespace(reading=lambda *a, **k: None, ASK=0)}
        self.write("2026-12-09", {"t": T0 + 1200, "secs": 600, "waited": 600, "workspace": "aaaaaaaa-0000"})
        with mock.patch.dict(sys.modules, stubs), mock.patch.object(blockers, "stage_lines", lambda: (lines, list(missing))), \
                mock.patch.object(blockers, "live_workspaces", lambda: {"aaaaaaaa", "bbbbbbbb"}), \
                mock.patch.object(blockers, "BLOCKED", "/nonexistent"), mock.patch.object(blockers, "worker_waits", lambda since: more), \
                mock.patch.object(blockers, "land_waits", lambda since, now: tuple(map(list, lands)), create=True), \
                mock.patch.object(blockers, "read_pace", lambda: None, create=True), \
                mock.patch.object(blockers, "CAP_LOGS", "/nonexistent", create=True):
            return json.loads(json.dumps(blockers.fleet_reading(days=2, now=T0 + 3600)))

    LINES = [line(0, "aaaaaaaa", "submit", "Running"), line(0, "bbbbbbbb", "stop", "Quick"), line(1, "bbbbbbbb", "submit", "Running"),
             line(30, "bbbbbbbb", "blocked", "Quick")]

    def test_every_row_has_causes_that_add_up_and_a_workers_waits_count_once(self):
        # The worker's own wait overlaps this Mac's of the same session by 5 minutes; its other names no session here.
        got = self.reading(([(T0 + 900, 601, "aaaaaaaa"), (T0, 3600, "cccccccc")], []), self.LINES)
        self.assertEqual((got["missing"], got["now"]), ([], {"working": 1, "owner": 0, "systems": 1}))
        today = got["days"][-1]
        self.assertAlmostEqual(today["causes"]["build"], 901 / 3600, places=9, msg="not rounded")
        self.assertAlmostEqual(today["causes"]["dialogs"], 25 / 60, msg="a day counts the last tick at 11:00, when he answered nothing")
        self.assertEqual(got["days"][0]["causes"], {}, "a day with no hours")
        for rows in (got["days"], got["hours"], got["slots"]):
            for r in rows:
                parts = lambda *names: sum(r["causes"].get(k, 0) for k in names)  # noqa: E731
                self.assertAlmostEqual(r["systems"], parts("queue", "failures", "dialogs", "loadcap"), delta=0.0051)
                self.assertAlmostEqual(r["compute"], parts("build"), delta=0.0051)
        for rows in (got["hours"], got["slots"]):
            self.assertAlmostEqual(sum(r["causes"].get("build", 0) for r in rows), 901 / 3600)

    def test_a_worker_whose_waits_didnt_read_is_missing_and_the_sessions_now_still_count(self):
        got = self.reading(([], ["Atlas build waits"]), self.LINES)
        self.assertEqual((got["missing"], got["now"]), (["Atlas build waits"], {"working": 1, "owner": 0, "systems": 1}))
        self.assertAlmostEqual(got["days"][-1]["causes"]["build"], 600 / 3600)
        self.assertIsNone(self.reading(([], []), self.LINES, ["Atlas stage log"])["now"])





class Macs(unittest.TestCase):
    def test_another_macs_log_joins_in_time_order_and_a_silent_one_is_named(self):
        here = [line(0, "aaaaaaaa", "submit", "Running"), line(30, "aaaaaaaa", "stop", "Quick")]
        there = [line(10, "aaaaaaaa", "stop", "Running"), line(5, "bbbbbbbb", "stop", "Quick")]
        logs = {"atlas": there, "ember": None}
        orig = blockers.STAGE_LOG
        import tempfile
        with tempfile.NamedTemporaryFile("w", suffix=".log", delete=False) as f:
            f.write("\n".join(here) + "\n")
        try:
            blockers.STAGE_LOG = f.name
            lines, missing = blockers.stage_lines([("Atlas", "atlas"), ("Ember", "ember")], read=logs.get)
        finally:
            blockers.STAGE_LOG = orig
            os.unlink(f.name)
        self.assertEqual(missing, ["Ember stage log"])
        events, seen = blockers.stage_events(lines)
        self.assertEqual([e[1] for e in events["aaaaaaaa"]], ["submit", "stop", "stop"])
        self.assertEqual([e[2] for e in events["aaaaaaaa"]], ["Running", "Running", "Quick"])
        self.assertEqual(seen["aaaaaaaa"], T0 + 30 * 60)
        self.assertIn("bbbbbbbb", events)

    def test_a_silent_local_log_still_reads_the_others(self):
        orig = blockers.STAGE_LOG
        try:
            blockers.STAGE_LOG = "/nonexistent/stage/log"
            lines, missing = blockers.stage_lines([("Atlas", "atlas")], read={"atlas": ["x\n"]}.get)
            self.assertEqual((lines, missing), (["x\n"], ["this Mac's stage log"]))
            self.assertEqual(blockers.stage_lines([("Atlas", "atlas")], read=lambda a: None),
                             (None, ["this Mac's stage log", "Atlas stage log"]))
        finally:
            blockers.STAGE_LOG = orig

    def test_another_macs_log_is_read_from_where_the_last_read_ended(self):
        import shutil
        import subprocess
        import tempfile
        from unittest import mock
        home = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, home)
        log = os.path.join(home, ".local/state/session-stage/log")
        os.makedirs(os.path.dirname(log))
        sent = []

        def there(cmd, text=True, timeout=None):
            r = subprocess.run(["/bin/zsh", "-fc", cmd[-1]], capture_output=True, env={"HOME": home, "PATH": "/usr/bin:/bin:/sbin"})
            sent.append(int(r.stdout.split(b"\n", 2)[1]) if r.returncode == 0 else None)
            return r

        def write(text, mode="w"):
            with open(log, mode) as f:
                f.write(text)

        def read():
            return "".join(blockers.remote_lines("atlas") or ["-"])
        with mock.patch.object(blockers, "tracked", there), mock.patch.object(blockers, "REMOTE_LOGS", home + "/kept"), \
                mock.patch.object(blockers, "local_clock", lambda lines, zone: lines):
            self.assertEqual(read(), "-", "no log there")
            os.rmdir(os.path.dirname(log))
            self.assertEqual(blockers.remote_lines("atlas"), [], "no session has run there")
            os.mkdir(os.path.dirname(log))
            write("one é\ntw")
            self.assertEqual(read(), "one é\ntw")
            write("o\n", "a")
            self.assertEqual(read(), "one é\ntwo\n")
            self.assertEqual(read(), "one é\ntwo\n")
            write("a new log, longer than the old\n")
            self.assertEqual(read(), "a new log, longer than the old\n")
            write("short\n")
            self.assertEqual(read(), "short\n")
            shutil.rmtree(os.path.dirname(log))
            self.assertIsNone(blockers.remote_lines("atlas"), "a log read before is gone")
        self.assertEqual(sent, [None, 0, 0, 9, 11, 0, 0, None], "the bytes each read kept")
        self.assertEqual(os.listdir(home + "/kept"), ["atlas"])

    def test_a_read_cut_short_is_no_reading_and_keeps_the_copy(self):
        import subprocess
        import tempfile
        from unittest import mock
        with tempfile.TemporaryDirectory() as kept:
            with open(kept + "/atlas", "w") as f:
                f.write("one\n")
            for out in (b"", b"/zoneinfo/UTC\n4\n\x1f\x8b", b"/zoneinfo/UTC\nx\n"):
                with mock.patch.object(blockers, "REMOTE_LOGS", kept), mock.patch.object(
                        blockers, "tracked", lambda *a, **k: subprocess.CompletedProcess(a, 0, out, b"")):
                    self.assertIsNone(blockers.remote_lines("atlas"), out)
            with open(kept + "/atlas") as f:
                self.assertEqual(f.read(), "one\n")

    def test_another_macs_clock_moves_to_this_ones_at_each_dates_offset(self):
        lines = ["2026-07-01 10:00:00 aaaaaaaa stop -> x Quick | n\n", "2026-12-01 10:00:00 aaaaaaaa stop -> x Quick | n\n",
                 "junk\n"]
        moved = blockers.local_clock(lines, "America/New_York", here="America/Los_Angeles")
        self.assertEqual([m[:19] for m in moved[:2]], ["2026-07-01 07:00:00", "2026-12-01 07:00:00"])
        self.assertEqual(blockers.local_clock(lines, "Europe/London", here="America/Los_Angeles")[0][:19], "2026-07-01 02:00:00")
        self.assertEqual(blockers.local_clock(lines, "Europe/London", here="America/Los_Angeles")[1][:19], "2026-12-01 02:00:00")
        self.assertEqual(moved[2], "junk\n")
        self.assertIs(blockers.local_clock(lines, "America/Los_Angeles", here="America/Los_Angeles"), lines)

    def test_the_quick_clock_reads_as_strptime_did(self):
        import os
        import time
        was = os.environ.get("TZ")
        self.addCleanup(time.tzset)
        self.addCleanup(lambda: os.environ.pop("TZ", None) if was is None else os.environ.update(TZ=was))
        for zone in ("America/Los_Angeles", "America/Phoenix", "Australia/Lord_Howe", "Asia/Kolkata"):
            os.environ["TZ"] = zone
            time.tzset()
            minutes = {}
            for day in ("2026-03-08", "2026-04-05", "2026-10-04", "2026-11-01", "2026-12-29"):
                for at in range(0, 86400, 397):  # both sides of each change, and the hour it skips or repeats
                    stamp = f"{day} {at // 3600:02}:{at // 60 % 60:02}:{at % 60:02}"
                    slow = dt.datetime.strptime(stamp, "%Y-%m-%d %H:%M:%S").timestamp()
                    self.assertEqual(blockers.clock(stamp, minutes), slow, (zone, stamp))
        for bad in ("2026-13-01 10:00:00", "2026-12-01 10:00:60", "2026-12-01 10:00", "2026-12-01 10:00:0x", "2026-12-01 10:00.00"):
            with self.assertRaises(ValueError, msg=bad):
                blockers.clock(bad, {})

    def test_without_hosts_json(self):
        orig = blockers.HOSTS
        try:
            blockers.HOSTS = ["/nonexistent/hosts.json"]
            # One Mac needs no hosts.json: its own log and marks are the whole count, and nothing is missing.
            self.assertEqual(blockers.other_macs(), [])
            self.assertNotIn("hosts.json", blockers.stage_lines()[1])
        finally:
            blockers.HOSTS = orig

    def test_this_mac_is_left_out_of_the_others(self):
        orig = blockers.HOSTS
        import tempfile
        with tempfile.NamedTemporaryFile("w", suffix=".json", delete=False) as f:
            f.write('{"Laptop": {"label": "Nova", "hostnames": ["Nova"], "ssh": "laptop"},'
                    ' "Atlas": {"label": "Atlas", "hostnames": ["Atlas"], "ssh": "atlas"}}')
        try:
            blockers.HOSTS = [f.name]
            self.assertEqual(blockers.other_macs("Nova.local"), [("Atlas", "atlas")])
        finally:
            blockers.HOSTS = orig
            os.unlink(f.name)


class Waiting(unittest.TestCase):
    """waiting_reading: the count beside the menu bar's second dot."""

    def setUp(self):
        import tempfile
        self.folder = tempfile.TemporaryDirectory()
        self.addCleanup(self.folder.cleanup)
        self.path = os.path.join(self.folder.name, "state", "waiting-last.json")

    def read(self, now, got, offline=(), lists=None):
        hosts = [{"id": h, "name": h.title(), "online": "no" if h in offline else "yes"} for h in got]
        got = {h: w if w is None else {"waits": w, "workspaces": (lists or {}).get(h, [])} for h, w in got.items()}
        return blockers.waiting_reading(now, hosts, got.get, self.path)

    def count(self, got):
        return {k: v for k, v in got.items() if k != "macs"}

    def test_counts_every_mac_and_drops_day_old_reviews(self):
        self.assertEqual(self.count(self.read(T0, {"ember": []})), {"count": 0, "oldest": None, "until": T0 + blockers.HOLD, "held": {}, "missing": []})
        got = {"atlas": [["quick", T0], ["review", T0 - 60]], "ember": [["grill", T0 + 60]]}
        self.assertEqual(self.count(self.read(T0 + 3600, got)), {"count": 3, "oldest": T0 - 60, "until": T0 + 3600 + blockers.HOLD, "held": {}, "missing": []})
        late = self.read(T0 + 25 * 3600, got)
        self.assertEqual((late["count"], late["oldest"]), (2, T0))

    def test_a_sleeping_mac_keeps_its_last_reading_however_old(self):
        self.read(T0, {"atlas": [["quick", T0]], "ember": []})
        for hours in (1, 9, 72):
            now = T0 + hours * 3600
            got = self.read(now, {"atlas": None, "ember": [["grill", T0]]}, offline=["atlas"])
            self.assertEqual(self.count(got), {"count": 2, "oldest": T0, "until": now + blockers.HOLD, "held": {"Atlas": T0}, "missing": []})

    def test_an_online_mac_that_stops_answering_is_unknown_after_the_hold(self):
        self.read(T0, {"atlas": [["quick", T0]], "ember": []})
        got = self.read(T0 + 540, {"atlas": None, "ember": []})
        self.assertEqual((got["count"], got["until"]), (1, T0 + blockers.HOLD), "good for the minute left, not ten more")
        got = self.read(T0 + blockers.HOLD + 1, {"atlas": None, "ember": []})
        self.assertEqual((got["count"], got["missing"]), (None, ["Atlas"]))
        back = self.read(T0 + 9000, {"atlas": None, "ember": []}, offline=["atlas"])
        self.assertEqual(back["count"], 1, "its last reading outlives the misses, for when it turns out asleep")

    def test_a_local_mac_that_stops_answering_is_unknown_after_the_hold(self):
        # ParaDev calls this Mac "local": it holds like any online Mac, not like a sleeping one.
        hosts = [{"id": "atlas", "name": "Atlas", "online": "local"}]
        blockers.waiting_reading(T0, hosts, {"atlas": {"waits": [["quick", T0]], "workspaces": []}}.get, self.path)
        got = blockers.waiting_reading(T0 + 540, hosts, {"atlas": None}.get, self.path)
        self.assertEqual((got["count"], got["until"]), (1, T0 + blockers.HOLD))
        got = blockers.waiting_reading(T0 + blockers.HOLD + 1, hosts, {"atlas": None}.get, self.path)
        self.assertEqual((got["count"], got["missing"]), (None, ["Atlas"]))

    def test_a_mac_never_read_or_no_list_of_macs_is_unknown(self):
        self.assertEqual(self.read(T0, {"atlas": None}, offline=["atlas"])["missing"], ["Atlas"])
        os.makedirs(os.path.dirname(self.path), exist_ok=True)
        for junk in ("[]", "{", '{"atlas": 3}', '{"atlas": {"at": "x"}}',
                     '{"atlas": {"at": 1, "waits": [["review", "bad"]]}}', '{"atlas": {"at": 1, "waits": [3]}}'):
            with open(self.path, "w") as f:
                f.write(junk)
            self.assertIsNone(self.read(T0, {"atlas": None}, offline=["atlas"])["count"], junk)
        with open(self.path, "w") as f:
            f.write('{"atlas": {"at": 1, "waits": [["review", 1], ["quick", 1, "ws1"]]}}')
        self.assertEqual(self.read(T0, {"atlas": None}, offline=["atlas"])["count"], 1, "rows saved before ids, and with them")
        self.assertEqual(blockers.waiting_reading(T0, [], path=self.path)["missing"], ["ParaDev"])

    def test_a_slower_poll_keeps_a_newer_polls_reading(self):
        self.read(T0, {"atlas": [["quick", T0]]})
        two = [["quick", T0], ["grill", T0 + 5]]
        hosts = [{"id": "atlas", "name": "Atlas", "online": "yes"}]

        def slow(answer):
            def read(_):
                blockers.waiting_reading(T0 + 710, hosts, lambda _: {"waits": two, "workspaces": []}, self.path)  # a newer poll finishes first
                return answer
            return read
        for answer in (None, {"waits": [["quick", T0]], "workspaces": []}):
            self.read(T0, {"atlas": [["quick", T0]]})
            got = blockers.waiting_reading(T0 + 700, hosts, slow(answer), self.path)
            self.assertEqual((got["count"], got["until"]), (2, T0 + 700 + blockers.HOLD), answer)
            with open(self.path) as f:
                self.assertEqual(json.load(f)["atlas"]["at"], T0 + 710, answer)

    def test_a_rename_that_drops_the_wait_keeps_its_start(self):
        old = T0 - 30 * 3600
        self.assertEqual(self.read(T0, {"atlas": [["review", old, "ws1", False]]})["count"], 0, "a day-old Review")
        self.assertEqual(self.read(T0 + 120, {"atlas": [["review", T0 + 100, "ws1", True]]})["count"], 0, "renamed, no wait")
        self.assertEqual(self.read(T0 + 240, {"atlas": [["review", T0 + 200, "ws1", False]]})["count"], 1, "the hook's wait wins")
        self.read(T0 + 300, {"atlas": [["review", old, "ws1", False]]})
        self.assertEqual(self.read(T0 + 360, {"atlas": [["quick", T0 + 340, "ws1", True]]})["count"], 1, "a new stage starts anew")

    def test_leaving_ends_a_paradev_call_still_running(self):
        import stat
        from unittest import mock
        fake = os.path.join(self.folder.name, "paradev")
        with open(fake, "w") as f:
            f.write('#!/bin/sh\necho $$ > "$0.pid"\nexec sleep 30\n')
        os.chmod(fake, stat.S_IRWXU)
        self.addCleanup(setattr, blockers, "READS", set())
        count = {"count": 1, "oldest": T0, "until": T0 + 600, "held": {}, "missing": []}
        with mock.patch.object(blockers, "PARADEV", fake), mock.patch.object(blockers, "waiting_reading", return_value=count), \
                mock.patch.object(blockers, "stage_lines", return_value=([], [])), \
                mock.patch.object(blockers, "last_prompt", return_value=(T0, "aaaaaaaa")):
            self.assertIsNone(blockers.waiting_with_batch(blockers.time.time(), patience=0.5)["batch"])
            for _ in range(200):  # A loaded Mac can take seconds to start it.
                if os.path.exists(fake + ".pid") and os.path.getsize(fake + ".pid"):
                    break
                blockers.time.sleep(0.05)
            with open(fake + ".pid") as f:
                pid = int(f.read())
            os.kill(pid, 0)
            blockers.end_reads()
            for _ in range(40):
                try:
                    os.kill(pid, 0)
                except ProcessLookupError:
                    break
                blockers.time.sleep(0.05)
            else:
                self.fail("the paradev call outlived end_reads")
            self.assertIsNone(blockers.live_workspaces(), "and none starts after")

    def test_a_stalled_log_read_costs_the_batch_not_the_count(self):
        import threading
        from unittest import mock
        gate = threading.Event()
        self.addCleanup(gate.set)
        count = {"count": 1, "oldest": T0, "until": T0 + 600, "held": {}, "missing": []}
        with mock.patch.object(blockers, "waiting_reading", return_value=count), \
                mock.patch.object(blockers, "stage_lines", side_effect=lambda: gate.wait(30) and ([], [])), \
                mock.patch.object(blockers, "live_workspaces", return_value=set()), \
                mock.patch.object(blockers, "last_prompt", return_value=(T0, "aaaaaaaa")):
            got = blockers.waiting_with_batch(blockers.time.time(), patience=0.2)
            self.assertEqual(got, dict(count, batch=None))
            gate.set()
            got = blockers.waiting_with_batch(blockers.time.time(), patience=5)
            self.assertEqual((got["count"], got["batch"]["new"]), (1, 0))

    def test_a_failed_paradev_call_is_no_reading_not_an_empty_one(self):
        import stat
        fake = os.path.join(self.folder.name, "paradev")
        orig = blockers.PARADEV
        self.addCleanup(setattr, blockers, "PARADEV", orig)
        blockers.PARADEV = fake
        for body, want in (("echo 'Error: Host is not online' >&2; exit 1", None), ("echo '[]'; exit 1", None),
                           ("echo nonsense", None), ("echo '{}'", None), ("echo '[]'", []),
                           ("""echo '[{"id": "w1", "tags": "✋ quick", "name": "X ⏳ 45m", "updatedAt": "2026-12-17T19:45:00.000Z"}, """
                            """{"id": "w2", "tags": "🏃 running", "name": "👀 Y", "updatedAt": "2026-12-17T19:45:00.000Z"}, """
                            """{"id": "w3", "tags": "👀 review", "name": "Z", "updatedAt": "2026-12-17T19:45:00.000Z"}, """
                            """{"id": "w4", "type": "local", "tags": "", "name": "local", "updatedAt": "2026-12-17T19:45:00.000Z"}]'""",
                            [["quick", 1797534000.0, "w1", False], ["review", 1797536700.0, "w3", True]])):
            with open(fake, "w") as f:
                f.write("#!/bin/sh\n" + body + "\n")
            os.chmod(fake, stat.S_IRWXU)
            got = blockers.host_waits("atlas")
            self.assertEqual(got and got["waits"], want, body)
        self.assertEqual([{k: w[k] for k in ("stage", "since", "name", "id")} for w in got["workspaces"]],
                                            [{"stage": "quick", "since": 1797534000.0, "name": "X", "id": "w1"},
                                             {"stage": "running", "since": None, "name": "👀 Y", "id": "w2"},
                                             {"stage": "review", "since": 1797536700.0, "name": "Z", "id": "w3"}])

    def test_every_workspace_comes_with_its_stage_and_a_held_mac_keeps_its_list(self):
        one = [{"stage": "grill", "since": T0, "name": "A", "title": "A"}, {"stage": None, "since": None, "name": "B", "title": "B"}]
        got = self.read(T0, {"atlas": [["grill", T0]], "ember": []}, lists={"atlas": one})
        self.assertEqual(got["macs"], [{"id": "atlas", "name": "Atlas", "at": T0, "workspaces": one}, {"id": "ember", "name": "Ember", "at": T0, "workspaces": []}])
        got = self.read(T0 + 3600, {"atlas": None, "ember": []}, offline=["atlas"])
        self.assertEqual((got["count"], got["macs"][0]), (1, {"id": "atlas", "name": "Atlas", "at": T0, "workspaces": one}), "asleep, so it can't move")
        with open(self.path) as f:
            saved = json.load(f)
        saved["atlas"]["workspaces"] = [{"stage": "nope", "since": T0, "name": "A"}]
        with open(self.path, "w") as f:
            json.dump(saved, f)
        got = self.read(T0 + 7200, {"atlas": None, "ember": []}, offline=["atlas"])
        self.assertEqual((got["count"], [(m["name"], m["workspaces"] is None) for m in got["macs"]]), (1, [("Atlas", True), ("Ember", False)]),
                         "a damaged list costs the list, not the count, and says the Mac has none")
        got = self.read(T0 + 9 * 3600, {"atlas": None, "ember": [["quick", T0]]})
        self.assertEqual((got["count"], got["macs"][0]), (None, {"id": "atlas", "name": "Atlas", "at": None, "workspaces": None}), "unread, named")

    def test_a_mac_kept_off_sessions_says_it_takes_only_builds(self):
        hosts = os.path.join(self.folder.name, "hosts.json")
        orig = blockers.HOSTS
        self.addCleanup(setattr, blockers, "HOSTS", orig)
        blockers.HOSTS = [os.path.join(self.folder.name, "missing.json"), hosts]
        with open(hosts, "w") as f:
            json.dump({"A": {"host_id": "atlas"}, "B": {"host_id": "ember", "sessions": False, "rented_projects": True}, "C": {"sessions": False},
                       "D": {"sessions": False, "host_id": ["x"]}, "_note": "x",
                       "E": {"sessions": False, "rented": True, "rented_projects": True, "host_id": "atlas"}}, f)
        got = self.read(T0, {"atlas": [], "ember": []})
        self.assertEqual([m.get("builds_only") for m in got["macs"]], [None, True])
        self.assertEqual(self.read(T0 + 60, {"atlas": [], "ember": None})["macs"][1]["builds_only"], True, "a held list too")
        os.unlink(hosts)
        self.assertEqual([m.get("builds_only") for m in self.read(T0 + 120, {"atlas": [], "ember": []})["macs"]], [None, None])

    def test_a_renamed_wait_keeps_its_start_in_the_list_too(self):
        old = T0 - 3600
        ws = lambda since: [{"stage": "quick", "since": since, "name": "A", "id": "ws1"}]  # noqa: E731
        self.read(T0, {"atlas": [["quick", old, "ws1", False]]}, lists={"atlas": ws(old)})
        got = self.read(T0 + 120, {"atlas": [["quick", T0 + 100, "ws1", True]]}, lists={"atlas": ws(T0 + 100)})
        self.assertEqual(got["macs"][0]["workspaces"][0]["since"], old)

    def test_a_saved_list_prints_no_age_for_a_stage_not_waiting(self):
        old = [{"stage": "running", "since": T0, "name": "A", "title": "A"}, {"stage": "quick", "since": T0, "name": "B", "title": "B"}]
        self.read(T0, {"atlas": []}, lists={"atlas": old})
        got = self.read(T0 + 60, {"atlas": None}, offline=["atlas"])
        self.assertEqual([w["since"] for w in got["macs"][0]["workspaces"]], [None, T0])
        with open(self.path) as f:
            saved = json.load(f)
        saved["atlas"]["workspaces"] = [{"name": "A", "since": None}]
        with open(self.path, "w") as f:
            json.dump(saved, f)
        got = self.read(T0 + 120, {"atlas": None}, offline=["atlas"])
        self.assertEqual(got["macs"][0]["workspaces"], [{"name": "A", "since": None, "title": "A"}], "a row with no stage key reads as no stage")

    def test_a_damaged_stage_in_the_saved_list_never_stops_the_poll(self):
        self.read(T0, {"atlas": [["quick", T0]]})
        with open(self.path) as f:
            saved = json.load(f)
        saved["atlas"]["workspaces"] = [{"stage": ["grill"], "since": T0, "name": "A"}]
        with open(self.path, "w") as f:
            json.dump(saved, f)
        got = self.read(T0 + 60, {"atlas": None}, offline=["atlas"])
        self.assertEqual((got["count"], got["macs"]), (1, [{"id": "atlas", "name": "Atlas", "at": None, "workspaces": None}]))
        saved["atlas"]["workspaces"] = [{"stage": "grill", "since": float("inf"), "name": "A"}]
        with open(self.path, "w") as f:
            json.dump(saved, f)
        got = self.read(T0 + 120, {"atlas": None}, offline=["atlas"])
        self.assertIsNone(got["macs"][0]["workspaces"], "an endless time would print Infinity, which Swift can't read")

    def test_a_bad_time_on_a_workspace_not_waiting_costs_only_its_age(self):
        import stat
        fake = os.path.join(self.folder.name, "paradev")
        orig = blockers.PARADEV
        self.addCleanup(setattr, blockers, "PARADEV", orig)
        blockers.PARADEV = fake
        with open(fake, "w") as f:
            f.write("#!/bin/sh\necho '[{\"id\": \"w1\", \"tags\": \"✋ quick\", \"name\": \"X\", \"updatedAt\": \"2026-12-17T19:45:00.000Z\"}, "
                    "{\"id\": \"w2\", \"tags\": \"🏃 running\", \"name\": 5, \"updatedAt\": null}]'\n")
        os.chmod(fake, stat.S_IRWXU)
        got = blockers.host_waits("atlas")
        self.assertEqual((len(got["waits"]), got["workspaces"][1]["since"], got["workspaces"][1]["name"]), (1, None, ""))

    def test_an_offline_host_named_like_an_online_one_is_the_install_it_moved_off(self):
        self.read(T0, {"old": [["quick", T0]], "new": []})
        hosts = [{"id": "old", "name": "Nova", "online": "no"}, {"id": "new", "name": "Nova", "online": "local"},
                 {"id": "atlas", "name": "Atlas", "online": "no"}]
        got = blockers.waiting_reading(T0 + 60, hosts, {"new": {"waits": [], "workspaces": []}, "old": None, "atlas": None}.get,
                                       self.path)
        self.assertEqual((got["count"], [m["id"] for m in got["macs"]]), (None, ["new", "atlas"]),
                         "the old host's quick isn't counted; an offline Mac with no twin still is a Mac")

    def test_while_both_hosts_named_alike_are_offline_the_one_read_last_stands(self):
        self.read(T0, {"old": [["quick", T0]]})
        self.read(T0 + 3600, {"new": [["grill", T0 + 3600]]})
        hosts = [{"id": "old", "name": "Nova", "online": "no"}, {"id": "new", "name": "Nova", "online": "no"}]
        got = blockers.waiting_reading(T0 + 4000, hosts, {}.get, self.path)
        self.assertEqual((got["count"], [m["id"] for m in got["macs"]]), (1, ["new"]), "the Mac asleep, not the install it left")
        hosts = [{"id": "a", "name": "Nova", "online": "no"}, {"id": "b", "name": "Nova", "online": "no"}]
        self.assertEqual([h["id"] for h in blockers.current(hosts)], ["b"], "never read: exactly one stands, never both")

    def test_stage_of_reads_folders_then_icons(self):
        for ws, want in (({"tags": "🔍 peek", "name": "🐦 X"}, "peek"), ({"tags": "⚙️ running", "name": "X"}, "running"),
                         ({"tags": "📌 pinned", "name": "🚨 ✅ 🐦 X"}, "done"), ({"tags": "📌 pinned", "name": "⚙️ X"}, "running"),
                         ({"tags": None, "name": "🐦 X"}, None), ({"tags": "", "name": ""}, None),
                         ({"tags": "⏸ standby", "name": "X"}, "scheduled"), ({"tags": "🕒 scheduled", "name": "X"}, "scheduled"),
                         ({"tags": "💤 later", "name": "X"}, "parked"), ({"tags": "📌 pinned", "name": "💤 X"}, "parked")):
            self.assertEqual(blockers.stage_of(ws), want, ws)


class PhoneRows(unittest.TestCase):
    """What the iPhone's list draws, which host_waits takes from the listing it already reads (row_facts)."""

    FIXTURE = os.path.join(HERE, "..", "..", "Mac", "Tests", "Fixtures", "waiting.json")
    NOW = 1_797_534_000  # 2026-12-17T19:00:00Z

    def setUp(self):
        from unittest import mock
        self.folder = tempfile.TemporaryDirectory()
        self.addCleanup(self.folder.cleanup)
        self.path = os.path.join(self.folder.name, "state", "waiting-last.json")
        self.calls = []
        for name, value in (("OWNER_MARKS", self.folder.name), ("HOSTS", []), ("paradev_json", self.paradev)):
            patch = mock.patch.object(blockers, name, value, create=True)
            patch.start()
            self.addCleanup(patch.stop)

    def paradev(self, *args):
        self.calls.append(args)
        return self.listing.get(args[-1])

    def ws(self, wid, name, tags="", **more):
        """One row as ParaDev lists it, with what must stay on the Mac."""
        return dict({"id": wid, "name": name, "tags": tags, "type": "worktree", "projectId": "p-garden", "projectName": "Garden",
                     "createdAt": "2026-12-17T08:00:00.000Z", "updatedAt": "2026-12-17T19:00:00.000Z",
                     "branch": "SECRET-branch", "worktreePath": "/SECRET/path", "url": "https://SECRET.example/a",
                     "webUrl": "https://SECRET.example/b", "line": "SECRET line", "question": "SECRET question",
                     "pages": ["SECRET page"]}, **more)

    def hook_file(self, wid, due, tag="🟢 25m"):
        with open(os.path.join(self.folder.name, wid + ".name.json"), "w") as f:
            json.dump({"due_at": due, "tag": tag, "line": "SECRET line"}, f)

    def two_macs(self):
        """Atlas with every stage, both marks, a wait and a late run; Ember read an hour before, and not since."""
        hosts = [{"id": h, "name": h.title(), "online": "yes"} for h in ("atlas", "ember")]
        self.listing = {"ember": [self.ws("e1", "🪁 Kite plans ⏳ 5m", "✋ quick", updatedAt="2026-12-17T18:00:00.000Z"),
                                  self.ws("e2", "🧵 Thread chart 🟢 2h", "🏃 running", updatedAt="2026-12-17T18:00:00.000Z")]}
        self.listing["atlas"] = [
            self.ws("a-quick", "🚨 📦 Parcel tracker ⏳ 45m", "✋ quick"),
            self.ws("a-grill", "⭐ 🔥 🧭 Trail map ⏳ 1.5h", "📌 pinned", projectId="p-hikes", projectName="Hikes"),
            self.ws("a-review", "🔥 Hot path ⏳ 2h", "👀 review"),
            self.ws("a-late", "🚲 Bike routes 🔴 8m late · done ~3:30", "🏃 running"),
            self.ws("a-peek", "🎨 Paint chart 🟢 25m", "🔍 peek"),
            self.ws("a-asleep", "🌱 Seed list 🟢 18h", "🕒 scheduled"),
            self.ws("a-done", "📚 Reading log ⏳ 3h", "✅ done"),
            self.ws("a-parked", "🧹 Attic sort", "💤 parked"),
            self.ws("a-none", "🚨 Alarm fix", None, projectId=None, projectName=None, createdAt="soon"),
            self.ws("../a", "🧨 Odd id", "🏃 running")]
        self.hook_file("a-peek", self.NOW + 23 * 60 + 30)
        blockers.waiting_reading(self.NOW - 3600, hosts, path=self.path)
        self.listing["ember"] = None
        self.calls.clear()
        return blockers.waiting_reading(self.NOW, hosts, path=self.path)

    def test_two_macs_give_clean_titles_and_the_fields_the_phone_draws(self):
        got = self.two_macs()
        self.assertEqual(self.calls, [("ws", "list", "--host", "atlas"), ("ws", "list", "--host", "ember")], "one call a Mac, as before")
        atlas, ember = got["macs"]
        row = {w["id"]: w for w in atlas["workspaces"]}
        self.assertEqual([(w["title"], w["stage"], w["priority"]) for w in atlas["workspaces"]],
                         [("📦 Parcel tracker", "quick", "urgent"), ("🧭 Trail map", "grill", "high"), ("🔥 Hot path", "review", None),
                          ("🚲 Bike routes", "running", None), ("🎨 Paint chart", "peek", None), ("🌱 Seed list", "scheduled", None),
                          ("📚 Reading log", "done", None), ("🧹 Attic sort", "parked", None), ("🚨 Alarm fix", None, None),
                          ("🧨 Odd id", "running", None)])
        self.assertEqual({k: w["due"] and w["due"] - self.NOW for k, w in row.items() if w["due"]},
                         {"a-late": -480, "a-peek": 23.5 * 60, "a-asleep": 18 * 3600}, "the hook's own time where it has one")
        self.assertEqual((row["a-grill"]["project"], row["a-grill"]["project_id"], row["a-quick"]["created"]),
                         ("Hikes", "p-hikes", self.NOW - 11 * 3600))
        self.assertEqual([row["a-none"][k] for k in ("project", "project_id", "created")], [None] * 3)
        self.assertEqual(row["a-late"]["name"], "🚲 Bike routes 🔴 8m late · done ~3:30", "the popover's name is as it was")
        self.assertEqual((ember["at"], ember["workspaces"], ember["last"]["at"]), (None, None, self.NOW - 3600))
        self.assertEqual([(w["title"], w["since"], w["due"]) for w in ember["last"]["workspaces"]],
                         [("🪁 Kite plans", self.NOW - 3900, None), ("🧵 Thread chart", None, self.NOW + 3600)])

    def test_the_fixture_the_swift_tests_read_is_this_scripts_own_output(self):
        with open(self.FIXTURE) as f:
            self.assertEqual(json.load(f), json.loads(json.dumps(self.two_macs())),
                             "Mac/Tests/Fixtures/waiting.json is two_macs() as JSON: write it again")

    def test_nothing_else_of_a_session_leaves_the_mac(self):
        self.assertNotIn("SECRET", json.dumps(self.two_macs()))

    def test_a_due_time_is_only_where_the_name_counts_down(self):
        due = lambda name, stage, wid="w1", **more: blockers.due_at(self.ws(wid, name, **more), stage)  # noqa: E731
        self.assertEqual(due("🐦 X 🟠 due now", "running"), self.NOW)
        self.assertEqual(due("🐦 X 🟢 1.3h", "running"), self.NOW + 1.3 * 3600)
        for name, stage, more in (("🐦 X", "running", {}), ("🐦 X ⏳ 4m", "running", {}), ("🐦 X ⚠️ limit", "running", {}),
                                  ("🐦 X 🟠 4m", "quick", {}), ("🐦 X 🟢 4m", "running", {"updatedAt": None})):
            self.assertIsNone(due(name, stage, **more), name)
        self.hook_file("w1", self.NOW + 7 * 3600)
        self.assertEqual(due("🐦 X 🟢 25m", "running"), self.NOW + 1500, "a file left from before it moved to another Mac")
        self.hook_file("w1", self.NOW - 600, "🔴 10m late")
        self.assertEqual(due("🐦 X 🟢 4m", "running"), self.NOW + 240, "its old Mac's file, which the new one's countdown outran")
        self.hook_file("w1", self.NOW + 900, "🟢 25m")
        self.assertEqual(due("🐦 X 🟢 25m", "running"), self.NOW + 1500, "its old Mac's file, whose tag was the same ten minutes ago")
        self.hook_file("w1", self.NOW + 200, "🟢 4m")
        self.assertEqual(due("🐦 X 🟢 4m", "running"), self.NOW + 200)
        self.assertIsNone(due("🐦 X 🟢 " + "9" * 400 + "m", "running"))
        self.assertIsNone(due("🐦 X", "running"), "a file alone never gives a time the name doesn't show")
        for bad in ("soon", None, float("inf"), float("nan")):
            self.hook_file("w1", bad)
            self.assertEqual(due("🐦 X 🟢 25m", "running"), self.NOW + 1500, bad)

    def test_a_field_that_doesnt_read_never_costs_the_row_or_the_count(self):
        self.listing = {"atlas": [dict(self.ws("w1", "🐦 X ⏳ 5m", "✋ quick"), projectName=5, projectId=[], createdAt=7),
                                  dict(self.ws("w2", 5, "🏃 running"), updatedAt=None)]}
        got = blockers.host_waits("atlas")
        self.assertEqual((len(got["waits"]), [[w[k] for k in ("title", "project", "project_id", "created", "due")] for w in got["workspaces"]]),
                         (1, [["🐦 X", None, None, None, None], [None, "Garden", "p-garden", self.NOW - 11 * 3600, None]]))

    def test_a_name_with_an_endless_time_still_prints_as_json(self):
        self.listing = {"atlas": [self.ws("w1", "🐦 X 🟢 " + "9" * 400 + "m", "🏃 running"), self.ws("w2", "🪁 Kite ⏳ 5m", "✋ quick")]}
        got = blockers.host_waits("atlas")
        json.dumps(got, allow_nan=False)
        self.assertEqual([w["due"] for w in got["workspaces"]], [None, None])
        self.assertEqual(blockers.waiting_since(self.ws("w1", "🐦 X ⏳ " + "9" * 400 + "m")), self.NOW)

    def test_a_list_saved_before_titles_gets_them_from_its_names(self):
        rows = blockers.titled([{"stage": "quick", "since": 5, "name": "🚨 🪁 Kite plans", "id": "w1"}, {"stage": "running", "since": 5, "name": "🧵 Thread 🟢 2h"}])
        self.assertEqual([w["title"] for w in rows], ["🪁 Kite plans", "🧵 Thread"])
        titles = [("review", "🔥 Hot path", "🔥 Hot path"), ("grill", "🔥 Hot path", "Hot path"), ("grill", "⭐ 🔥 🧭 Trail map", "🧭 Trail map"), (None, "Attic", "Attic")]
        rows = blockers.titled([{"stage": s, "since": None, "name": n} for s, n, _ in titles])
        self.assertEqual([w["title"] for w in rows], [t for *_, t in titles])
        for name in ("🔥 🟢 25m", "🚨 ⏳ 5m"):
            self.assertEqual(blockers.clean_name({"name": name, "tags": "🏃 running"}), (None, name.split()[0]))

    def test_a_saved_list_with_an_endless_time_is_dropped(self):
        row = {"stage": "running", "since": None, "name": "A"}
        self.assertTrue(blockers.listed([row, dict(row, due=self.NOW, created=self.NOW)]))
        for key in ("due", "created"):
            self.assertFalse(blockers.listed([dict(row, **{key: float("inf")})]), key)


class Batch(unittest.TestCase):
    """He last typed at minute 10, to aaaaaaaa."""
    LAST = (T0 + 600, "aaaaaaaa")

    def batch(self, lines, at=70, live=None, last=LAST):
        events, seen = blockers.stage_events(lines)
        return blockers.batch_now(events, set(seen) if live is None else live, last, T0 + at * 60)

    def test_counts_only_workspaces_that_came_to_him_since_he_left(self):
        got = self.batch([
            line(5, "eeeeeeee", "stop", "Quick"),  # waited when he left
            line(5, "bbbbbbbb", "stop", "Quick"), line(20, "bbbbbbbb", "submit", "Running"),
            line(25, "bbbbbbbb", "stop", "Quick"),  # so did this one: its own agent woke it
            line(30, "cccccccc", "stop", "Review"),  # new
            line(40, "dddddddd", "stop", "Running"),
        ])
        self.assertEqual((got["new"], got["ready"], got["since"]), (1, False, self.LAST[0]))

    def test_the_session_he_just_answered_is_new_when_it_stops_again(self):
        # The hook marks his prompt at minute 10, then logs its submit line.
        self.assertEqual(self.batch([line(5, "aaaaaaaa", "stop", "Quick"), line(11, "aaaaaaaa", "submit", "Running"),
                                     line(30, "aaaaaaaa", "stop", "Quick")])["new"], 1)

    def test_only_the_session_he_answered_can_come_back_as_new(self):
        # bbbbbbbb waited too, and its own agent woke it before the hook logged his prompt to aaaaaaaa.
        got = self.batch([line(5, "aaaaaaaa", "stop", "Quick"), line(5, "bbbbbbbb", "stop", "Quick"),
                          line(10.1, "bbbbbbbb", "submit", "Running"), line(10.5, "aaaaaaaa", "submit", "Running"),
                          line(20, "bbbbbbbb", "stop", "Quick")])
        self.assertEqual(got["new"], 0)

    def test_a_fresh_ask_after_a_review_that_had_gone_stale_is_new(self):
        day = 24 * 60
        lines = [line(0, "bbbbbbbb", "stop", "Review"), line(2 * day + 5, "bbbbbbbb", "submit", "Running"),
                 line(2 * day + 9, "bbbbbbbb", "stop", "Quick")]
        self.assertEqual(self.batch(lines, at=2 * day + 20, last=(T0 + 2 * day * 60, "aaaaaaaa"))["new"], 1)

    def test_a_review_over_a_day_old_makes_no_batch(self):
        lines = [line(20 + i, f"{i:08x}", "stop", "Review") for i in range(blockers.BATCH_READY)]
        self.assertTrue(self.batch(lines)["ready"])
        got = self.batch(lines, at=2 * 24 * 60)
        self.assertEqual((got["new"], got["ready"], got["ready_at"]), (0, False, None))

    def test_old_asks_that_stop_again_add_nothing_to_the_forecast(self):
        lines = [l for i in range(6) for l in (line(5, f"{i:08x}", "stop", "Quick"), line(200, f"{i:08x}", "submit", "Running"),
                                               line(210 + i, f"{i:08x}", "stop", "Quick"))]
        got = self.batch(lines, at=230)
        self.assertEqual((got["new"], got["ready_at"]), (0, None))

    def test_ready_at_the_threshold_and_a_forecast_below_it(self):
        lines = [line(20 + i, f"{i:08x}", "stop", "Quick") for i in range(blockers.BATCH_READY)]
        got = self.batch(lines)
        self.assertEqual((got["ready"], got["ready_at"]), (True, None))
        got = self.batch(lines[:6])  # 6 came in 3 hours, so the 2 still short take an hour
        self.assertFalse(got["ready"])
        self.assertAlmostEqual(got["ready_at"], T0 + 70 * 60 + 3600)

    def test_no_forecast_with_nothing_coming_and_unknown_without_a_source(self):
        self.assertIsNone(self.batch([line(5, "aaaaaaaa", "stop", "Running")])["ready_at"])
        self.assertIsNone(self.batch([line(30, "aaaaaaaa", "stop", "Quick")], last=None))
        events, _ = blockers.stage_events([line(30, "aaaaaaaa", "stop", "Quick")])
        self.assertIsNone(blockers.batch_now(events, None, self.LAST, T0 + 3600))

    def test_a_deleted_workspace_isnt_new(self):
        self.assertEqual(self.batch([line(30, "aaaaaaaa", "stop", "Quick")], live=set())["new"], 0)

    def test_the_remote_mark_tells_an_empty_folder_from_one_that_doesnt_read(self):
        with tempfile.TemporaryDirectory() as home:
            def ask():
                r = subprocess.run(["/bin/zsh", "-fc", blockers.NEWEST_MARK], capture_output=True, text=True,
                                   env=dict(os.environ, HOME=home))
                return r.returncode, r.stdout.strip()
            d = os.path.join(home, ".local/state/session-stage")
            self.assertEqual(ask(), (0, "0 -"))
            os.makedirs(d)
            self.assertEqual(ask(), (0, "0 -"))
            for name, at in (("aaaaaaaa-1.owner", T0), ("bbbbbbbb-1.owner", T0 + 60), ("owner.last", T0 + 999)):
                open(os.path.join(d, name), "w").close()
                os.utime(os.path.join(d, name), (at, at))
            code, out = ask()
            self.assertEqual((code, float(out.split()[0]), out.split()[1]), (0, T0 + 60, "bbbbbbbb-1.owner"))
            os.chmod(d, 0o000)
            try:
                self.assertNotEqual(ask()[0], 0)
            finally:
                os.chmod(d, 0o700)

    def test_last_prompt_is_the_newest_mark_and_unknown_when_a_mac_doesnt_answer(self):
        orig = blockers.OWNER_MARKS
        with tempfile.TemporaryDirectory() as d:
            for name, at in (("aaaaaaaa-1.owner", T0), ("bbbbbbbb-1.owner", T0 - 60), ("owner.last", T0 + 999)):
                path = os.path.join(d, name)
                open(path, "w").close()
                os.utime(path, (at, at))
            blockers.OWNER_MARKS = d
            try:
                def run(out, code=0):
                    return lambda *a, **k: subprocess.CompletedProcess(a, code, out, "")
                macs = [("Atlas", "atlas")]
                self.assertEqual(blockers.last_prompt(macs, run("0 -\n")), (T0, "aaaaaaaa"))
                self.assertEqual(blockers.last_prompt(macs, run(f"{int(T0) + 60}.5 cccccccc-1.owner\n")), (T0 + 60.5, "cccccccc"))
                self.assertIsNone(blockers.last_prompt(macs, run("", 255)))
                self.assertIsNone(blockers.last_prompt(macs, run("")))
                blockers.OWNER_MARKS = os.path.join(d, "none")
                self.assertIsNone(blockers.last_prompt(macs, run("0 -\n")))
            finally:
                blockers.OWNER_MARKS = orig


class MoreOf(unittest.TestCase):
    def day(self, **kw):
        return dict({"owner": 0, "systems": 0, "tokens": 0, "compute": 0}, **kw)

    def test_the_longest_hold_is_picked_and_says_how_sure(self):
        days = [self.day(owner=10, systems=3)] * 3
        self.assertEqual([blockers.more_of(days)[k] for k in ("pick", "sure", "days")], ["owner", "clear", 3])
        # A Mac's unread log could hold hours of any kind, so a lead of three times isn't clear and of ten is.
        self.assertEqual(blockers.more_of(days, missing=["Mini stage log"])["sure"], "likely")
        self.assertEqual(blockers.more_of([self.day(owner=30, systems=3)] * 3, missing=["Mini stage log"])["sure"], "clear")
        self.assertEqual(blockers.more_of([self.day(owner=10, compute=8)] * 3)["sure"], "close")
        self.assertEqual(blockers.more_of([self.day(owner=90), self.day(owner=5, compute=9)])["sure"], "likely")

    def test_nothing_held_up_recommends_nothing(self):
        self.assertIsNone(blockers.more_of([self.day()] * 3))

    def test_accounts_about_to_run_dry_come_first(self):
        days = [self.day(owner=10)] * 3
        self.assertEqual(blockers.more_of(days, {"dry": 30, "burn": 9, "ceiling": 5})["pick"], "tokens")
        self.assertEqual(blockers.more_of(days, {"dry": 90, "burn": 9, "ceiling": 5})["pick"], "owner")



if __name__ == "__main__":
    unittest.main()
