import importlib.util, os, plistlib, tempfile, unittest
from unittest import mock

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
spec = importlib.util.spec_from_file_location("disk_guard_settings", os.path.join(HERE, "disk-guard.py"))
dg = importlib.util.module_from_spec(spec)
spec.loader.exec_module(dg)




class Settings(unittest.TestCase):
    """~/.config/fleet/disk-guard.json, which is optional."""

    def read(self, text):
        with tempfile.TemporaryDirectory() as d:
            path = os.path.join(d, "disk-guard.json")
            with open(path, "w") as f:
                f.write(text)
            return dg.settings(path)

    def keep_globals(self):
        for n in ("FLOOR_GIB", "CACHE_BELOW_GIB", "ALERT_BELOW_GIB", "URGENT_BELOW_GIB", "REPO_GLOBS"):
            p = mock.patch.object(dg, n, getattr(dg, n))
            p.start()
            self.addCleanup(p.stop)

    def test_no_file_means_the_defaults(self):
        self.keep_globals()
        before = (dg.FLOOR_GIB, dg.CACHE_BELOW_GIB, dg.ALERT_BELOW_GIB, dg.URGENT_BELOW_GIB, dg.REPO_GLOBS)
        with mock.patch.object(dg, "CONFIG", "/nonexistent-disk-guard-test"):
            dg.apply_settings()
        self.assertEqual((dg.FLOOR_GIB, dg.CACHE_BELOW_GIB, dg.ALERT_BELOW_GIB, dg.URGENT_BELOW_GIB, dg.REPO_GLOBS), before)

    def test_reads_both(self):
        self.assertEqual(self.read('{"floor_gib": 30, "repos": ["~/work/*"]}'), (30, ["~/work/*"]))
        self.assertEqual(self.read("{}"), (None, None))

    def test_anything_odd_is_refused(self):
        for text in ("", "[]", "{", '{"floor": 30}', '{"floor_gib": "30"}', '{"floor_gib": -1}', '{"floor_gib": true}',
                     '{"floor_gib": NaN}', '{"repos": "~/x"}', '{"repos": ["x"]}', '{"repos": [1]}', '{"repos": [""]}'):
            with self.subTest(text), self.assertRaises(ValueError):
                self.read(text)

    def test_a_low_floor_lowers_the_urgent_line_too(self):
        self.keep_globals()
        with mock.patch.object(dg, "settings", lambda: (5, None)):
            dg.apply_settings()
        self.assertEqual([dg.FLOOR_GIB, dg.CACHE_BELOW_GIB, dg.ALERT_BELOW_GIB, dg.URGENT_BELOW_GIB], [5] * 4)

    def test_a_bad_file_stops_the_run_before_anything_else(self):
        with mock.patch.object(dg, "settings", mock.Mock(side_effect=ValueError("no"))), \
                mock.patch.object(dg, "take_lock") as lock, mock.patch.object(dg.sys, "argv", ["disk-guard.py"]):
            with self.assertRaises(SystemExit):
                dg.main()
        lock.assert_not_called()


if __name__ == "__main__":
    unittest.main()
