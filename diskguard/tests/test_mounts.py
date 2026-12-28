"""Deletion stays on one filesystem. Temp folders and faked mounts only: nothing here touches a real mount."""
import importlib.util, os, re, shutil, subprocess, sys, tempfile, unittest
from types import SimpleNamespace
from unittest import mock

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
spec = importlib.util.spec_from_file_location("disk_guard_mounts", os.path.join(HERE, "disk-guard.py"))
dg = importlib.util.module_from_spec(spec)
spec.loader.exec_module(dg)


class Deletion(unittest.TestCase):
    def setUp(self):
        self.d = os.path.realpath(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.d, True)
        self.events = []
        self.mounts = {"/"}
        for p in (mock.patch.object(dg, "HOME", self.d), mock.patch.object(dg, "DRY", False),
                  mock.patch.object(dg, "log", lambda event, **kw: self.events.append((event, kw))),
                  mock.patch.object(dg, "mount_points", lambda: self.mounts)):
            p.start()
            self.addCleanup(p.stop)

    def file(self, *parts):
        path = os.path.join(self.d, *parts)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w") as f:
            f.write("x")
        return path

    def foreign(self, *paths):
        """Make lstat report these inodes as another filesystem."""
        inodes, real = {os.lstat(p).st_ino for p in paths}, dg.lstat

        def fake(name, dir_fd=None):
            st = real(name, dir_fd)
            if st.st_ino in inodes:
                return SimpleNamespace(st_dev=st.st_dev + 1, st_ino=st.st_ino, st_mode=st.st_mode)
            return st
        p = mock.patch.object(dg, "lstat", fake)
        p.start()
        self.addCleanup(p.stop)

    def test_plain_tree_and_file_go(self):
        f = self.file("c", "a", "b", "f")
        g = self.file("g")
        self.assertTrue(dg.remove_tree(os.path.join(self.d, "c")))
        self.assertTrue(dg.remove_file(g))
        self.assertFalse(os.path.exists(f) or os.path.exists(g))

    def test_mount_in_the_table_at_or_under_the_path_deletes_nothing(self):
        for where in ("c", "c/a", "c/a/phone"):
            f, before = self.file("c", "a", "phone", "rec.m4a"), self.file("c", "0first")
            self.mounts = {"/", os.path.join(self.d, where)}
            self.assertFalse(dg.remove_tree(os.path.join(self.d, "c")))
            self.assertTrue(os.path.exists(f) and os.path.exists(before), where)

    def test_path_inside_a_mount_is_refused_even_on_the_same_device(self):
        f = self.file("mnt", "c", "f")
        self.mounts = {"/", os.path.join(self.d, "mnt")}
        self.assertFalse(dg.remove_tree(os.path.join(self.d, "mnt", "c")))
        self.assertTrue(os.path.exists(f))

    def test_own_drive_is_allowed_when_it_is_the_home(self):
        self.file("mnt", "c", "f")
        self.mounts = {"/", os.path.join(self.d, "mnt")}
        self.assertTrue(dg.remove_tree(os.path.join(self.d, "mnt", "c"), home=os.path.join(self.d, "mnt")))

    def test_sibling_mount_with_the_same_prefix_is_no_reason_to_refuse(self):
        self.file("c", "f")
        self.mounts = {"/", os.path.join(self.d, "c-other")}
        self.assertTrue(dg.remove_tree(os.path.join(self.d, "c")))

    def test_another_device_at_any_depth_survives(self):
        for where in ("c", "c/a", "c/a/b", "c/a/b/f"):
            f = self.file("c", "a", "b", "f")
            with mock.patch.object(dg, "lstat", dg.lstat):
                self.foreign(os.path.join(self.d, where))
                self.assertFalse(dg.remove_tree(os.path.join(self.d, "c")))
                self.assertTrue(os.path.exists(f), where)

    def test_mount_that_appears_mid_walk(self):
        f = self.file("c", "a", "phone", "rec.m4a")
        late, real = os.path.join(self.d, "c", "a", "phone"), os.path.ismount
        with mock.patch.object(dg.os.path, "ismount", lambda p: p == late or real(p)):
            self.assertFalse(dg.remove_tree(os.path.join(self.d, "c")))
        self.assertTrue(os.path.exists(f))

    def test_folder_swapped_between_stat_and_open(self):
        f, real = self.file("c", "a", "f"), os.fstat

        def fake(fd):
            st = real(fd)
            return SimpleNamespace(st_dev=st.st_dev, st_ino=st.st_ino + 1)
        with mock.patch.object(dg.os, "fstat", fake):
            self.assertFalse(dg.remove_tree(os.path.join(self.d, "c")))
        self.assertTrue(os.path.exists(f))

    def test_stat_errors_keep_the_entry_and_its_parents(self):
        f, real = self.file("c", "a", "keep"), dg.lstat

        def fake(name, dir_fd=None):
            if os.path.basename(name) == "keep":
                raise PermissionError(1, "no")
            return real(name, dir_fd)
        with mock.patch.object(dg, "lstat", fake):
            self.assertFalse(dg.remove_tree(os.path.join(self.d, "c")))
        self.assertTrue(os.path.exists(f))

    def test_unreadable_mount_table_deletes_nothing(self):
        f = self.file("c", "f")

        def broken():
            raise dg.Refused("no table")
        with mock.patch.object(dg, "mount_points", broken):
            self.assertFalse(dg.remove_tree(os.path.join(self.d, "c")))
            self.assertEqual(dg.scan_safe(os.path.join(self.d, "c")), [])
        self.assertTrue(os.path.exists(f))

    def test_symlinks(self):
        outside = self.file("outside", "f")
        link = os.path.join(self.d, "link")
        os.symlink(os.path.join(self.d, "outside"), link)
        self.assertFalse(dg.remove_tree(link))
        self.assertFalse(dg.remove_file(link))
        self.assertEqual(dg.scan_safe(link), [])
        self.file("c", "f")
        os.symlink(os.path.join(self.d, "outside"), os.path.join(self.d, "c", "in"))
        self.assertTrue(dg.remove_tree(os.path.join(self.d, "c")))
        self.assertTrue(os.path.exists(outside) and os.path.islink(link))

    def test_dry_run_keeps_everything(self):
        f = self.file("c", "f")
        with mock.patch.object(dg, "DRY", True):
            dg.remove_tree(os.path.join(self.d, "c"))
        self.assertTrue(os.path.exists(f))

    def test_clear_caches_skips_a_mounted_cache_and_clears_the_rest(self):
        phone = self.file("caches", "DeviceFS", "AppDataContainers", "app", "rec.m4a")
        good = self.file("caches", "plain", "x", "f")
        roots = [os.path.join(self.d, "caches", n) for n in ("DeviceFS", "plain")]
        self.mounts = {"/", roots[0]}
        with mock.patch.object(dg, "CACHE_PATHS", roots), \
                mock.patch.object(dg, "user_temp", lambda: None), \
                mock.patch.object(dg, "open_paths", lambda: ["/nothing"]), \
                mock.patch.object(dg, "installing", lambda: False), \
                mock.patch.object(dg.os.path, "expanduser", lambda p: p.replace("~", self.d)), \
                mock.patch.object(dg.subprocess, "run") as run:
            dg.clear_caches()
        run.assert_not_called()  # no simulators folder here, so simctl stays out of it
        self.assertTrue(os.path.exists(phone))
        self.assertFalse(os.path.exists(good))

