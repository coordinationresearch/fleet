"""What disk guard must keep: one test or more per guard, each failing without it. Temp folders and fakes only."""
import contextlib, glob, importlib.util, json, os, shutil, socket, sqlite3, stat, subprocess, sys, tempfile, time, unittest
from types import SimpleNamespace
from unittest import mock

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
spec = importlib.util.spec_from_file_location("disk_guard_hard", os.path.join(HERE, "disk-guard.py"))
dg = importlib.util.module_from_spec(spec)
spec.loader.exec_module(dg)
REAL_RUN = subprocess.run


def slurp(path, mode="r"):
    with open(path, mode) as f:
        return f.read()


def spew(path, mode, text):
    with open(path, mode) as f:
        f.write(text)


class Base(unittest.TestCase):
    def setUp(self):
        self.d = os.path.realpath(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.d, True)
        self.events, self.open = [], ["/nothing"]
        self.mounts = {"/"}
        self.patch(HOME=self.d, DRY=False, log=lambda event, **kw: self.events.append((event, kw)),
                   mount_points=lambda: self.mounts, open_paths=lambda: self.open,
                   _listing=[0.0, None])

    def patch(self, **kw):
        for k, v in kw.items():
            p = mock.patch.object(dg, k, v)
            p.start()
            self.addCleanup(p.stop)

    def file(self, *parts, text="x"):
        path = os.path.join(self.d, *parts)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w") as f:
            f.write(text)
        return path

    def dir(self, *parts):
        path = os.path.join(self.d, *parts)
        os.makedirs(path, exist_ok=True)
        return path

    def age(self, path, days):
        t = time.time() - days * 86400
        for root, dirs, files in os.walk(path):
            for n in dirs + files:
                os.utime(os.path.join(root, n), (t, t), follow_symlinks=False)
        os.utime(path, (t, t), follow_symlinks=False)

    def reasons(self, event="skip_unsafe"):
        return [kw.get("reason") for e, kw in self.events if e == event]


def fake_run(answers):
    """subprocess.run where a command whose first word's basename is in answers gets that result."""
    def run(cmd, *a, **k):
        r = answers.get(os.path.basename(cmd[0]), KeyError)
        if r is KeyError:
            return REAL_RUN(cmd, *a, **k)
        if isinstance(r, type) and issubclass(r, BaseException):
            raise r(cmd[0], 1) if r is subprocess.TimeoutExpired else r()
        return r(cmd) if callable(r) else SimpleNamespace(returncode=r[0], stdout=r[1], stderr="")
    return mock.patch.object(dg.subprocess, "run", run)


class Walls(Base):
    """The mount and symlink guards, and the ones nothing tested before."""

    def test_other_device_at_the_root_or_its_parent(self):
        f = self.file("c", "f")
        real = dg.lstat
        for where in (os.path.dirname(f), self.d):
            ino = os.lstat(where).st_ino
            seen = []

            def fake(name, dir_fd=None):
                st = real(name, dir_fd)
                if dir_fd is None and st.st_ino == ino:
                    seen.append(name)
                    return SimpleNamespace(st_dev=st.st_dev + 1, st_ino=st.st_ino, st_mode=st.st_mode)
                return st
            with mock.patch.object(dg, "lstat", fake):
                self.assertFalse(dg.remove_tree(os.path.dirname(f)))
            self.assertTrue(seen and os.path.exists(f), where)

    def test_opened_folder_on_another_device(self):
        f = self.file("c", "f")
        real = os.fstat
        for target in (self.d, os.path.dirname(f)):
            ino = os.lstat(target).st_ino

            def fake(fd):
                st = real(fd)
                return SimpleNamespace(st_dev=st.st_dev + (st.st_ino == ino), st_ino=st.st_ino)
            with mock.patch.object(dg.os, "fstat", fake):
                self.assertFalse(dg.remove_tree(os.path.dirname(f)))
            self.assertTrue(os.path.exists(f), target)

    def test_empty_dir_refuses_another_device_itself(self):
        c = self.dir("c")  # empty, so only its own check can refuse
        fd = os.open(c, os.O_RDONLY)
        try:
            with self.assertRaises(dg.Refused):
                dg.empty_dir(fd, c, os.fstat(fd).st_dev + 1)
        finally:
            os.close(fd)

    def test_folders_are_opened_without_following_links(self):
        f = self.file("c", "a", "f")
        flags, real = [], os.open

        def spy(name, fl, *a, **k):
            flags.append(fl)
            return real(name, fl, *a, **k)
        with mock.patch.object(dg.os, "open", spy):
            self.assertTrue(dg.remove_tree(os.path.join(self.d, "c")))
        self.assertEqual(len(flags), 3)
        self.assertTrue(all(fl & os.O_NOFOLLOW and fl & os.O_DIRECTORY for fl in flags))
        self.assertFalse(os.path.exists(f))

    def test_child_swapped_for_a_link_after_the_stat(self):
        f, out = self.file("c", "a", "f"), self.file("out", "keep")
        real = os.open

        def swap(name, fl, *a, **k):
            if name == "a":
                shutil.move(os.path.join(self.d, "c", "a"), os.path.join(self.d, "moved"))
                os.symlink(os.path.dirname(out), os.path.join(self.d, "c", "a"))
            return real(name, fl, *a, **k)
        with mock.patch.object(dg.os, "open", swap):
            self.assertFalse(dg.remove_tree(os.path.join(self.d, "c")))
        self.assertTrue(os.path.exists(out))
        self.assertFalse(os.path.exists(f) and not os.path.exists(os.path.join(self.d, "moved", "f")))

    def test_folder_swapped_before_its_rmdir(self):
        self.dir("c", "a")
        real, n = dg.lstat, []

        def fake(name, dir_fd=None):
            st = real(name, dir_fd)
            if name == "a" and dir_fd is not None:
                n.append(1)
                if len(n) == 2:
                    return SimpleNamespace(st_dev=st.st_dev, st_ino=st.st_ino + 1, st_mode=st.st_mode)
            return st
        with mock.patch.object(dg, "lstat", fake):
            self.assertFalse(dg.remove_tree(os.path.join(self.d, "c")))
        self.assertTrue(os.path.isdir(os.path.join(self.d, "c", "a")))

    def test_kind_must_match(self):
        f, c = self.file("f"), self.dir("c")
        self.assertFalse(dg.remove_tree(f))
        self.assertFalse(dg.remove_file(c))
        self.assertTrue(os.path.exists(f) and os.path.isdir(c))

    def test_an_entry_that_cannot_go_keeps_every_parent(self):
        self.file("c", "a", "stay")
        real, rmdirs = dg.os.unlink, []

        def unlink(name, dir_fd=None):
            if name == "stay":
                raise PermissionError(1, "no")
            return real(name, dir_fd=dir_fd)
        with mock.patch.object(dg.os, "unlink", unlink), \
                mock.patch.object(dg.os, "rmdir", lambda n, dir_fd=None: rmdirs.append(n)):
            self.assertFalse(dg.remove_tree(os.path.join(self.d, "c")))
        self.assertEqual(rmdirs, [])  # not even tried

    def test_symlinked_parent_is_refused(self):
        f = self.file("real", "c", "f")
        os.symlink(os.path.join(self.d, "real"), os.path.join(self.d, "link"))
        self.assertFalse(dg.remove_tree(os.path.join(self.d, "link", "c")))
        self.assertEqual(dg.scan_safe(os.path.join(self.d, "link", "c")), [])
        self.assertTrue(os.path.exists(f))

    def test_scan_safe_refuses_mounts_links_and_files(self):
        c = self.dir("c")
        self.file("c", "f")
        with mock.patch.object(dg.os.path, "ismount", lambda p: p == c):
            self.assertEqual(dg.scan_safe(c), [])
        self.assertEqual(len(dg.scan_safe(c)), 1)
        self.assertEqual(dg.scan_safe(os.path.join(c, "f")), [])

    def test_canonical(self):
        self.assertEqual(dg.canonical(dg.DATA + self.d + "/x"), self.d + "/x")
        for bad in ("relative", self.d + "/a/../b", self.d + "/a/", ""):
            with self.assertRaises(dg.Refused):
                dg.canonical(bad)
        real = os.path.realpath
        with mock.patch.object(dg.os.path, "realpath", lambda p: dg.DATA + real(p)):
            self.assertEqual(dg.canonical(self.d + "/x"), self.d + "/x")

    def test_check_hook_keeps_an_entry(self):
        keep, go = self.file("c", "a", "keep"), self.file("c", "go")

        def check(path, st):
            if path.endswith("keep"):
                raise dg.Refused("keep")
        self.assertFalse(dg.remove_tree(os.path.join(self.d, "c"), check=check))
        self.assertTrue(os.path.exists(keep))

    def test_recursion_and_odd_names_are_not_deleted(self):
        self.assertFalse(dg.remove_tree(self.d + "/a\0b"))


class MountTable(unittest.TestCase):
    def test_every_failure_is_refused(self):
        good = "/dev/disk1 on / (apfs)\n"
        for r in ((1, good), OSError, subprocess.TimeoutExpired, ValueError):
            with fake_run({"mount": r}):
                with self.assertRaises(dg.Refused):
                    dg.mount_points()
        with fake_run({"mount": (0, good)}):
            self.assertEqual(dg.mount_points(), {"/"})

    def test_a_line_it_cannot_read(self):
        with self.assertRaises(dg.Refused):
            dg.parse_mounts("/dev/disk1 on / (apfs)\nsomething strange\n")

    def test_the_data_volume_prefix_goes(self):
        self.assertIn("/Users/x/DeviceFS",
                      dg.parse_mounts("/dev/disk1 on / (apfs)\nd on /System/Volumes/Data/Users/x/DeviceFS (devicefs)\n"))


