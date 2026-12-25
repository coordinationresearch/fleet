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


class CodexGroup(unittest.TestCase):
    """Codex has a group of its own in the Macs popover, as Claude Code does."""
    CWD = "/Users/someone/.paradev/worktrees/app/a-feature"
    BIN = "/Users/someone/.local/lib/node_modules/@openai/codex/vendor/bin/"
    ROWS = [(9100001, 1, "/bin/zsh", "/bin/zsh -l"),
            # ParaDev's wrapper carries the prompt, so words in it must not file the session as background work.
            (9100002, 9100001, "/bin/bash", "/bin/bash /Users/someone/.paradev/bin/codex -c x=y fix the xcodebuild and npm run land"),
            (9100003, 9100002, BIN + "codex", "codex -c x=y fix the xcodebuild"),
            (9100004, 9100003, BIN + "codex-code-mode-host", "codex-code-mode-host"),
            (9100005, 9100003, "/opt/homebrew/bin/node", "node some-mcp"),
            (9100006, 1, "/opt/homebrew/bin/node", "node /opt/homebrew/bin/codex exec look"),
            (9100007, 1, "/bin/bash", "/bin/bash scripts/check.sh codex"),
            (9100008, 9100001, "/opt/homebrew/bin/node", "node node_modules/.bin/vitest run"),
            (9100009, 9100008, BIN + "codex", "codex exec look"),
            # An update replaced its program, so macOS gives no path for it any more (6 of 10 on 2026-12-24).
            (9100010, 9100002, "", BIN + "codex -c x=y fix the xcodebuild")]

    def setUp(self):
        self.table = {}
        for pid, ppid, exe, args in self.ROWS:
            p = collect.Proc(pid, ppid, collect.ME, 0, 50.0, 1024)
            p._exe, p._args, p._cwd = exe, args, self.CWD
            self.table[pid] = p

    def test_its_processes_are_one_group(self):
        group = collect.Grouper(self.table).group
        for pid in (9100002, 9100003, 9100004, 9100006, 9100009, 9100010):
            self.assertEqual(group(pid), ("codex", "Codex"), self.table[pid].args)
        for pid in (9100001, 9100005, 9100007, 9100008):
            self.assertNotEqual(group(pid)[0], "codex", self.table[pid].args)

    def test_stop_never_reaches_one(self):
        kids = collect.children_map(self.table)
        self.assertIn("Codex", collect.stop_refusal(self.table, kids, self.table[9100008], set()))
        del self.table[9100009]
        self.assertIsNone(collect.stop_refusal(self.table, collect.children_map(self.table), self.table[9100008], set()))


if __name__ == "__main__":
    unittest.main()
