import importlib.util, os, unittest
from unittest import mock

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
spec = importlib.util.spec_from_file_location("disk_guard_stale", os.path.join(HERE, "disk-guard.py"))
dg = importlib.util.module_from_spec(spec)
spec.loader.exec_module(dg)


class Stale(unittest.TestCase):
    """Under the floor, worktrees idle LOW_STALE_HOURS go; above it, STALE_HOURS."""

    def setUp(self):
        # These tests run main() with DRY off. On 2026-12-27 one that lacked a stub for a new step ran that step on
        # Atlas's real worktrees, so no step finds a repo from here, stubbed or not.
        p = mock.patch.object(dg, "REPO_GLOBS", [])
        p.start()
        self.addCleanup(p.stop)

    def run_at(self, free, calls=None):
        seen = []
        quiet = {n: mock.DEFAULT for n in ("apply_settings", "watchdog", "cap_tsx_cache", "clear_caches", "prune_mirrors",
                                           "prune_device_support", "drop_idle_worktree_builds",
                                           "drop_idle_xcode_builds", "offload",
                                           "mirror_generations", "write_status", "log", "thin_snapshots",
                                           "prune_simulators", "exclude_build_output",
                                           "prune_code_sign_clones", "prune_claude_tmp")
                 if hasattr(dg, n)}
        with mock.patch.multiple(dg, **quiet) as m, mock.patch.object(dg, "take_lock", lambda: object()), \
                mock.patch.object(dg, "gib_free", lambda: free), mock.patch.object(dg.sys, "argv", ["disk-guard.py"]), \
                mock.patch.object(dg, "prune_agent_worktrees", lambda h: seen.append(h) or 0):
            m["cap_tsx_cache"].return_value = 0
            m["prune_code_sign_clones"].return_value = 0
            m["prune_claude_tmp"].return_value = 0
            if calls is not None:
                m["prune_code_sign_clones"].side_effect = lambda: calls.append("clones") or 0
                m["prune_claude_tmp"].side_effect = lambda: calls.append("claude") or 0
                m["thin_snapshots"].side_effect = lambda: calls.append("thin")
                m["cap_tsx_cache"].side_effect = lambda: calls.append("tsx") or 0
                m["clear_caches"].side_effect = lambda: calls.append("caches")
                if "prune_mirrors" in m:
                    m["prune_mirrors"].side_effect = lambda days: calls.append(("mirrors", days))
            if "prune_simulators" in m:
                m["prune_simulators"].return_value = (0, 0)
            m["drop_idle_worktree_builds"].return_value = 0
            if "drop_idle_xcode_builds" in m:
                m["drop_idle_xcode_builds"].return_value = 0
                if calls is not None:
                    m["drop_idle_xcode_builds"].side_effect = lambda: calls.append("xcode") or 0
            if calls is not None:
                m["drop_idle_worktree_builds"].side_effect = lambda: calls.append("builds") or 0
            if "exclude_build_output" in m:  # it walks the real checkouts: 624 s of the gate on 2026-12-22
                m["exclude_build_output"].return_value = 0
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
