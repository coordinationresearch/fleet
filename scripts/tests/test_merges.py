"""Tests for Mac/Resources/merges.py. Run: python3 -m unittest scripts/tests/test_merges.py"""
import io
import json
import os
import sys
import tempfile
import unittest
from contextlib import redirect_stdout
from datetime import date, datetime
from pathlib import Path
from unittest import mock

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "..", "Mac", "Resources"))
sys.path.insert(0, os.path.join(HERE, "..", "..", "cloudboard"))  # the fleet.py merges imports, this checkout's
import merges  # noqa: E402


class WithoutGh(unittest.TestCase):
    def run_main(self, cache):
        seen = []

        def other(first, prs, unread):
            seen.append(prs)
            return {"tidepool": [0] * (merges.DAYS * 24)}, True

        def no_gh(*_):
            raise AssertionError("gh asked for without gh")

        out = io.StringIO()
        with mock.patch.object(merges, "GH", False), mock.patch.object(merges, "CACHE", cache), \
                mock.patch.object(merges, "pr_projects", lambda *_: []), mock.patch.object(merges, "github_lands", no_gh), \
                mock.patch.object(merges, "other", other), redirect_stdout(out):
            merges.main()
        return json.loads(out.getvalue()), seen

    def test_no_pr_day_is_asked_for_or_kept(self):
        # A day kept empty while gh was missing would never be asked for once gh was installed.
        with tempfile.TemporaryDirectory() as d:
            cache = Path(d) / "merge-days.json"
            reading, seen = self.run_main(cache)
            self.assertEqual(reading["missing"], [])
            self.assertNotIn(merges.PRS, json.loads(cache.read_text()))

    def test_kept_pr_days_stay_without_gh(self):
        # Without gh no "prs" project is read; that isn't a change in what the kept days counted.
        with tempfile.TemporaryDirectory() as d:
            cache = Path(d) / "merge-days.json"
            kept = {merges.PRS: {"2026-01-01": []}, "orchard": {"2026-01-01": [0] * 24},
                    merges.SKIP: ["someone/orchard"], merges.SOURCES: {"orchard": "prs:someone/orchard"}}
            cache.write_text(json.dumps(kept))
            self.run_main(cache)
            self.assertEqual(json.loads(cache.read_text()), kept)

    def test_checkouts_pulls_count_without_gh(self):
        # No PR list to take their place, so a checkout's pulls stay in, as when gh fails.
        with tempfile.TemporaryDirectory() as d:
            _, seen = self.run_main(Path(d) / "merge-days.json")
            self.assertEqual(seen, [None])


NOON = datetime(2026, 3, 4, 12).astimezone()


def clock(at):
    class Clock(datetime):
        @classmethod
        def now(cls, tz=None):
            return at.astimezone(tz)
    return Clock


