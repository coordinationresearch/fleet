"""Tests for the stage hook that hold in the public copy too. Every name here is invented.

Run: /usr/bin/python3 -m unittest discover -s hooks/tests -p 'test_stage_public.py'
STAGE_HOOK names another copy of session-stage.py to test (test_public_hooks.py runs these against the export).
"""
import importlib.util
import io
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
import unittest
import warnings
from unittest.mock import patch

HOOKS = os.path.dirname(os.path.dirname(os.path.realpath(__file__)))
HOOK = os.environ.get("STAGE_HOOK") or os.path.join(HOOKS, "session-stage.py")
RULES = ["format", "waker", "timers", "verify", "mock", "checkin"]
FOLDERED = "Gardenia"

# The hook reads HOME and its config at import, so both are set while it loads and put back after: other test files
# in the same run start hooks with this process's environment.
HOME = tempfile.mkdtemp(prefix="stage-public-home-")
CONFIG = os.path.join(HOME, "stage.json")
with open(CONFIG, "w") as f:
    json.dump({"folders": [FOLDERED], "rules": RULES, "rename": False, "archive": None}, f)
with patch.dict(os.environ, {"HOME": HOME, "STAGE_CONFIG": CONFIG}):
    spec = importlib.util.spec_from_file_location("stage_public", HOOK)
    stage = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(stage)
_home = patch.dict(os.environ, {"HOME": HOME})


def setUpModule():
    _home.start()  # Nothing the hook reads from ~ while it runs comes from the real home.


def tearDownModule():
    _home.stop()
    shutil.rmtree(HOME, ignore_errors=True)

WS = "a1b2c3d4-0000-4000-8000-000000000001"


def clock_in(minutes):
    """A Running line's clock time `minutes` from now, as an agent writes it."""
    return time.strftime("%-I:%M", time.localtime(time.time() + minutes * 60))


def transcript(*rows):
    f = tempfile.NamedTemporaryFile("w", suffix=".jsonl", delete=False, dir=HOME)
    for row in rows:
        f.write(json.dumps(row) + "\n")
    f.close()
    return f.name


def tool_use(name, inp, uid="tu1", ts="2030-01-01T00:00:00Z"):
    return {"type": "assistant", "timestamp": ts, "cwd": "/w",
            "message": {"content": [{"type": "tool_use", "id": uid, "name": name, "input": inp}]}}


def tool_result(uid, text):
    return {"type": "user", "message": {"content": [{"type": "tool_result", "tool_use_id": uid, "content": text}]}}


class Config(unittest.TestCase):
    def write(self, data):
        path = os.path.join(tempfile.mkdtemp(dir=HOME), "stage.json")
        with open(path, "w") as f:
            f.write(data if isinstance(data, str) else json.dumps(data))
        return path

    def test_the_six_rules(self):
        self.assertEqual(list(stage.RULES_ALL), RULES)

    def test_a_missing_file_reads_as_the_default(self):
        self.assertEqual(stage.load_config(os.path.join(HOME, "nothing.json")), stage.CONFIG_DEFAULT)

    def test_a_broken_file_reads_as_the_default(self):
        self.assertEqual(stage.load_config(self.write("{not json")), stage.CONFIG_DEFAULT)
        self.assertEqual(stage.load_config(self.write([1, 2])), stage.CONFIG_DEFAULT)

    def test_a_key_of_the_wrong_type_keeps_its_default(self):
        got = stage.load_config(self.write({"folders": "Gardenia", "rules": [1], "rename": "no", "archive": 3}))
        self.assertEqual(got, stage.CONFIG_DEFAULT)

    def test_an_archive_path_that_cannot_be_a_path(self):
        self.assertEqual(stage.load_config(self.write({"archive": "~nobody\u0000/log"}))["archive"],
                         stage.CONFIG_DEFAULT["archive"])

    def test_an_archive_that_is_not_absolute_falls_back(self):
        self.assertIsNone(stage.archive_path("~nobody-here-at-all/log"))
        self.assertIsNone(stage.archive_path("logs/stage"))
        self.assertEqual(stage.archive_path("/var/tmp/stage-log"), "/var/tmp/stage-log")

    def test_each_key_overrides(self):
        got = stage.load_config(self.write({"folders": ["Orchard"], "rules": ["format"], "rename": False,
                                            "archive": None}))
        self.assertEqual(got, {"folders": ["Orchard"], "rules": ["format"], "rename": False, "archive": None})

    def test_folders_all_files_every_project(self):
        self.assertEqual(stage.load_config(self.write({"folders": "all"}))["folders"], "all")
        saved = stage.FOLDERED
        try:
            stage.FOLDERED = stage.ALL
            self.assertTrue(stage.in_folders({"projectName": "Orchard", "tags": ""}))
            self.assertFalse(stage.in_folders({"projectName": "Orchard", "tags": "📌 pinned"}))
        finally:
            stage.FOLDERED = saved

    def test_the_test_config_loaded(self):
        self.assertEqual(stage.FOLDERED, {FOLDERED})
        self.assertEqual(stage.RULES, set(RULES))
        self.assertIsNone(stage.ARCHIVE)

    def test_no_rename_asks_no_model(self):
        with patch.object(stage.subprocess, "run") as run:
            self.assertEqual(stage.haiku("name this"), "")
        run.assert_not_called()


