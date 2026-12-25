#!/usr/bin/env python3
"""Draws the README's pictures into docs/images from made-up data.

    scripts/screenshots.py ["path/to/Fleet Dev.app"] [--wallpaper <picture>]
    scripts/screenshots.py ["path/to/Fleet Dev.app"] --clear <dir>

With a desktop picture (--wallpaper or FLEET_WALLPAPER) it also writes fleet.jpg, the README's picture.

--clear writes the same five pictures into <dir> instead, with no window color behind them, only the popovers' own
text, charts and rows on a transparent background, for a web page that sets them on its own glass. docs/images is
left alone.

It makes a throwaway home folder with invented accounts, load, spend, projects and workspaces, and runs the Debug app
there with --screenshots. Nothing comes on screen and no real account is read. Build the app first (scripts/test.sh does).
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
        # heavy's room on each Mac, as hostload's builds_state gives it: the Mini is past its load mark, with builds waiting.
        m["builds"] = {"Laptop": {"waiting": 0, "room": 2, "full": []}, "Studio": {"waiting": 0, "room": 5, "full": []},
                       "Mini": {"waiting": 2, "room": 0, "full": ["load"]}, "Air": {"waiting": 0, "room": 3, "full": []}}[name]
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


# The Pipeline's made-up projects: name, how it lands, its bar's color, merges in a busy hour.
PROJECTS = [("my-app", "prs", "blue", 2.4), ("web", "prs", "green", 1.5), ("infra", "main", "orange", 0.9)]
# The projects Other adds up, with merges in a busy hour.
OTHERS = [("docs-site", 0.5), ("dotfiles", 0.3), ("scripts", 0.4)]
MACS = [("Laptop", "laptopcomputer", "green", "daily", 4), ("Studio", "macstudio", "blue", "worker", 6),
        ("Mini", "macmini", "purple", "worker", 3), ("Air", "laptopcomputer", "orange", "worker", 0)]
# stage, minutes in it, name: what ParaDev lists on each Mac, as the stage hook files it.
WORKSPACES = {
    "Laptop": [("quick", 38, "🔧 Fix login"), ("grill", 21, "🎨 Settings redesign"), ("review", 12, "📦 Release 1.4"),
               ("running", 6, "🚀 Build wave"), ("done", 50, "📝 Onboarding copy")],
    "Studio": [("running", 14, "🧪 Flaky test"), ("running", 3, "🔍 Search speed"), ("peek", 9, "📈 Usage chart"),
               ("quick", 7, "🐛 Crash on resume"), ("done", 80, "🗂️ Cache cleanup"), ("running", 22, "🌐 Offline mode")],
    "Mini": [("review", 31, "🧭 Nav bar"), ("running", 11, "⚡ Cold start"), ("later", 600, "🧹 Old flags")],
    "Air": [],
}


def work(t):
    """busy() on a clock moved so that now is mid-afternoon, so the Pipeline's charts look the same whenever this runs."""
    here = time.localtime(NOW)
    return busy(t + (15.5 - here.tm_hour - here.tm_min / 60) * HOUR)


def merge_times(rate, hours, rng):
    """Made-up merge times over the last `hours`, about `rate` in a busy hour."""
    out = []
    for h in range(hours):
        start = NOW - (h + 1) * HOUR
        n = int(rate * work(start + HOUR / 2) * 1.6 + rng.random())
        out += [start + rng.random() * HOUR for _ in range(n)]
    return sorted(t for t in out if t < NOW - 60)


