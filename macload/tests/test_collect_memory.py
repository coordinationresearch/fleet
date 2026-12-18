import json
import os
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
import collect  # noqa: E402


class Memguard(unittest.TestCase):
    """collect.memguard_state is what Fleet's Memory section shows in place of memguard's notifications."""

    def read(self, text):
        with tempfile.TemporaryDirectory() as d:
            path = os.path.join(d, "memguard.json")
            if text is not None:
                with open(path, "w") as f:
                    f.write(text)
            return collect.memguard_state(path)

    @unittest.skipUnless(hasattr(collect, "memguard_state"), "the public copy has no memguard")
    def test_pauses_and_kills(self):
        got = self.read(json.dumps({"paused": {"1": {"at": 50.0}, "2": {"at": 20.0}}, "swap": [],
                                    "kills": [{"at": 5.0, "text": "node at 180 GB in app"}]}))
        self.assertGreater(got.pop("at"), 0)
        self.assertEqual(got, {"paused": 2, "paused_since": 20.0, "kills": [{"at": 5.0, "text": "node at 180 GB in app"}]})
        got = self.read('{"paused": {}}')
        self.assertEqual((got["paused"], got["paused_since"], got["kills"]), (0, None, []))
        for text in (None, "not json", "[]", "{}", '{"paused": {"1": {"at": "unknown"}}}'):
            self.assertIsNone(self.read(text), text)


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