class Openings(unittest.TestCase):
    def test_each_opening_files_its_stage(self):
        for line, want in (("Grill: answer Q1 to Q3, or say yes.", stage.GRILL),
                           ("Quick: merge the parser fix? Say yes.", stage.QUICK),
                           ("Review: the settings page is up.", stage.REVIEW),
                           ("Peek until 3:10: the draft page is up.", stage.PEEK),
                           ("Running until 3:10: tests run.", stage.RUN),
                           ("Scheduled until tomorrow 9:00 AM: check the nightly.", stage.SCHEDULED),
                           ("Done: the parser fix is merged.", stage.DONE)):
            self.assertEqual(stage.stage_of(line), want, line)
            self.assertTrue(stage.opened(line), line)

    def test_a_park_asks_him_so_it_files_as_quick(self):
        for word in ("Parked", "Later"):
            self.assertEqual(stage.stage_of(f"{word}: park the export until you say."), stage.QUICK)
            self.assertTrue(stage.opened(f"{word}: park the export until you say."))

    def test_the_older_name_of_a_folder_reads_as_the_new_one(self):
        with patch.object(stage, "FOLDERED", stage.ALL):
            self.assertEqual(stage.stage_now({"tags": "💤 later", "name": "🧪 Sample"}, None), stage.LATER.lower())
        self.assertIn("Parked", stage.LATER)

    def test_prose_has_no_opening(self):
        for line in ("The parser fix is merged.", "Running vs. waiting on a face: which?"):
            self.assertFalse(stage.opened(line), line)

    def test_a_running_time(self):
        self.assertEqual(stage.eta_problem("Running: tests run."), "it names no time")
        self.assertIsNone(stage.eta_problem(f"Running until {clock_in(60)}: tests run."))
        self.assertIn("already passed", stage.eta_problem(f"Running until {clock_in(-60)}: tests run."))
        self.assertIsNone(stage.eta_problem(f"Running until {clock_in(-60)} tomorrow: the overnight run."))

    def test_marks(self):
        self.assertEqual(stage.split_mark("🚨 ✋ 🔧 Fix login"), ("urgent", "✋ 🔧 Fix login"))
        self.assertEqual(stage.split_mark("✋ ⭐ 🔧 Fix login"), ("high", "✋ 🔧 Fix login"))
        self.assertEqual(stage.split_mark("🔧 Fix login"), (None, "🔧 Fix login"))

    def test_whose_prompt(self):
        self.assertTrue(stage.owners("fix the login bug"))
        self.assertFalse(stage.owners("<task-notification>done</task-notification>"))
        self.assertFalse(stage.owners("This session is being continued from a previous conversation."))
        self.assertFalse(stage.owners(""))

    def test_folders(self):
        ws = {"projectName": FOLDERED, "tags": ""}
        self.assertTrue(stage.in_folders(ws))
        self.assertTrue(stage.in_folders(dict(ws, tags="✋ quick")))
        self.assertFalse(stage.in_folders(dict(ws, tags="📌 pinned")), "a folder he made is his")
        self.assertFalse(stage.in_folders({"projectName": "Orchard", "tags": ""}))


