import json
import os
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
import collect  # noqa: E402


class Placements(unittest.TestCase):
    """collect.placements sums heavy's last hour for Fleet's Macs popover (2026-11-23)."""

    def write(self, d, rows):
        path = os.path.join(d, "p.jsonl")
        with open(path, "w") as f:
            for r in rows:
                f.write((r if isinstance(r, str) else json.dumps(r)) + "\n")
        return path

    def test_counts_the_last_hour(self):
        now = 10_000
        rows = [{"t": now - 4000, "where": "here", "linux": True},             # over an hour ago
                {"t": now - 50, "where": "here", "linux": True, "cmd": "npm run types", "project": "notes",
                 "peak_mb": 2189},
                {"t": now - 40, "where": "here", "linux": False},
                {"t": now - 30, "where": "there", "linux": True},
                {"t": now - 20, "where": "cloud", "linux": True},
                "not json", {"where": "here"}]
        with tempfile.TemporaryDirectory() as d:
            out = collect.placements(now=now, path=self.write(d, rows))
        self.assertEqual({k: out[k] for k in ("here", "there", "cloud", "here_linux", "there_linux")},
                         {"here": 2, "there": 1, "cloud": 1, "here_linux": 1, "there_linux": 1})
        self.assertEqual(out["linux_here"], [{"cmd": "npm run types", "project": "notes", "peak_mb": 2189,
                                              "t": now - 50}])

    def test_no_log_is_none(self):
        self.assertIsNone(collect.placements(path="/nonexistent/placements.jsonl"))


class Memory(unittest.TestCase):
    def test_own_footprint_and_pressure_read(self):
        self.assertGreater(collect.footprint(os.getpid()), 1_000_000)
        self.assertIn(collect.pressure(), (1, 2, 4))


if __name__ == "__main__":
    unittest.main()
