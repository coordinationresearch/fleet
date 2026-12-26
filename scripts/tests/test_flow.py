"""Tests for Mac/Resources/flow.py. Run: python3 -m unittest scripts/tests/test_flow.py"""
import json
import os
import sys
import unittest
from unittest import mock

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "..", "Mac", "Resources"))
sys.path.insert(0, os.path.join(HERE, "..", "..", "cloudboard"))  # the fleet.py flow imports, this checkout's
import fleet  # noqa: E402

fleet.GH = True  # flow reads its projects at import: as if gh were installed, whatever this Mac has
import flow  # noqa: E402

OPENED, MERGED = "2026-12-10T10:00:00Z", "2026-12-10T12:00:00Z"


def label(at, name="land-ready"):
    return {"createdAt": at, "label": {"name": name}}


def pr(events, number=1):
    return {"number": number, "createdAt": OPENED, "mergedAt": MERGED, "headRefName": f"b{number}",
            "commits": {"nodes": [{"commit": {"authoredDate": "2026-12-10T09:00:00Z"}}]},
            "closingIssuesReferences": {"nodes": []},
            "timelineItems": {"nodes": events}}


def day(*prs):
    """github_day's changes for one page of search results holding `prs`."""
    page = {"data": {"search": {"pageInfo": {"hasNextPage": False, "endCursor": None}, "nodes": list(prs)}}}
    with mock.patch.object(flow, "sh", return_value=json.dumps(page)):
        return flow.github_day(".", "repo:o/r", flow.datetime(2026, 12, 10).astimezone(), flow.datetime(2026, 12, 11).astimezone())


class LandReady(unittest.TestCase):
    def test_the_last_label_before_the_merge_is_ready(self):
        [c] = day(pr([label("2026-12-10T10:30:00Z"), label("2026-12-10T11:00:00Z"), label("2026-12-10T10:45:00Z", "bug")]))
        self.assertEqual(c["queued"], flow.ts("2026-12-10T11:00:00Z"))
        s = flow.stages(c)
        self.assertEqual((s["reviewing"], s["landing"]), (60, 60))

    def test_labels_after_the_merge_are_ignored(self):
        [c] = day(pr([label("2026-12-10T11:30:00Z"), label("2026-12-10T12:05:00Z")]))
        self.assertEqual(c["queued"], flow.ts("2026-12-10T11:30:00Z"))
        self.assertEqual(flow.stages(c)["landing"], 30)
        [c] = day(pr([label("2026-12-10T12:05:00Z")]))
        self.assertNotIn("queued", c)

    def test_no_label_lands_from_opened_as_before(self):
        [c] = day(pr([label("2026-12-10T11:00:00Z", "bug")]))
        self.assertNotIn("queued", c)
        s = flow.stages(c)
        self.assertEqual(s["landing"], 120)
        self.assertNotIn("reviewing", s)

    def test_lead_and_total_keep_their_meaning(self):
        c = {"issue": 0, "started": 600, "ready": 1200, "queued": 3000, "landed": 3600, "closed": 3660}
        s = flow.stages(c)
        self.assertEqual(s, {"waiting": 10, "building": 10, "reviewing": 30, "landing": 10, "total": 61, "lead": 50})
        # A kept day from before the label has no queued time: landing reads from ready.
        del c["queued"]
        self.assertEqual(flow.stages(c)["landing"], 40)

    def test_a_labeled_repo_lands_only_from_the_label(self):
        # A repo whose land queue labels each land as it joins, so an unlabeled PR's opened-to-merged time, review
        # rounds and all, stays out of Landing; its lead and building keep their meaning.
        c = {"started": 600, "ready": 1200, "landed": 3600}
        s = flow.stages(c, labeled=True)
        self.assertNotIn("landing", s)
        self.assertEqual(s["lead"], 50)
        c["queued"] = 3000
        self.assertEqual(flow.stages(c, labeled=True)["landing"], 10)

    def test_a_pr_merged_at_the_days_end_belongs_to_the_next_day(self):
        # GitHub's merged:a..b includes b, so the same PR came back in both days' searches.
        at_end = dict(pr([]), mergedAt="2026-12-11T00:00:00", number=2)
        at_end["mergedAt"] = flow.datetime(2026, 12, 11).astimezone().isoformat()
        self.assertEqual([c["pr"] for c in day(pr([]), at_end)], [1])

    def test_a_change_names_its_repo_for_others_checkout(self):
        p = dict(pr([]), repository={"nameWithOwner": "Someone/Kitesite"})
        [c] = day(p)
        self.assertEqual(c["repo"], "someone/kitesite")

    def test_reviewing_is_the_last_column(self):
        # Readers of the six-column rows find every older stage where it was.
        self.assertEqual(flow.STAGES[:5], ("waiting", "building", "landing", "total", "lead"))
        self.assertEqual(flow.STAGES[-1], "reviewing")