class Shape(unittest.TestCase):
    def test_a_grill_out_of_format(self):
        self.assertIn("round format", stage.shape_problem("Grill: which parser, and which cache?", "x"))
        text = "❓ **Q1** - **Parser**: which?\n➡️ the fast one\n---\n❓ **Q2** - **Cache**: which?\n➡️ disk"
        self.assertIsNone(stage.shape_problem("Grill: answer Q1 and Q2, or say yes.", text))

    def test_a_long_quick(self):
        line = "Quick: the parser is done. It passed. Merge it now? Say yes."
        self.assertIn("2 sentences", stage.shape_problem(line, line))

    def test_a_choice_with_no_pick(self):
        line = "Quick: SQLite or Postgres for the cache?"
        self.assertIn("recommendation", stage.shape_problem(line, line))
        self.assertIsNone(stage.shape_problem(line, "- I'd pick SQLite: one file.\n\n" + line))

    def test_a_one_question_grill(self):
        text = "❓ **Q1** - **Parser**: which?\n➡️ the fast one"
        self.assertEqual(stage.ending_problem("Grill: answer Q1, or say yes.", text)[0], "one question")

    def test_a_done_that_asks_or_waits(self):
        line = "Done: the parser fix is merged, tell me if you want the docs too."
        self.assertEqual(stage.ending_problem(line, line)[0], "asks")
        line = "Done: the release waits on the build."
        self.assertEqual(stage.ending_problem(line, line)[0], "waits")
        line = "Done: the parser fix is merged."
        self.assertIsNone(stage.ending_problem(line, line))

    def test_a_quick_that_hands_him_a_step(self):
        line = "Quick: run these commands and paste the output?"
        self.assertEqual(stage.ending_problem(line, line)[0], "his step")


