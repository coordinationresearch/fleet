#!/usr/bin/env python3
"""Draws the README's pictures into docs/images from made-up data.

    scripts/screenshots.py ["path/to/Fleet Dev.app"] [--wallpaper <picture>]

With a desktop picture (--wallpaper or FLEET_WALLPAPER) it also writes fleet.jpg, the README's picture.

It makes a throwaway home folder with invented accounts, load and spend, and runs the Debug app there with
--screenshots. Nothing comes on screen and no real account is read. Build the app first (scripts/test.sh does).
"""
import copy
import datetime
import json
import math
import os
import random
import shutil
import subprocess
import sys
import tempfile
import time

ROOT = os.path.dirname(os.path.dirname(os.path.realpath(__file__)))
APP = os.path.join(ROOT, "Mac/build/dd/Build/Products/Debug/Fleet Dev.app")
NOW = time.time()
HOUR, DAY = 3600, 86400
# name, weekly percent used, hours to the weekly reset, 5-hour percent used (None for an account not in use)
ACCOUNTS = [("personal", 81, 31, None), ("work", 46, 74, 38), ("studio", 22, 118, None), ("team", 9, 152, None)]


def iso(t):
    return datetime.datetime.fromtimestamp(t, datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def put(path, text, mode=0o644):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as f:
        f.write(text)
    os.chmod(path, mode)


def prints(path, cases):
    """An executable that prints cases[key] for the first key found in its arguments."""
    put(path, "#!/usr/bin/python3\nimport sys\nline = ' '.join(sys.argv[1:])\nfor key, text in %r:\n"
              "    if key in line:\n        print(text)\n        break\n" % ([(k, json.dumps(v)) for k, v in cases],), 0o755)


def busy(t):
    """How hard a made-up developer works at t, 0 to 1: days more than nights."""
    hour = time.localtime(t).tm_hour + time.localtime(t).tm_min / 60
    return max(0.05, math.sin((hour - 7) / 16 * math.pi)) if 7 <= hour <= 23 else 0.05


def accounts(home):
    rows = []
    for n, (name, used, left, session) in enumerate(ACCOUNTS, 1):
        usage = {"sevenDay": {"pct": used, "resetsAt": iso(NOW + left * HOUR)}}
        if session is not None:
            usage["fiveHour"] = {"pct": session, "resetsAt": iso(NOW + 2.4 * HOUR)}
        rows.append({"number": n, "alias": name, "email": name + "@example.com", "active": session is not None, "usage": usage})
    prints(home + "/.local/bin/cswap", [("list", {"schemaVersion": 1, "accounts": rows})])
    codex = [{"provider": "codex", "usage": {"secondary": {"windowMinutes": 10080, "resetsAt": iso(NOW + 90 * HOUR), "usedPercent": 41}}}]
    devin = [{"provider": "devin", "usage": {"secondary": {"windowMinutes": 10080, "resetsAt": iso(NOW + 50 * HOUR), "usedPercent": 63}}}]
    days = [time.strftime("%Y-%m-%d", time.localtime(NOW - d * DAY)) for d in range(95)]
    cost = [{"provider": p, "daily": [{"date": d, "totalCost": round(random.uniform(low, high), 2)} for d in days]}
            for p, low, high in (("claude", 40, 160), ("codex", 5, 30))]
    prints(home + "/codexbar", [("--provider codex", codex), ("--provider devin", devin), ("cost", cost)])


def usage_history(home):
    """95 days of Fleet's own samples and of claude-swap's log, so the 30- and 90-day ranges fill, ending at ACCOUNTS'
    numbers."""
    lines, log = [], []
    start = NOW - 95 * DAY
    times = [start + i * 1800 for i in range(int(95 * DAY / 1800))]
    for t in times:
        used, resets = {}, {}
        for name, now_used, left, _ in ACCOUNTS:
            reset = NOW + left * HOUR
            while reset - 7 * DAY > t:
                reset -= 7 * DAY
            full = now_used if reset > NOW else 70 + 25 * random.Random(name + str(int(reset))).random()
            end = min(NOW, reset)
            done = sum(busy(x) for x in range(int(reset - 7 * DAY), int(t), HOUR))
            whole = sum(busy(x) for x in range(int(reset - 7 * DAY), int(end), HOUR)) or 1
            pct = round(full * min(1, done / whole), 1)
            used["claude:" + name], resets["claude:" + name] = pct, iso(reset)
            log.append("%s - INFO - usage %s@example.com: 5h 10%% 7d %s%%" % (
                time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(t)), name, pct))
        lines.append(json.dumps({"at": iso(t), "used": used, "resets": resets}))
    put(home + "/Library/Application Support/Fleet/ai-usage/quotas-history.jsonl", "\n".join(lines) + "\n")
    put(home + "/.claude-swap-backup/claude-swap.log", "\n".join(log) + "\n")


