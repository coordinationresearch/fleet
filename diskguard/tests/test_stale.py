import importlib.util, os, unittest
from unittest import mock

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
spec = importlib.util.spec_from_file_location("disk_guard_stale", os.path.join(HERE, "disk-guard.py"))
dg = importlib.util.module_from_spec(spec)
spec.loader.exec_module(dg)


class Stale(unittest.TestCase):
    """Under the floor, worktrees idle LOW_STALE_HOURS go; above it, STALE_HOURS."""

    def run_at(self, free):
        seen = []
        quiet = {n: mock.DEFAULT for n in ("apply_settings", "watchdog", "cap_tsx_cache", "clear_caches", "prune_mirrors",
                                           "prune_device_support", "drop_idle_worktree_builds", "offload",
                                           "mirror_generations", "write_status", "log")
                 if hasattr(dg, n)}
        with mock.patch.multiple(dg, **quiet) as m, mock.patch.object(dg, "take_lock", lambda: object()), \
                mock.patch.object(dg, "gib_free", lambda: free), mock.patch.object(dg.sys, "argv", ["disk-guard.py"]), \
                mock.patch.object(dg, "prune_agent_worktrees", lambda h: seen.append(h) or 0):
            m["cap_tsx_cache"].return_value = 0
            m["drop_idle_worktree_builds"].return_value = 0
            if "offload" in m:
                m["offload"].return_value = 0
            if "mirror_generations" in m:
                m["mirror_generations"].return_value = 0
            dg.main()
        return seen[0]

    def test_just_under_the_floor_uses_the_short_wait(self):
        self.assertEqual(self.run_at(dg.FLOOR_GIB - 1), dg.LOW_STALE_HOURS)

    def test_above_the_floor_waits_a_day(self):
        self.assertEqual(self.run_at(dg.FLOOR_GIB + 1), dg.STALE_HOURS)


if __name__ == "__main__":
    unittest.main()
