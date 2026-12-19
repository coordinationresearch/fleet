"""Tests for Mac/Resources/merges.py. Run: python3 -m unittest scripts/tests/test_merges.py"""
import io
import json
import os
import sys
import tempfile
import unittest
from contextlib import redirect_stdout
from pathlib import Path
from unittest import mock

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "..", "Mac", "Resources"))
sys.path.insert(0, os.path.join(HERE, "..", "..", "cloudboard"))  # the fleet.py merges imports, this checkout's
import merges  # noqa: E402


class WithoutGh(unittest.TestCase):
    def run_main(self, cache):
        seen = []

        def other(first, prs):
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


if __name__ == "__main__":
    unittest.main()