def macs(home):
    with open(os.path.join(ROOT, "Mac/Tests/Fixtures/macs.json")) as f:
        doc = json.load(f)
    groups = [("my-app: swift build", 318.0, 14, 2900, 8.4), ("Claude Code", 96.0, 22, 6100, 2.6), ("web: npm test", 88.0, 9, 1700, 2.2),
              ("WindowServer", 41.0, 1, 210, 1.1), ("Safari", 22.0, 8, 1900, 0.6)]
    looks = [("Laptop", "laptopcomputer", "green", "daily", 1.4, 46, 34, 58), ("Studio", "macstudio", "blue", "worker", 0.6, 21, 12, 41),
             ("Mini", "macmini", "purple", "worker", 2.3, 74, 9, 81), ("Air", "laptopcomputer", "orange", "worker", 0.2, 7, 3, 33)]
    while len(doc["macs"]) < len(looks):
        doc["macs"].append(copy.deepcopy(doc["macs"][-1]))
    for m, (name, symbol, color, role, per_core, cpu, gpu, mem) in zip(doc["macs"], looks):
        cores = m["cores"]
        m.update(key=name, name=name, host=name, symbol=symbol, color=color, role=role, ssh=None if m["here"] else name.lower(), per_core=per_core,
                 load=[per_core * cores, per_core * cores * 0.9, per_core * cores * 0.8], status="calm", level=0, load_level=0,
                 free_level=0, badge=None, heavy=[], untracked=[], low_disk=None, locks=[], sims=[], placements=None, watchdog=None,
                 power_tool=True, fans=dict(m["fans"], installed=True, mode="auto", pinned=False, up=False, forced=False))
        m["groups"] = [{"label": g, "cpu": c, "procs": p, "rss_mb": r, "energy": e} for g, c, p, r, e in groups]
        m["mem_groups"] = sorted(({"label": g, "mb": r, "procs": p} for g, _, p, r, _ in groups), key=lambda x: -x["mb"])
        m["energy_groups"] = [{"label": g, "watts": e, "procs": p} for g, _, p, _, e in groups]
        r = m["readings"]
        r["cpu"].update(user=cpu * 0.75, system=cpu * 0.25, idle=100 - cpu, usage=cpu, load=m["load"])
        for c in r["cpu"]["clusters"]:
            c.update(active=cpu, usage=cpu)
        rng = random.Random(name)
        for c in r["cpu"]["cores"]:
            v = round(min(100, max(2, rng.gauss(cpu, 22))), 1)
            c.update(active=v, usage=v)
        total = r["memory"]["total"]
        r["memory"].update(app=total * mem / 100 * 0.6, wired=total * mem / 100 * 0.2, compressed=total * mem / 100 * 0.2,
                           free=total * (1 - mem / 100), cached=total * 0.2, swap_used=0, free_gb=round(total * (1 - mem / 100) / 2 ** 30, 1))
        m["free_gb"], m["swap"] = r["memory"]["free_gb"], {"total": 0, "used": 0}
        r["gpu"].update(util=gpu, usage=gpu, watts=3.1)
        r["sensors"].update(cpu_temp=61.0, gpu_temp=55.0)
        r["power"].update(cpu_w=14.2, gpu_w=3.1, sys_w=38.0, sys_in_w=39.0, on_battery=m["here"], battery_pct=62)
        m["battery"] = {"pct": 62, "ac": not m["here"]} if m["here"] else None
        for f in r["sensors"]["fans"]:
            f["rpm"] = 1980
    doc["histories"] = {name: [[NOW - (18 - i) * 10, max(3, cpu + 14 * math.sin(i / 2)), gpu + 8 * math.sin(i / 3), mem + math.sin(i / 4)]
                               for i in range(18)] for name, _, _, _, _, cpu, gpu, mem in looks}
    doc.update(watchdog=None, menu="/usr/bin/false")
    put(home + "/macs.json", json.dumps(doc))
    records = {}
    rng = random.Random(7)

    def record(t, ramp=1.0):
        # ramp: a project that grew over the quarter, so the 90-day range has a shape
        b = min(0.97, max(0.04, (busy(t) * 0.55 + 0.14 * math.sin(t / 900)) * ramp + rng.gauss(0, 0.03)))
        return {"ts": t, "busy": round(b, 3), "per_core": round(b * 3, 2), "mem_used": round(50 + 12 * b, 1), "swap_gb": 0, "gpu": round(40 * b),
                "cpu_temp": round(45 + 30 * b, 1), "gpu_temp": round(42 + 22 * b, 1), "fan_rpm": 1500 + 1200 * b, "disk_free_gb": 412,
                "disk_r": 9e6 * b, "disk_w": 6e6 * b, "net_rx": 8e5 * b, "net_tx": 1e5 * b, "cpu_w": 30 * b, "gpu_w": 4 * b,
                "sys_w": 14 + 50 * b, "in_w": 15 + 50 * b}
    for i in range(7 * 1440):
        t = NOW - i * 60
        records.setdefault(time.strftime("%Y-%m-%d", time.localtime(t)), []).append(record(t))
    for day, rows in records.items():
        put(home + "/.local/share/fleet/mac-load/logs/load/%s.jsonl" % day, "".join(json.dumps(r) + "\n" for r in reversed(rows)))
    # The 30- and 90-day ranges read sample.py --hourly: one averaged row an hour, oldest first.
    hourly = [record(NOW - h * HOUR, 0.55 + 0.45 * (1 - h / (95 * 24))) for h in range(95 * 24, 0, -1)]
    put(home + "/.local/share/fleet/mac-load/hourly.jsonl", "".join(json.dumps(r) + "\n" for r in hourly))
    put(home + "/.local/share/fleet/mac-load/sample.py",
        "import os, sys\nsys.stdout.write(open(os.path.join(os.path.dirname(os.path.abspath(__file__)), 'hourly.jsonl')).read())\n")