class Checks(Base):
    def test_lsof_failures_count_as_busy(self):
        for p in mock._patch._active_patches[:]:
            if getattr(p, "attribute", "") == "open_paths":
                p.stop()
        for r in ((1, "n/x\n"), (0, ""), (0, "p1\n"), OSError, subprocess.TimeoutExpired):
            with fake_run({"lsof": r}):
                self.assertIsNone(dg.open_paths(), r)
                self.assertTrue(dg.busy("/x"), r)
        with fake_run({"lsof": (0, "p1\nn/x/y\nn->socket\n")}):
            self.assertEqual(dg.open_paths(), ["/x/y"])
            self.assertTrue(dg.busy("/x"))
            self.assertFalse(dg.busy("/x/yy"))
            self.assertFalse(dg.busy("/x/y/z"))
            self.assertFalse(dg.busy("/z"))

    def test_busy_sees_the_resolved_and_data_names(self):
        real = self.dir("real")
        os.symlink(real, os.path.join(self.d, "link"))
        for seen in (real + "/f", dg.DATA + real + "/f", real):
            self.open = [seen]
            self.assertTrue(dg.busy(os.path.join(self.d, "link")), seen)
            self.assertTrue(dg.busy(real), seen)

    def test_a_socket_lsof_lists_under_var_or_tmp_is_open_by_its_real_name(self):
        for bound in ("/var/folders/a/b/T/scoped_dirX/SingletonSocket", "/tmp/a/s.sock"):
            self.open = [bound]
            self.assertTrue(dg.busy("/private" + os.path.dirname(bound)), bound)
            self.assertTrue(dg.busy(os.path.dirname(bound)), bound)
            self.assertFalse(dg.busy("/private" + os.path.dirname(bound) + "2"), bound)

    @unittest.skipUnless(sys.platform == "darwin", "macOS's lsof and its /var link")
    def test_an_old_folder_with_a_listening_socket_stays(self):
        for p in mock._patch._active_patches[:]:
            if getattr(p, "attribute", "") == "open_paths":
                p.stop()
        folder = tempfile.mkdtemp(dir="/tmp")  # bound by the link's name, as an app binds one in $TMPDIR
        self.addCleanup(shutil.rmtree, folder, True)
        with socket.socket(socket.AF_UNIX) as s:
            s.bind(os.path.join(folder, "s"))
            s.listen()
            self.assertFalse(dg.remove_old("/private" + folder, time.time() + 60))
            self.assertTrue(os.path.exists(os.path.join(folder, "s")))

    def test_a_listing_is_reused_only_when_asked_and_only_briefly(self):
        clock, asked = [100.0], []
        self.patch(open_paths=lambda: asked.append(1) or ["/nothing"], _listing=[0.0, None])
        with mock.patch.object(dg.time, "monotonic", lambda: clock[0]):
            dg.busy("/a")
            dg.busy("/a")
            self.assertEqual(len(asked), 2)  # always fresh
            dg.busy("/a", 5)
            self.assertEqual(len(asked), 2)
            clock[0] += 6
            dg.busy("/a", 5)
            self.assertEqual(len(asked), 3)
            self.patch(open_paths=lambda: asked.append(1))
            self.assertTrue(dg.busy("/a"))
            self.assertTrue(dg.busy("/a", 5))  # a failed listing is asked again, and counts as busy
            self.assertEqual(len(asked), 5)

    def test_every_other_delete_asks_afresh(self):
        src = slurp(os.path.join(HERE, "disk-guard.py"))
        self.assertEqual(src.count("OPEN_REUSE_SECONDS)"), 2)  # the temp and cache sweeps only

    def test_newest(self):
        f = self.file("c", "a", "f")
        self.assertAlmostEqual(dg.newest(os.path.join(self.d, "c")), os.lstat(f).st_ctime, delta=5)
        old = time.time() - 9 * 86400
        self.age(os.path.join(self.d, "c"), 9)
        self.assertGreater(dg.newest(os.path.join(self.d, "c")), old + 86400)  # ctime can't be set back
        self.assertIsNone(dg.newest(os.path.join(self.d, "none")))
        real = os.scandir
        with mock.patch.object(dg.os, "scandir", lambda p: (_ for _ in ()).throw(PermissionError())):
            self.assertIsNone(dg.newest(os.path.join(self.d, "c")))
        del real

    def test_newest_stops_at_another_device(self):
        self.file("c", "a", "f")
        real = dg.lstat

        def fake(name, dir_fd=None):
            st = real(name, dir_fd)
            return SimpleNamespace(st_dev=st.st_dev + 1, st_mode=st.st_mode, st_mtime=0, st_ctime=0)
        with mock.patch.object(dg, "lstat", fake):
            self.assertIsNone(dg.newest(os.path.join(self.d, "c")))

    def test_newest_reads_below_the_top(self):
        self.file("c", "a", "b", "f")
        self.age(os.path.join(self.d, "c"), 9)  # mtimes old; ctimes stay new
        top = SimpleNamespace(st_dev=os.lstat(self.d).st_dev, st_mode=stat.S_IFDIR, st_mtime=1, st_ctime=1)
        seen, real = [], os.scandir
        with mock.patch.object(dg, "lstat", lambda n, dir_fd=None: top), \
                mock.patch.object(dg.os, "scandir", lambda p: seen.append(p) or real(p)):
            self.assertGreater(dg.newest(os.path.join(self.d, "c")), time.time() - 60)
        self.assertIn(os.path.join(self.d, "c", "a", "b"), seen)

    def test_remove_old(self):
        c = self.dir("c")
        f = self.file("c", "f")
        future = time.time() + 5
        self.assertFalse(dg.remove_old(c, time.time() - 100))  # changed since the cutoff
        self.open = [f]
        self.assertFalse(dg.remove_old(c, future))
        self.open = ["/nothing"]
        with mock.patch.object(dg, "newest", lambda p: None):
            self.assertFalse(dg.remove_old(c, future))
        self.assertTrue(os.path.exists(f))
        self.assertTrue(dg.remove_old(c, future))

    def test_remove_old_keeps_a_new_empty_folder(self):
        c = self.dir("c", "empty")
        self.assertFalse(dg.remove_old(os.path.dirname(c), time.time() - 100))
        self.assertTrue(os.path.isdir(c))

    def test_remove_old_checks_each_file_again(self):
        f = self.file("c", "f")
        with mock.patch.object(dg, "newest", lambda p: 0):  # it was old when it was looked at
            self.assertFalse(dg.remove_old(os.path.dirname(f), time.time() - 100))
        self.assertTrue(os.path.exists(f))

    def test_last_touched_is_none_when_it_cannot_tell(self):
        repo = self.dir("r")
        self.assertIsNone(dg.last_touched(repo))  # not a repo
        subprocess.run(["git", "init", "-q", repo], check=True)
        self.assertIsNotNone(dg.last_touched(repo))
        self.assertIsNone(dg.last_touched(os.path.join(self.d, "none")))
        with mock.patch.object(dg, "git", mock.Mock(side_effect=subprocess.TimeoutExpired("git", 1))):
            self.assertIsNone(dg.last_touched(repo))
        with mock.patch.object(dg, "git", lambda *a, **k: SimpleNamespace(returncode=0, stdout="\n")):
            self.assertIsNone(dg.last_touched(repo))
        with mock.patch.object(dg, "git", lambda *a, **k: SimpleNamespace(returncode=128, stdout=repo + "/.git\n")):
            self.assertIsNone(dg.last_touched(repo))

    def test_last_touched_reads_git_files(self):
        repo = self.dir("r")
        subprocess.run(["git", "init", "-q", repo], check=True)
        self.age(repo, 10)
        head = os.path.join(repo, ".git", "HEAD")
        now = time.time()
        os.utime(head, (now, now))
        self.assertAlmostEqual(dg.last_touched(repo), now, delta=5)

    def test_a_reflog_written_again_by_git_upkeep_is_no_use_of_the_worktree(self):
        repo, wt, now = self.dir("r"), os.path.join(self.d, "wt"), time.time()
        subprocess.run(["git", "init", "-q", repo], check=True)
        date = "%d +0000" % (now - 10 * 86400)
        env = dict(os.environ, GIT_COMMITTER_DATE=date, GIT_AUTHOR_DATE=date, GIT_CONFIG_GLOBAL="/dev/null")

        def git(*args):
            subprocess.run(["git", "-C", repo, "-c", "user.name=T", "-c", "user.email=t@example.com", *args],
                           check=True, env=env)
        git("commit", "-q", "--allow-empty", "-m", "x")
        git("commit", "-q", "--allow-empty", "-m", "y")
        git("worktree", "add", "-q", "--detach", wt)
        log = os.path.join(repo, ".git", "worktrees", "wt", "logs", "HEAD")
        self.age(repo, 10)
        self.age(wt, 10)
        self.assertLess(dg.last_touched(wt, deep=False), now - 9 * 86400)
        git("reflog", "expire", "--expire=never", "--all")
        self.assertGreater(os.stat(log).st_mtime, now - 60)  # git wrote it again
        self.assertLess(dg.last_touched(wt, deep=False), now - 9 * 86400)
        # A move of HEAD counts as now, even one dated ten days ago that changes no other file.
        time.sleep(1.1)
        subprocess.run(["git", "-C", wt, "-c", "user.name=T", "-c", "user.email=t@example.com", "update-ref",
                        "--no-deref", "HEAD", "HEAD~1"], check=True, env=env)
        os.utime(os.path.join(os.path.dirname(os.path.dirname(log)), "HEAD"), (now - 864000, now - 864000))
        self.assertGreater(dg.last_touched(wt, deep=False), now - 60)

    def test_reflog_time_falls_back_to_the_mtime(self):
        now = time.time()

        def write(text, name):
            return self.file("logs", name, text=text)
        for i, text in enumerate(("not a reflog\n", "a b T <t@e> 1000000000 -0800\tx\ncut sh")):
            self.assertAlmostEqual(dg.reflog_time(write(text, f"bad{i}")), now, delta=5, msg=text)
        self.assertAlmostEqual(dg.reflog_time(write("a b T <t@e> %d +0000\tahead\n" % (now + 9999), "ahead")), now, delta=5)
        whole = write("a b T <t@e> 1000000000 -0800\n", "whole")  # an entry with no message
        self.assertEqual(dg.reflog_time(whole), 1000000000)
        os.utime(whole, (now + 5, now + 5))  # added to since it was made
        self.assertAlmostEqual(dg.reflog_time(whole), now + 5, delta=1)
        self.assertIsNone(dg.reflog_time(whole + ".none"))
        self.assertIsNone(dg.reflog_time(write("", "empty")))  # every entry expired

    def test_recently_changed_fails_closed(self):
        c = self.dir("c")
        self.age(c, 2)
        self.assertFalse(dg.recently_changed(c, 5))
        for r in ((1, ""), OSError, subprocess.TimeoutExpired):
            with fake_run({"find": r}):
                self.assertTrue(dg.recently_changed(c, 5), r)
        with fake_run({"find": (0, "x\n")}):
            self.assertTrue(dg.recently_changed(c, 5))



    def test_idle_builds_walk_deep_only_when_something_may_go(self):
        self.dir("repo", ".claude", "worktrees", "agent-a", "src")
        walked = []
        self.patch(REPO_GLOBS=[os.path.join(self.d, "repo")], recently_changed=lambda w, m: False,
                   last_touched=lambda p, deep=True: walked.append(p) if deep else 0)
        dg.drop_idle_worktree_builds()  # no build output
        self.file("repo", ".claude", "worktrees", "agent-a", "node_modules", "f")
        self.patch(rebuildable=lambda p: False)  # git no longer knows the worktree
        dg.drop_idle_worktree_builds()
        self.patch(rebuildable=lambda p: True, last_touched=lambda p, deep=True: walked.append(p) if deep else time.time())
        dg.drop_idle_worktree_builds()  # the quick read is fresh
        self.assertEqual(walked, [])
        self.patch(last_touched=lambda p, deep=True: walked.append(p) or 1 if deep else 1)
        self.assertEqual(dg.drop_idle_worktree_builds(), 1)
        self.assertEqual(len(walked), 1)

    def test_idle_builds_need_the_age_and_lsof(self):
        wt = self.dir("repo", ".claude", "worktrees", "agent-a")
        self.file("repo", ".claude", "worktrees", "agent-a", "node_modules", "f")
        self.patch(REPO_GLOBS=[os.path.join(self.d, "repo")], recently_changed=lambda w, m: False,
                   last_touched=lambda p, deep=True: None)
        dg.drop_idle_worktree_builds()
        self.assertTrue(os.path.exists(os.path.join(wt, "node_modules", "f")))
        self.patch(last_touched=lambda p, deep=True: time.time())
        dg.drop_idle_worktree_builds()
        self.assertTrue(os.path.exists(os.path.join(wt, "node_modules", "f")))
        self.patch(last_touched=lambda p, deep=True: 1, recently_changed=lambda w, m: True)
        dg.drop_idle_worktree_builds()
        self.assertTrue(os.path.exists(os.path.join(wt, "node_modules", "f")))
        self.patch(recently_changed=lambda w, m: False)
        self.open = None
        dg.drop_idle_worktree_builds()
        self.assertTrue(os.path.exists(os.path.join(wt, "node_modules", "f")))
        self.open = [wt]
        dg.drop_idle_worktree_builds()
        self.assertTrue(os.path.exists(os.path.join(wt, "node_modules", "f")))
        self.open = ["/nothing"]
        dg.drop_idle_worktree_builds()
        self.assertFalse(os.path.exists(os.path.join(wt, "node_modules")))