class FailedRead(unittest.TestCase):
    """gh out of its rate limit: a failed query is no reason for a total to fall."""

    def run_main(self, cache, hours, prs, source="prs:someone/orchard", days=3, now=None):
        seen = []

        def other(first, got, unread):
            seen.append((got, unread))
            return {"tidepool": [0] * (merges.DAYS * 24)}, True

        out = io.StringIO()
        with mock.patch.object(merges, "GH", True), mock.patch.object(merges, "CACHE", cache), \
                mock.patch.object(merges, "DAYS", days), \
                mock.patch.object(merges, "datetime", clock(now or NOON)), \
                mock.patch.object(merges, "pr_projects", lambda *_: [{"name": "orchard", "path": "/orchard", "lands": "prs"}]), \
                mock.patch.object(merges, "source", lambda _: source), \
                mock.patch.object(merges, "day_hours", hours), mock.patch.object(merges, "github_lands", prs), \
                mock.patch.object(merges, "other", other), redirect_stdout(out):
            merges.main()
        return json.loads(out.getvalue()), *seen[0]

    good_hours = staticmethod(lambda repo, start, end: [2] + [0] * 23)
    good_prs = staticmethod(lambda start, end: [["someone/kite", int(start.timestamp()), "abc"]])
    failed = staticmethod(lambda *_: None)

    def test_a_failed_read_keeps_the_last_one(self):
        with tempfile.TemporaryDirectory() as d:
            cache = Path(d) / "merge-days.json"
            before, prs, _ = self.run_main(cache, self.good_hours, self.good_prs)
            self.assertEqual((sum(before["repos"]["orchard"]), len(prs), before["missing"]), (6, 3, []))
            for _ in range(2):  # a second failure in a row still has it
                after, kept, unread = self.run_main(cache, self.failed, self.failed)
                self.assertEqual(after["repos"]["orchard"], before["repos"]["orchard"])
                self.assertEqual((kept, unread), (prs, set()))
                self.assertEqual(after["missing"], ["Other", "orchard"])

    def test_a_failed_day_never_read_is_the_only_one_unread(self):
        with tempfile.TemporaryDirectory() as d:
            cache = Path(d) / "merge-days.json"
            self.run_main(cache, self.good_hours, self.good_prs)
            kept = json.loads(cache.read_text())
            del kept[merges.LAST]
            cache.write_text(json.dumps(kept))
            reading, prs, unread = self.run_main(cache, self.failed, self.failed)
            self.assertEqual((len(prs), unread), (2, {date(2026, 3, 4)}))
            self.assertIn("Other", reading["missing"])

    def test_kept_days_outside_the_range_dont_make_a_day_read(self):
        with tempfile.TemporaryDirectory() as d:
            cache = Path(d) / "merge-days.json"
            self.run_main(cache, self.good_hours, self.good_prs)
            later = datetime(2026, 3, 20, 12).astimezone()
            _, prs, unread = self.run_main(cache, self.failed, self.failed, days=1, now=later)
            self.assertEqual((prs, unread), ([], {date(2026, 3, 20)}))

    def test_a_shorter_range_keeps_the_other_days_last_readings(self):
        # Half past midnight: yesterday isn't final yet, and a one-day run doesn't ask for it.
        with tempfile.TemporaryDirectory() as d:
            cache, early = Path(d) / "merge-days.json", datetime(2026, 3, 4, 0, 30).astimezone()
            before, *_ = self.run_main(cache, self.good_hours, self.good_prs, days=2, now=early)
            self.run_main(cache, self.good_hours, self.good_prs, days=1, now=early)
            after, _, unread = self.run_main(cache, self.failed, self.failed, days=2, now=early)
            self.assertEqual((after["repos"]["orchard"], unread), (before["repos"]["orchard"], set()))

    def test_a_final_day_leaves_the_last_readings(self):
        with tempfile.TemporaryDirectory() as d:
            cache = Path(d) / "merge-days.json"
            self.run_main(cache, self.good_hours, self.good_prs)
            self.run_main(cache, self.good_hours, self.good_prs, now=datetime(2026, 3, 5, 12).astimezone())
            last = json.loads(cache.read_text())[merges.LAST]
            self.assertEqual({n: list(v) for n, v in last.items()}, {"orchard": ["2026-03-05"], merges.PRS: ["2026-03-05"]})

    def test_pulls_count_only_on_the_unread_days(self):
        # Each day has a land of its own and a pull; the first day's pull is a PR gh listed, the second's isn't known.
        first = datetime(2026, 3, 3).astimezone()
        at = lambda day, hour: int(datetime(2026, 3, day, hour).timestamp())

        def project_lands(projects, since, prs):
            if prs is None:
                return {"kite": [at(3, 1), at(3, 2), at(4, 1), at(4, 2)]}
            return {"kite": [at(3, 1), at(4, 1)] + [t for _, t, _ in prs]}

        with mock.patch.object(merges, "DAYS", 2), mock.patch.object(merges, "PARADEV", Path("/nonexistent")), \
                mock.patch.object(merges, "checkouts", lambda _: []), mock.patch.object(merges, "project_lands", project_lands):
            out, ok = merges.other(first, [("someone/kite", at(3, 5), "abc")], {date(2026, 3, 4)})
        self.assertEqual([i for i, n in enumerate(out["kite"]) if n], [1, 5, 25, 26])
        self.assertTrue(ok)

    def test_a_project_on_another_repo_drops_its_last_reading(self):
        with tempfile.TemporaryDirectory() as d:
            cache = Path(d) / "merge-days.json"
            self.run_main(cache, self.good_hours, self.good_prs)
            reading, *_ = self.run_main(cache, self.failed, self.good_prs, source="prs:someone/elsewhere")
            self.assertEqual(sum(reading["repos"]["orchard"]), 0)

    def test_a_source_git_doesnt_say_keeps_every_day(self):
        with tempfile.TemporaryDirectory() as d:
            cache = Path(d) / "merge-days.json"
            before, prs, _ = self.run_main(cache, self.good_hours, self.good_prs)
            after, kept, _ = self.run_main(cache, self.failed, self.failed, source=None)
            self.assertEqual((after["repos"]["orchard"], kept), (before["repos"]["orchard"], prs))
            # What they counted stays too, so a change is still seen once git answers.
            reading, kept, _ = self.run_main(cache, self.failed, self.failed, source="prs:someone/elsewhere")
            self.assertEqual((sum(reading["repos"]["orchard"]), kept), (0, []))

    def test_a_cache_from_before_sources_waits_for_git(self):
        with tempfile.TemporaryDirectory() as d:
            cache = Path(d) / "merge-days.json"
            before, *_ = self.run_main(cache, self.good_hours, self.good_prs)
            kept = json.loads(cache.read_text())
            del kept[merges.SKIP], kept[merges.SOURCES]
            cache.write_text(json.dumps(kept))
            after, *_ = self.run_main(cache, self.failed, self.failed, source=None)
            self.assertEqual(after["repos"]["orchard"], before["repos"]["orchard"])
            self.assertNotIn(merges.SOURCES, json.loads(cache.read_text()))

    def test_one_default_git_cant_say_leaves_the_others_compared(self):
        with tempfile.TemporaryDirectory() as d:
            cache = Path(d) / "merge-days.json"
            self.run_main(cache, self.good_hours, self.good_prs)
            kept = json.loads(cache.read_text())
            del kept[merges.SKIP], kept[merges.SOURCES]
            kept["skiff"] = dict(kept["orchard"])
            cache.write_text(json.dumps(kept))
            asked = iter(["prs:someone/elsewhere", "prs:someone/skiff"])  # now, then what the defaults say
            defaults = {"orchard": "prs:someone/orchard", "skiff": None}
            projects = [{"name": n, "path": "/" + n, "lands": "prs"} for n in defaults]
            with mock.patch.object(merges, "GH", True), mock.patch.object(merges, "CACHE", cache), \
                    mock.patch.object(merges, "DAYS", 3), mock.patch.object(merges, "datetime", clock(NOON)), \
                    mock.patch.object(merges, "pr_projects", lambda given=None: projects), \
                    mock.patch.object(merges, "source", lambda p: next(asked, None) or defaults[p["name"]]), \
                    mock.patch.object(merges, "day_hours", self.failed), mock.patch.object(merges, "github_lands", self.failed), \
                    mock.patch.object(merges, "other", lambda *_: ({"tidepool": [0] * 72}, True)), redirect_stdout(io.StringIO()):
                merges.main()
            after = json.loads(cache.read_text())
            self.assertNotIn("orchard", after)
            self.assertEqual(after["skiff"], kept["skiff"])

    def test_an_old_cache_waits_until_git_can_say_what_it_counted(self):
        with tempfile.TemporaryDirectory() as d:
            cache = Path(d) / "merge-days.json"
            self.run_main(cache, self.good_hours, self.good_prs)
            kept = json.loads(cache.read_text())
            del kept[merges.SKIP], kept[merges.SOURCES]
            cache.write_text(json.dumps(kept))
            now, default = [{"name": "orchard", "path": "/new", "lands": "prs"}], [{"name": "orchard", "path": "/old", "lands": "prs"}]

            def run(said):
                with mock.patch.object(merges, "GH", True), mock.patch.object(merges, "CACHE", cache), \
                        mock.patch.object(merges, "DAYS", 3), mock.patch.object(merges, "datetime", clock(NOON)), \
                        mock.patch.object(merges, "pr_projects", lambda given=None: now if given is None else default), \
                        mock.patch.object(merges, "source", lambda p: said[p["path"]]), \
                        mock.patch.object(merges, "day_hours", self.failed), mock.patch.object(merges, "github_lands", self.failed), \
                        mock.patch.object(merges, "other", lambda *_: ({"tidepool": [0] * 72}, True)), redirect_stdout(io.StringIO()):
                    merges.main()
                return json.loads(cache.read_text())
            for _ in range(2):  # the old clone can't be read, so nothing says the days are the new one's
                self.assertEqual(run({"/new": "prs:someone/elsewhere", "/old": None}), kept)
            after = run({"/new": "prs:someone/elsewhere", "/old": "prs:someone/orchard"})
            self.assertFalse({"orchard", merges.PRS} & set(after))
            self.assertEqual((after[merges.SOURCES], after[merges.SKIP]), ({"orchard": "prs:someone/elsewhere"}, ["someone/elsewhere"]))

    def test_a_pr_kept_by_two_days_counts_once(self):
        with tempfile.TemporaryDirectory() as d:
            same = lambda start, end: [["someone/kite", 1, "abc"]]
            _, prs, _ = self.run_main(Path(d) / "merge-days.json", self.good_hours, same)
            self.assertEqual(prs, [("someone/kite", 1, "abc")])


if __name__ == "__main__":
    unittest.main()