class SendBack(unittest.TestCase):
    """The Stop hook itself, as Claude Code runs it."""

    def setUp(self):
        self.home = tempfile.mkdtemp(dir=HOME)
        os.makedirs(os.path.join(self.home, ".local/state/session-stage"))
        # A ParaDev CLI that knows no workspace, so the forked child files nothing and ends at once.
        bin_dir = os.path.join(self.home, ".superset/bin")
        os.makedirs(bin_dir)
        with open(os.path.join(bin_dir, "paradev"), "w") as f:
            f.write("#!/bin/sh\necho '[]'\n")
        os.chmod(os.path.join(bin_dir, "paradev"), 0o755)
        self.addCleanup(shutil.rmtree, self.home, True)

    def stop(self, line, text="The parser fix is in.", retry=False, rules=RULES, transcript_path=None, kind="stop",
             entrypoint="cli", ws=WS):
        config = os.path.join(self.home, "stage.json")
        with open(config, "w") as f:
            json.dump({"folders": [FOLDERED], "rules": rules, "rename": False, "archive": None}, f)
        env = {"HOME": self.home, "PATH": "/usr/bin:/bin", "STAGE_CONFIG": config, "SUPERSET_TERMINAL_ID": "term-1",
               "CLAUDE_CODE_ENTRYPOINT": entrypoint}
        if ws:
            env["SUPERSET_WORKSPACE_ID"] = ws
        if os.environ.get("TZ"):  # clock_in reads this process's clock, so the hook must run on it too.
            env["TZ"] = os.environ["TZ"]
        event = {"last_assistant_message": f"{text}\n\n{line}"}
        if retry:
            event["stop_hook_active"] = True
        if transcript_path:
            event["transcript_path"] = transcript_path
        out = subprocess.run([sys.executable, HOOK, kind], env=env, input=json.dumps(event), text=True,
                             capture_output=True, timeout=60)
        self.assertEqual(out.returncode, 0, out.stderr[-600:])
        return json.loads(out.stdout)["reason"] if out.stdout.strip() else None

    def test_no_opening_goes_back_once(self):
        self.assertIn("none of the openings", self.stop("The parser fix is in."))
        self.assertIsNone(self.stop("The parser fix is in.", retry=True), "the retry stands")
        self.assertIsNone(self.stop("The parser fix is in."), "once per 30 minutes")

    def test_a_standby_line_goes_back(self):
        self.assertIsNotNone(self.stop("Standby: asleep until the next wake."))

    def test_the_format_rule_off(self):
        self.assertIsNone(self.stop("The parser fix is in.", rules=["waker"]))
        self.assertIsNone(self.stop("Quick: the parser is done. It passed. Merge it now? Say yes.", rules=["waker"]))

    def test_a_long_quick_goes_back(self):
        self.assertIn("2 sentences", self.stop("Quick: the parser is done. It passed. Merge it now? Say yes."))

    def test_a_done_that_asks_goes_back(self):
        self.assertIn("wrong section", self.stop("Done: merged, tell me if you want the docs too."))

    def test_running_with_no_time(self):
        self.assertIn("names no time", self.stop("Running: the tests run."))
        self.assertIsNone(self.stop("Running: the tests run.", rules=["format"]))

    def test_scheduled_wants_a_time_and_a_timer(self):
        self.assertIn("names no time", self.stop("Scheduled: the nightly."))

    def test_running_on_a_time_already_past(self):
        self.assertIn("already passed", self.stop(f"Running until {clock_in(-60)}: the tests run."))

    def test_running_with_no_timer(self):
        path = transcript(tool_use("Bash", {"command": "make test"}), tool_result("tu1", "ok"))
        line = f"Running until {clock_in(60)}: the tests run."
        self.assertIn("no timer is running", self.stop(line, transcript_path=path))
        for marker in os.listdir(os.path.join(self.home, ".local/state/session-stage")):  # Once per 30 minutes.
            os.unlink(os.path.join(self.home, ".local/state/session-stage", marker))
        self.assertIn("no timer is running", self.stop("Scheduled until tomorrow 9:00 AM: the nightly.", transcript_path=path))
        self.assertIsNone(self.stop(line, transcript_path=path, rules=["format"]))

    def test_running_with_a_timer(self):
        path = transcript(tool_use("Bash", {"command": "end=$(( $(date +%s) + 3600 )); until [ $(date +%s) -ge $end ];"
                                                       " do sleep 20; done", "run_in_background": True}),
                          tool_result("tu1", "Command running in background with ID: b1. Output is being written"))
        self.assertIsNone(self.stop(f"Running until {clock_in(60)}: the tests run.", transcript_path=path))

    def test_a_timer_left_under_done(self):
        path = transcript(tool_use("Bash", {"command": "sleep 1800", "run_in_background": True}),
                          tool_result("tu1", "Command running in background with ID: b1. Output is being written"))
        self.assertIn("TaskStop", self.stop("Done: the parser fix is merged.", transcript_path=path))
        self.assertIsNone(self.stop("Done: the parser fix is merged.", transcript_path=path, retry=True))

    def test_the_timers_rule_off(self):
        path = transcript(tool_use("Bash", {"command": "sleep 1800", "run_in_background": True}),
                          tool_result("tu1", "Command running in background with ID: b1. Output is being written"))
        self.assertIsNone(self.stop("Done: the parser fix is merged.", transcript_path=path,
                                    rules=["format", "waker", "verify", "mock", "checkin"]))

    def test_ui_edits_with_no_verify_page(self):
        path = transcript(tool_use("Edit", {"file_path": "/w/App/Sidebar.swift", "old_string": "a", "new_string": "b"}))
        self.assertIn("Verify page", self.stop("Done: the sidebar is narrower.", transcript_path=path))

    def test_an_unverified_line_or_the_rule_off(self):
        path = transcript(tool_use("Edit", {"file_path": "/w/App/Sidebar.swift", "old_string": "a", "new_string": "b"}))
        text = "Unverified: the sidebar width, needs a window fixture"
        self.assertIn("again on `Review:`",
                      self.stop("Done: the sidebar is narrower.", transcript_path=path, text=text))
        self.assertIsNone(self.stop("Review: is the sidebar narrow enough?", transcript_path=path, text=text))
        self.assertIn("Verify page", self.stop("Done: the sidebar is narrower.", transcript_path=path, text="Unverified: none"),
                      "it names nothing, so it doesn't stand in for the page")
        self.assertIsNone(self.stop("Done: the sidebar is narrower.", transcript_path=path,
                                    rules=["format", "waker", "timers", "mock", "checkin"]))

    def test_a_test_file_is_not_ui(self):
        path = transcript(tool_use("Edit", {"file_path": "/w/Tests/SidebarTests.swift", "old_string": "a",
                                            "new_string": "b"}))
        self.assertIsNone(self.stop("Done: the sidebar test passes.", transcript_path=path))

    def test_a_visual_question_with_no_mock(self):
        path = transcript({"type": "user", "timestamp": "2030-01-01T00:00:00Z",
                           "message": {"content": "make the sidebar nicer"}})
        line = "Quick: should the sidebar icons be blue or gray, with rounded borders? I'd pick blue, say yes."
        self.assertIn("mock", self.stop(line, transcript_path=path))
        self.assertIsNone(self.stop(line, transcript_path=path, text="No mock: both colors are already live."),
                          "a No mock line answers it")

    def test_the_mock_rule_off(self):
        path = transcript({"type": "user", "timestamp": "2030-01-01T00:00:00Z",
                           "message": {"content": "make the sidebar nicer"}})
        line = "Quick: should the sidebar icons be blue or gray, with rounded borders? I'd pick blue, say yes."
        self.assertIsNone(self.stop(line, transcript_path=path, rules=["format", "waker", "timers", "verify"]))

    def test_a_headless_session_is_left_alone(self):
        self.assertIsNone(self.stop("The parser fix is in.", entrypoint="sdk-cli"))

    def test_outside_a_workspace_nothing_happens(self):
        self.assertIsNone(self.stop("The parser fix is in.", ws=None))
        self.assertEqual(os.listdir(os.path.join(self.home, ".local/state/session-stage")), [])