class Table(unittest.TestCase):
    def test_parse(self):
        text = ("/dev/disk3s1s1 on / (apfs, sealed)\n/dev/disk3s5 on /System/Volumes/Data (apfs)\n"
                "devices -- file:///a/b/ on /System/Volumes/Data/Users/x/DeviceFS (devicefs, fskit)\n"
                "/dev/disk9 on /Volumes/a on /b (1) (apfs)\n")
        points = dg.parse_mounts(text)
        self.assertIn("/Users/x/DeviceFS", points)
        self.assertTrue({"/Volumes/a on /b (1)", "/b (1)"} <= points)

    def test_unreadable_table_is_refused(self):
        for text in ("", "garbage\n", "/dev/x on /Volumes/x (apfs)\n"):
            with self.assertRaises(dg.Refused):
                dg.parse_mounts(text)

    def test_failed_mount_is_refused(self):
        with mock.patch.object(dg.subprocess, "run", lambda *a, **k: SimpleNamespace(returncode=1, stdout="")):
            with self.assertRaises(dg.Refused):
                dg.mount_points()


class Source(unittest.TestCase):
    def test_no_raw_deletes_and_no_device_mount(self):
        with open(os.path.join(HERE, "disk-guard.py")) as f:
            src = f.read()
        self.assertFalse(any("CoreDevice" in p for p in dg.CACHE_PATHS))
        self.assertNotIn("rmtree", src)
        self.assertEqual(len(re.findall(r"os\.(?:remove|unlink|rmdir)\(", src)), 2)  # both in remove_entry


if __name__ == "__main__":
    unittest.main()
