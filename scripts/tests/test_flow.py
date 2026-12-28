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


class EveryRepo(unittest.TestCase):
    """Each repo under its own name, and the ones that land on main without a PR (user, 2026-12-28)."""

    def setUp(self):
        import subprocess
        import tempfile
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.dir = flow.Path(tmp.name)
        self.clock = 1_798_000_000
        self.run_git = lambda where, *args, **env: subprocess.run(
            ["git", "-C", str(where), "-c", "user.name=t", "-c", "user.email=t@t", *args], check=True, capture_output=True, text=True,
            env=dict(os.environ, GIT_AUTHOR_DATE=f"{self.clock} +0000", GIT_COMMITTER_DATE=f"{self.clock} +0000", **env)).stdout.strip()

    def repo(self, name="skiff"):
        path = self.dir / name
        path.mkdir()
        self.run_git(path, "init", "-q", "-b", "main")
        self.run_git(path, "commit", "-q", "--allow-empty", "-m", "first")
        return path

    def commit(self, path, minutes, **env):
        self.clock += minutes * 60
        self.run_git(path, "commit", "-q", "--allow-empty", "-m", "work", **env)
        return self.run_git(path, "rev-parse", "HEAD")

    def land(self, path, branch, minutes, **env):
        """A branch from main with one commit, landed by its commit `minutes` later, as a reviewed land does."""
        self.run_git(path, "checkout", "-q", "-b", branch, "main")
        sha = self.commit(path, 5, **env)
        self.clock += minutes * 60
        self.run_git(path, "checkout", "-q", "main")
        self.run_git(path, "merge", "-q", "--ff-only", sha)
        return sha

    def test_a_land_that_names_only_its_commit_still_finds_its_branch(self):
        path = self.repo()
        self.land(path, "sail", 12)
        [c] = flow.fleet_changes(path, 0)
        self.assertEqual((c["branch"], flow.stages(c)["landing"], flow.stages(c)["building"]), ("sail", 12, 5))

    def test_a_commit_on_main_and_a_pr_merged_on_github_are_no_lands_of_this_mac(self):
        path = self.repo()
        self.commit(path, 1)
        self.land(path, "sail", 3)
        self.land(path, "from-github", 4, GIT_COMMITTER_EMAIL="noreply@github.com")
        self.assertEqual([c["branch"] for c in flow.fleet_changes(path, 0, own=True)], ["sail"])
        self.assertEqual(flow.fleet_changes(path, self.clock + 1, own=True), [])

    def test_the_line_own_log_stands_in_for_the_clone_that_follows_it(self):
        path = self.repo()
        first = self.run_git(path, "rev-parse", "main")
        self.land(path, "sail", 1)
        a = self.run_git(path, "rev-parse", "main")
        b = self.land(path, "keel", 30)  # the clone heard of it 30 minutes late
        log = "\n".join([f"{'0' * 40} {first} t <t@t> {self.clock - 9000} -0800", f"{a} {b} t <t@t> {self.clock - 1500} -0800\tpush"])
        said = {"remote": "shed:.local/share/line/skiff.git", "ssh": log}
        with mock.patch.object(flow, "sh", lambda *cmd, **kw: said["ssh" if cmd[0] == "ssh" else "remote"]):
            line = flow.line_log(path)
            self.assertEqual(line, [(self.clock - 1500, a, b, None, "push")])
            said["ssh"] = None
            self.assertIsNone(flow.line_log(path), "that Mac didn't answer")
            said["remote"] = "git@github.com:someone/skiff.git"
            self.assertEqual(flow.line_log(path), [], "GitHub is no line of his")
        got = flow.fleet_changes(path, 0, line=line)
        self.assertEqual([(c["branch"], flow.stages(c)["landing"]) for c in got], [("sail", 1), ("keel", 5)])

    def test_own_lands_leaves_out_what_is_read_another_way(self):
        path, other = self.repo("skiff"), self.repo("tidepool")
        self.land(path, "sail", 1)
        self.land(other, "wave", 1)
        projects = [{"name": "skiff", "path": path, "slug": None}, {"name": "tidepool", "path": other, "slug": None},
                    {"name": ".dots", "path": path, "slug": None}]
        self.assertEqual(list(flow.own_lands(projects, {os.path.realpath(other)}, lambda _name: 0, {})), ["skiff"])

    def test_a_repo_shows_under_its_projects_name(self):
        projects = [{"name": "Kite Site", "path": self.dir, "slug": "someone/kitesite"}]
        moved = {"older/kitesite": "someone/kitesite", "stranger/kitesite": "stranger/kitesite"}
        with mock.patch.object(flow, "slug_now", lambda s: moved.get(s, s)):
            self.assertEqual(flow.named(["older/kitesite", "someone/buoy", "someone/kitesite", "stranger/kitesite"], projects), {
                "someone/kitesite": "Kite Site", "older/kitesite": "Kite Site", "someone/buoy": "buoy",
                "stranger/kitesite": "kitesite"})
            self.assertEqual(flow.named(["a/widget", "b/widget", "a/skiff"], projects, used=["Skiff"]),
                             {"a/widget": "a/widget", "b/widget": "b/widget", "a/skiff": "a/skiff"}, "two repos never share a row")

    def test_a_commit_on_main_is_a_land_of_a_project_set_to_land_there(self):
        path = self.repo()
        self.commit(path, 1)
        self.assertEqual(len(flow.fleet_changes(path, 0)), 1)

    def test_a_reflog_that_does_not_read_is_unread_and_not_empty(self):
        self.assertIsNone(flow.fleet_changes(self.dir / "gone", 0))
        self.assertIsNone(flow.fleet_changes(self.repo(), 0, ref="no-such-branch"))

    def test_two_projects_never_share_a_name(self):
        said = json.dumps([{"name": "Skiff", "path": "/b/skiff"}, {"name": "Skiff", "path": "/a/boat"}, {"name": "Buoy", "path": "/c/buoy"},
                           {"name": "Kite", "path": "/d/kite"}])
        with mock.patch.object(flow, "sh", lambda *cmd, **kw: said if "projects" in cmd else None):
            got = {str(p["path"]): p["name"] for p in flow.listed({"Buoy": "/z/buoy", "Kite": "/d/kite"})}
        self.assertEqual(got, {"/a/boat": "Skiff", "/b/skiff": "Skiff (skiff)", "/c/buoy": "Buoy (buoy)", "/d/kite": "Kite"})

    def test_days_kept_from_the_clone_since_the_line_began_are_read_again_once(self):
        with mock.patch.object(flow, "ARCHIVE", self.dir):
            for day in ("1", "2"):
                flow.keep("skiff", day, [])
            line, days = [(150, "a", "b", None, "push")], [("1", 100), ("2", 200)]
            flow.relined("skiff", None, days)
            self.assertEqual((flow.load("skiff", "1"), flow.load("skiff", "2")), ([], []), "the line didn't answer")
            flow.relined("skiff", line, days)
            self.assertEqual((flow.load("skiff", "1"), flow.load("skiff", "2")), ([], None))
            flow.keep("skiff", "2", [])
            flow.relined("skiff", line, days)
            self.assertEqual(flow.load("skiff", "2"), [])

    def test_a_push_the_clone_has_not_fetched_is_a_gap(self):
        path = self.repo()
        first = self.run_git(path, "rev-parse", "main")
        landed = self.land(path, "sail", 1)
        gaps = []
        line = [(self.clock, first, landed, None, "push"), (self.clock + 60, landed, "ab" * 20, None, "push")]
        self.assertEqual(len(flow.fleet_changes(path, 0, line=line, gaps=gaps)), 1)
        self.assertEqual(gaps, [self.clock + 60])