class Repos(unittest.TestCase):
    def test_projects_split_by_how_they_land(self):
        projects = [{"name": "tidepool", "lands": "main", "color": None, "path": "/code/tidepool"},
                    {"name": "orchard", "lands": "prs", "color": "pink", "path": "/code/orchard"},
                    {"name": "skiff", "lands": "prs", "color": None, "path": "/code/skiff", "labels": True}]
        github, mains, labeled = flow.repos(projects)
        self.assertEqual(github, [("orchard", flow.Path("/code/orchard"), None), ("skiff", flow.Path("/code/skiff"), None)])
        self.assertEqual(mains, [("tidepool", flow.Path("/code/tidepool"))])
        self.assertEqual(labeled, {"skiff"})

    def test_kept_days_go_when_what_they_counted_changes(self):
        import tempfile
        with tempfile.TemporaryDirectory() as d, mock.patch.object(flow, "ARCHIVE", flow.Path(d)), \
                mock.patch.object(flow, "DEFAULTS", {"Other": ["someone/orchard"]}):
            folder = flow.Path(d) / "Other"
            flow.keep("Other", "2026-12-01", [{"landed": 1}])
            flow.counts("Other", ["someone/orchard"])
            self.assertIsNotNone(flow.load("Other", "2026-12-01"), "a folder from before the list counted the defaults'")
            flow.counts("Other", ["someone/orchard", "someone/skiff"])
            self.assertIsNone(flow.load("Other", "2026-12-01"), "a project moved into a bar asks for Other's days again")
            self.assertEqual(json.loads((folder / "counts.json").read_text()), ["someone/orchard", "someone/skiff"])
            flow.keep("Other", "2026-12-01", [{"landed": 2}])
            flow.counts("Other", ["someone/orchard", "someone/skiff"])
            self.assertEqual(flow.load("Other", "2026-12-01"), [{"landed": 2}])
            # A project that now reads another repo starts over too; one with no counts.json and no default does.
            flow.keep("tidepool", "2026-12-01", [{"landed": 3}])
            flow.counts("tidepool", "main:/code/tidepool")
            self.assertIsNone(flow.load("tidepool", "2026-12-01"))

    def test_kept_days_stay_when_git_doesnt_say_what_they_counted(self):
        import tempfile
        with tempfile.TemporaryDirectory() as d, mock.patch.object(flow, "ARCHIVE", flow.Path(d)), \
                mock.patch.object(flow, "DEFAULTS", {"orchard": "prs:someone/orchard", "skiff": None}):
            saved = flow.Path(d) / "orchard" / "counts.json"
            flow.keep("orchard", "2026-12-01", [{"landed": 1, "started": 0}])
            flow.counts("orchard", None)
            self.assertIsNotNone(flow.load("orchard", "2026-12-01"), "a failed lookup now")
            self.assertFalse(saved.exists())
            flow.counts("orchard", "prs:someone/orchard")
            self.assertIsNotNone(flow.load("orchard", "2026-12-01"))
            self.assertEqual(json.loads(saved.read_text()), "prs:someone/orchard", "saved, though the default may not be read again")
            flow.counts("orchard", "prs:someone/grove")
            self.assertIsNone(flow.load("orchard", "2026-12-01"), "a rename still asks again")
            self.assertEqual(json.loads(saved.read_text()), "prs:someone/grove")
            # The default's lookup failed: the days stay and nothing is saved, so the next run compares.
            flow.keep("skiff", "2026-12-01", [{"landed": 2}])
            flow.counts("skiff", "prs:someone/skiff")
            self.assertIsNotNone(flow.load("skiff", "2026-12-01"))
            self.assertFalse((flow.Path(d) / "skiff" / "counts.json").exists())

    def test_others_default_is_unknown_when_one_of_its_repos_is(self):
        projects = [{"name": "orchard", "lands": "prs", "path": "/orchard"}, {"name": "skiff", "lands": "prs", "path": "/skiff"}]
        said = {"/orchard": "prs:someone/orchard", "/skiff": None}
        with mock.patch.object(flow, "DEFAULT_PROJECTS", projects), mock.patch.object(flow, "source", lambda p: said[p["path"]]):
            self.assertEqual(flow.defaults(), {"orchard": "prs:someone/orchard", "skiff": None, "Other": None})
            said["/skiff"] = "prs:someone/skiff"
            self.assertEqual(flow.defaults()["Other"], ["someone/orchard", "someone/skiff"])


if __name__ == "__main__":
    unittest.main()