def main():
    argv = sys.argv[1:]
    wallpaper = os.environ.get("FLEET_WALLPAPER")
    if "--wallpaper" in argv:
        i = argv.index("--wallpaper")
        wallpaper = argv[i + 1]
        del argv[i:i + 2]
    app = argv[0] if argv else APP
    out = os.path.join(ROOT, "docs/images")
    os.makedirs(out, exist_ok=True)
    random.seed(3)
    with tempfile.TemporaryDirectory(prefix="fleet-demo-") as home:
        accounts(home)
        usage_history(home)
        macs(home)
        renders = os.path.join(home, "renders")
        env = dict(os.environ, HOME=home, CFFIXED_USER_HOME=home, FLEET_CODEXBAR=home + "/codexbar")
        subprocess.run([os.path.join(app, "Contents/MacOS/Fleet Dev"), "--screenshots", renders], env=env, check=True, timeout=180)
        for name in ("macs.png", "quotas.png", "battery.png", "menubar.png"):
            shutil.copy(os.path.join(renders, name), os.path.join(out, name))
        if wallpaper:
            # All three popovers open on glass over the desktop picture (scripts/compose.swift), as fleet.jpg.
            subprocess.run(["/usr/bin/swift", os.path.join(ROOT, "scripts/compose.swift"), renders, wallpaper, out],
                           check=True, timeout=300, stdout=subprocess.DEVNULL)
    print("\n".join(sorted(os.path.join(out, f) for f in os.listdir(out))))


if __name__ == "__main__":
    main()