class Slowdowns(unittest.TestCase):
    NOW = 1_798_000_000

    def rows(self, usual, now, days=14, each=2, today=6):
        row = lambda ago, m: [self.NOW - ago, None, None, m, None, None, None]
        return [row(86400 * d + 90000 + i, usual) for d in range(days) for i in range(each)] + [row(60 * i, now) for i in range(today)]

    def names(self, **repos):
        return [s["repo"] for s in flow.slowdowns(repos, self.NOW)]

    def test_twice_its_usual_and_five_minutes_more(self):
        self.assertEqual(flow.slowdowns({"skiff": self.rows(2, 11)}, self.NOW), [{"repo": "skiff", "now": 11, "usual": 2, "n": 6}])
        self.assertEqual(self.names(skiff=self.rows(2, 6)), [], "4 minutes more")
        self.assertEqual(self.names(skiff=self.rows(20, 35)), [], "under twice")

    def test_too_few_changes_say_nothing(self):
        self.assertEqual(self.names(skiff=self.rows(2, 90, today=4)), [])
        self.assertEqual(self.names(skiff=self.rows(2, 90, days=4)), [])

    def test_the_most_minutes_lost_comes_first(self):
        self.assertEqual(self.names(skiff=self.rows(2, 11), tidepool=self.rows(2, 30)), ["tidepool", "skiff"])


if __name__ == "__main__":
    unittest.main()
