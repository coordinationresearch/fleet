import os
import subprocess
import sys
import tempfile
import time
import unittest
from unittest import mock

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

import fleet  # noqa: E402

# Every test reads as if gh were installed, whatever this Mac has; ToolsAbsent turns it off.
fleet.GH = True


def git(path, *args):
    return subprocess.run(["git", "-C", path, *args], capture_output=True, text=True, check=True).stdout.strip()




class Lands(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        self.path = self.dir.name
        git(self.path, "init", "-q", "-b", "main")
        git(self.path, "config", "user.email", "t@t")
        git(self.path, "config", "user.name", "t")
        git(self.path, "commit", "-q", "--allow-empty", "-m", "first")
        self.pr = git(self.path, "commit-tree", "HEAD^{tree}", "-p", "HEAD", "-m", "a PR merged on GitHub")
        git(self.path, "update-ref", "-m", "pull: Fast-forward", "refs/heads/main", self.pr)
        self.ff = git(self.path, "commit-tree", "HEAD^{tree}", "-p", "HEAD", "-m", "a branch landed here")
        git(self.path, "update-ref", "-m", "merge feature: Fast-forward", "refs/heads/main", self.ff)

    def tearDown(self):
        self.dir.cleanup()

    def test_reflog_alone_counts_every_move(self):
        self.assertEqual(len(fleet.lands(self.path, 0)), 3)

    def test_a_checkout_whose_prs_count_from_github_drops_pulls_and_their_merges(self):
        # The pull brought in a PR GitHub already counts; the local fast-forward still counts.
        self.assertEqual(len(fleet.lands(self.path, 0, merged=set())), 2)
        self.assertEqual(len(fleet.lands(self.path, 0, merged={self.ff})), 1)


class ProjectLands(unittest.TestCase):
    PROJECTS = [{"name": "Kitesite", "path": "/site"}, {"name": "loom", "path": "/loom"},
                {"name": "website", "path": "/old"}, {"name": "website", "path": "/acme"}]

    def run_with(self, prs):
        slugs = {"/site": "o/kitesite", "/loom": "o/loom", "/old": None, "/acme": "acme/website"}
        reflogs = {"/site": [50], "/loom": [10, 20], "/old": [30], "/acme": []}
        seen = {}

        def lands(path, since, merged=None):
            seen[path] = merged
            return list(reflogs[path])
        with mock.patch.object(fleet, "slug", side_effect=lambda p: slugs[p]), \
             mock.patch.object(fleet, "lands", side_effect=lands):
            return fleet.project_lands(self.PROJECTS, 0, prs), seen

    def test_a_repo_nobody_checks_out_never_takes_a_configured_projects_name(self):
        # The popover draws both lists in one chart, and the phone app stopped on a name that was in each.
        with mock.patch.object(fleet, "configured_projects", lambda: [{"name": "tidepool", "path": "/tidepool", "lands": "prs"}]):
            out, _ = self.run_with([("someone/tidepool", 100, "a"), ("someone/tools", 200, "b")])
        self.assertEqual((out.get("someone/tidepool"), out.get("tidepool"), out["tools"]), ([100], None, [200]))

    def test_prs_count_under_the_project_that_checks_out_their_repo(self):
        prs = [("o/kitesite", 100, "a"), ("o/kitesite", 200, "b"), ("acme/website", 300, "c"),
               ("o/tools", 400, "d")]
        out, seen = self.run_with(prs)
        self.assertEqual(out["Kitesite"], [50, 100, 200])
        self.assertEqual(seen["/site"], {"a", "b"})
        # A GitHub checkout with no PRs still drops pulls; one with no GitHub origin keeps its whole reflog.
        self.assertEqual(seen["/loom"], set())
        self.assertIsNone(seen["/old"])
        self.assertEqual(out["loom"], [10, 20])
        # Two projects with one name add up, and a repo no project checks out counts under its own name.
        self.assertEqual(out["website"], [30, 300])
        self.assertEqual(out["tools"], [400])

    def test_when_gh_fails_reflogs_count_as_before(self):
        out, seen = self.run_with(None)
        self.assertEqual(out, {"Kitesite": [50], "loom": [10, 20], "website": [30]})
        self.assertTrue(all(m is None for m in seen.values()))


# Invented projects, as a stranger's projects.json gives them: two with merge bars in file order, one heavy alone knows.
FIXTURE = {
    "_comment": "invented",
    "tidepool": {"origins": ["someone/tidepool"], "main_clone": "~/code/tidepool", "lands": "main"},
    "lantern": {"origins": ["someone/lantern"], "main_clone": "~/code/lantern"},
    "orchard": {"origins": ["someone/orchard"], "main_clone": "~/code/orchard", "lands": "prs", "color": "pink"},
}


class PipelineProjects(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()

    def tearDown(self):
        self.dir.cleanup()

    def write(self, data, name="projects.json"):
        path = os.path.join(self.dir.name, name)
        with open(path, "w") as f:
            f.write(data if isinstance(data, str) else fleet.json.dumps(data))
        return path

    def test_entries_with_lands_in_file_order(self):
        got = fleet.pipeline_projects(self.write(FIXTURE))
        home = os.path.expanduser("~")
        self.assertEqual(got, [{"name": "tidepool", "lands": "main", "color": None, "path": home + "/code/tidepool"},
                               {"name": "orchard", "lands": "prs", "color": "pink", "path": home + "/code/orchard"}])
        self.assertEqual([p["name"] for p in fleet.pr_projects(got)], ["orchard"])

    def test_the_environment_names_the_file_as_for_heavy(self):
        with mock.patch.dict(os.environ, {"MAC_LOAD_PROJECTS": self.write(FIXTURE)}):
            self.assertEqual([p["name"] for p in fleet.pipeline_projects()], ["tidepool", "orchard"])

    def test_no_file_bad_json_or_no_lands_gives_the_defaults(self):
        for path in (os.path.join(self.dir.name, "none.json"), self.write("{not json", "bad.json"),
                     self.write({"lantern": FIXTURE["lantern"], "a": {"lands": "prs"}, "b": {"lands": "tags", "main_clone": "~/b"}},
                                "none-land.json")):
            self.assertEqual(fleet.pipeline_projects(path), fleet.DEFAULT_PROJECTS, path)

    def test_merges_reads_each_prs_project_in_its_checkout(self):
        projects = fleet.pipeline_projects(self.write(FIXTURE))
        now = fleet.datetime.now(fleet.timezone.utc)
        merged = (now - fleet.timedelta(minutes=10)).strftime("%Y-%m-%dT%H:%M:%SZ")
        calls = []

        def sh(*cmd, cwd=None, timeout=40):
            calls.append(cwd)
            return fleet.json.dumps([{"number": 7, "mergedAt": merged}])
        with mock.patch.object(fleet, "sh", side_effect=sh):
            got = fleet.merges({}, projects)
        self.assertEqual(list(got), ["orchard"])
        self.assertEqual(calls, [os.path.expanduser("~/code/orchard")])
        self.assertEqual((got["orchard"]["hours"][-1], got["orchard"]["last_hour"]), (1, [7]))

    def test_merges_age_out_of_the_last_hour_while_github_doesnt_answer(self):
        projects = fleet.pipeline_projects(self.write(FIXTURE))
        now = fleet.datetime.now(fleet.timezone.utc).timestamp()
        early, late, gone = int(now - 90 * 60), int(now - 30 * 60), int(now - 25 * 3600)
        hours = [0] * (fleet.HOURS - 1) + [2]
        old = {"merges": {"orchard": {"hours": hours, "last_hour": [7, 8], "merged_at": [gone, early, late], "stale": False}}}
        with mock.patch.object(fleet, "sh", return_value=""):
            got = fleet.merges(old, projects)["orchard"]
            none = fleet.merges({}, projects)["orchard"]
        self.assertEqual((got["hours"][-3:], got["last_hour"], got["merged_at"], got["stale"]), ([0, 1, 1], [], [early, late], True))
        self.assertEqual((sum(none["hours"]), none["stale"]), (0, True))

    def test_a_main_project_counts_its_clone_once_under_its_own_name(self):
        projects = fleet.pipeline_projects(self.write(FIXTURE))
        tide = os.path.join(self.dir.name, "tidepool")
        os.mkdir(tide)
        os.symlink(tide, os.path.join(self.dir.name, "tide-link"))
        projects[0]["path"] = tide
        listed = [{"name": "Tide Pool", "path": os.path.join(self.dir.name, "tide-link")},  # the same clone through a link
                  {"name": "tidepool", "path": "/elsewhere/tidepool"},  # another checkout under the same name
                  {"name": "skiff", "path": "/code/skiff"}]
        listed.append({"name": "orchard", "path": "/elsewhere/orchard"})  # a "prs" project's lands are its PRs
        self.assertEqual(fleet.checkouts(listed, projects),
                         [{"name": "tidepool", "path": tide, "main": True}, {"name": "skiff", "path": "/code/skiff"}])

    def test_a_source_is_unknown_only_when_git_didnt_say(self):
        repo = os.path.join(self.dir.name, "tidepool")
        p = {"lands": "prs", "path": repo}
        self.assertIsNone(fleet.source(p), "a clone that isn't there")
        os.mkdir(repo)
        git(repo, "init", "-q")
        path = "prs:" + os.path.realpath(repo)
        self.assertEqual(fleet.source(p), path, "no origin")
        git(repo, "remote", "add", "origin", "other-mac:code/tidepool")
        self.assertEqual(fleet.source(p), path, "an origin that isn't GitHub")
        git(repo, "remote", "set-url", "origin", "git@github.com:Someone/Tidepool.git")
        self.assertEqual(fleet.source(p), "prs:someone/tidepool")
        with mock.patch.object(fleet.subprocess, "run", side_effect=subprocess.TimeoutExpired("git", 10)):
            self.assertIsNone(fleet.source(p))
            self.assertIsNone(fleet.slug(repo))

    def test_reserved_names_and_paths_are_not_projects(self):
        bad = {n: {"main_clone": "~/o", "lands": "prs"} for n in ("Other", "Other PRs", "../elsewhere", "a/b", ".hidden")}
        got = fleet.pipeline_projects(self.write({**bad, **FIXTURE}))
        self.assertEqual([p["name"] for p in got], ["tidepool", "orchard"])

    def test_a_project_named_as_a_default_keeps_its_flow_settings(self):
        default = dict(fleet.DEFAULT_PROJECTS[0] if fleet.DEFAULT_PROJECTS else {"name": "lakeside", "lands": "prs"},
                       cloud="/tmp/sessions.json", labels=True)
        with mock.patch.object(fleet, "DEFAULT_PROJECTS", [default]):
            got = fleet.pipeline_projects(self.write({default["name"]: {"main_clone": "~/h", "lands": "prs"}}))
        self.assertEqual((got[0]["cloud"], got[0]["labels"]), ("/tmp/sessions.json", True))

    def test_a_main_project_counts_its_main_branch_whatever_is_checked_out(self):
        repo = os.path.join(self.dir.name, "tidepool")
        git = lambda *a: subprocess.run(["git", "-C", repo, *a], check=True, capture_output=True)  # noqa: E731
        os.mkdir(repo)
        git("init", "-q", "-b", "main")
        git("-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-q", "--allow-empty", "-m", "one")
        git("checkout", "-q", "-b", "feature")
        for _ in range(3):
            git("-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-q", "--allow-empty", "-m", "wip")
        since = time.time() - 3600
        main = fleet.project_lands([{"name": "tidepool", "path": repo, "main": True}], since, None)
        checkout = fleet.project_lands([{"name": "tidepool", "path": repo}], since, None)
        self.assertEqual(len(main["tidepool"]), 1, "main's one commit, not the feature branch's")
        self.assertEqual(len(checkout["tidepool"]), 3, "a ParaDev checkout counts its checked-out branch")



class ToolsAbsent(unittest.TestCase):
    """A Mac without gh or ParaDev: the bars count main's lands alone, and the reading names what's missing once."""

    def test_without_gh_only_main_projects_count(self):
        with tempfile.TemporaryDirectory() as d:
            path = os.path.join(d, "projects.json")
            with open(path, "w") as f:
                f.write(fleet.json.dumps(FIXTURE))
            with mock.patch.object(fleet, "GH", False):
                self.assertEqual([p["name"] for p in fleet.pipeline_projects(path)], ["tidepool"])
                with mock.patch.object(fleet, "sh", side_effect=AssertionError("ran gh")):
                    self.assertEqual(fleet.github_lands(0), [])

    def test_without_gh_pulls_count_and_the_count_isnt_stale(self):
        # No PR list replaces a checkout's pulls, so they count as lands, and nothing failed.
        seen = []

        def lands(projects, since, prs):
            seen.append(prs)
            return {"tidepool": [fleet.time.time() - 60]}

        with mock.patch.object(fleet, "GH", False), mock.patch.object(fleet, "sh", return_value="[]"), \
                mock.patch.object(fleet, "checkouts", lambda listed: []), mock.patch.object(fleet, "project_lands", lands):
            got = fleet.other()
        self.assertEqual(seen, [None])
        self.assertFalse(got["stale"])
        self.assertEqual(got["repos"], {"tidepool": 1})

    def test_without_gh_a_prs_projects_checkout_stays_out_of_other(self):
        # Its branches would read as lands with nothing to replace them.
        with tempfile.TemporaryDirectory() as d:
            path = os.path.join(d, "projects.json")
            with open(path, "w") as f:
                f.write(fleet.json.dumps(FIXTURE))
            with mock.patch.object(fleet, "GH", False), mock.patch.dict(os.environ, {"MAC_LOAD_PROJECTS": path}):
                got = fleet.checkouts([{"name": "orchard", "path": "/elsewhere/orchard"},
                                       {"name": "kelp", "path": os.path.expanduser("~/code/orchard")}])
        self.assertEqual([p["name"] for p in got], ["tidepool"])

    def test_absent_names_each_missing_tool(self):
        with mock.patch.object(fleet, "GH", False), mock.patch.object(fleet, "PARADEV", fleet.Path("/nonexistent/paradev")):
            self.assertEqual(fleet.absent(), ["gh", "ParaDev"])
        with mock.patch.object(fleet, "GH", True), mock.patch.object(fleet, "PARADEV", fleet.Path(sys.executable)):
            self.assertEqual(fleet.absent(), [])



class WorkerId(unittest.TestCase):
    ROWS = {"MacBook-Pro": "local", "Build-Mac": "worker"}

    def test_this_mac_is_skipped_by_its_paradev_id_whatever_its_names(self):
        self.assertEqual(fleet.worker_id(self.ROWS, "local", "desk-mac"), "worker")

    def test_a_worker_sharing_a_name_with_this_mac_still_counts(self):
        self.assertEqual(fleet.worker_id(self.ROWS, "local", "build-mac"), "worker")

    def test_without_an_id_the_host_name_decides(self):
        self.assertEqual(fleet.worker_id(self.ROWS, None, "macbook-pro"), "worker")

if __name__ == "__main__":
    unittest.main()