def per_hour(stamps, hours=24):
    counts = [0] * hours
    for t in stamps:
        ago = int((NOW - t) // HOUR)
        if 0 <= ago < hours:
            counts[hours - 1 - ago] += 1
    return counts


def pipeline(home):
    """The Pipeline's readings as each of its scripts prints them, in <home>/pipeline, and the projects.json and
    hosts.json they come from."""
    rng = random.Random(11)
    mac_load = home + "/.local/share/fleet/mac-load/"
    put(mac_load + "projects.json", json.dumps({name: {"origins": ["you/" + name], "main_clone": "~/code/" + name, "lands": lands,
                                                       "color": color} for name, lands, color, _ in PROJECTS}, indent=1))
    put(mac_load + "hosts.json", json.dumps({name: {"label": name, "role": role, "ssh": name.lower(), "hostnames": [name],
                                                    "symbol": symbol, "color": color} for name, symbol, color, role, _ in MACS}))
    out = home + "/pipeline/"
    # fleet.py: merges per hour in each project that lands by PR over 24 hours, and Other's by project, which holds the
    # projects that land on main too, as fleet.py reads them from each clone's reflog.
    merges = {}
    for name, lands, _, rate in PROJECTS:
        if lands == "prs":
            stamps = merge_times(rate, 24, rng)
            merges[name] = {"hours": per_hour(stamps), "last_hour": [], "merged_at": [round(t) for t in stamps], "stale": False}
    by_repo = {name: [round(t) for t in merge_times(rate, 24, rng)] for name, lands, _, rate in PROJECTS if lands == "main"}
    by_repo.update({name: [round(t) for t in merge_times(rate, 24, rng)] for name, rate in OTHERS})
    every = sorted(t for v in by_repo.values() for t in v)
    merges["Other"] = {"hours": per_hour(every), "last_hour": [], "merged_at": every, "stale": False,
                       "repos": {k: len(v) for k, v in by_repo.items()}, "by_repo": by_repo}
    agents = lambda n: {"working": [{"name": "agent", "project": PROJECTS[i % 3][0]} for i in range(n)], "waiting": [], "idle": 1}
    put(out + "fleet.json", json.dumps({"at": iso(NOW - 40), "merges": merges, "queue": {"stopped": False, "batch": None, "waiting": []},
                                        "agents": {"This Mac": agents(4), "Other Mac": agents(6)}, "load": {}, "cloud": [], "absent": []}))
    # merges.py: 90 days by local hour, from the first midnight.
    start = time.mktime(time.localtime(NOW - 89 * DAY)[:3] + (0, 0, 0, 0, 0, -1))
    hours = int((NOW - start) // HOUR) + 1

    def history(rate):
        return [int(rate * work(start + h * HOUR) * 1.6 * (0.6 + 0.4 * h / hours) + rng.random()) for h in range(hours)]
    others = {name: history(rate) for name, rate in OTHERS}
    put(out + "merges.json", json.dumps({"start": start, "days": 90, "missing": [], "projects": others,
                                         "repos": dict({name: history(rate) for name, _, _, rate in PROJECTS},
                                                       Other=[sum(v[h] for v in others.values()) for h in range(hours)])}))
    # flow.py: each change's landed time and its stages in minutes (waiting, building, landing, total, lead, reviewing).
    flow = {}
    for k, name in enumerate([p[0] for p in PROJECTS] + ["Other"]):
        rows, t = [], NOW - 90 * DAY
        while t < NOW:
            t += HOUR * (1.5 + k + 3 * (1 - work(t)))
            b, l, r = rng.uniform(15, 90), rng.lognormvariate(1.6, 0.6), rng.uniform(4, 30) if k < 2 else None
            w = rng.uniform(20, 600) if rng.random() < 0.4 else None
            lead = b + l + (r or 0)
            rows.append([round(t), w and round(w), round(b), round(l, 1), w and round(w + lead), round(lead), r and round(r)])
        flow[name] = [row for row in rows if row[0] < NOW]
    put(out + "flow.json", json.dumps({"repos": flow, "missing": []}))
    # blockers.py --fleet: session-hours by what held them up, by day, hour and 10 minutes.
    def parts(at, width):
        b, h = work(at), width / HOUR
        return {"working": round(11 * b * h, 2), "owner": round((2 + 3 * (1 - b)) * h * b, 2), "systems": round(0.6 * h * b, 2),
                "tokens": round(0.3 * h * b, 2), "compute": round(0.9 * h * b, 2)}
    today = datetime.date.fromtimestamp(NOW)  # By calendar day, so a daylight-saving change never repeats a date.
    days = [dict(parts(NOW - d * DAY, 16 * HOUR), day=(today - datetime.timedelta(days=d)).isoformat()) for d in range(89, -1, -1)]
    bins = lambda width, n: [dict(parts(NOW - (i + 1) * width, width), start=round(NOW - (i + 1) * width)) for i in range(n - 1, -1, -1)]
    put(out + "blockers.json", json.dumps({"days": days, "hours": bins(HOUR, 24), "slots": bins(600, 12), "first": NOW - 90 * DAY,
                                           "now": {"working": 9, "owner": 5, "systems": 1}, "replies": None, "missing": []}))
    # blockers.py --waiting: what waits on you now, and every workspace on each Mac.
    lists = [{"name": mac, "at": NOW - 30, "workspaces": [{"stage": s, "since": NOW - m * 60, "name": n} for s, m, n in WORKSPACES[mac]]}
             for mac, *_ in MACS]
    on_you = [w for m in lists for w in m["workspaces"] if w["stage"] in ("quick", "grill", "review")]
    put(out + "waiting.json", json.dumps({"count": len(on_you), "oldest": min(w["since"] for w in on_you), "until": NOW + 3600,
                                          "held": {}, "batch": {"since": NOW - 25 * 60, "new": 3, "ready": False, "ready_at": NOW + 20 * 60},
                                          "macs": lists, "missing": []}))
    # live.py on each Mac: sessions and spawned agents each minute for 2 hours, and spend.
    n = 120
    for k, (mac, _, _, _, now_working) in enumerate(MACS):
        top = [max(0, round(now_working * (0.5 + 0.5 * work(NOW - (n - 1 - i) * 60)) + math.sin(i / 9 + k))) for i in range(n)]
        top[-1] = now_working
        sub = [round(x * 1.5) for x in top]
        usd = [round(x * 0.04, 3) for x in top]
        # Spend in buckets over each window up to 7 days, as live.py keeps it, so the Spend card draws every pick.
        buckets = {"30": [sum(usd[i:i + 2]) for i in range(n - 30, n, 2)], "120": [sum(usd[i:i + 5]) for i in range(0, n, 5)]}
        for window, size in ((720, 30), (1440, 60), (10080, 420)):
            buckets[str(window)] = [round(sum(now_working * 0.04 * (0.5 + 0.5 * work(NOW - (window - m) * 60)) for m in range(b, b + size)), 3)
                                    for b in range(0, window, size)]
        totals = {k: round(sum(v), 2) for k, v in buckets.items()}
        put(out + "live-%s.json" % mac.lower(), json.dumps({
            "host": mac, "now": NOW, "start": NOW - (n - 1) * 60, "top": top, "headless": [x // 2 for x in top], "sub": sub,
            "codex": [0] * n, "usd": usd, "usd_min": totals, "usd_buckets_min": buckets, "covered_min": 10140,
            "fable_min": {k: round(v * 0.18, 2) for k, v in totals.items()},
            "fable_buckets_min": {k: [round(x * 0.18, 3) for x in v] for k, v in buckets.items()}, "fable_covered_min": 10140,
            "codex_usd": [0] * n, "codex_usd_min": {k: 0 for k in totals}, "codex_usd_buckets_min": {k: [0] * len(v) for k, v in buckets.items()},
            "codex_covered_min": 10140, "codex_unsorted": 0}))
    # starts.py on each Mac: sessions started by hour over 30 days, by kind (0 yours, 1 headless, 2 subagent).
    for k, (mac, _, _, _, size) in enumerate(MACS):
        at, kind, ids = [], [], []
        for h in range(30 * 24, 0, -1):
            t = NOW - h * HOUR
            for i in range(int((1 + size) * work(t) * 1.4 + rng.random())):
                at.append(int(t // HOUR))
                kind.append(0 if i % 3 == 0 else 2 if i % 3 == 1 else 1)
                ids.append("%s%08d" % (mac[0].lower(), len(ids)))
        put(out + "starts-%s.json" % mac.lower(), json.dumps({"host": mac, "at": at, "kind": kind, "id": ids, "kb": [40] * len(at)}))


def main():
    argv = sys.argv[1:]
    wallpaper = os.environ.get("FLEET_WALLPAPER")
    if "--wallpaper" in argv:
        i = argv.index("--wallpaper")
        wallpaper = argv[i + 1]
        del argv[i:i + 2]
    clear = None
    if "--clear" in argv:
        i = argv.index("--clear")
        if i + 1 >= len(argv):
            sys.exit("usage: scripts/screenshots.py [app] --clear <dir>")
        clear = os.path.abspath(argv[i + 1])
        del argv[i:i + 2]
    app = argv[0] if argv else APP
    out = clear or os.path.join(ROOT, "docs/images")
    os.makedirs(out, exist_ok=True)
    random.seed(3)
    with tempfile.TemporaryDirectory(prefix="fleet-demo-") as home:
        accounts(home)
        usage_history(home)
        macs(home)
        pipeline(home)
        renders = os.path.join(home, "renders")
        env = dict(os.environ, HOME=home, CFFIXED_USER_HOME=home, FLEET_CODEXBAR=home + "/codexbar")
        subprocess.run([os.path.join(app, "Contents/MacOS/Fleet Dev"), "--screenshots", renders], env=env, check=True, timeout=180)
        # The app draws each on a clear background too, in parts/: pop-<name> for a popover, menubar.png for the strip.
        names = ("macs.png", "quotas.png", "battery.png", "pipeline.png", "menubar.png")
        sources = {n: os.path.join(renders, "parts", n if n == "menubar.png" else "pop-" + n) if clear else os.path.join(renders, n)
                   for n in names}
        # All five or none, so a build from before the clear strip leaves the folder as it was.
        missing = [p for p in sources.values() if not os.path.exists(p)]
        if missing:
            sys.exit("The app didn't draw %s: rebuild it (scripts/test.sh)" % ", ".join(os.path.relpath(p, renders) for p in missing))
        for name, src in sources.items():
            shutil.copy(src, os.path.join(out, name))
        if wallpaper and not clear:
            # All four popovers open on glass over the desktop picture (scripts/compose.swift), as fleet.jpg.
            subprocess.run(["/usr/bin/swift", os.path.join(ROOT, "scripts/compose.swift"), renders, wallpaper, out],
                           check=True, timeout=300, stdout=subprocess.DEVNULL)
    print("\n".join(sorted(os.path.join(out, f) for f in os.listdir(out))))


if __name__ == "__main__":
    main()
