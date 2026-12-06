import importlib.util, os, shutil, tempfile, unittest

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
spec = importlib.util.spec_from_file_location("disk_guard", os.path.join(HERE, "disk-guard.py"))
dg = importlib.util.module_from_spec(spec)
spec.loader.exec_module(dg)


class TsxCache(unittest.TestCase):
    """tsx's transform cache is moved aside past TSX_CAP entries and the moved copies deleted."""

    def setUp(self):
        self.tmp = os.path.realpath(tempfile.mkdtemp())
        self.cache = os.path.join(self.tmp, f"tsx-{os.getuid()}")
        os.mkdir(self.cache)
        self.saved = (dg.TSX_CAP, dg.DRY, dg.log)
        dg.TSX_CAP, dg.DRY, dg.log = 5, False, (lambda *a, **k: None)

    def tearDown(self):
        dg.TSX_CAP, dg.DRY, dg.log = self.saved
        shutil.rmtree(self.tmp, ignore_errors=True)

    def fill(self, n):
        for i in range(n):
            open(os.path.join(self.cache, f"{i}-entry"), "w").close()

    def test_under_the_cap_stays(self):
        self.fill(5)
        self.assertEqual(dg.cap_tsx_cache(self.tmp), 5)
        self.assertEqual(len(os.listdir(self.cache)), 5)

    def test_over_the_cap_moves_aside_and_deletes(self):
        self.fill(6)
        self.assertGreater(dg.cap_tsx_cache(self.tmp), dg.TSX_CAP)
        self.assertFalse(os.path.exists(self.cache))  # tsx makes a fresh one on its next run
        self.assertEqual(os.listdir(self.tmp), [])

    def test_an_earlier_aside_copy_goes(self):
        old = self.cache + dg.TSX_ASIDE + "1700000000"
        os.mkdir(old)
        open(os.path.join(old, "x"), "w").close()
        self.fill(1)
        dg.cap_tsx_cache(self.tmp)
        self.assertEqual(os.listdir(self.tmp), [os.path.basename(self.cache)])

    def test_another_users_cache_and_other_entries_stay(self):
        other = os.path.join(self.tmp, "tsx-999999" + dg.TSX_ASIDE + "1")
        keep = os.path.join(self.tmp, "tsx-something-else")
        os.mkdir(other); os.mkdir(keep)
        self.fill(6)
        dg.cap_tsx_cache(self.tmp)
        self.assertEqual(sorted(os.listdir(self.tmp)), sorted([os.path.basename(other), os.path.basename(keep)]))

    def test_dry_run_moves_nothing(self):
        dg.DRY = True
        self.fill(6)
        dg.cap_tsx_cache(self.tmp)
        self.assertEqual(len(os.listdir(self.cache)), 6)

    def test_no_cache(self):
        os.rmdir(self.cache)
        self.assertIsNone(dg.cap_tsx_cache(self.tmp))


if __name__ == "__main__":
    unittest.main()
