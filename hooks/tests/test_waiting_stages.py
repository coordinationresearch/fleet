"""Fleet's menu bar counts the sessions waiting on you from the folders, icons and ages the stage hook writes
(Mac/Resources/blockers.py, waiting_reading), so a change to the hook's names must reach it.
Run: /usr/bin/python3 -m unittest discover -s hooks/tests"""
import datetime as dt
import importlib.util
import os
import unittest
import unittest.mock

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.realpath(__file__))))


def load(name, path):
    spec = importlib.util.spec_from_file_location(name, os.path.join(ROOT, path))
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


stage = load("session_stage_names", "hooks/session-stage.py")
blockers = load("blockers_names", "Mac/Resources/blockers.py")


class WaitingStages(unittest.TestCase):
    def test_every_stage_the_hook_files_reads_the_same_here(self):
        waits = {stage.GRILL: "grill", stage.QUICK: "quick", stage.REVIEW: "review"}
        for folder in stage.STAGES + ("💤 Later", stage.STANDBY):
            want = waits.get(folder)
            self.assertIn(folder.lower(), set(blockers.WAITING_STAGES) | blockers.OTHER_STAGES, "a stage Fleet doesn't know")
            self.assertEqual(blockers.waiting_stage({"tags": folder.lower(), "name": "🐦 X"}), want, folder)
            icon = folder.split()[0]
            for mark in ("", "🚨 ", "⭐ ", "⭐️ "):
                self.assertEqual(blockers.waiting_stage({"tags": "📌 pinned", "name": f"{mark}{icon} 🐦 X"}), want, mark + folder)

    def test_the_newer_names_are_stages_and_his_own_folders_stay_his(self):
        for tags, now, folded in (("🕒 scheduled", "🕒 scheduled", True), ("💤 parked", "💤 parked", True), ("💤 later", "💤 parked", True),
                                  ("⏸ standby", "🕒 scheduled", True), ("🕒 ideas", "", False), ("⏸ paused", "", False)):
            ws = {"name": "🧪 Sample", "tags": tags, "projectName": "Fleet"}
            with unittest.mock.patch.object(stage, "FOLDERED", stage.ALL):
                self.assertEqual((stage.in_folders(ws), stage.stage_now(ws, None)), (folded, now), tags)
        self.assertEqual(stage.split_name("🕒 🧪 Sample 🟢 18h", None)[:2], ("🕒", "🧪 Sample"))
        self.assertEqual(stage.stage_of("Scheduled until tomorrow 5:41 PM: the letter."), stage.SCHEDULED)

    def test_the_wait_the_hook_writes_reads_back(self):
        now = 1_797_000_000
        at = dt.datetime.fromtimestamp(now, dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.000Z")
        for minutes in (0.5, 5, 45, 60, 90, 180, 1440, 5000):
            tag = stage.name_tag({"waiting_since": now - minutes * 60}, now)
            got = (now - blockers.waiting_since({"name": f"🐦 X {tag}".strip(), "updatedAt": at})) / 60
            self.assertLessEqual(got, minutes, tag)
            self.assertGreaterEqual(got, minutes / 2 if minutes >= 5 else 0, tag)


if __name__ == "__main__":
    unittest.main()