class CheckIn(unittest.TestCase):
    def setUp(self):
        self.saved = stage.STATE
        stage.STATE = tempfile.mkdtemp(dir=HOME)
        self.now = time.time()

    def tearDown(self):
        shutil.rmtree(stage.STATE, True)
        stage.STATE = self.saved

    def test_a_long_run_checks_in_while_he_is_around(self):
        line = f"Running until {clock_in(60)}: the migration runs."
        with patch.object(stage, "owner_around", return_value=True), \
                patch.object(stage, "owner_time", return_value=self.now - 7 * 3600):
            self.assertIn("last wrote to this session", stage.checkin_reason(WS, {}, line, None, self.now))
        with patch.object(stage, "owner_around", return_value=False), \
                patch.object(stage, "owner_time", return_value=self.now - 7 * 3600):
            self.assertIsNone(stage.checkin_reason(WS, {}, line, None, self.now), "only while he's around")
        with patch.object(stage, "owner_around", return_value=True), \
                patch.object(stage, "owner_time", return_value=self.now - 3600):
            self.assertIsNone(stage.checkin_reason(WS, {}, line, None, self.now), "he wrote an hour ago")


class Filing(unittest.TestCase):
    """apply(), the forked child's work, with the ParaDev CLI faked."""

    def setUp(self):
        self.saved = {k: getattr(stage, k) for k in ("STATE", "cli", "MOVE_WAITS", "log")}
        stage.STATE = tempfile.mkdtemp(dir=HOME)
        stage.MOVE_WAITS = {}
        stage.log = lambda msg: None
        self.now = time.time()
        warnings.simplefilter("ignore", ResourceWarning)  # The hook leaves its lock open for the process's life.

    def tearDown(self):
        temp = stage.STATE
        for k, v in self.saved.items():
            setattr(stage, k, v)
        shutil.rmtree(temp, True)

    def fake(self, name, project="Orchard", tags=""):
        ws = {"id": WS, "name": name, "tags": tags, "projectName": project, "worktreePath": "/w", "hostId": "h"}

        def cli(*args):
            if args[:2] == ("ws", "list"):
                return [dict(ws)]
            if args[:2] == ("ws", "get"):
                return dict(ws)
            if args[:2] == ("ws", "update"):
                a = list(args)
                if "--tag" in a:
                    ws["tags"] = a[a.index("--tag") + 1].lower()
                if "--clear-tags" in a:
                    ws["tags"] = ""
                if "--name" in a:
                    ws["name"] = a[a.index("--name") + 1]
            return None
        stage.cli = cli
        return ws

    def test_an_icon_before_the_name_outside_the_folders(self):
        ws = self.fake("🔧 Fix login")
        stage.apply(WS, "stop", "Quick: merge the fix? Say yes.", self.now)
        self.assertTrue(ws["name"].startswith("✋ 🔧 Fix login"), ws["name"])

    def test_the_tag_after_the_name(self):
        self.assertEqual(stage.name_tag({"waiting_since": self.now - 30 * 60}, self.now), "⏳ 30m")
        self.assertEqual(stage.name_tag({"waiting_since": self.now}, self.now), "⏳ 0m", "a turn that just ended has a time")
        self.assertEqual(stage.name_tag({"due_at": self.now + 15 * 60, "done": "3:30"}, self.now), "🟢 15m · done ~3:30")
        self.assertEqual(stage.name_tag({"due_at": self.now - 10 * 60}, self.now), "🔴 10m late")
        self.assertEqual(stage.name_tag({"limit": True}, self.now), stage.LIMIT_TAG)

    def test_a_folder_in_a_listed_project(self):
        ws = self.fake("🔧 Fix login", project=FOLDERED)
        stage.apply(WS, "stop", "Review: the login page is up.", self.now)
        self.assertEqual(ws["tags"], "👀 review")
        self.assertFalse(ws["name"].startswith("👀"), ws["name"])

    def test_his_prompt_runs_it(self):
        ws = self.fake("✋ 🔧 Fix login")
        stage.apply(WS, "submit", "", self.now, prompt="yes, merge it")
        self.assertTrue(ws["name"].startswith("🏃 🔧 Fix login"), ws["name"])

    def test_a_running_line_counts_down(self):
        ws = self.fake("🔧 Fix login")
        stage.apply(WS, "stop", f"Running until {clock_in(40)}: the tests run.", self.now)
        self.assertTrue(ws["name"].startswith("🏃 "), ws["name"])
        self.assertIn("🟢", ws["name"])

    def test_only_a_failure_or_a_dialog_waits_to_settle(self):
        stage.MOVE_WAITS = self.saved["MOVE_WAITS"]
        waits = {}
        for at, kind in enumerate(("submit", "stop", "failed", "blocked")):
            ws = self.fake("💤 🔧 Fix login" if kind == "submit" else "🏃 🔧 Fix login")
            if kind == "blocked":
                open(os.path.join(stage.STATE, WS + ".blocked"), "w").close()
            with patch.object(stage.time, "sleep") as slept:
                stage.apply(WS, kind, "Done: the login fix is merged." if kind == "stop" else "", self.now + at,
                            prompt="yes, merge it")
            waits[kind] = max((call.args[0] for call in slept.call_args_list), default=0)
        self.assertEqual(waits, {"submit": 0, "stop": 0, "failed": 5, "blocked": 1.5})

    def test_done(self):
        ws = self.fake("🔧 Fix login")
        stage.apply(WS, "stop", "Done: the login fix is merged.", self.now)
        self.assertTrue(ws["name"].startswith("✅ 🔧 Fix login"), ws["name"])

    def test_a_page_turns_done_into_review(self):
        ws = self.fake("🔧 Fix login")
        stage.apply(WS, "stop", "Done: the login fix is merged.", self.now, look=True)
        self.assertTrue(ws["name"].startswith("👀 "), ws["name"])

    def test_a_dialog_waits_on_him(self):
        ws = self.fake("🏃 🔧 Fix login")
        with open(os.path.join(stage.STATE, WS + ".blocked"), "w") as f:  # What the hook's main() writes first.
            json.dump(["Bash"], f)
        stage.apply(WS, "blocked", "", self.now)
        self.assertTrue(ws["name"].startswith("✋ "), ws["name"])

    def test_a_usage_limit_is_tagged(self):
        ws = self.fake("🏃 🔧 Fix login")
        stage.apply(WS, "failed", stage.USAGE_LIMIT, self.now)
        self.assertIn(stage.LIMIT_TAG, ws["name"])

    def test_a_mark_stays_before_the_icon(self):
        ws = self.fake("🚨 🏃 🔧 Fix login")
        stage.apply(WS, "stop", "Done: the login fix is merged.", self.now)
        self.assertTrue(ws["name"].startswith("🚨 ✅ 🔧 Fix login"), ws["name"])

    def test_the_priority_command(self):
        ws = self.fake("✋ 🔧 Fix login", project=FOLDERED, tags="✋ quick")
        with patch("sys.stdout", io.StringIO()) as out:
            stage.priority_command(["urgent", "--workspace", WS])
        self.assertTrue(ws["name"].startswith("🚨 "), ws["name"])
        self.assertIn("Urgent", out.getvalue())
        with patch("sys.stdout", io.StringIO()):
            stage.priority_command(["normal", "--workspace", WS])
        self.assertFalse(ws["name"].startswith("🚨"), ws["name"])

    def test_nothing_is_archived_with_no_archive(self):
        stage.log = self.saved["log"]
        stage.log(f"{WS[:8]} stop -> ✋ Quick | x")
        self.assertEqual(sorted(os.listdir(stage.STATE)), ["log"])