class Caches(Base):
    def setUp(self):
        super().setUp()
        self.patch(CACHE_PATHS=[], user_temp=lambda: None, remove_old=mock.Mock())
        p = mock.patch.object(dg.os.path, "expanduser", lambda p: p.replace("~", self.d))
        p.start()
        self.addCleanup(p.stop)

    def test_trash_is_not_in_the_list(self):
        src = slurp(os.path.join(HERE, "disk-guard.py"))
        self.assertNotIn(".Trash", src)

    def test_temp_is_the_systems_whatever_tmpdir_says(self):
        mine = self.file("mine", "f")
        self.patch(user_temp=REAL_USER_TEMP)
        with mock.patch.dict(os.environ, {"TMPDIR": os.path.dirname(mine)}):
            for r in ((1, "/var/folders/a/b/T/\n"), (0, os.path.dirname(mine)), (0, ""), (0, "/var/folders/a/b/C/\n"),
                      (0, "/var/folders/a/b/T/x/../../\n"), OSError, subprocess.TimeoutExpired):
                with fake_run({"getconf": r}):
                    self.assertIsNone(dg.user_temp(), r)
            with fake_run({"getconf": (0, "/var/folders/a/b/T/\n")}):
                self.assertEqual(dg.user_temp(), "/private/var/folders/a/b/T")

    def test_temp_and_derived_data_go_through_remove_old(self):
        self.file("tmp", "a")
        self.dir("Library", "Developer", "Xcode", "DerivedData", "P")
        self.patch(user_temp=lambda: os.path.join(self.d, "tmp"))
        dg.clear_caches()
        now = time.time()
        cut = {c.args[0]: now - c.args[1] for c in dg.remove_old.call_args_list}
        self.assertAlmostEqual(cut[os.path.join(self.d, "tmp", "a")], dg.TEMP_KEEP_DAYS * 86400, delta=5)
        self.assertAlmostEqual(cut[os.path.join(self.d, "Library/Developer/Xcode/DerivedData/P")], 3 * 86400, delta=5)
        self.assertEqual(len(cut), 2)

    def test_a_shared_temp_folder_is_aged_entry_by_entry(self):
        tmp = os.path.join(self.d, "tmp")
        self.file("tmp", "Shared", "run-1", "f")
        self.file("tmp", "Shared", "run-2", "f")
        self.file("tmp", "other", "f")
        self.patch(user_temp=lambda: tmp, TEMP_SHARED=("Shared", "missing"))
        dg.clear_caches()
        asked = sorted(os.path.relpath(c.args[0], tmp) for c in dg.remove_old.call_args_list)
        self.assertEqual(asked, ["Shared/run-1", "Shared/run-2", "other"])  # never the shared folder itself

    def test_the_temp_pass_stops_in_time(self):
        for n in "abc":
            self.file("tmp", n)
        self.patch(user_temp=lambda: os.path.join(self.d, "tmp"), TEMP_SECONDS=-1)
        dg.clear_caches()
        dg.remove_old.assert_not_called()

    def test_the_cache_pass_stops_in_time(self):
        cache = self.dir("cache")
        for n in "abc":
            self.file("cache", n, "pkg")
        self.patch(CACHE_PATHS=[cache], CACHE_SECONDS=-1, runtimes_ready=lambda: False)
        with mock.patch.object(dg, "scan_safe", wraps=dg.scan_safe) as scan:
            dg.clear_caches()
        self.assertNotIn(cache, [c.args[0] for c in scan.call_args_list])  # past the deadline, no root is even listed
        self.assertEqual(sorted(os.listdir(cache)), ["a", "b", "c"])

    def test_the_cache_pass_waits_for_an_install(self):
        cache = self.dir("cache")
        self.file("cache", "a", "pkg")
        self.patch(CACHE_PATHS=[cache], runtimes_ready=lambda: False)
        for args, left in (("9 1 00:01 /x/bun install --frozen-lockfile\n", ["a"]), (None, ["a"]), ("9 1 00:01 bun run dev\n", [])):
            with mock.patch.object(dg, "process_rows", return_value=args), mock.patch.object(dg, "busy", return_value=False):
                dg.clear_caches()
            self.assertEqual(os.listdir(cache), left, args)

    def test_what_counts_as_an_install(self):
        kinds = {
            "install": (
                "bun install", "/a/b/bun i", "npm ci", "npm install lodash", "npm --prefix x install", "npm -w web install",
                "node /opt/lib/node_modules/npm/bin/npm-cli.js install", "uv pip install x", "uv --directory a sync",
                "/usr/bin/python3 -m pip install x", "/x/Python /opt/homebrew/bin/pip3.14 install x",
                "ruby -W1 --disable=gems /opt/Library/Homebrew/brew.rb upgrade", "/bin/bash -p /opt/homebrew/bin/brew upgrade",
                "pnpm add left-pad", "pnpm -w add x", "node --require ./a.js /opt/homebrew/bin/pnpm install", "yarn",
                "/a/yarn --frozen-lockfile", "yarn --cwd web --silent", "yarn workspace web add x", "yarn global add x",
                "node /opt/homebrew/bin/yarn.js", "node .yarn/releases/yarn-4.5.0.cjs install",
                "node .yarn/releases/yarn-4.5.0.cjs", "node --max-old-space-size=4096 /a/yarn-berry.cjs install",
                "node /opt/homebrew/bin/corepack yarn install", "bun /a/yarn.js install", "npm --odd x install"),
            "runner": (
                "bunx tsc", "npm exec tsx --test a", "npx tsc", "node /a/npx-cli.js tsc", "uvx ruff", "uv run x",
                "uv tool run x"),
            None: (
                "bun run dev", "bun run dev -- --mode install", "bun --watch run dev -- --mode install", "npm run watch",
                "npm run install", "npm test -- install", "yarn dev", "yarn --cwd web dev", "yarn --version",
                "yarn workspace web dev", "node /a/yarn.js run dev", "pnpm --filter web dev", "uv pip list",
                "node server.js install", "bun server.ts --mode install", "node --import ./x.mjs server.js yarn install",
                "/bin/zsh -c echo install", "/bin/zsh -c python3 -m pip install x", "bash -lc npm ci",
                "python3 -c x pip install", "claude fix the bun install", "heavy -- npm ci", "vim install.md", "")}
        for want, lines in kinds.items():
            for line in lines:
                self.assertEqual(dg.install_kind(line), want, line)

    def test_a_runner_counts_until_it_has_a_child(self):
        for rows, want in (("  10 1 00:05 npm exec tsx x\n", True), ("  10 1 00:05 npm exec tsx x\n  11 10 00:01 node x\n", False),
                           ("  10 1 00:05 npm ci\n  11 10 00:01 node x\n", True)):
            with mock.patch.object(dg, "process_rows", return_value=rows):
                self.assertEqual(dg.installing(), want, rows)

    def test_a_day_old_install_no_longer_counts(self):
        for elapsed, want in (("23:59:59", True), ("01-00:00:01", False)):
            with mock.patch.object(dg, "process_rows", return_value="  10 1 %s npm ci\n" % elapsed):
                self.assertEqual(dg.installing(), want)

    def test_the_process_list_reads_and_a_failed_one_counts_as_installing(self):
        mine = [r.split(None, 3) for r in dg.process_rows().splitlines() if r.split(None, 1)[0] == str(os.getpid())]
        self.assertEqual(mine[0][1], str(os.getppid()))
        self.assertIn(":", mine[0][2])
        with mock.patch.object(dg, "process_rows", return_value=None):
            self.assertTrue(dg.installing())

    def test_a_slow_open_files_check_past_the_deadline_removes_nothing(self):
        cache = self.dir("cache")
        self.file("cache", "a", "pkg")
        self.patch(CACHE_PATHS=[cache], CACHE_SECONDS=0, runtimes_ready=lambda: False)
        clock = iter([0.0, 0.0, 0.0, 5.0, 5.0, 5.0, 5.0, 5.0])
        with mock.patch.object(dg.time, "monotonic", lambda: next(clock, 5.0)), \
                mock.patch.object(dg, "busy", return_value=False):
            dg.clear_caches()
        self.assertEqual(os.listdir(cache), ["a"])

    def test_an_install_that_starts_mid_pass_ends_it(self):
        cache = self.dir("cache")
        for n in "ab":
            self.file("cache", n, "pkg")
        self.patch(CACHE_PATHS=[cache], runtimes_ready=lambda: False)
        with mock.patch.object(dg, "process_rows", side_effect=["9 1 00:01 zsh\n", "9 1 00:01 bun install\n"]), \
                mock.patch.object(dg, "busy", return_value=False):
            dg.clear_caches()
        self.assertEqual(len(os.listdir(cache)), 1)

    def test_a_slow_process_listing_past_the_deadline_removes_nothing(self):
        cache, clock = self.dir("cache"), [0.0]
        self.file("cache", "a", "pkg")
        self.patch(CACHE_PATHS=[cache], CACHE_SECONDS=10, runtimes_ready=lambda: False)

        def slow():
            clock[0] = 60.0
            return "9 1 00:01 zsh\n"
        with mock.patch.object(dg.time, "monotonic", lambda: clock[0]), mock.patch.object(dg, "process_rows", slow), \
                mock.patch.object(dg, "busy", return_value=False):
            dg.clear_caches()
        self.assertEqual(os.listdir(cache), ["a"])

    def test_each_half_hour_starts_the_cache_pass_at_the_next_root(self):
        roots = [self.dir(n) for n in ("r0", "r1", "r2")]
        self.patch(CACHE_PATHS=roots, runtimes_ready=lambda: False)
        for slot, first in ((0, "r0"), (1, "r1"), (2, "r2"), (3, "r0")):
            with mock.patch.object(dg, "scan_safe", return_value=[]) as scan, \
                    mock.patch.object(dg.time, "time", return_value=slot * 1800 + 5):
                dg.clear_caches()
            listed = [os.path.basename(c.args[0]) for c in scan.call_args_list if os.path.basename(c.args[0]).startswith("r")]
            self.assertEqual(listed[0], first)
            self.assertEqual(sorted(listed), ["r0", "r1", "r2"])

    def test_derived_data_behind_a_link_is_left(self):
        self.dir("elsewhere", "DerivedData", "P")
        self.dir("Library", "Developer")
        os.symlink(os.path.join(self.d, "elsewhere"), os.path.join(self.d, "Library", "Developer", "Xcode"))
        dg.clear_caches()
        dg.remove_old.assert_not_called()

    def test_simctl_needs_a_safe_folder_and_every_runtime(self):
        calls = []

        def xcrun(cmd):
            calls.append(cmd)
            return SimpleNamespace(returncode=0, stdout="", stderr="")
        ready = mock.Mock(return_value=True)
        self.patch(runtimes_ready=ready)
        with fake_run({"xcrun": xcrun}):
            dg.clear_caches()  # no Devices folder
            self.assertEqual(calls, [])
            devices = self.dir("Library", "Developer", "CoreSimulator", "Devices")
            self.mounts = {"/", devices}
            dg.clear_caches()
            self.assertEqual(calls, [])
            self.mounts = {"/"}
            ready.return_value = False
            dg.clear_caches()
            self.assertEqual(calls, [])
            ready.return_value = True
            with mock.patch.object(dg, "DRY", True):
                dg.clear_caches()
            self.assertEqual(calls, [])
            dg.clear_caches()
            self.assertEqual(len(calls), 1)

    def test_simctl_that_hangs_is_given_up_on(self):
        self.dir("Library", "Developer", "CoreSimulator", "Devices")
        self.patch(runtimes_ready=lambda: True)
        with fake_run({"xcrun": subprocess.TimeoutExpired}):
            dg.clear_caches()
        seen = []
        with mock.patch.object(dg.subprocess, "run", lambda *a, **k: seen.append(k.get("timeout"))):
            dg.clear_caches()
        self.assertEqual(seen, [300])

    def runtimes(self, images, listed, code=0):
        import json

        def xcrun(cmd):
            out = images if "runtime" in cmd else {"runtimes": listed}
            return SimpleNamespace(returncode=code, stdout=json.dumps(out), stderr="")
        with fake_run({"xcrun": xcrun}):
            return dg.runtimes_ready()

    def test_runtimes_ready(self):
        bundle = self.dir("rt")
        i = {"state": "Ready", "runtimeBundlePath": bundle, "runtimeIdentifier": "ios"}
        r = {"identifier": "ios", "isAvailable": True}
        self.assertTrue(self.runtimes({"a": i}, [r]))
        self.assertFalse(self.runtimes({"a": i}, [r], code=1))
        self.assertFalse(self.runtimes({}, [r]))
        self.assertFalse(self.runtimes({"a": i}, []))
        self.assertFalse(self.runtimes({"a": i}, [dict(r, isAvailable=False)]))
        self.assertFalse(self.runtimes({"a": dict(i, state="Unmounted")}, [r]))
        self.assertFalse(self.runtimes({"a": dict(i, runtimeBundlePath=bundle + "x")}, [r]))
        self.assertFalse(self.runtimes({"a": dict(i, runtimeIdentifier="tv")}, [r]))
        self.assertFalse(self.runtimes({"a": {}}, [r]))
        for bad in (OSError, subprocess.TimeoutExpired, (0, "not json"), (0, "[]")):
            with fake_run({"xcrun": bad}):
                self.assertFalse(dg.runtimes_ready())


REAL_USER_TEMP = dg.user_temp


