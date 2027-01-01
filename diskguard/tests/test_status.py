import importlib.util, json, os, subprocess, tempfile, unittest, unittest.mock

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
spec = importlib.util.spec_from_file_location("disk_guard", os.path.join(HERE, "disk-guard.py"))
dg = importlib.util.module_from_spec(spec)
spec.loader.exec_module(dg)


class Problems(unittest.TestCase):
    def test_low_or_fine(self):
        self.assertEqual(dg.problem_list(dg.FLOOR_GIB + 1), [])
        self.assertEqual(dg.problem_list(43.2), ["only 43 GiB free after cleanup"])


class Status(unittest.TestCase):
    def test_write_replaces_whole_file(self):
        with tempfile.TemporaryDirectory() as d:
            path = os.path.join(d, "sub", "status.json")
            dg.write_status({"free_gib": 1}, path)
            dg.write_status({"free_gib": 2}, path)
            self.assertEqual(json.load(open(path)), {"free_gib": 2})
            self.assertEqual(os.listdir(os.path.dirname(path)), ["status.json"])

    def test_a_run_the_watchdog_cut_never_reads_as_finished(self):
        with tempfile.TemporaryDirectory() as d:
            path = os.path.join(d, "status.json")
            self.assertIsNone(dg.last_finished(path))
            for old, want in (({"ts": 50, "problems": []}, 50),  # both from before finished_ts
                              ({"ts": 60, "problems": ["disk guard stopped itself after 3 h, stuck x"]}, None),
                              ({"ts": 90, "finished_ts": 50, "problems": ["disk guard stopped itself"]}, 50),
                              ({"ts": 90, "finished_ts": None}, None), ([], None)):
                dg.write_status(old, path)
                self.assertEqual(dg.last_finished(path), want)

    def test_no_notification_code(self):
        src = open(os.path.join(HERE, "disk-guard.py")).read()
        self.assertNotIn("osascript", src)


class IdleWorktreeBuilds(unittest.TestCase):
    def setUp(self):
        self.d = os.path.realpath(tempfile.mkdtemp())
        self.saved = (dg.REPO_GLOBS, dg.open_paths, dg.DRY)
        dg.REPO_GLOBS, dg.open_paths, dg.DRY = [self.d], (lambda: ["/nothing"]), False
        self.free, dg.gib_free = dg.gib_free, lambda: dg.FLOOR_GIB - 1
        self.touched, self.log = dg.last_touched, dg.log
        dg.log = lambda *a, **k: None
        dg.last_touched = lambda p, deep=True: os.stat(p).st_mtime

    def tearDown(self):
        import shutil
        dg.REPO_GLOBS, dg.open_paths, dg.DRY = self.saved
        dg.last_touched, dg.log, dg.gib_free = self.touched, self.log, self.free
        shutil.rmtree(self.d)

    def worktree(self, name, age_h):
        wt = os.path.join(self.d, ".claude", "worktrees", name)
        os.makedirs(os.path.join(wt, "node_modules", "pkg"))
        os.makedirs(os.path.join(wt, "src"))
        for f in ("node_modules/pkg/index.js", "src/app.ts"):
            open(os.path.join(wt, f), "w").close()
        t = __import__("time").time() - age_h * 3600
        for root, dirs, files in os.walk(wt):
            for x in dirs + files:
                os.utime(os.path.join(root, x), (t, t))
        os.utime(wt, (t, t))
        return wt

    def test_agent_worktree_idle_three_hours_loses_node_modules_keeps_code(self):
        wt = self.worktree("agent-a1", 3)
        dg.drop_idle_worktree_builds()
        self.assertFalse(os.path.exists(os.path.join(wt, "node_modules")))
        self.assertTrue(os.path.exists(os.path.join(wt, "src", "app.ts")))

    def test_agent_worktree_touched_an_hour_ago_is_kept(self):
        wt = self.worktree("agent-a2", 1)
        dg.drop_idle_worktree_builds()
        self.assertTrue(os.path.exists(os.path.join(wt, "node_modules")))

    def test_named_worktree_waits_three_days(self):
        wt = self.worktree("lane-c", 3)
        dg.drop_idle_worktree_builds()
        self.assertTrue(os.path.exists(os.path.join(wt, "node_modules")))
        old = self.worktree("lane-d", 24 * 3 + 1)
        dg.drop_idle_worktree_builds()
        self.assertFalse(os.path.exists(os.path.join(old, "node_modules")))

    def test_nearly_full_disk_takes_any_build_idle_over_an_hour(self):
        old, new = self.worktree("lane-f", 1.5), self.worktree("lane-g", 0.5)
        dg.gib_free = lambda: dg.URGENT_BELOW_GIB - 1
        dg.drop_idle_worktree_builds()
        self.assertFalse(os.path.exists(os.path.join(old, "node_modules")))
        self.assertTrue(os.path.exists(os.path.join(old, "src", "app.ts")))
        self.assertTrue(os.path.exists(os.path.join(new, "node_modules")))

    def test_nearly_full_disk_keeps_a_build_a_process_has_open(self):
        wt = self.worktree("lane-h", 5)
        dg.gib_free = lambda: dg.URGENT_BELOW_GIB - 1
        dg.open_paths = lambda: [os.path.join(wt, "src")]
        dg.drop_idle_worktree_builds()
        self.assertTrue(os.path.exists(os.path.join(wt, "node_modules")))


    def test_landed_named_worktree_waits_like_a_subagent(self):
        wt = self.worktree("lane-e", 3)
        real, dg.landed = dg.landed, lambda p: p == wt
        try:
            dg.drop_idle_worktree_builds()
        finally:
            dg.landed = real
        self.assertFalse(os.path.exists(os.path.join(wt, "node_modules")))

    def test_busy_worktree_is_kept(self):
        wt = self.worktree("agent-a3", 3)
        dg.open_paths = lambda: [os.path.join(wt, "src")]
        dg.drop_idle_worktree_builds()
        self.assertTrue(os.path.exists(os.path.join(wt, "node_modules")))


if __name__ == "__main__":
    unittest.main()