class ForTheSidebar(unittest.TestCase):
    """`said`, which ParaDev's sidebar shows under each session's name."""

    setUp, tearDown, fake = Filing.setUp, Filing.tearDown, Filing.fake

    def said(self):
        with patch.object(sys, "argv", ["session-stage.py", "said"]), patch("sys.stdout", io.StringIO()) as out, \
                patch.object(stage, "cli", side_effect=AssertionError("said ran the CLI")):
            stage.main()
        got = json.loads(out.getvalue())
        self.assertEqual(got["v"], 1)
        return got["rows"]

    def test_a_reply_gives_its_closing_line(self):
        self.fake("🔧 Fix login")
        stage.apply(WS, "submit", "", self.now - 60, prompt="fix the login")
        stage.apply(WS, "stop", "Quick: merge the fix? Say yes.", self.now)
        row = self.said()[WS]
        self.assertEqual((row["kind"], row["at"], row["line"]), ("stop", self.now, "Quick: merge the fix? Say yes."))
        self.assertLessEqual({"asked", "asked_at"}, set(row), "the sidebar drops every row when one lacks these")

    def test_a_running_turn_gives_the_agents_newest_words(self):
        self.fake("🔧 Fix login")
        at = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(self.now + 5))
        path = transcript({"type": "assistant", "timestamp": at,
                           "message": {"content": [{"type": "text", "text": "Reading the login\nform."}]}})
        stage.apply(WS, "submit", "", self.now, prompt="fix the login", transcript=path)
        row = self.said()[WS]
        self.assertEqual((row["kind"], row["line"]), ("submit", "Reading the login form."))
        os.remove(path)
        self.assertEqual(self.said()[WS]["line"], "", "a transcript that's gone costs only the words")

    def test_a_turn_that_failed_keeps_its_last_line(self):
        with open(os.path.join(stage.STATE, WS + ".name.json"), "w") as f:
            json.dump({"last_kind": "stop", "failed": True, "line": "API Error: 500", "said_at": self.now}, f)
        row = self.said()[WS]
        self.assertEqual(row["kind"], "failed")
        self.assertTrue(row["line"])

    def test_a_workspace_quiet_for_a_month_has_no_row(self):
        with open(os.path.join(stage.STATE, WS + ".name.json"), "w") as f:
            json.dump({"last_kind": "stop", "line": "Done: shipped.", "said_at": self.now - 31 * 86400}, f)
        self.assertEqual(self.said(), {})