class Worktrees(Base):
    def setUp(self):
        super().setUp()
        self.repo = os.path.join(self.d, "r")
        subprocess.run(["git", "init", "-q", "-b", "main", self.repo], check=True)
        for k, v in (("user.name", "t"), ("user.email", "t@t"), ("commit.gpgsign", "false")):
            self.g("config", k, v)
        self.file("r", "a.txt", text="base\n")
        self.file("r", ".gitignore", text="*.log\nnode_modules/\n.build/\n*.local\n")
        self.file("r", ".build2", text="x")
        self.g("add", "-A")
        self.g("commit", "-qm", "base")
        self.n = 0
        # Each test starts with no refusals remembered, and prunes again with the same quick read, so the cache of
        # refusals stays off unless a test turns it on (remember_refusals).
        self.real_load_unsafe = dg.load_unsafe
        self.patch(REPO_GLOBS=[self.repo], last_touched=lambda p, deep=True: 0, load_unsafe=lambda: {})
        self.wt = self.add("agent-x")

    def remember_refusals(self):
        self.patch(load_unsafe=self.real_load_unsafe)

    def g(self, *a, cwd=None):
        return subprocess.run(["git", "-C", cwd or self.repo, *a], check=True, capture_output=True, text=True).stdout

    def add(self, name, *extra):
        wt = os.path.join(self.repo, ".claude", "worktrees", name)
        self.g("worktree", "add", "-q", "--detach", *extra, wt)
        return wt

    def put(self, rel, text="x"):
        return self.file("r", ".claude", "worktrees", "agent-x", *rel.split("/"), text=text)

    def prune(self):
        return dg.prune_agent_worktrees(1)

    def kept(self, why=None):
        self.assertEqual(self.prune(), 0)
        self.assertTrue(os.path.isdir(self.wt))
        self.assertIn("agent-x", self.g("worktree", "list"))
        if why:
            self.assertTrue(any(why in (r or "") for r in self.reasons()), self.events)

    def refs(self):
        return dict(l.split(" ") for l in
                    self.g("for-each-ref", "--format=%(refname) %(objectname)", "refs/disk-guard").splitlines())


    def test_a_refused_worktree_untouched_since_is_kept_without_a_snapshot(self):
        calls = []
        self.remember_refusals()
        self.patch(snapshot=lambda path, name: calls.append(path) or (None, None, "548 MB of untracked files"))
        self.kept("548 MB")
        self.kept()
        self.assertEqual(calls, [self.wt])
        self.assertEqual([e for e, _ in self.events].count("skip_unsafe"), 1)

    def test_a_refused_worktree_is_tried_again_once_it_changes_or_the_retry_passes(self):
        calls, quick = [], [0]
        self.remember_refusals()
        self.patch(snapshot=lambda path, name: calls.append(path) or (None, None, "a repo sits in x/.build"),
                   last_touched=lambda p, deep=True: quick[0])
        self.kept()
        quick[0] = 5
        self.kept()
        self.assertEqual(len(calls), 2)
        data = json.loads(slurp(dg.unsafe_file()))
        data[self.wt]["at"] -= dg.UNSAFE_RETRY_HOURS * 3600 + 1
        spew(dg.unsafe_file(), "w", json.dumps(data))
        self.kept()
        self.assertEqual(len(calls), 3)

    def test_a_refusal_by_other_rules_is_tried_again(self):
        calls = []
        self.remember_refusals()
        self.patch(snapshot=lambda path, name: calls.append(path) or (None, None, "a repo sits in x/.build"))
        self.kept()
        self.patch(rules=lambda: self.fail("the script was read again during the run"))
        self.kept()
        self.assertEqual(len(calls), 1)
        self.patch(RULES="a later version")
        self.kept()
        self.kept()
        self.assertEqual(len(calls), 2)
        data = json.loads(slurp(dg.unsafe_file()))
        del data[self.wt]["rules"]  # as every refusal remembered before 2026-12-31
        spew(dg.unsafe_file(), "w", json.dumps(data))
        self.kept()
        self.assertEqual(len(calls), 3)
        self.patch(RULES=None)  # a script that can't be read trusts nothing it remembered
        self.kept()
        self.kept()
        self.assertEqual(len(calls), 5)

    def test_a_refusal_that_can_end_on_its_own_is_never_remembered(self):
        calls = []
        self.remember_refusals()
        self.patch(remove_worktree=lambda *a, **k: calls.append(1) or "in use")
        self.kept("in use")
        self.kept("in use")
        self.assertEqual(len(calls), 2)
        for why in ("in use", "touched since", "its ref moved", "a.txt is changing", "git status failed",
                    "not everything could be removed", "couldn't be checked (OSError)"):
            self.assertIsNone(dg.LASTING_REFUSAL.match(why), why)
        for why in ("a repo sits in x/.build", "the snapshot doesn't hold a/b", "548 MB of untracked files",
                    "operation in progress or not its own (MERGE_HEAD)", "locked"):
            self.assertTrue(dg.LASTING_REFUSAL.match(why), why)

    def test_a_refusal_is_not_remembered_when_the_worktree_moved_during_the_check(self):
        calls = []  # the quick read moves once the snapshot has refused
        self.remember_refusals()
        self.patch(last_touched=lambda p, deep=True: 7 if calls and not deep else 0,
                   snapshot=lambda path, name: calls.append(path) or (None, None, "a repo sits in x/.build"))
        self.kept()
        self.assertEqual(calls, [self.wt])
        self.assertNotIn(self.wt, json.loads(slurp(dg.unsafe_file())))

    def test_a_bad_remembered_time_is_ignored(self):
        self.remember_refusals()
        os.makedirs(os.path.dirname(dg.unsafe_file()), exist_ok=True)
        spew(dg.unsafe_file(), "w", json.dumps({self.wt: {"quick": 0, "at": "soon"}}))
        self.assertEqual(self.prune(), 1)

    def test_an_open_worktree_skips_the_git_checks(self):
        self.open = [os.path.join(self.wt, "a.txt")]
        self.patch(landed=lambda p: self.fail("landed was asked about an open worktree"))
        self.kept()
        self.assertIn("skip_busy", [e for e, _ in self.events])

    def test_plain_worktree_goes_and_its_work_is_kept(self):
        self.put("a.txt", "changed\n")
        self.put("new.txt", "new\n")
        self.put("node_modules/p/index.js")
        os.symlink("a.txt", os.path.join(self.wt, "ln"))
        self.assertEqual(self.prune(), 1)
        self.assertFalse(os.path.exists(self.wt))
        self.assertNotIn("agent-x", self.g("worktree", "list"))
        self.assertEqual(self.g("show", "refs/disk-guard/agent-x:a.txt"), "changed\n")
        self.assertEqual(self.g("show", "refs/disk-guard/agent-x:new.txt"), "new\n")
        self.assertEqual(self.g("cat-file", "-p", "refs/disk-guard/agent-x:ln"), "a.txt")

    def test_local_commit_is_kept(self):
        self.put("new.txt")
        self.g("add", "-A", cwd=self.wt)
        self.g("commit", "-qm", "work", cwd=self.wt)
        sha = self.g("rev-parse", "HEAD", cwd=self.wt).strip()
        self.assertEqual(self.prune(), 1)
        self.assertEqual(self.refs()["refs/disk-guard/agent-x"], sha)

    def test_commits_only_the_reflog_has_get_refs(self):
        self.put("new.txt")
        self.g("add", "-A", cwd=self.wt)
        self.g("commit", "-qm", "work", cwd=self.wt)
        sha = self.g("rev-parse", "HEAD", cwd=self.wt).strip()
        self.g("reset", "-q", "--hard", "HEAD~1", cwd=self.wt)
        self.assertEqual(self.prune(), 1)
        self.assertIn(sha, self.refs().values())

    def unland(self):
        """A commit only this worktree has, so its HEAD isn't on main."""
        self.put("mine.txt")
        self.g("add", "mine.txt", cwd=self.wt)
        self.g("commit", "-qm", "mine", cwd=self.wt)

    def test_ignored_files_stay_until_it_lands(self):
        self.unland()
        f = self.put("notes.log", "only here")
        self.kept("notes.log")
        self.assertTrue(os.path.exists(f))

    def no_snapshot(self):
        """Fails the test when a worktree is walked whole or a snapshot of it is made."""
        def touched(path, deep=True):
            if deep:
                self.fail("walked whole")
            return 0
        self.patch(snapshot=lambda path, name: self.fail("a snapshot was made"), last_touched=touched)

    def test_what_git_can_refuse_needs_no_walk_or_snapshot(self):
        # One ignored file used to cost a full walk and hash of the worktree it kept.
        self.unland()
        self.no_snapshot()
        for rel in ("notes.log", "secret.local/deep/x", "new/notes.log"):
            with self.subTest(rel):
                f = self.put(rel, "only here")
                self.kept(f"the snapshot doesn't hold {rel}")
                os.remove(f)
        gd = self.g("rev-parse", "--absolute-git-dir", cwd=self.wt).strip()
        spew(os.path.join(gd, "MERGE_HEAD"), "w", "x")
        self.kept("MERGE_HEAD")
        self.assertEqual(self.refs(), {})

    def test_an_early_look_that_finds_nothing_sure_leaves_it_to_the_snapshot(self):
        # A file HEAD has is in the snapshot though git ignores it and the index dropped it. The rest may go with the folder.
        for name in ("kept.log", ":(literal)odd.log"):
            self.put(name, "in HEAD")
            self.g("add", "-f", "./" + name, cwd=self.wt)
        self.g("commit", "-qm", "mine", cwd=self.wt)
        self.g("rm", "-q", "--cached", "./kept.log", "./:(literal)odd.log", cwd=self.wt)
        self.put("secret.local/node_modules/p/index.js")
        self.put("node_modules/p/notes.log")
        os.makedirs(os.path.join(self.wt, "empty.local", "in"))
        self.assertIsNone(dg.early_refusal(self.wt))
        self.assertEqual(self.prune(), 1)
        self.assertEqual(self.g("show", "refs/disk-guard/agent-x:kept.log"), "in HEAD")

    def test_ignored_folder_not_on_the_list_stays_until_it_lands(self):
        self.unland()
        self.put("secret.local/x")
        self.kept("doesn't hold")

    def test_landed_worktree_goes_with_its_ignored_files(self):
        self.put("notes.log", "capture")
        self.put("secret.local/x")
        self.put("new.txt", "new\n")
        self.assertEqual(self.prune(), 1)
        self.assertFalse(os.path.exists(self.wt))
        self.assertEqual(self.g("show", "refs/disk-guard/agent-x:new.txt"), "new\n")


    def link_modules(self, wt, to):
        """node_modules in wt as a link git ignores: `node_modules` in .gitignore, since `node_modules/` misses links."""
        spew(os.path.join(self.repo, ".git", "info", "exclude"), "w", "node_modules\n")
        os.symlink(to, os.path.join(wt, "node_modules"))

    def test_a_linked_node_modules_does_not_keep_a_worktree(self):
        # Forge, 2026-12-27: about 30 idle worktrees stayed, "the snapshot doesn't hold node_modules".
        kept = self.file("shared", "node_modules", "p", "index.js")
        self.unland()
        self.link_modules(self.wt, os.path.join(self.d, "shared", "node_modules"))
        self.assertEqual(self.prune(), 1)
        self.assertFalse(os.path.lexists(self.wt))
        self.assertTrue(os.path.exists(kept))

    def test_another_ignored_link_still_keeps_an_unlanded_worktree(self):
        self.unland()
        os.symlink("a.txt", os.path.join(self.wt, "notes.log"))
        self.kept("notes.log")

    def test_a_worktree_another_links_its_packages_to_stays(self):
        user = self.add("mine")  # not an agent- name, and not landed or pushed: it stays
        self.put("node_modules/p/index.js")
        spew(os.path.join(user, "own.txt"), "w", "x")
        self.g("add", "own.txt", cwd=user)
        self.g("commit", "-qm", "own", cwd=user)
        self.link_modules(user, "../agent-x/node_modules")
        self.kept()
        self.assertTrue(any("links into it" in (r or "") for r in self.reasons()), self.events)
        os.unlink(os.path.join(user, "node_modules"))
        self.assertEqual(self.prune(), 1)

    def test_a_link_that_kept_a_worktree_is_read_again_without_a_snapshot(self):
        user, real, asked = self.add("mine"), dg.lent, []
        self.remember_refusals()
        self.put("node_modules/p/index.js")
        self.link_modules(user, "../agent-x/node_modules")
        self.patch(landed=lambda p: p == self.wt, pushed=lambda p: False,
                   lent=lambda p: asked.append(p) or real(p), RULES="one version")
        self.kept("links into it")
        self.patch(RULES="the next version")
        self.kept()
        self.assertEqual(asked, [self.wt])
        data = json.loads(slurp(dg.unsafe_file()))
        data[self.wt]["at"] -= dg.UNSAFE_RETRY_HOURS * 3600 + 1
        spew(dg.unsafe_file(), "w", json.dumps(data))
        self.kept()
        self.assertEqual(asked, [self.wt] * 2)
        os.unlink(os.path.join(user, "node_modules"))
        self.assertEqual(self.prune(), 1)  # at once, with the refusal minutes old

    def test_a_link_through_a_worktrees_own_link_keeps_it_too(self):
        user = self.add("mine")
        self.link_modules(self.wt, self.dir("shared", "node_modules"))
        self.dir("shared", "node_modules", "packages")
        link = os.path.join(user, "node_modules")
        for to in ("../agent-x/node_modules", "../agent-x/node_modules/packages"):
            with self.subTest(to):
                os.symlink(to, link)
                self.assertTrue(dg.lent(self.wt))
                self.assertFalse(dg.lent(user))
                os.unlink(link)
        self.assertFalse(dg.lent(self.wt))

    def test_a_link_in_a_deep_package_keeps_it(self):
        user = self.add("mine")
        spew(os.path.join(self.dir("r", ".claude", "worktrees", "mine", "apps", "web", "client"), "package.json"), "w", "{}")
        self.g("add", "-A", cwd=user)
        os.symlink(os.path.join(self.wt, "node_modules"), os.path.join(user, "apps", "web", "client", "node_modules"))
        self.assertTrue(dg.lent(self.wt))

    def test_another_checkout_git_cannot_read_keeps_it(self):
        user, real = self.add("mine"), dg.git
        self.patch(git=lambda cwd, *a, **k: SimpleNamespace(returncode=1, stdout="", stderr="")
                   if a[0] == "ls-files" and cwd == user else real(cwd, *a, **k))
        self.kept("git ls-files failed")

    def test_an_untracked_package_or_another_repos_link_keeps_it(self):
        user = self.add("mine")
        far = self.dir("r2")
        self.dir("r2", ".git")
        self.patch(REPO_GLOBS=[os.path.join(self.d, "r"), far])
        for folder in (os.path.join(user, "apps", "prototype"), far):
            with self.subTest(folder):
                os.makedirs(folder, exist_ok=True)
                link = os.path.join(folder, "node_modules")
                self.assertFalse(dg.lent(self.wt))
                os.symlink(os.path.join(self.wt, "node_modules"), link)
                self.assertTrue(dg.lent(self.wt))
                os.unlink(link)

    def test_a_link_in_another_case_keeps_it(self):
        user = self.add("mine")
        if not os.path.exists(self.wt.replace("agent-x", "Agent-X")):
            self.skipTest("this volume tells case apart")
        self.link_modules(user, "../Agent-X/node_modules")
        self.assertTrue(dg.lent(self.wt))

    def test_a_link_made_during_the_snapshot_keeps_it(self):
        user, real = self.add("mine"), dg.snapshot
        self.put("node_modules/p/index.js")

        def snapshot(path, name):
            out = real(path, name)
            if path == self.wt:
                self.link_modules(user, "../agent-x/node_modules")
            return out
        self.patch(snapshot=snapshot, landed=lambda p: p == self.wt, pushed=lambda p: False)
        self.kept("links into it")

    def test_landed_worktree_with_a_repo_in_an_ignored_folder_stays(self):
        for where in ("secret.local/nested", "node_modules/nested", ".build/nested"):
            with self.subTest(where):
                path = os.path.join(self.wt, *where.split("/"))
                os.makedirs(path)
                subprocess.run(["git", "init", "-q", path], check=True)
                self.kept()
                shutil.rmtree(path)

    def test_listed_name_that_git_tracks_or_does_not_ignore_stays(self):
        tracked = self.put("sub/.next/page.js", "src")
        self.g("add", "-f", "sub/.next/page.js", cwd=self.wt)
        self.g("commit", "-qm", "tracked", cwd=self.wt)
        self.assertFalse(dg.regenerable(self.wt, os.path.dirname(tracked), {"sub/.next/page.js": 1}))
        self.assertFalse(dg.regenerable(self.wt, os.path.dirname(tracked), {}))  # not ignored
        self.put(".build/out.o")
        self.assertTrue(dg.regenerable(self.wt, os.path.join(self.wt, ".build"), {}))
        self.assertFalse(dg.regenerable(self.wt, os.path.join(self.wt, ".build"), {".build": 1}))
        self.assertFalse(dg.regenerable(self.wt, os.path.join(self.wt, ".build2"), {}))

    def test_the_branch_origin_head_names_is_a_main_line_too(self):
        # A repo that lands on `fleet` kept 12 landed worktrees on 2026-12-31.
        self.unland()
        self.g("branch", "-f", "fleet", self.g("rev-parse", "HEAD", cwd=self.wt).strip(), cwd=self.wt)
        self.assertFalse(dg.landed(self.wt))
        for names in ("refs/heads/fleet", "refs/remotes/origin/fleet"):
            with self.subTest(names):
                self.g("symbolic-ref", "refs/remotes/origin/HEAD", names, cwd=self.wt)
                self.assertTrue(dg.landed(self.wt))
        self.g("symbolic-ref", "refs/remotes/origin/HEAD", "refs/heads/gone", cwd=self.wt)
        self.assertFalse(dg.landed(self.wt))

    def test_a_branch_like_a_main_line_is_not_that_line(self):
        # for-each-ref takes a name as a folder of names too.
        self.unland()
        head = self.g("rev-parse", "HEAD", cwd=self.wt).strip()
        self.g("symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/fleet", cwd=self.wt)
        for ref in ("refs/heads/fleet/topic", "refs/remotes/origin/fleet/fleet", "refs/remotes/origin/main/topic",
                    "refs/remotes/fork/fleet"):
            with self.subTest(ref):
                self.g("update-ref", ref, head, cwd=self.wt)
                self.assertFalse(dg.landed(self.wt))
                self.g("update-ref", "-d", ref, cwd=self.wt)

    def test_tracked_file_in_a_listed_folder_is_checked_like_any_other(self):
        self.unland()
        f = self.put("node_modules/mine.js", "v1")
        self.g("add", "-f", "node_modules/mine.js", cwd=self.wt)
        self.g("commit", "-qm", "t", cwd=self.wt)
        self.put("node_modules/extra.log")
        self.kept("extra.log")
        self.assertTrue(os.path.exists(f))

    def test_nested_repos_stay(self):
        for where in ("nested", "node_modules/nested", ".build/nested"):
            with self.subTest(where):
                path = os.path.join(self.wt, *where.split("/"))
                os.makedirs(path)
                subprocess.run(["git", "init", "-q", path], check=True)
                self.kept()
                shutil.rmtree(path)

    def test_bare_repo_inside_build_output_stays(self):
        path = self.dir("r", ".claude", "worktrees", "agent-x", ".build", "mine.git")
        subprocess.run(["git", "init", "-q", "--bare", path], check=True)
        self.kept()

    def test_swiftpm_clones_are_build_output(self):
        for where in (".build/checkouts/pkg", ".build/repositories/pkg-1"):
            path = os.path.join(self.wt, where)
            os.makedirs(path)
            subprocess.run(["git", "init", "-q"] + (["--bare"] if "repositories" in where else []) + [path], check=True)
        self.assertEqual(self.prune(), 1)

    def test_a_git_file_counts_as_a_repo(self):
        path = self.dir("plain", "linked")
        with open(os.path.join(path, ".git"), "w") as f:
            f.write("gitdir: /elsewhere\n")
        self.assertTrue(dg.holds_repo(os.path.join(self.d, "plain")))

    def test_unreadable_folder_counts_as_holding_a_repo(self):
        with mock.patch.object(dg.os, "walk", lambda p, onerror=None: onerror(PermissionError())):
            self.assertTrue(dg.holds_repo(self.wt))

    def test_submodule_stays(self):
        sha = self.g("rev-parse", "HEAD").strip()
        self.g("update-index", "--add", "--cacheinfo", f"160000,{sha},sub", cwd=self.wt)
        os.makedirs(os.path.join(self.wt, "sub"))
        self.kept("submodule")

    def test_hidden_flags_stay(self):
        for flag in ("--skip-worktree", "--assume-unchanged"):
            with self.subTest(flag):
                self.g("update-index", flag, "a.txt", cwd=self.wt)
                self.put("a.txt", "hidden edit\n")
                self.kept("skip-worktree")
                self.g("update-index", flag.replace("--", "--no-"), "a.txt", cwd=self.wt)

    def test_locked_stays(self):
        self.g("worktree", "lock", self.wt)
        self.kept("locked")

    def test_operations_in_progress_stay(self):
        gd = self.g("rev-parse", "--absolute-git-dir", cwd=self.wt).strip()
        for marker in ("MERGE_HEAD", "rebase-merge", "rebase-apply", "CHERRY_PICK_HEAD", "REVERT_HEAD", "BISECT_LOG",
                       "modules", "index.lock"):
            with self.subTest(marker):
                os.mkdir(os.path.join(gd, marker))
                self.kept(marker)
                os.rmdir(os.path.join(gd, marker))

    def test_worktree_only_refs_stay(self):
        self.g("update-ref", "refs/worktree/mine", "HEAD", cwd=self.wt)
        self.kept("refs only")

    def test_staged_version_that_differs_stays(self):
        self.put("a.txt", "staged\n")
        self.g("add", "a.txt", cwd=self.wt)
        self.put("a.txt", "later\n")
        self.kept("staged version")

    def test_fifo_stays(self):
        os.mkfifo(os.path.join(self.wt, "pipe"))
        self.kept()

    def test_folder_that_is_no_worktree_stays(self):
        self.dir("r", ".claude", "worktrees", "agent-plain")
        f = self.file("r", ".claude", "worktrees", "agent-plain", "f")
        self.prune()
        self.assertTrue(os.path.exists(f))
        clone = os.path.join(self.repo, ".claude", "worktrees", "agent-clone")
        subprocess.run(["git", "clone", "-q", self.repo, clone], check=True)
        self.prune()
        self.assertTrue(os.path.isdir(os.path.join(clone, ".git")))

    def test_git_file_pointing_at_a_main_repo_stays(self):
        path = self.dir("r", ".claude", "worktrees", "agent-odd")
        with open(os.path.join(path, ".git"), "w") as f:
            f.write("gitdir: " + os.path.join(self.repo, ".git") + "\n")
        self.prune()
        self.assertIn("no git folder of its own", self.reasons())
        self.assertTrue(os.path.isdir(path))

    def test_big_untracked_stays(self):
        self.put("big.bin", "x" * 2000)
        self.patch(MAX_UNTRACKED_BYTES=1000)
        self.kept("untracked")

    def test_named_worktree_stays_until_its_commits_are_on_main(self):
        wt = os.path.join(self.repo, ".claude", "worktrees", "landing")
        self.g("worktree", "add", "-q", "-b", "landing", wt)
        self.file("r", ".claude", "worktrees", "landing", "work.txt")
        self.g("add", "work.txt", cwd=wt)
        self.g("commit", "-qm", "work", cwd=wt)
        self.file("r", ".claude", "worktrees", "landing", ".scratch.log")
        shutil.rmtree(self.wt)
        self.g("worktree", "prune")
        self.assertEqual(self.prune(), 0)
        self.assertTrue(os.path.isdir(wt))
        self.g("merge", "-q", "--ff-only", "landing")  # main takes it
        self.assertEqual(self.prune(), 1)
        self.assertFalse(os.path.isdir(wt))

    def test_only_a_worktree_that_may_go_is_walked(self):
        # 2026-12-10: walking each of about 1,170 worktrees, node_modules and all, before asking whether
        # it may go kept every run going about 40 minutes.
        wt = os.path.join(self.repo, ".claude", "worktrees", "cloud-check-y")
        self.g("worktree", "add", "-q", "-b", "cloud-check-y", wt)
        self.file("r", ".claude", "worktrees", "cloud-check-y", "work.txt")
        self.g("add", "work.txt", cwd=wt)
        self.g("commit", "-qm", "work", cwd=wt)
        shutil.rmtree(self.wt)
        self.g("worktree", "prune")
        walked = []
        self.patch(last_touched=lambda p, deep=True: walked.append(p) if deep else 0)
        self.assertEqual(self.prune(), 0)  # named, not on main and not pushed
        self.assertEqual(walked, [])
        self.patch(last_touched=lambda p, deep=True: walked.append(p) if deep else time.time())
        self.assertEqual(self.prune(), 0)  # the quick read says it was just touched
        self.assertEqual(walked, [])

    def test_a_remote_main_counts_as_landed(self):
        wt = os.path.join(self.repo, ".claude", "worktrees", "builder")
        self.g("worktree", "add", "-q", "-b", "builder", wt)
        self.file("r", ".claude", "worktrees", "builder", "work.txt")
        self.g("add", "work.txt", cwd=wt)
        self.g("commit", "-qm", "work", cwd=wt)
        self.assertFalse(dg.landed(wt))
        self.g("update-ref", "refs/remotes/origin/main", "builder")
        self.assertTrue(dg.landed(wt))
        self.g("update-ref", "-d", "refs/remotes/origin/main")
        self.g("update-ref", "refs/remotes/origin/feature", "builder")
        self.assertFalse(dg.landed(wt))

    def test_a_named_worktree_on_a_pushed_branch_goes_keeping_its_ignored_files(self):
        wt = os.path.join(self.repo, ".claude", "worktrees", "cloud-check-x-abc1234")
        self.g("worktree", "add", "-q", "-b", "claude/x", wt)
        self.file("r", ".claude", "worktrees", "cloud-check-x-abc1234", "work.txt")
        self.g("add", "work.txt", cwd=wt)
        self.g("commit", "-qm", "work", cwd=wt)
        shutil.rmtree(self.wt)
        self.g("worktree", "prune")
        self.assertFalse(dg.pushed(wt))
        self.assertEqual(self.prune(), 0)  # its commit is on no remote yet
        self.g("update-ref", "refs/remotes/origin/claude/x", "claude/x")
        self.assertTrue(dg.pushed(wt))
        self.file("r", ".claude", "worktrees", "cloud-check-x-abc1234", "notes.local")
        self.assertEqual(self.prune(), 0)  # an ignored file the snapshot can't hold keeps it
        os.remove(os.path.join(wt, "notes.local"))
        self.assertEqual(self.prune(), 1)
        self.assertFalse(os.path.isdir(wt))

    def test_the_cloud_lanes_new_folder_is_swept(self):
        self.g("update-ref", "refs/remotes/origin/main", "HEAD")
        shutil.rmtree(self.wt)
        self.g("worktree", "prune")
        self.assertEqual(dg.worktree_folders(self.repo)[0][1], [])
        os.makedirs(os.path.join(self.repo, ".claude", "worktrees", ".kept"))
        self.assertEqual([e.name for e in dg.worktree_folders(self.repo)[0][1]], [])  # a hidden name never counts
        self.g("worktree", "add", "-q", "--detach", os.path.join(self.repo, ".scratch", "worktrees", "cloud-check-x-abc1234"))
        self.assertEqual(self.prune(), 1)
        self.assertEqual(os.listdir(os.path.join(self.repo, ".scratch", "worktrees")), [])

    def own_wt(self, name, *extra):
        """A session's own linked worktree in .scratch/worktrees, with .claude/worktrees' own one gone."""
        if os.path.isdir(self.wt):
            shutil.rmtree(self.wt)
            self.g("worktree", "prune")
        wt = os.path.join(self.repo, ".scratch", "worktrees", name)
        self.g("worktree", "add", "-q", *(extra or ("--detach",)), wt)
        return wt

    def test_a_sessions_own_scratch_worktree_goes_only_once_its_commits_are_saved(self):
        # Atlas on 2026-12-26: about 120 of them, 140 GB, that nothing swept. An agent-* name earns no exception.
        wt = self.own_wt("agent-pool-1", "-b", "mine")
        self.file("r", ".scratch", "worktrees", "agent-pool-1", "work.txt")
        self.g("add", "work.txt", cwd=wt)
        self.g("commit", "-qm", "work", cwd=wt)
        self.assertEqual(self.prune(), 0)
        self.g("update-ref", "refs/remotes/origin/mine", "mine")
        self.assertEqual(self.prune(), 1)
        self.assertFalse(os.path.isdir(wt))

    def test_a_sessions_own_scratch_worktree_keeps_its_ignored_files_on_a_main_line_too(self):
        self.g("update-ref", "refs/remotes/origin/main", "HEAD")
        wt = self.own_wt("pool-1")
        self.file("r", ".scratch", "worktrees", "pool-1", "notes.local")
        self.assertEqual(self.prune(), 0)
        os.remove(os.path.join(wt, "notes.local"))
        self.assertEqual(self.prune(), 1)

    def test_a_sessions_own_scratch_worktree_stays_a_day_however_low_the_disk(self):
        self.g("update-ref", "refs/remotes/origin/main", "HEAD")
        wt = self.own_wt("wt-1")
        hours = {}
        real = dg.last_touched
        self.patch(last_touched=lambda path, deep=True: time.time() - hours["age"] * 3600 if path == wt else real(path, deep=deep))
        hours["age"] = 23
        self.assertEqual(dg.prune_agent_worktrees(dg.LOW_STALE_HOURS), 0)
        self.assertTrue(os.path.isdir(wt))

    def cache_wt(self, rel, *extra):
        """A linked worktree in this HOME's ~/Library/Caches, with .claude/worktrees' own one gone."""
        if os.path.isdir(self.wt):
            shutil.rmtree(self.wt)
            self.g("worktree", "prune")
        self.patch(CACHE_WORKTREE_ROOTS=[os.path.join(self.d, "Library", "Caches")])
        wt = os.path.join(self.d, "Library", "Caches", *rel.split("/"))
        os.makedirs(os.path.dirname(wt), exist_ok=True)
        self.g("worktree", "add", "-q", *(extra or ("--detach",)), wt)
        return wt

    def test_a_main_checkout_under_a_cache_root_is_never_a_cache_worktree(self):
        # Land review 2: git lists the main checkout first.
        self.patch(CACHE_WORKTREE_ROOTS=[os.path.dirname(os.path.realpath(self.repo))])
        listed = [os.path.realpath(p) for _, p, _ in dg.cache_worktrees([self.repo])]
        self.assertNotIn(os.path.realpath(self.repo), listed)

    def test_a_cache_worktree_on_main_goes_after_three_days(self):
        # Atlas on 2026-12-22: 42 GiB of them untouched 3 days, 40 of it on a main line or pushed.
        wt = self.cache_wt("safari-wave/plain-tile")
        self.file("Library", "Caches", "safari-wave", "plain-tile", "out.log")  # ignored: goes with it, on main
        young, old = time.time() - 2.9 * 86400, time.time() - 3.1 * 86400
        self.patch(last_touched=lambda p, deep=True: young)
        self.assertEqual(self.prune(), 0)  # under 3 days, though the pass's own wait is an hour
        self.patch(last_touched=lambda p, deep=True: old)
        self.assertEqual(self.prune(), 1)
        self.assertFalse(os.path.lexists(wt))
        self.assertNotIn("plain-tile", self.g("worktree", "list"))
        self.assertTrue(os.path.isdir(os.path.join(self.d, "Library", "Caches", "safari-wave")))

    def test_a_cache_worktree_goes_only_landed_or_pushed_whatever_its_name(self):
        wt = self.cache_wt("safari-wave/agent-tabs", "-b", "tabs")
        self.file("Library", "Caches", "safari-wave", "agent-tabs", "work.txt")
        self.g("add", "work.txt", cwd=wt)
        self.g("commit", "-qm", "work", cwd=wt)
        self.assertEqual(self.prune(), 0)  # agent-* in .claude/worktrees would go; here its commit is nowhere else
        self.assertTrue(os.path.isdir(wt))
        self.g("update-ref", "refs/remotes/origin/tabs", "tabs")
        self.assertEqual(self.prune(), 1)
        self.assertFalse(os.path.lexists(wt))

    def test_a_cache_worktree_with_uncommitted_work_keeps_it_in_a_snapshot(self):
        wt = self.cache_wt("edges-wt")
        self.file("Library", "Caches", "edges-wt", "a.txt", text="changed\n")
        self.assertEqual(self.prune(), 1)
        self.assertFalse(os.path.lexists(wt))
        (ref, sha), = self.refs().items()
        self.assertEqual(self.g("show", f"{sha}:a.txt"), "changed\n")

    def test_a_cache_worktree_a_process_has_open_stays(self):
        wt = self.cache_wt("verify-edges-wt")
        self.open = [os.path.join(wt, "a.txt")]
        self.assertEqual(self.prune(), 0)
        self.assertTrue(os.path.isdir(wt))

    def test_only_worktrees_in_the_cache_folders_are_added(self):
        shutil.rmtree(self.wt)
        self.g("worktree", "prune")
        self.patch(CACHE_WORKTREE_ROOTS=[os.path.join(self.d, "Library", "Caches")])
        elsewhere = os.path.join(self.d, "elsewhere-wt")
        self.g("worktree", "add", "-q", "--detach", elsewhere)
        lookalike = os.path.join(self.d, "Library", "Caches-old", "x-wt")
        self.g("worktree", "add", "-q", "--detach", lookalike)
        wt = self.cache_wt("c1fix-wt")
        self.patch(REPO_GLOBS=[self.repo, self.repo, os.path.join(self.d, "*")])  # one repo, named three ways
        self.assertEqual(dg.cache_worktrees([self.repo, self.repo]), [(self.repo, wt, dg.CACHE_WORKTREE_HOURS)])
        self.assertEqual(self.prune(), 1)
        self.assertTrue(os.path.isdir(elsewhere) and os.path.isdir(lookalike))

    def land_wt(self, rel, *extra):
        """A linked worktree in a temp folder of this test's own, where the land queue makes its gates' checkouts."""
        tmp = self.dir("T")
        self.cache_wt("unused-wt")
        self.g("worktree", "remove", "--force", os.path.join(self.d, "Library", "Caches", "unused-wt"))
        self.patch(user_temp=lambda: tmp)
        wt = os.path.join(tmp, *rel.split("/"))
        self.g("worktree", "add", "-q", *(extra or ("--detach",)), wt)
        return wt

    def test_a_land_checkout_in_temp_goes_after_a_day_with_its_edits_kept(self):
        # Forge on 2026-12-25: 45 of them, up to 72 GB, one or two a PR.
        wts = [self.land_wt(f"notes-land-{gate}-tree/12/0123456789abcdef") for gate in ("cause", "notes")]
        for wt in wts:
            for rel, text in (("a.txt", "the PR's test\n"), ("node_modules/x.js", "x")):
                self.file(*os.path.relpath(os.path.join(wt, rel), self.d).split("/"), text=text)
        now = time.time()
        self.patch(last_touched=lambda p, deep=True: now - 23 * 3600)
        self.assertEqual(self.prune(), 0)
        self.patch(last_touched=lambda p, deep=True: now - 25 * 3600)
        self.assertEqual(self.prune(), 2)
        self.assertFalse(any(os.path.lexists(wt) for wt in wts))
        self.assertNotIn("notes-land", self.g("worktree", "list"))
        self.assertEqual({self.g("show", f"{sha}:a.txt") for sha in self.refs().values()}, {"the PR's test\n"})

    def test_a_land_checkout_in_use_or_with_commits_nowhere_else_stays(self):
        wt = self.land_wt("notes-land-cause-tree/7/0123456789abcdef")
        self.open = [os.path.join(wt, "a.txt")]
        self.assertEqual(self.prune(), 0)
        self.open = ["/nothing"]
        self.file(*os.path.relpath(os.path.join(wt, "work.txt"), self.d).split("/"))
        self.g("add", "work.txt", cwd=wt)
        self.g("commit", "-qm", "work", cwd=wt)
        self.assertEqual(self.prune(), 0)
        self.assertTrue(os.path.isdir(wt))

    def test_only_the_land_gates_checkouts_in_temp_are_added(self):
        for rel in ("notes-land-tree/0123456789abcdef", "notes-land-cause-tree/0123456789abcdef",
                    "notes-land-cause-tree/7/mine", "notes-land-cause-tree/x7/0123456789abcdef",
                    "sub/notes-land-cause-tree/7/0123456789abcdef", "my-wt"):
            self.land_wt(rel)
        self.assertEqual(dg.cache_worktrees([self.repo]), [])
        self.land_wt("notes-land-notes-tree/7/0123456789abcdef")
        self.patch(user_temp=lambda: None)  # the system didn't say where temp is
        self.assertEqual(dg.cache_worktrees([self.repo]), [])

    def scratch_wt(self, rel, *extra):
        """A linked worktree in a Claude temp folder of this test's own."""
        self.land_wt("unused-too")
        self.g("worktree", "remove", "--force", os.path.join(self.d, "T", "unused-too"))
        root = self.dir("claude-501")
        self.patch(claude_tmp_root=lambda: root)
        wt = os.path.join(root, *rel.split("/"))
        self.g("worktree", "add", "-q", *(extra or ("--detach",)), wt)
        return wt

    def test_a_scratchpads_worktree_goes_after_a_day_only_once_its_commits_are_safe(self):
        # Forge on 2026-12-26: 33 of them in two live sessions' scratchpads, at 0.1 GiB free.
        wt = self.scratch_wt("s/111111111111/scratchpad/wave/text", "-b", "text")
        self.assertEqual(dg.cache_worktrees([self.repo]), [(self.repo, wt, dg.OWN_WORKTREE_HOURS)])
        now = time.time()
        self.patch(last_touched=lambda p, deep=True: now - 23 * 3600)
        self.assertEqual(self.prune(), 0)
        self.patch(last_touched=lambda p, deep=True: now - 25 * 3600)
        self.file(*os.path.relpath(os.path.join(wt, "work.txt"), self.d).split("/"))
        self.g("add", "work.txt", cwd=wt)
        self.g("commit", "-qm", "work", cwd=wt)
        self.assertEqual(self.prune(), 0)  # its commit is nowhere else
        self.g("update-ref", "refs/remotes/origin/text", "text")
        self.open = [os.path.join(wt, "a.txt")]
        self.assertEqual(self.prune(), 0)  # a process has it open
        self.open = ["/nothing"]
        self.patch(_listing=[0.0, None, None])  # the early check reuses a listing for a minute
        self.assertEqual(self.prune(), 1)
        self.assertFalse(os.path.lexists(wt))

    def test_a_scratchpads_worktree_on_main_keeps_what_git_ignores(self):
        wt = self.scratch_wt("-Users-me-repo/0b1c2d3e-4f50-4a61-8b72-9c83ad94be05/scratchpad/look")
        self.file(*os.path.relpath(os.path.join(wt, "out.log"), self.d).split("/"), text="a capture")
        self.assertEqual(self.prune(), 0)
        self.assertTrue(os.path.isfile(os.path.join(wt, "out.log")))

    def paradev(self, *folders, tables=True):
        """A ParaDev home in this HOME whose one host holds folders as its workspaces."""
        path = os.path.join(self.dir(".paradev", "host", "org"), "host.db")
        with contextlib.closing(sqlite3.connect(path)) as db:
            if tables:
                db.execute("CREATE TABLE IF NOT EXISTS workspaces (worktree_path text NOT NULL, archived_at integer)")
                db.executemany("INSERT INTO workspaces VALUES (?, 1)", [(f,) for f in folders])
            db.commit()
        return path

    def session_wt(self, rel):
        """A linked worktree under this HOME's ParaDev worktrees, its HEAD on origin's main."""
        self.patch(CACHE_WORKTREE_ROOTS=[], SESSION_ROOT=os.path.join(self.d, ".paradev", "worktrees"))
        self.g("update-ref", "refs/remotes/origin/main", "HEAD")
        if os.path.isdir(self.wt):
            shutil.rmtree(self.wt)
            self.g("worktree", "prune")
        wt = os.path.join(self.d, ".paradev", "worktrees", *rel.split("/"))
        self.g("worktree", "add", "-q", "--detach", wt)
        real = dg.paradev_folders
        self.patch(paradev_folders=lambda *a: real(self.d))
        return wt

    def test_a_worktree_no_paradev_workspace_names_goes_after_a_day(self):
        # One Mac on 2026-12-30 held 229 of them, at 14 GiB free.
        kept, loose = self.session_wt("App/claude/mine"), self.session_wt("App/claude/flaky-1")
        self.paradev(kept)
        self.assertEqual(dg.cache_worktrees([self.repo]), [(self.repo, loose, dg.OWN_WORKTREE_HOURS)])
        spew(os.path.join(loose, "out.log"), "w", "a capture")
        self.assertEqual(self.prune(), 0)  # what git ignores there may be the session's captures
        os.remove(os.path.join(loose, "out.log"))
        self.assertEqual(self.prune(), 1)
        self.assertFalse(os.path.lexists(loose))
        self.assertTrue(os.path.isdir(kept))

    def test_a_worktree_git_names_through_the_old_folders_link_goes_too(self):
        # Atlas on 2026-12-30: git still named 19 of them under ~/.superset, a link to ~/.paradev since November. Every
        # pass snapshot each one, refused to delete it, and left one more ref, 9 for each by the evening.
        self.session_wt("App/other")
        old, new = self.dir("old-home"), os.path.join(self.d, ".paradev")
        self.g("worktree", "add", "-q", "--detach", os.path.join(old, "App", "claude", "flaky-1"))
        self.g("worktree", "add", "-q", "--detach", os.path.join(old, "App", "claude", "mine"))
        shutil.move(os.path.join(old, "App", "claude"), os.path.join(new, "worktrees", "App", "claude"))
        shutil.rmtree(old)
        os.symlink(os.path.join(new, "worktrees"), old)
        loose, kept = (os.path.join(new, "worktrees", "App", "claude", n) for n in ("flaky-1", "mine"))
        self.paradev(os.path.join(old, "App", "claude", "mine"), os.path.join(new, "worktrees", "App", "other"))
        self.assertIn(os.path.join(old, "App", "claude", "flaky-1"), self.g("worktree", "list"))
        self.assertEqual(dg.cache_worktrees([self.repo]), [(self.repo, loose, dg.OWN_WORKTREE_HOURS)])
        self.assertEqual(self.prune(), 1)
        self.assertFalse(os.path.lexists(loose))
        self.assertNotIn("flaky-1", self.g("worktree", "list"))
        self.assertTrue(os.path.isdir(kept))

    def test_a_link_changed_while_the_list_is_read_never_passes_one_folder_for_another(self):
        # Land review 1: the checks passed one folder and the list held another.
        self.session_wt("App/other")
        self.paradev(os.path.join(self.d, ".paradev", "worktrees", "App", "other"))
        root = os.path.join(self.d, ".paradev", "worktrees", "App")
        old, away = self.dir("old-home"), self.dir("away")
        self.g("worktree", "add", "-q", "--detach", os.path.join(old, "claude", "flaky-1"))
        shutil.move(os.path.join(old, "claude"), os.path.join(root, "claude"))
        os.symlink(os.path.join(root, "claude"), os.path.join(old, "claude"))
        for turn in range(1, 6):
            link, calls, real = os.path.join(old, "claude"), [0], os.path.realpath

            def realpath(p, *a, **k):
                if str(p).startswith(link):
                    calls[0] += 1
                    if calls[0] == turn:
                        os.remove(link)
                        os.symlink(away, link)
                return real(p, *a, **k)
            with mock.patch.object(dg.os.path, "realpath", realpath):
                found = [p for _, p, _ in dg.cache_worktrees([self.repo])]
            self.assertEqual([p for p in found if not p.startswith(root + "/")], [], turn)
            os.remove(link)
            os.symlink(os.path.join(root, "claude"), link)

    def test_a_name_that_now_leads_to_another_worktree_of_the_same_name_is_skipped(self):
        # Land review 2: two folders can each hold a flaky-1 of one repo.
        other = self.session_wt("App/other/flaky-1")
        root, old = os.path.join(self.d, ".paradev", "worktrees", "App"), self.dir("old-home")
        self.g("worktree", "add", "-q", "--detach", os.path.join(old, "claude", "flaky-1"))
        shutil.move(os.path.join(old, "claude"), os.path.join(root, "claude"))
        link = os.path.join(old, "claude")
        os.symlink(os.path.join(root, "claude"), link)
        named = os.path.join(link, "flaky-1")
        self.assertTrue(dg.is_entry(os.path.join(root, "claude", "flaky-1"), named))
        self.assertFalse(dg.is_entry(other, named))
        os.remove(link)
        os.symlink(os.path.dirname(other), link)
        self.paradev(other)
        self.assertEqual(dg.cache_worktrees([self.repo]), [])
        os.remove(os.path.join(self.d, ".paradev", "host", "org", "host.db"))
        self.paradev()  # no workspace names it either: it goes under its own name alone, never the other's
        with mock.patch.object(dg, "is_entry", wraps=dg.is_entry) as asked:
            self.assertEqual([p for _, p, _ in dg.cache_worktrees([self.repo])], [other])
        asked.assert_called_once_with(other, named)

    def test_a_link_where_a_worktree_was_stays_a_link(self):
        wt = self.session_wt("App/claude/flaky-1")
        self.paradev()
        moved = os.path.join(self.d, ".paradev", "worktrees", "App", "claude", "moved")
        os.rename(wt, moved)
        os.symlink(moved, wt)
        self.assertEqual(self.prune(), 0)
        self.assertTrue(os.path.isdir(moved) and os.path.islink(wt))

    def test_no_worktree_of_paradevs_goes_when_its_workspaces_cant_be_read(self):
        self.session_wt("App/claude/flaky-1")
        self.assertEqual(dg.cache_worktrees([self.repo]), [])  # no host database
        path = self.paradev(tables=False)
        self.assertEqual(dg.cache_worktrees([self.repo]), [])  # one with no workspaces table
        spew(path, "w", "not a database, and longer than a header is" * 9)
        self.assertEqual(dg.cache_worktrees([self.repo]), [])

    def test_a_host_folder_that_cant_be_read_keeps_them_all(self):
        self.session_wt("App/claude/flaky-1")
        self.paradev()
        self.assertEqual(len(dg.cache_worktrees([self.repo])), 1)
        shut = self.dir(".paradev", "host", "other")
        os.chmod(shut, 0)
        self.addCleanup(os.chmod, shut, 0o700)
        self.assertEqual(dg.cache_worktrees([self.repo]), [])

    def test_a_sessions_own_worktree_inside_a_workspace_still_goes(self):
        self.session_wt("App/other")
        repo = self.dir(".paradev", "worktrees", "App", "mine")
        self.g("clone", "-q", self.repo, repo)
        wt = os.path.join(repo, ".scratch", "worktrees", "own-1")
        self.g("worktree", "add", "-q", "--detach", wt, cwd=repo)
        self.paradev(repo, os.path.join(self.d, ".paradev", "worktrees", "App", "other"))
        self.patch(REPO_GLOBS=[repo])
        self.assertEqual(self.prune(), 1)
        self.assertFalse(os.path.lexists(wt))

    def test_one_paradev_takes_in_during_the_pass_stays(self):
        wt = self.session_wt("App/claude/flaky-1")
        self.paradev()
        real = dg.lent

        def lent(path):  # among the last checks before a removal
            self.paradev(wt)
            return real(path)
        self.patch(lent=lent)
        self.assertEqual(self.prune(), 0)
        self.assertTrue(os.path.isdir(wt))

    def test_a_worktree_around_or_inside_a_workspace_stays(self):
        self.patch(SESSION_ROOT="/w")
        for real, loose in (("/w/P/a", False), ("/w/P/a/in", False), ("/w/P", False), ("/w/P/ab", True), ("/x/P/b", False)):
            self.assertEqual(dg.loose_worktree(real, {dg.folded("/w/P/a")}), loose, real)
        self.assertFalse(dg.loose_worktree("/w/P/b", None))
        self.assertFalse(dg.loose_worktree("/W/p/A", {dg.folded("/w/P/a")}))  # the same folder in another case

    def test_only_worktrees_inside_a_scratchpad_are_added(self):
        for rel in ("s/111111111111/tasks/wt", "s/222222222222/scratchpad", "scratchpad/wt", "s/333333333333/scratchpads/wt",
                    "s/scratchpad/wt/x", "s/manual/scratchpad/wt", "-Users-me-repo/notes/scratchpad/wt",
                    "-Users-me-repo/0b1c2d3e-4f50-4a61-8b72-9c83ad94be05/tasks/scratchpad/wt"):
            self.scratch_wt(rel)
        self.assertEqual(dg.cache_worktrees([self.repo]), [])

    def test_age_and_open_files(self):
        self.patch(last_touched=lambda p, deep=True: time.time())
        self.kept()
        self.patch(last_touched=lambda p, deep=True: None)
        self.kept()
        self.patch(last_touched=lambda p, deep=True: 0)
        self.open = [os.path.join(self.wt, "a.txt")]
        self.kept()
        self.open = None
        self.kept()

    def test_opened_or_touched_during_the_run(self):
        answers = iter([0, time.time()])
        self.patch(last_touched=lambda p, deep=True: next(answers) if deep else 0)
        self.kept("touched since")
        self.patch(last_touched=lambda p, deep=True: 0)
        answers = iter([0, None])
        self.patch(last_touched=lambda p, deep=True: next(answers) if deep else 0)
        self.kept("touched since")
        self.patch(last_touched=lambda p, deep=True: 0)
        busy = iter([False, False, True])  # the early check, the fresh one before the snapshot, the one at removal
        self.patch(busy=lambda p, reuse=0: next(busy))
        self.kept("in use")

    def test_written_after_the_snapshot(self):
        real = dg.snapshot

        def late(path, name):
            out = real(path, name)
            self.put("late.txt", "late")
            return out
        self.patch(snapshot=late)
        self.kept("late.txt")

    def test_changed_after_the_snapshot(self):
        real = dg.snapshot

        def late(path, name):
            out = real(path, name)
            self.put("a.txt", "late")
            return out
        self.patch(snapshot=late)
        self.kept("a.txt")
        self.assertEqual(slurp(os.path.join(self.wt, "a.txt")), "late")

    def test_changed_between_the_check_and_the_delete(self):
        real = dg.held
        for what in ("a.txt", "new.txt"):
            with self.subTest(what):
                def late(wt, sha, *a, what=what):
                    out = real(wt, sha, *a)
                    self.put(what, "late")
                    return out
                with mock.patch.object(dg, "held", late):
                    self.assertEqual(self.prune(), 0)
                self.assertEqual(slurp(os.path.join(self.wt, what)), "late")
                self.g("checkout", "-q", "-f", "HEAD", cwd=self.wt)

    def test_locked_between_the_check_and_the_delete(self):
        real = dg.held

        def late(wt, sha, *a):
            out = real(wt, sha, *a)
            self.g("worktree", "lock", self.wt)
            return out
        self.patch(held=late)
        self.kept("locked")

    def test_changing_while_it_is_read(self):
        real = dg.blob_id

        def slow(path, st):
            out = real(path, st)
            if path.endswith("a.txt"):
                os.utime(path, (1, 1))
            return out
        self.patch(blob_id=slow)
        self.kept("is changing")

    def test_links_and_files_must_match_in_kind(self):
        sha, ref, why = dg.snapshot(self.wt, "agent-x")
        self.assertIsNone(why)
        os.unlink(os.path.join(self.wt, "a.txt"))
        os.symlink("base\n", os.path.join(self.wt, "a.txt"))  # same bytes, other kind
        with self.assertRaises(dg.Keep):
            dg.held(self.wt, sha)

    def test_git_folder_is_refused(self):
        sha, _, _ = dg.snapshot(self.wt, "agent-x")
        dg.held(self.wt, sha)  # clean: held
        os.rename(os.path.join(self.wt, ".git"), os.path.join(self.d, "gitfile"))
        os.mkdir(os.path.join(self.wt, ".git"))
        with self.assertRaises(dg.Keep):
            dg.held(self.wt, sha)

    def test_git_file_that_is_a_link_stays(self):
        os.rename(os.path.join(self.wt, ".git"), os.path.join(self.d, "gitfile"))
        os.symlink(os.path.join(self.d, "gitfile"), os.path.join(self.wt, ".git"))
        self.kept("not a linked git worktree")

    def test_a_ref_made_by_someone_else_meanwhile_is_not_moved(self):
        other = self.g("commit-tree", "HEAD^{tree}", "-m", "theirs").strip()
        self.g("update-ref", "refs/disk-guard/agent-x", other)
        mine = self.g("commit-tree", "HEAD^{tree}", "-m", "mine").strip()
        real = dg.git

        def blind(cwd, *a, **k):  # rev-parse misses the ref, as if it was made just after
            if a[:3] == ("rev-parse", "-q", "--verify"):
                return SimpleNamespace(returncode=1, stdout="", stderr="")
            return real(cwd, *a, **k)
        with mock.patch.object(dg, "git", blind):
            ref = dg.keep_ref(self.wt, "agent-x", mine)
        self.assertEqual(self.refs()["refs/disk-guard/agent-x"], other)
        self.assertEqual(self.refs()[ref], mine)

    def test_snapshot_and_removal_report_errors(self):
        with mock.patch.object(dg, "git", mock.Mock(side_effect=subprocess.TimeoutExpired("git", 1))):
            self.assertEqual(dg.snapshot(self.wt, "agent-x")[:2], (None, None))
            self.assertTrue(dg.snapshot(self.wt, "agent-x")[2])
        with mock.patch.object(dg, "held", mock.Mock(side_effect=PermissionError())):
            self.assertIn("couldn't be checked", dg.remove_worktree(self.wt, "x", "refs/x"))

    def test_recent_worktree_stays_when_nothing_moves(self):
        now = time.time()
        self.patch(last_touched=lambda p, deep=True: now)
        self.kept()

    def test_dry_run_leaves_a_clean_worktree_and_its_record(self):
        self.patch(DRY=True)
        self.prune()
        self.assertTrue(os.path.isdir(self.wt))
        self.assertIn("agent-x", self.g("worktree", "list"))

    def test_record_locked_at_the_last_moment_stays(self):
        real = dg.remove_worktree

        def then_lock(path, sha, ref, *a, **k):
            out = real(path, sha, ref, *a, **k)
            self.g("worktree", "lock", path)
            return out
        self.patch(remove_worktree=then_lock)
        self.assertEqual(self.prune(), 1)
        self.assertFalse(os.path.exists(self.wt))
        self.assertIn("agent-x", self.g("worktree", "list"))

    def test_moved_ref_keeps_it(self):
        real = dg.snapshot

        def moved(path, name):
            sha, ref, why = real(path, name)
            self.g("update-ref", "-d", ref)
            return sha, ref, why
        self.patch(snapshot=moved)
        self.kept()

    def test_moved_to_another_commit_keeps_it(self):
        real = dg.snapshot

        def moved(path, name):
            sha, ref, why = real(path, name)
            tree = self.g("rev-parse", "HEAD^{tree}").strip()
            other = self.g("commit-tree", tree, "-m", "other").strip()
            self.g("update-ref", ref, other)
            return sha, ref, why
        self.patch(snapshot=moved)
        self.kept("ref moved")

    def test_an_existing_ref_is_never_overwritten(self):
        first = self.g("commit-tree", "HEAD^{tree}", "-m", "someone's old snapshot").strip()
        self.g("update-ref", "refs/disk-guard/agent-x", first)
        self.put("new.txt")
        self.assertEqual(self.prune(), 1)
        refs = self.refs()
        self.assertEqual(refs["refs/disk-guard/agent-x"], first)
        self.assertEqual(len(refs), 2)

    def test_same_snapshot_reuses_its_ref(self):
        sha, ref, _ = dg.snapshot(self.wt, "agent-x")
        self.assertEqual(dg.snapshot(self.wt, "agent-x")[:2], (sha, ref))

    def test_a_ref_that_cannot_be_made_keeps_the_worktree(self):
        self.patch(keep_ref=mock.Mock(side_effect=dg.Keep("no ref")))
        self.kept("no ref")

    def test_a_ref_git_cannot_write_is_given_up_on_after_three_names(self):
        real, tried = dg.git, []

        def full(cwd, *a, **k):
            if a[0] == "update-ref":
                tried.append(a[2])
                return SimpleNamespace(returncode=1, stdout="", stderr="")
            return real(cwd, *a, **k)
        self.patch(git=full)
        self.kept("couldn't make a ref")
        self.assertEqual(len(set(tried)), 3, tried)

    GIT_VERBS = ("rev-parse", "ls-files", "ls-tree", "read-tree", "add", "write-tree", "status", "for-each-ref",
                 "update-ref", "commit-tree")

    def git_failure_keeps_the_worktree(self, verb):
        real = dg.git
        self.put("new.txt")

        def fail(cwd, *a, **k):
            if a[0] == verb:
                return SimpleNamespace(returncode=1, stdout="", stderr="")
            return real(cwd, *a, **k)
        with mock.patch.object(dg, "git", fail):
            self.assertEqual(self.prune(), 0)
        self.assertTrue(os.path.exists(os.path.join(self.wt, "new.txt")))

    def test_git_that_hangs_keeps_the_worktree(self):
        self.patch(git=mock.Mock(side_effect=subprocess.TimeoutExpired("git", 1)))
        self.kept("couldn't be checked")

    def test_commit_hooks_do_not_run(self):
        hooks = self.dir("r", ".git", "hooks")
        for h in ("post-commit", "pre-commit", "post-checkout", "reference-transaction", "post-index-change"):
            path = os.path.join(hooks, h)
            with open(path, "w") as f:
                f.write(f"#!/bin/sh\ntouch '{self.d}/ran-{h}'\n")
            os.chmod(path, 0o755)
        self.put("new.txt")
        self.assertEqual(self.prune(), 1)
        self.assertEqual(glob.glob(self.d + "/ran-*"), [])

    def test_the_index_and_head_are_not_touched(self):
        self.put("new.txt")
        gd = self.g("rev-parse", "--absolute-git-dir", cwd=self.wt).strip()
        os.utime(os.path.join(self.wt, "a.txt"), (1, 1))
        before = [slurp(os.path.join(gd, n), "rb") for n in ("index", "HEAD")]
        dg.snapshot(self.wt, "agent-x")
        self.assertEqual([slurp(os.path.join(gd, n), "rb") for n in ("index", "HEAD")], before)

    def test_other_records_are_not_pruned(self):
        gone = self.add("agent-gone")
        os.rename(gone, os.path.join(self.d, "unmounted"))  # as when a drive with a worktree is unplugged
        self.assertEqual(self.prune(), 1)
        self.assertIn("agent-gone", self.g("worktree", "list"))

    def test_dry_run_makes_no_ref(self):
        self.patch(DRY=True)
        self.put("new.txt")
        self.prune()
        self.assertEqual(self.refs(), {})
        self.assertTrue(os.path.isdir(self.wt))

    def test_mount_inside_keeps_the_folder_and_the_record(self):
        self.put("new.txt")
        self.mounts = {"/", os.path.join(self.wt, "mnt")}
        self.kept()
        self.assertTrue(self.reasons("refused_delete"))

    def test_folder_that_stays_keeps_its_record(self):
        self.patch(remove_tree=lambda *a, **k: False)
        self.kept("not everything")
        self.patch(remove_tree=lambda *a, **k: True)  # says gone, but isn't
        self.kept("not everything")

    def test_staleness_is_read_from_the_parent_link_target_only_once(self):
        os.symlink(self.repo, os.path.join(self.d, "link"))
        self.patch(REPO_GLOBS=[os.path.join(self.d, "link")])
        self.assertEqual(self.prune(), 0)  # reached through a link: refused
        self.assertTrue(os.path.isdir(self.wt))


