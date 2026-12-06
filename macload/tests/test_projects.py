"""projects.json, which tells heavy how to run a repository on another Mac."""
import json
import os
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.realpath(__file__))))
import projects  # noqa: E402


class LoadProjects(unittest.TestCase):
    def load(self, text):
        with tempfile.NamedTemporaryFile("w", suffix=".json") as f:
            f.write(text)
            f.flush()
            return projects.load_projects(f.name)

    def test_no_file_means_no_projects(self):
        self.assertEqual(projects.load_projects("/nonexistent/projects.json"), {})

    def test_the_example_loads_and_matches_by_origin_or_folder(self):
        here = os.path.dirname(os.path.dirname(os.path.realpath(__file__)))
        loaded = projects.load_projects(os.path.join(here, "projects.example.json"))
        saved, projects.PROJECTS = projects.PROJECTS, loaded
        try:
            self.assertEqual(projects.find("git@github.com:You/My-App.git", "x")[0], "my-app")
            self.assertEqual(projects.find("", "My-App")[0], "my-app")
            name, config = projects.find("git@github.com:you/other.git", "other")
            self.assertEqual((name, config), ("other", {}))
        finally:
            projects.PROJECTS = saved

    def test_a_listed_project_with_no_settings_still_counts(self):
        self.assertTrue(self.load('{"app": {"folders": ["app"]}}')["app"])

    def test_a_wrong_setting_stops(self):
        for config in ({"npm_cl": ["."]}, {"npm_ci": "."}):
            with self.assertRaises(SystemExit):
                self.load(json.dumps({"app": config}))
        with self.assertRaises(SystemExit):
            self.load("{")


if __name__ == "__main__":
    unittest.main()
