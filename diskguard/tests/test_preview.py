"""Without --delete, disk guard only says what it would remove. Nothing here touches files outside a temp folder."""
import contextlib, importlib.util, io, json, os, shutil, subprocess, sys, tempfile, time, unittest
from unittest import mock

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SCRIPT = os.path.join(HERE, "disk-guard.py")


def load(home, *argv):
    with mock.patch.dict(os.environ, {"HOME": home}), mock.patch.object(sys, "argv", ["disk-guard.py", *argv]):
        spec = importlib.util.spec_from_file_location("disk_guard_preview", SCRIPT)
        dg = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(dg)
    return dg


def fingerprint(root):
    out = {}
    for d, dirs, files in os.walk(root):
        for n in dirs + files:
            st = os.lstat(os.path.join(d, n))
            out[os.path.join(d, n)] = (st.st_mode, st.st_size, st.st_mtime_ns, st.st_ctime_ns, st.st_ino)
    return out


class Preview(unittest.TestCase):
    def setUp(self):
        self.home = os.path.realpath(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.home, True)
        self.repo = os.path.join(self.home, "Developer", "app")
        os.makedirs(self.repo)
        self.git("init", "-q")
        self.write(os.path.join(self.repo, ".gitignore"), "node_modules/\n")
        self.git("add", "-A")
        self.git("commit", "-qm", "x")
        self.wt = os.path.join(self.repo, ".claude", "worktrees", "agent-1")
        self.git("worktree", "add", "-q", "--detach", self.wt)
        self.write(os.path.join(self.wt, "work.txt"), "uncommitted")
        self.write(os.path.join(self.wt, "node_modules", "pkg", "f"), "x")
        self.cache = self.write(os.path.join(self.home, ".npm", "_cacache", "f"), "x")
        self.temp = os.path.dirname(self.write(os.path.join(self.home, "T", "old", "f"), "x"))
        self.scratch = os.path.dirname(self.write(os.path.join(self.home, "claude-tmp", "s", "000000000001", "f"), "x"))
        self.support = [self.write(os.path.join(self.home, "Library/Developer/Xcode/iOS DeviceSupport", n, "f"), "x")
                        for n in ("iPhone1 (1)", "iPhone1 (2)")]

    def git(self, *args):
        subprocess.run(["git", "-c", "user.name=t", "-c", "user.email=t@t", "-C", self.repo, *args], check=True)

    def write(self, path, text):
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w") as f:
            f.write(text)
        return path

    def run_main(self, *argv):
        """main() on a Mac that reads as nearly full, a month from now, with nothing open."""
        dg, out = load(self.home, *argv), io.StringIO()
        later = time.time() + 30 * 86400
        real_remove, outside = dg._remove, []

        def remove_inside(path, *args, **kwargs):
            if not os.path.realpath(path).startswith(self.home + os.sep):
                outside.append(path)
                return False
            return real_remove(path, *args, **kwargs)
        fakes = mock.patch.multiple(dg, gib_free=lambda: 1.0, open_paths=lambda: ["/nothing"], mount_points=lambda: {"/"},
                                    user_temp=lambda: os.path.join(self.home, "T"), runtimes_ready=lambda: False,
                                    claude_tmp_root=lambda: os.path.join(self.home, "claude-tmp"),
                                    live_claude_sessions=set, installing=lambda: False, _remove=remove_inside,
                                    recently_changed=lambda w, m: False, watchdog=lambda s: None)
        with mock.patch.dict(os.environ, {"HOME": self.home}), fakes, \
                mock.patch.object(sys, "argv", ["disk-guard.py", *argv]), \
                mock.patch.object(dg.time, "time", lambda: later), contextlib.redirect_stdout(out):
            dg.main()
        events = [json.loads(l) for l in out.getvalue().splitlines()]
        outside += [e["path"] for e in events if "path" in e and not e["path"].startswith(self.home + os.sep)]
        self.assertEqual(outside, [], "the test reached real files")
        return events

    def test_a_preview_changes_nothing_and_says_what_would_go(self):
        for argv in ((), ("--dry-run",), ("--delete", "--dry-run")):
            with self.subTest(argv):
                before = fingerprint(self.home)
                events = self.run_main(*argv)
                self.assertEqual(fingerprint(self.home), before)
                self.assertTrue(all(e["dry"] for e in events))
                told = {e.get("path") for e in events
                        if e["event"] in ("would_delete", "removed_worktree", "pruned_device_support")}
                for path in (self.wt, self.cache, self.temp, self.scratch, os.path.join(self.wt, "node_modules")):
                    self.assertIn(path, told)

    def test_delete_removes_it_and_keeps_the_work(self):
        self.run_main("--delete")
        for path in (self.wt, self.cache, self.temp, self.scratch):
            self.assertFalse(os.path.lexists(path), path)
        self.assertEqual(sum(map(os.path.exists, self.support)), 1)
        kept = subprocess.run(["git", "-C", self.repo, "show", "refs/disk-guard/agent-1:work.txt"],
                              capture_output=True, text=True)
        self.assertEqual(kept.stdout, "uncommitted")
        with open(os.path.join(self.home, ".local/state/disk-guard/status.json")) as f:
            status = json.load(f)
        self.assertEqual((status["worktrees_removed"], status["low"], status["dry"]), (1, True, False))

    def test_an_argument_it_does_not_know_stops_it(self):
        before = fingerprint(self.home)
        for argv in (("--del",), ("--force",), ("--delete", "--dryrun"), ("--delete", "--stale-hours", "nan"),
                     ("--delete", "--stale-hours", "0")):
            with self.subTest(argv), contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
                self.run_main(*argv)
        self.assertEqual(fingerprint(self.home), before)


if __name__ == "__main__":
    unittest.main()