for verb in Worktrees.GIT_VERBS:  # a test each, so the gate's runner can run them side by side
    setattr(Worktrees, "test_a_failed_git_%s_keeps_the_worktree" % verb.replace("-", "_"),
            lambda self, verb=verb: self.git_failure_keeps_the_worktree(verb))


class BuildOutput(Base):
    def setUp(self):
        super().setUp()
        self.repo = os.path.join(self.d, "r")
        subprocess.run(["git", "init", "-q", self.repo], check=True)
        self.file("r", ".gitignore", text=".build/\nnode_modules/\n")

    def drop(self):
        dg.drop_build_output(self.repo)

    def test_ignored_output_goes(self):
        f = self.file("r", "x", ".build", "o")
        self.drop()
        self.assertFalse(os.path.exists(f))

    def test_tracked_files_stay(self):
        f = self.file("r", "node_modules", "mine.js")
        subprocess.run(["git", "-C", self.repo, "add", "-f", f], check=True)
        self.drop()
        self.assertTrue(os.path.exists(f))

    def test_untracked_and_not_ignored_stays(self):
        f = self.file("r", "Pods", "Podfile.lock")
        self.drop()
        self.assertTrue(os.path.exists(f))

    def test_home_that_is_a_repo_needs_only_nothing_tracked(self):
        home = self.dir("home")
        subprocess.run(["git", "init", "-q", home], check=True)
        gone = self.file("home", "Library", "Caches", "t", "node_modules", "f")
        kept = self.file("home", "Library", "Caches", "u", "node_modules", "f")
        subprocess.run(["git", "-C", home, "add", "-f", kept], check=True)
        self.patch(HOME=home)
        dg.drop_build_output(os.path.join(home, "Library", "Caches"))
        self.assertFalse(os.path.exists(gone))
        self.assertTrue(os.path.exists(kept))

    def test_nested_repo_stays(self):
        path = self.dir("r", ".build", "nested")
        subprocess.run(["git", "init", "-q", path], check=True)
        self.drop()
        self.assertTrue(os.path.isdir(path))

    def test_git_failures_keep_it(self):
        f = self.file("r", ".build", "o")
        real = dg.git
        for verb in ("ls-files", "check-ignore"):
            def fail(cwd, *a, **k):
                return SimpleNamespace(returncode=128, stdout="") if a[0] == verb else real(cwd, *a, **k)
            with mock.patch.object(dg, "git", fail):
                self.drop()
            self.assertTrue(os.path.exists(f), verb)
        with mock.patch.object(dg, "git", mock.Mock(side_effect=subprocess.TimeoutExpired("git", 1))):
            self.drop()
        with mock.patch.object(dg, "repo_of", mock.Mock(side_effect=PermissionError())):
            self.drop()
        self.assertTrue(os.path.exists(f))

    def test_open_output_and_links_stay(self):
        f = self.file("r", ".build", "o")
        self.open = [f]
        self.drop()
        self.assertTrue(os.path.exists(f))
        self.open = ["/nothing"]
        with mock.patch.object(dg, "DRY", True):
            self.drop()
        self.assertTrue(os.path.exists(f))

    def xcode_output(self, name):
        self.dir("r", "ios", name, "Build", "Products")
        self.dir("r", "ios", name, "Logs")
        return self.file("r", "ios", name, "info.plist")

    def test_ignored_xcode_output_goes_by_its_contents(self):
        self.file("r", "ios", ".gitignore", text="build/\n")
        f = self.xcode_output("build")
        self.drop()
        self.assertFalse(os.path.exists(os.path.dirname(f)))

    def test_a_folder_named_build_without_xcode_output_stays(self):
        self.file("r", "ios", ".gitignore", text="build/\nout/\n")
        kept = self.file("r", "ios", "build", "Build", "notes.txt")  # no Logs or info.plist
        not_ignored = self.xcode_output("out2")
        self.drop()
        self.assertTrue(os.path.exists(kept))
        self.assertTrue(os.path.exists(not_ignored))

    def test_outside_a_repo_a_repo_inside_stays(self):
        path = self.dir("plain", "DerivedData", "nested")
        subprocess.run(["git", "init", "-q", path], check=True)
        gone = self.file("plain", "node_modules", "f")
        dg.drop_build_output(os.path.join(self.d, "plain"))
        self.assertTrue(os.path.isdir(path))
        self.assertFalse(os.path.exists(gone))




