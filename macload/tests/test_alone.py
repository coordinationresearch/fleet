"""Tests for the collector inside the app (alone.py): one Mac, no hosts.json, nothing written beside it.
Run: /usr/bin/python3 -m unittest discover -s tests -p 'test_alone.py'"""
import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest

ROOT = os.path.dirname(os.path.dirname(os.path.realpath(__file__)))
FILES = ("alone.py", "menu.py", "collect.py", "hostload.py")

# Runs alone.py's functions in their own process, so the other tests' menu and hostload keep their Macs.
PROBE = """
import json, sys
sys.path.insert(0, %r)
import alone
alone.set_up(name="Jamie's MacBook", laptop=True)
def data(**over):
    d = {"cores": 10, "load": [5.0, 4.0, 5.0], "swap": None, "host": "h", "pressure": 1, "heavy": [], "untracked": [],
         "builds": None, "placements": None, "locks": [], "macmon_error": "macmon not installed",
         "readings": {"cpu": {"user": 20.0, "system": 10.0, "idle": 70.0, "usage": None},
                      "memory": {"total": 100, "app": 40, "wired": 10, "compressed": 5, "free_gb": 20.0},
                      "gpu": {"util": None, "usage": None}, "sensors": {}, "power": {}}}
    d.update(over)
    return d
def failing(**kw):
    raise OSError("ps timed out")
def show(read, only=False):
    print(json.dumps(alone.reading(only=only, read=read, now=1000.0)))
"""


class Alone(unittest.TestCase):
    def setUp(self):
        self.home = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, self.home, True)
        # A read-only copy with nothing else in it, as the app's bundle holds it.
        self.app = os.path.join(self.home, "App", "mac-load")
        os.makedirs(self.app)
        for name in FILES:
            shutil.copy(os.path.join(ROOT, name), self.app)
        self.empty = os.path.join(self.home, "Home")
        os.mkdir(self.empty)
        self.env = {"HOME": self.empty, "PATH": "/usr/bin:/bin"}

    def probe(self, code):
        r = subprocess.run([sys.executable, "-B", "-c", PROBE % self.app + code], env=self.env, stdout=subprocess.PIPE,
                           stderr=subprocess.PIPE, timeout=60, check=False)
        self.assertEqual(r.returncode, 0, r.stderr.decode())
        return json.loads(r.stdout.decode().splitlines()[-1])

    def run_alone(self, *words):
        return subprocess.run([sys.executable, "-I", "-B", os.path.join(self.app, "alone.py"), *words], env=self.env,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=60, check=False)

    def test_reads_this_mac_from_an_empty_home(self):
        for words in (["json"], ["json", "--only", "this-mac"]):
            r = self.run_alone(*words)
            self.assertEqual(r.returncode, 0, r.stderr.decode())
            doc = json.loads(r.stdout.decode())
            self.assertEqual([m["key"] for m in doc["macs"]], ["this-mac"])
            mac = doc["macs"][0]
            self.assertTrue(mac["alone"] and mac["here"])
            self.assertGreaterEqual(mac["per_core"], 0)
            self.assertGreater(mac["readings"]["memory"]["total"], 0)
            self.assertIsNotNone(mac["readings"]["cpu"]["usage"])
            for key in ("heavy", "untracked", "builds", "placements", "locks", "watchdog"):
                self.assertNotIn(key, mac)
            self.assertIsNone(mac["fan_install"])
            self.assertIsNone(mac["power_install"])
        self.assertEqual(sorted(os.listdir(self.app)), sorted(FILES), "nothing may be written inside a signed app")

    def test_cpu_and_memory_without_macmon(self):
        doc = self.probe("show(lambda **kw: data())")
        mac = doc["macs"][0]
        self.assertEqual(mac["name"], "Jamie's MacBook")
        self.assertEqual(mac["readings"]["cpu"]["usage"], 30.0)
        self.assertIsNone(mac["readings"]["gpu"])
        self.assertEqual(mac["readings_error"], "macmon not installed")
        self.assertEqual(mac["status"], "calm")
        self.assertEqual(doc["histories"], {"this-mac": [[1000.0, 30.0, None, 55.0]]})

    def test_the_word_counts_memory_without_macmon(self):
        full = '{"cpu": {"idle": 70.0}, "memory": {"total": 100, "app": 80, "wired": 10, "compressed": 5}}'
        self.assertEqual(self.probe("show(lambda **kw: data(readings=%s))" % full)["macs"][0]["status"], "overloaded")

    def test_a_part_that_did_not_read_is_unknown_and_never_zero(self):
        none = '{"cpu": {"user": None, "idle": None, "usage": None}, "memory": {"total": 100, "app": None}, "gpu": {}}'
        doc = self.probe("show(lambda **kw: data(readings=%s))" % none)
        readings = doc["macs"][0]["readings"]
        self.assertEqual((readings["cpu"], readings["memory"], readings["gpu"]), (None, None, None))
        self.assertEqual(doc["histories"], {"this-mac": []})

    def test_memory_and_gpu_keep_their_sample_when_the_cpu_did_not_read(self):
        some = '{"cpu": {}, "memory": {"total": 100, "app": 40, "wired": 10, "compressed": 5}, "gpu": {"util": 12.0, "usage": 12.0}}'
        doc = self.probe("show(lambda **kw: data(readings=%s))" % some)
        self.assertEqual(doc["histories"], {"this-mac": [[1000.0, None, 12.0, 55.0]]})

    def test_the_installed_collectors_history_is_left_alone(self):
        doc = self.probe("""
import menu, os
os.makedirs(os.path.dirname(menu.HISTORIES), exist_ok=True)
menu.save_history({"studio": [[990.0, 5.0, 1.0, 20.0]]}, menu.HISTORIES)
alone.reading(read=lambda **kw: data(), now=990.0)
doc = alone.reading(read=lambda **kw: data(), now=1000.0)
print(json.dumps([menu.load_histories(), doc["histories"]]))""")
        self.assertEqual(doc, [{"studio": [[990.0, 5.0, 1.0, 20.0]]}, {"this-mac": [[990.0, 30.0, None, 55.0], [1000.0, 30.0, None, 55.0]]}])

    def test_a_failed_read_says_why(self):
        mac = self.probe("show(failing)")["macs"][0]
        self.assertEqual((mac["status"], mac["per_core"], mac["error"]), ("unreachable", None, "ps timed out"))
        self.assertTrue(mac["alone"])

    def test_acts_only_on_this_mac(self):
        r = self.run_alone("act", "studio", "stop", "1", "2")
        self.assertEqual((r.returncode, r.stdout.decode().strip()), (2, "this copy acts only on this Mac"))
        r = self.run_alone("act", "local", "stop", "x", "2")
        self.assertIn("stop takes a pid", r.stdout.decode())
        r = self.run_alone("act", "powermode", "elsewhere", "low")
        self.assertIn("no Mac 'elsewhere'", r.stdout.decode())
        self.assertEqual(sorted(os.listdir(self.app)), sorted(FILES))

    def test_only_takes_this_macs_key(self):
        self.assertEqual(self.run_alone("json", "--only", "studio").returncode, 2)


if __name__ == "__main__":
    unittest.main()
