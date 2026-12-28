"""Tests for the small hooks: agent-brief.py, answer-removal-check.py and account-moves.py. Every account here is
invented. Run: /usr/bin/python3 -m unittest discover -s hooks/tests -p 'test_small_hooks.py'"""
import importlib.util
import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
import unittest.mock

HOOKS = os.path.dirname(os.path.dirname(os.path.realpath(__file__)))
# HOME is a folder of its own while these tests run, so no hook here reads or writes the real one.
_home = None


def setUpModule():
    global _home
    _home = unittest.mock.patch.dict(os.environ, {"HOME": tempfile.mkdtemp(prefix="small-hooks-home-")})
    _home.start()


def tearDownModule():
    home = os.environ["HOME"]
    _home.stop()
    shutil.rmtree(home, ignore_errors=True)


def load(name, file):
    spec = importlib.util.spec_from_file_location(name, os.path.join(HOOKS, file))
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def write_json(path, data):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as f:
        json.dump(data, f)


class AgentBrief(unittest.TestCase):
    """Every subagent reads the foreground-wait line."""
    def test_it_adds_the_line_as_subagent_context(self):
        r = subprocess.run([sys.executable, os.path.join(HOOKS, "agent-brief.py")], text=True, capture_output=True,
                           input=json.dumps({"hook_event_name": "SubagentStart", "agent_type": "general-purpose"}),
                           timeout=30)
        out = json.loads(r.stdout)["hookSpecificOutput"]
        self.assertEqual(out["hookEventName"], "SubagentStart")
        self.assertTrue(out["additionalContext"].startswith("Wait on every build, land or timer in the foreground"))
        self.assertIn("a Monitor or background run doesn't count", out["additionalContext"])
        self.assertIn("never SendMessage it your report", out["additionalContext"])



class RemovalCheck(unittest.TestCase):
    def setUp(self):
        self.removal = load("answer_removal_check", "answer-removal-check.py")

    def test_bypass_bash_dialog_is_refused_with_the_fix(self):
        out = self.removal.answer({"tool_name": "Bash", "permission_mode": "bypassPermissions",
                                   "tool_input": {"command": 'for f in ${(f)"$(ls)"}; do rm "$f"; done'}})
        decision = out["hookSpecificOutput"]["decision"]
        self.assertEqual(out["hookSpecificOutput"]["hookEventName"], "PermissionRequest")
        self.assertEqual(decision["behavior"], "deny")
        self.assertIn("while read f", decision["message"])

    def test_other_modes_and_tools_keep_their_dialog(self):
        self.assertIsNone(self.removal.answer({"tool_name": "Bash", "permission_mode": "default"}))
        self.assertIsNone(self.removal.answer({"tool_name": "Bash"}))
        self.assertIsNone(self.removal.answer({"tool_name": "AskUserQuestion", "permission_mode": "bypassPermissions"}))

    def test_the_script_prints_the_decision_and_logs_it(self):
        home = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, home, ignore_errors=True)
        event = {"tool_name": "Bash", "permission_mode": "bypassPermissions", "cwd": "/repo",
                 "tool_input": {"command": "rm $x"}}
        r = subprocess.run([sys.executable, os.path.join(HOOKS, "answer-removal-check.py")],
                           input=json.dumps(event), capture_output=True, text=True,
                           env=dict(os.environ, HOME=home))
        self.assertEqual(json.loads(r.stdout)["hookSpecificOutput"]["decision"]["behavior"], "deny")
        with open(os.path.join(home, ".local/state/removal-check/log.jsonl")) as f:
            self.assertEqual(json.loads(f.readline())["command"], "rm $x")