class DeviceSupport(Base):
    def test_behind_a_link_or_unreadable_nothing_goes(self):
        with mock.patch.object(dg.os.path, "expanduser", lambda p: p.replace("~", self.d)):
            a = self.file("Library", "Developer", "Xcode", "iOS DeviceSupport", "iPhone1 (1)", "f")
            b = self.file("Library", "Developer", "Xcode", "iOS DeviceSupport", "iPhone1 (2)", "f")
            os.utime(os.path.dirname(a), (1, 1))
            os.rename(os.path.join(self.d, "Library"), os.path.join(self.d, "Other"))
            os.symlink(os.path.join(self.d, "Other"), os.path.join(self.d, "Library"))
            dg.prune_device_support()
            self.assertTrue(os.path.exists(a) and os.path.exists(b))
            os.unlink(os.path.join(self.d, "Library"))
            os.rename(os.path.join(self.d, "Other"), os.path.join(self.d, "Library"))
            dg.prune_device_support()
            self.assertFalse(os.path.exists(a))
            self.assertTrue(os.path.exists(b))


class Review2(Base):
    """Findings N1 to N6 of the second review."""

    def git_tree(self, *parts):
        path = self.dir(*parts)
        subprocess.run(["git", "init", "-q", path], check=True)
        self.file(*parts, "work.txt", text="uncommitted")
        return path

    def test_n1_temp_entry_holding_a_repo_stays(self):
        entry = self.git_tree("tmp", "review")
        self.assertFalse(dg.remove_old(entry, time.time() + 5))
        self.assertTrue(os.path.exists(os.path.join(entry, "work.txt")))
        deeper = self.git_tree("tmp", "outer", "checkout")
        self.assertFalse(dg.remove_old(os.path.dirname(deeper), time.time() + 5))
        linked = self.dir("tmp", "wt")
        spew(os.path.join(linked, ".git"), "w", "gitdir: /elsewhere\n")
        self.assertFalse(dg.remove_old(linked, time.time() + 5))
        self.assertTrue(os.path.exists(os.path.join(linked, ".git")))

    def test_n2_a_deep_edit_makes_a_worktree_fresh(self):
        repo = self.git_tree("r")
        self.file("r", "src", "deep", "er", "f.txt")
        self.age(repo, 30 / 24)  # mtimes back 30 hours; the edit's ctime stays now
        self.assertGreater(dg.last_touched(repo), time.time() - 3600)
        with mock.patch.object(dg, "newest", lambda p: None):
            self.assertIsNone(dg.last_touched(repo))


    def test_n4_a_failed_removal_logs_its_snapshot(self):
        repo = os.path.join(self.d, "r")
        subprocess.run(["git", "init", "-q", repo], check=True)
        for k, v in (("user.name", "t"), ("user.email", "t@t")):
            subprocess.run(["git", "-C", repo, "config", k, v], check=True)
        self.file("r", "a.txt")
        subprocess.run(["git", "-C", repo, "add", "-A"], check=True)
        subprocess.run(["git", "-C", repo, "commit", "-qm", "x"], check=True)
        wt = os.path.join(repo, ".claude", "worktrees", "agent-x")
        subprocess.run(["git", "-C", repo, "worktree", "add", "-q", "--detach", wt], check=True)
        self.patch(REPO_GLOBS=[repo], last_touched=lambda p, deep=True: 0, remove_worktree=lambda *a, **k: "not everything could be removed")
        dg.prune_agent_worktrees(1)
        skip = [kw for e, kw in self.events if e == "skip_unsafe"]
        self.assertTrue(skip and skip[0].get("ref", "").startswith("refs/disk-guard/") and skip[0].get("sha"))

    def test_n5_every_deletion_is_logged_with_its_size(self):
        self.file("c", "a", "f", text="x" * 5000)
        self.assertTrue(dg.remove_tree(os.path.join(self.d, "c")))
        gone = [kw for e, kw in self.events if e == "deleted"]
        self.assertEqual(gone[0]["path"], os.path.join(self.d, "c"))
        self.assertGreaterEqual(gone[0]["bytes"], 5000)
        self.assertTrue(gone[0]["complete"])
        self.events.clear()
        self.file("p", "go", text="x" * 5000)
        self.file("p", "stay")
        real = dg.os.unlink

        def unlink(name, dir_fd=None):
            if name == "stay":
                raise PermissionError(1, "no")
            return real(name, dir_fd=dir_fd)
        with mock.patch.object(dg.os, "unlink", unlink):
            self.assertFalse(dg.remove_tree(os.path.join(self.d, "p")))
        gone = [kw for e, kw in self.events if e == "deleted"]
        self.assertTrue(gone and gone[0]["complete"] is False and gone[0]["bytes"] >= 5000)

    def test_n5_idle_build_drop_is_logged_however_small(self):
        src = slurp(os.path.join(HERE, "disk-guard.py"))
        self.assertNotIn("freed > 0.05", src)

    def test_n6a_an_open_cache_entry_stays(self):
        cache = self.dir("cache")
        f = self.file("cache", "store", "pkg")
        g = self.file("cache", "other", "pkg")
        self.patch(CACHE_PATHS=[cache], user_temp=lambda: None, runtimes_ready=lambda: False, installing=lambda: False)
        self.open = [f]
        with mock.patch.object(dg.os.path, "expanduser", lambda p: p.replace("~", self.d)):
            dg.clear_caches()
        self.assertTrue(os.path.exists(f))
        self.assertFalse(os.path.exists(g))

    def test_n6b_swiftpm_is_not_build_output(self):
        self.assertNotIn(".swiftpm", dg.BUILD_DIRS)
        self.assertNotIn(".swiftpm", dg.REGENERABLE)



if __name__ == "__main__":
    unittest.main()
