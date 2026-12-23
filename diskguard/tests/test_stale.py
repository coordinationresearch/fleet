import importlib.util, os, unittest
from unittest import mock

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
spec = importlib.util.spec_from_file_location("disk_guard_stale", os.path.join(HERE, "disk-guard.py"))
dg = importlib.util.module_from_spec(spec)
spec.loader.exec_module(dg)


class Stale(unittest.TestCase):
    """Under the floor, worktrees idle LOW_STALE_HOURS go; above it, STALE_HOURS."""

    def run_at(self, free, calls=None):
        seen = []
        quiet = {n: mock.DEFAULT for n in ("apply_settings", "watchdog", "cap_tsx_cache", "clear_caches", "prune_mirrors",
                                           "prune_device_support", "drop_idle_worktree_builds", "offload",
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

    def test_urgently_low_thins_snapshots_before_the_worktree_pass(self):
        # 2026-12-20: Atlas at 4 GiB while a run spent 28 minutes on worktrees a snapshot kept.
        calls = []
        self.run_at(dg.URGENT_BELOW_GIB - 1, calls)
        # 2026-12-22: and at under 1 GiB, 3-hour runs ended in the worktree pass with 9.8 GiB of idle mirrors left.
        # 2026-12-22: apps' leftover launch copies go first, at any free space, so the thin frees what a snapshot kept.
        # 2026-12-22: and dead Claude Code sessions' temp folders right after them.
        self.assertEqual(calls[:6], ["clones", "claude", "thin", ("mirrors", dg.PRUNE_DAYS_URGENT), "caches", "tsx"])
        calls.clear()
        self.run_at(dg.URGENT_BELOW_GIB + 1, calls)
        self.assertEqual(calls[:3], ["clones", "claude", "tsx"])
        calls.clear()
        self.run_at(dg.FLOOR_GIB + 1, calls)
        self.assertEqual(calls[0], "clones")

    def test_a_thin_that_clears_the_floor_keeps_the_day_long_wait(self):
        free = [dg.URGENT_BELOW_GIB - 1]
        with mock.patch.object(dg, "thin_snapshots", lambda: free.__setitem__(0, dg.FLOOR_GIB + 1)):
            seen = []
            quiet = {n: mock.DEFAULT for n in ("apply_settings", "watchdog", "cap_tsx_cache", "clear_caches",
                                               "prune_mirrors", "prune_device_support", "drop_idle_worktree_builds",
                                               "offload", "mirror_generations", "write_status", "log",
                                               "prune_simulators", "exclude_build_output", "prune_code_sign_clones",
                                               "prune_claude_tmp")
                     if hasattr(dg, n)}
            with mock.patch.multiple(dg, **quiet) as m, mock.patch.object(dg, "take_lock", lambda: object()), \
                    mock.patch.object(dg, "gib_free", lambda: free[0]), \
                    mock.patch.object(dg.sys, "argv", ["disk-guard.py"]), \
                    mock.patch.object(dg, "prune_agent_worktrees", lambda h: seen.append(h) or 0):
                for n, v in (("cap_tsx_cache", 0), ("prune_code_sign_clones", 0), ("prune_claude_tmp", 0), ("drop_idle_worktree_builds", 0), ("offload", 0),
                             ("mirror_generations", 0), ("prune_simulators", (0, 0)),
                             ("exclude_build_output", 0)):
                    if n in m:
                        m[n].return_value = v
                dg.main()
        self.assertEqual(seen[0], dg.STALE_HOURS)

    def test_above_the_floor_waits_a_day(self):
        self.assertEqual(self.run_at(dg.FLOOR_GIB + 1), dg.STALE_HOURS)


if __name__ == "__main__":
    unittest.main()