class ForTheLauncher(unittest.TestCase):
    """`facts` and `prompts`, which only read."""

    setUp, tearDown, fake = Filing.setUp, Filing.tearDown, Filing.fake

    def printed(self, *command):
        with patch.object(sys, "argv", ["session-stage.py", *command]), patch("sys.stdout", io.StringIO()) as out, \
                patch.object(stage, "cli", side_effect=AssertionError(f"{command[0]} ran the CLI")):
            stage.main()
        return json.loads(out.getvalue())

    def seed(self, ws=WS, **st):
        with open(os.path.join(stage.STATE, ws + ".name.json"), "w") as f:
            json.dump(st, f)

    def test_a_marked_workspace_says_what_it_waits_on(self):
        self.fake("🚨 🔧 Fix login")
        self.assertEqual(self.printed("facts")["rows"], [], "no hook event yet")
        stage.apply(WS, "submit", "", self.now - 60, prompt="fix the login")
        stage.apply(WS, "stop", "Quick: merge the fix? Say yes.", self.now)
        before = self.files()
        got = self.printed("facts")
        self.assertEqual(self.files(), before, "it writes nothing")
        self.assertEqual(got["v"], 1)
        self.assertGreaterEqual(got["at"], self.now)
        [row] = got["rows"]
        self.assertEqual({k: row[k] for k in ("ws", "priority", "kind", "stage", "line", "blocked", "due", "auto")},
                         {"ws": WS, "priority": "urgent", "kind": "stop", "stage": "quick",
                          "line": "Quick: merge the fix? Say yes.", "blocked": False, "due": None, "auto": None})
        self.assertEqual(row["said_at"], self.now)
        self.assertEqual(row["name"], "🔧 Fix login", "without the mark and the stage's icon")

    def files(self):
        return {n: os.stat(os.path.join(stage.STATE, n)).st_mtime_ns for n in os.listdir(stage.STATE)}

    def test_an_open_dialog_a_failed_turn_and_his_last_prompt(self):
        self.seed(priority="high", said_at=self.now, last_kind="submit", icon="🏃")
        for end in (".blocked", ".mine"):
            open(os.path.join(stage.STATE, WS + end), "w").close()
        os.utime(os.path.join(stage.STATE, WS + ".mine"), (self.now, self.now - 5))
        [row] = self.printed("facts")["rows"]
        self.assertEqual((row["priority"], row["kind"], row["stage"], row["blocked"]), ("high", "submit", "running", True))
        self.assertAlmostEqual(row["mine"], self.now - 5, places=3)
        self.seed(priority="high", said_at=self.now, last_kind="stop", failed=True, line="API Error: 500")
        [row] = self.printed("facts")["rows"]
        self.assertEqual((row["kind"], row["line"]), ("failed", stage.FAILED_ASK))

    def test_an_unmarked_workspace_only_when_asked_for(self):
        self.seed(said_at=self.now, last_kind="stop", icon="👀", line="Review: the page.")
        self.assertEqual(self.printed("facts")["rows"], [])
        got = self.printed("facts", WS, "../x", "never-seen")["rows"]
        self.assertEqual([(r["ws"], r["priority"], r["stage"]) for r in got], [(WS, None, "review")])

    def test_a_state_folder_it_cannot_list_is_a_failure(self):
        for command in ("facts", "prompts"):
            with patch.object(stage.os, "listdir", side_effect=PermissionError(13, "Permission denied")), \
                    self.assertRaises(SystemExit) as stopped:
                self.printed(command)
            self.assertIn("can't list", str(stopped.exception.code))

    def test_the_words_of_each_thread(self):
        def said(role, text):
            return {"type": role, "message": {"content": text if role == "user" else [{"type": "text", "text": text}]}}
        path = transcript(said("user", "Fix the   greenhouse vents"), said("assistant", "The **vents** open at `22` degrees."),
                          said("user", "<task-notification>done</task-notification>"), said("user", "Now the night setting"))
        self.seed(transcript=path, last_set="🌱 Night vents", history=["🌱 Vents"])
        self.seed("a-gone", transcript=os.path.join(HOME, "gone.jsonl"))
        left = os.path.join(stage.STATE, f"{stage.PROMPTS_CACHE}.{os.getpid()}.tmp")
        open(left, "w").close()
        os.chmod(left, 0o644)  # an older run with this pid ended before its rename
        want = {"v": 1, "rows": {WS: "Fix the greenhouse vents\nNow the night setting"},
                "said": {WS: "The vents open at 22 degrees."}, "names": {WS: "🌱 Vents"}}
        self.assertEqual(self.printed("prompts"), want)
        cache = os.path.join(stage.STATE, stage.PROMPTS_CACHE)
        self.assertEqual(os.stat(cache).st_mode & 0o777, 0o600, "his words are his alone")
        os.chmod(cache, 0o644)  # as an older hook left it
        with patch.object(stage, "owner_prompts", side_effect=AssertionError("read again")):
            self.assertEqual(self.printed("prompts"), want, "an unchanged transcript is read once")
        self.assertEqual(os.stat(cache).st_mode & 0o777, 0o600, "one that needs no write is closed too")


if __name__ == "__main__":
    unittest.main()