class AccountMovesProfiles(unittest.TestCase):
    """account-moves.py writes every ordered account pair into the default config and each cswap profile's."""

    A, B, C = "login:a:oa", "login:b:ob", "login:c:oc"

    def setUp(self):
        self.home = tempfile.mkdtemp(prefix="moves-home-")
        self.addCleanup(shutil.rmtree, self.home)
        self.default = os.path.join(self.home, ".claude", ".config.json")
        write_json(self.default, {"knownAccounts": {"a": {"organizations": {"oa": "A"}}},
                                  "approvedAccountMoves": {self.A + ">" + self.B: True}, "theme": "dark"})
        cswap = os.path.join(self.home, ".claude-swap-backup")
        write_json(os.path.join(cswap, "sequence.json"), {"accounts": {
            "1": {"uuid": "b", "organizationUuid": "ob"}, "2": {"uuid": "c", "organizationUuid": "oc"}}})
        self.profile = os.path.join(cswap, "sessions", "1-b_example.com", ".claude.json")
        self.profile_data = {"oauthAccount": {"emailAddress": "b@example.com"}, "mcpServers": {"x": {"command": "y"}},
                             "projects": {"/repo": {"hasTrustDialogAccepted": True}}}
        write_json(self.profile, self.profile_data)
        os.chmod(self.profile, 0o600)
        os.makedirs(os.path.join(cswap, "sessions", "2-c_example.com", "sessions"))  # never launched: no config

    def moves(self, *args):
        r = subprocess.run(["/usr/bin/python3", os.path.join(HOOKS, "account-moves.py"), *args],
                           capture_output=True, text=True, env=dict(os.environ, HOME=self.home))
        self.assertEqual(r.returncode, 0, r.stderr)
        return r.stdout

    def read(self, path):
        with open(path) as f:
            return json.load(f)

    def test_check_counts_per_config_and_changes_nothing(self):
        before = (self.read(self.default), self.read(self.profile))
        self.assertEqual(self.moves("--check"),
                         "default: 5 account moves missing\n1-b_example.com: 6 account moves missing\n")
        self.assertEqual((self.read(self.default), self.read(self.profile)), before)
        self.assertFalse(os.path.exists(os.path.join(self.home, ".claude-swap-backup", "sessions", "2-c_example.com",
                                                     ".claude.json")))

    def test_writes_every_pair_into_the_profile_touching_no_other_key(self):
        self.assertEqual(self.moves(), "approved 11 account moves (default 5, 1-b_example.com 6)\n")
        pairs = {a + ">" + b for a in (self.A, self.B, self.C) for b in (self.A, self.B, self.C) if a != b}
        profile = self.read(self.profile)
        self.assertEqual(set(profile.pop("approvedAccountMoves")), pairs)
        self.assertIs(profile.pop("claudeInChromeDefaultEnabled", False), False)  # Not in the public copy.
        self.assertIs(profile.pop("hasCompletedOnboarding", True), True)  # Nor this.
        self.assertEqual(profile, self.profile_data)
        self.assertEqual(set(self.read(self.default)["approvedAccountMoves"]), pairs)
        self.assertEqual(self.read(self.default)["theme"], "dark")
        self.assertEqual(os.stat(self.profile).st_mode & 0o777, 0o600)
        self.assertEqual(sorted(set(os.listdir(os.path.dirname(self.profile))) - {"plugins"}), [".claude.json"], "no temp file or lock left")
        self.assertFalse(os.path.exists(os.path.join(self.home, ".claude-swap-backup", "sessions", "2-c_example.com",
                                                     ".claude.json")), "a profile with no config is skipped")

    def test_a_second_run_changes_nothing(self):
        self.moves()
        before = os.stat(self.profile).st_mtime_ns, os.stat(self.default).st_mtime_ns
        self.assertEqual(self.moves(), "0 account moves missing\n")
        self.assertEqual((os.stat(self.profile).st_mtime_ns, os.stat(self.default).st_mtime_ns), before)
        self.assertIn("1-b_example.com: 0 account moves missing", self.moves("--check"))



    def test_a_profiles_own_known_accounts_join_the_pairs(self):
        data = dict(self.profile_data, knownAccounts={"d": {"organizations": {"od": "D"}}})
        write_json(self.profile, data)
        self.moves()
        self.assertIn("login:d:od>login:a:oa", self.read(self.default)["approvedAccountMoves"])

    def test_a_fresh_install_keeps_its_config_in_claude_json(self):
        """A Mac set up fresh has ~/.claude.json and no ~/.claude/.config.json."""
        fresh = os.path.join(self.home, ".claude.json")
        os.rename(self.default, fresh)
        self.moves()
        got = self.read(fresh)["approvedAccountMoves"]
        self.assertIn(self.B + ">" + self.C, got)
        self.assertEqual(self.read(fresh)["theme"], "dark")
        self.assertFalse(os.path.exists(self.default))

    def in_process(self):
        moves = load("account_moves_%d" % id(self), "account-moves.py")
        moves.CONFIG, moves.PROFILES = self.default, os.path.dirname(os.path.dirname(self.profile))
        moves.CSWAP = os.path.join(self.home, ".claude-swap-backup", "sequence.json")
        return moves

    def run_in_process(self, moves):
        import contextlib
        import io
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            self.assertEqual(moves.main([]), 0)
        return out.getvalue()

    def test_a_dead_writers_lock_is_taken_over(self):
        lock = self.profile + ".lock"
        os.mkdir(lock)
        os.utime(lock, (os.stat(lock).st_mtime - 60,) * 2)
        self.assertEqual(self.moves(), "approved 11 account moves (default 5, 1-b_example.com 6)\n")
        self.assertEqual(len(self.read(self.profile)["approvedAccountMoves"]), 6)
        self.assertEqual(sorted(set(os.listdir(os.path.dirname(self.profile))) - {"plugins"}), [".claude.json"], "no lock left")

    def test_a_lock_lost_while_held_writes_nothing(self):
        """A run stopped while it held the lock: a writer took it over (or could have) and saved since."""
        lock = self.profile + ".lock"
        moves = self.in_process()
        real_load = moves.load

        def taken_over(path):
            data = real_load(path)
            if path == self.profile and os.path.isdir(lock):
                # The new holder's, made while the old one still exists, so it can't reuse its inode.
                os.mkdir(lock + ".new")
                os.rmdir(lock)
                os.rename(lock + ".new", lock)
                with open(self.profile, "w") as f:
                    json.dump(dict(self.profile_data, theme="saved meanwhile"), f)
            return data

        def stopped(path):
            data = real_load(path)
            if path == self.profile and os.path.isdir(lock):
                os.utime(lock, (os.stat(lock).st_mtime - 20,) * 2)  # still ours, but old enough to be taken
            return data

        for fake in (taken_over, stopped):
            write_json(self.profile, self.profile_data)
            moves.load = fake
            self.assertEqual(self.run_in_process(moves).rstrip().split("; ")[-1], "busy, next run: 1-b_example.com")
            self.assertNotIn("approvedAccountMoves", self.read(self.profile))
            # The new holder's lock stays, and so does an old one of ours, which the next taker takes over as stale:
            # removing it could race that taker and remove the lock it just made.
            self.assertTrue(os.path.isdir(lock), fake.__name__)
            if fake is taken_over:
                self.assertEqual(self.read(self.profile)["theme"], "saved meanwhile")
            os.rmdir(lock)

    def test_one_configs_failure_leaves_the_others(self):
        other = os.path.join(self.home, ".claude-swap-backup", "sessions", "2-c_example.com", ".claude.json")
        write_json(other, {"x": 1})
        from unittest import mock
        moves, real = self.in_process(), os.replace

        def replace(src, dst):
            if dst == self.profile:
                raise OSError(28, "No space left on device")
            return real(src, dst)

        with mock.patch.object(os, "replace", replace):
            line = self.run_in_process(moves)
        self.assertEqual(line, "approved 11 account moves (default 5, 2-c_example.com 6); failed: "
                               "1-b_example.com ([Errno 28] No space left on device)\n")
        self.assertNotIn("approvedAccountMoves", self.read(self.profile))
        self.assertEqual(len(self.read(other)["approvedAccountMoves"]), 6)
        self.assertEqual(sorted(set(os.listdir(os.path.dirname(self.profile))) - {"plugins"}), [".claude.json"], "no temp file or lock")

    def test_a_profile_whose_approvals_arent_a_mapping_is_left_alone(self):
        bad = os.path.join(self.home, ".claude-swap-backup", "sessions", "2-c_example.com", ".claude.json")
        write_json(bad, {"approvedAccountMoves": ["login:a:oa>login:b:ob"], "knownAccounts": ["x"]})
        with open(bad) as f:
            before = f.read()
        self.assertEqual(self.moves(), "approved 11 account moves (default 5, 1-b_example.com 6); failed: "
                                       "2-c_example.com (approvedAccountMoves isn't a mapping)\n")
        with open(bad) as f:
            self.assertEqual(f.read(), before)
        self.assertIn("2-c_example.com: left alone, approvedAccountMoves isn't a mapping", self.moves("--check"))
        write_json(os.path.join(self.home, ".claude-swap-backup", "sequence.json"), {"accounts": [1, 2]})
        self.assertIn("0 account moves missing", self.moves())

    def test_a_null_approval_map_is_written(self):
        write_json(self.profile, dict(self.profile_data, approvedAccountMoves=None))
        self.assertIn("1-b_example.com: 6 account moves missing", self.moves("--check"))
        self.assertEqual(self.moves(), "approved 11 account moves (default 5, 1-b_example.com 6)\n")
        profile = self.read(self.profile)
        self.assertEqual(len(profile.pop("approvedAccountMoves")), 6)
        self.assertIs(profile.pop("claudeInChromeDefaultEnabled", False), False)  # Not in the public copy.
        self.assertIs(profile.pop("hasCompletedOnboarding", True), True)  # Nor this.
        self.assertEqual(profile, self.profile_data)

    def test_an_unreadable_config_is_reported_not_dropped(self):
        with open(self.profile, "w") as f:
            f.write("{not json")
        self.assertIn("1-b_example.com: left alone, unreadable", self.moves("--check"))
        self.assertIn("failed: 1-b_example.com (unreadable)", self.moves())
        with open(self.profile) as f:
            self.assertEqual(f.read(), "{not json")

    def test_a_linked_profile_folder_is_skipped(self):
        outside = tempfile.mkdtemp(prefix="outside-")
        self.addCleanup(shutil.rmtree, outside)
        write_json(os.path.join(outside, ".claude.json"), {"mine": True})
        os.symlink(outside, os.path.join(self.home, ".claude-swap-backup", "sessions", "5-e_example.com"))
        self.assertNotIn("5-e_example.com", self.moves("--check"))
        self.assertNotIn("5-e_example.com", self.moves())
        self.assertEqual(self.read(os.path.join(outside, ".claude.json")), {"mine": True})
        self.assertEqual(os.listdir(outside), [".claude.json"])

    def test_a_held_lock_leaves_that_config_for_the_next_run(self):
        os.mkdir(self.profile + ".lock")
        self.assertEqual(self.moves(), "approved 5 account moves (default 5); busy, next run: 1-b_example.com\n")
        self.assertNotIn("approvedAccountMoves", self.read(self.profile))
        os.rmdir(self.profile + ".lock")
        self.assertEqual(self.moves(), "approved 6 account moves (1-b_example.com 6)\n")


if __name__ == "__main__":
    unittest.main()
