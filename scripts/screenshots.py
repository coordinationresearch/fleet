#!/usr/bin/env python3
"""Draws the README's pictures into docs/images from made-up data.

    scripts/screenshots.py ["path/to/Fleet Dev.app"] [--wallpaper <picture>]
    scripts/screenshots.py ["path/to/Fleet Dev.app"] --clear <dir>
    scripts/screenshots.py ["path/to/Fleet Dev.app"] --updates <dir>

With a desktop picture (--wallpaper or FLEET_WALLPAPER) it also writes fleet.jpg, the README's picture.

On macOS 26 it draws the launcher inside that app too, in dark and light: launcher-prompt, launcher-queue, launcher-card and
its switch's row, launcher-switch.

--clear writes the same five pictures into <dir> instead, with no window color behind them, only the popovers' own
text, charts and rows on a transparent background, for a web page that sets them on its own glass. docs/images is
left alone.

--updates writes each popover into <dir> with the row that offers a new version and without it, in light and dark, and
the same over the longest footers. docs/images is left alone.

It makes a throwaway home folder with invented accounts, load, spend, projects and workspaces, and runs the Debug app
there with --screenshots. Nothing comes on screen and no real account is read. Build the app first (scripts/test.sh does).

One simulated quarter of work feeds every reading (WORK), so the popovers agree: a morning of builds shows in the lands,
the dollars, the load and the laptop's battery alike. The app runs in a time zone where it's mid-afternoon, so the
picture shows a working day whatever time it's drawn.
"""
import copy
import datetime
import glob
import json
import math
import os
import platform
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
ACCOUNTS = [("personal", 72, 31, None), ("work", 41, 74, 34), ("studio", 19, 118, None), ("team", 8, 152, None)]
DAYS = 96
MINUTES = DAYS * 1440


def afternoon():
    """The whole-hour time zone where it's between 3 and 4 in the afternoon now."""
    off = next(h for h in range(-12, 15) if time.gmtime(NOW + h * HOUR).tm_hour == 15)
    return "Etc/GMT%+d" % -off


os.environ["TZ"] = afternoon()  # The app and compose.swift inherit it.
time.tzset()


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


def drift(rng, n, spread, minutes):
    """n one-minute steps of a multiplier around 1 that wanders by about `spread` and forgets itself in `minutes`."""
    keep = math.exp(-1 / minutes)
    kick, x, out = spread * math.sqrt(1 - keep * keep), rng.gauss(0, spread), []
    for _ in range(n):
        x = x * keep + rng.gauss(0, kick)
        out.append(math.exp(x - spread * spread / 2))
    return out


def simulate():
    """How hard a made-up developer and their agents work each minute of the last DAYS days, oldest first, about 1 in a
    busy hour. Each day has its own start, lunch, end and pace, some have an evening or a run left on overnight, weekends
    are light, and the quarter grows."""
    midnight = time.mktime(time.localtime(NOW)[:3] + (0, 0, 0, 0, 0, -1))
    out = [0.0] * MINUTES
    first = NOW - MINUTES * 60
    for ago in range(DAYS + 1):
        rng = random.Random("day %d" % ago)
        start = midnight - ago * DAY
        weekday = time.localtime(start + 12 * HOUR).tm_wday
        pace = rng.uniform(0.85, 1.15) * (0.55 if weekday == 5 else 0.4 if weekday == 6 else 0.9 if weekday == 4 else 1)
        spans = [(rng.gauss(8.8, 0.5), rng.gauss(18.3, 0.6), 1.0)]
        if ago == 0:
            pace, spans = 1.05, [(8.4, 24, 1.0)]
        elif rng.random() < 0.7:
            spans.append((19.9 + rng.random(), 22.6 + rng.random() * 1.2, 0.6))
        if rng.random() < 0.6:
            at = rng.uniform(0, 4)
            spans.append((at, at + rng.uniform(1.5, 4), 0.45))
        lunch, away = rng.gauss(12.5, 0.3), rng.uniform(0.4, 0.9)
        pace *= 0.55 + 0.45 * (1 - ago / DAYS)
        for m in range(1440):
            i, h = int((start + m * 60 - first) // 60), m / 60
            if 0 <= i < MINUTES:
                level = max(min(1, max(0, (h - a) / 0.7), max(0, (b - h) / 0.9)) * top for a, b, top in spans)
                if lunch < h < lunch + away:
                    level *= 0.4
                out[i] = pace * max(0.14, level)
    rng = random.Random("work")
    return [w * a * b for w, a, b in zip(out, drift(rng, MINUTES, 0.26, 45), drift(rng, MINUTES, 0.2, 4))]


WORK = simulate()


def work(t, width=60):
    """The mean of WORK over `width` seconds from t."""
    i = min(MINUTES - 1, max(0, MINUTES - int((NOW - t) // 60) - 1))
    span = WORK[i:i + max(1, int(width // 60))]
    return sum(span) / len(span)


# Dollars a minute over every Mac, at API prices, and Fable's and Codex's parts of them.
_rng = random.Random("spend")
SPEND = [1.35 * w * x for w, x in zip(WORK, drift(_rng, MINUTES, 0.3, 30))]
FABLE = [min(0.7, 0.2 * x) for x in drift(_rng, MINUTES, 0.6, 150)]
CODEX = [0.13 * x for x in drift(_rng, MINUTES, 0.6, 90)]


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
    daily = {}
    for i, usd in enumerate(SPEND):
        day = daily.setdefault(time.strftime("%Y-%m-%d", time.localtime(NOW - (MINUTES - i) * 60)), [0, 0])
        day[0] += usd
        day[1] += usd * CODEX[i]
    cost = [{"provider": p, "daily": [{"date": d, "totalCost": round(v[k], 2)} for d, v in sorted(daily.items(), reverse=True)][:95]}
            for k, p in enumerate(("claude", "codex"))]
    prints(home + "/codexbar", [("--provider codex", codex), ("--provider devin", devin), ("cost", cost)])


def usage_history(home):
    """95 days of Fleet's own samples and of claude-swap's log, so the 30- and 90-day ranges fill, ending at ACCOUNTS'
    numbers. One account takes most of the work at a time, as claude-swap moves between them."""
    step = 1800
    n = 95 * DAY // step
    times = [NOW - (n - i) * step for i in range(n)]
    rng, turns = random.Random("turns"), []
    while len(turns) < n:
        turns += [rng.choice(ACCOUNTS)[0]] * rng.randint(4, 14)
    done = {}  # each account's work up to each time
    for name, *_ in ACCOUNTS:
        total, row = 0.0, [0.0]
        for t, turn in zip(times, turns):
            total += work(t, step) * (1 if turn == name else 0.12)
            row.append(total)
        done[name] = row
    at = lambda name, t: done[name][min(n, max(0, int((t - times[0]) // step)))]
    lines, log = [], []
    for t in times:
        used, resets = {}, {}
        for name, now_used, left, _ in ACCOUNTS:
            reset = NOW + left * HOUR
            while reset - 7 * DAY > t:
                reset -= 7 * DAY
            full = now_used if reset > NOW else random.Random(name + str(round((NOW - reset) / DAY))).uniform(76, 99)
            began = at(name, reset - 7 * DAY)
            whole = at(name, min(NOW, reset)) - began or 1
            pct = round(full * min(1, (at(name, t) - began) / whole), 1)
            used["claude:" + name], resets["claude:" + name] = pct, iso(reset)
            log.append("%s - INFO - usage %s@example.com: 5h 10%% 7d %s%%" % (
                time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(t)), name, pct))
        lines.append(json.dumps({"at": iso(t), "used": used, "resets": resets}))
    put(home + "/Library/Application Support/Fleet/ai-usage/quotas-history.jsonl", "\n".join(lines) + "\n")
    put(home + "/.claude-swap-backup/claude-swap.log", "\n".join(log) + "\n")


def laptop():
    """The laptop's mac-load record each minute, oldest first: WORK, and builds that take most of its cores for minutes."""
    rng = random.Random("laptop")
    build, builds = 0, []
    for w in WORK:
        if build <= 0 and rng.random() < 0.035 * w:
            build, size = rng.randint(2, 9), rng.uniform(0.25, 0.5)
        builds.append(size if build > 0 else 0)
        build -= 1
    n = MINUTES
    cpu, gpu, disk, net, mem = (drift(rng, n, *x) for x in ((0.2, 2), (0.45, 6), (1.0, 2), (0.9, 3), (0.12, 240)))
    heat, out = 0.2, []
    for i, w in enumerate(WORK):
        b = min(0.98, 0.05 + 0.25 * w * cpu[i] + builds[i] * rng.uniform(0.85, 1.1))
        heat += (b - heat) * 0.35  # the chip warms and cools over a few minutes
        g = min(96, 5 + 17 * w * gpu[i])
        out.append({"ts": NOW - (n - 1 - i) * 60, "busy": round(b, 3), "per_core": round(b * 2.9 * rng.uniform(0.9, 1.1), 2),
                    "mem_used": round(min(88, 40 + 17 * mem[i] + 5 * min(w, 1.5)), 1), "swap_gb": 0, "gpu": round(g),
                    "cpu_temp": round(41 + 46 * heat + rng.gauss(0, 0.8), 1), "gpu_temp": round(39 + 34 * heat + rng.gauss(0, 0.6), 1),
                    "fan_rpm": round(1350 + max(0, heat - 0.2) * 4200 + rng.gauss(0, 12)), "disk_free_gb": 412,
                    "disk_r": round(2.2e7 * b * disk[i]), "disk_w": round(3.1e7 * b * disk[-i - 1]), "net_rx": round(1.1e6 * w * net[i] + 2e4),
                    "net_tx": round(2.4e5 * w * net[-i - 1] + 9e3), "cpu_w": round(38 * b, 1), "gpu_w": round(g / 9, 1),
                    "sys_w": round(7 + 60 * b + g / 9 + rng.gauss(0, 0.7), 1), "in_w": round(8 + 60 * b + g / 9, 1), "wifi_rssi": -52 + round(rng.gauss(0, 1.5))})
    return out


LAPTOP = laptop()
FULL_WH, LIMIT, PCT_NOW, VOLTS = 93.8, 80, 62, 11.9


def battery(home):
    """The laptop's battery: held at its charge limit on the charger, and drained by LAPTOP's own watts off it. It came
    off the charger today as long ago as those watts take to bring it to about PCT_NOW. Returns the percent it shows."""
    rng = random.Random("battery")
    draw = [r["sys_w"] for r in LAPTOP]
    wh, unplugged = 0.0, MINUTES
    while wh < (LIMIT - PCT_NOW - 0.5) / 100 * FULL_WH:
        unplugged -= 1
        wh += draw[unplugged] / 60
    away = [False] * MINUTES
    i = 0
    while i < unplugged - 300:
        if WORK[i] > 0.5 and rng.random() < 0.004:  # a meeting, a cafe, the couch
            n = rng.randint(25, 110)
            away[i:i + n] = [True] * n
            i += n
        i += 1
    away[unplugged:] = [True] * (MINUTES - unplugged)
    pct, samples = float(LIMIT), []
    for i, w in enumerate(draw):
        batt = -w if away[i] else min(58, (LIMIT - pct) / 100 * FULL_WH * 60) if pct < LIMIT - 0.05 else 0
        pct = max(8, min(LIMIT, pct + batt / 60 / FULL_WH * 100))
        samples.append({"t": NOW - (MINUTES - 1 - i) * 60, "pct": round(pct), "draw": w, "batt": round(batt, 1), "ac": not away[i]})
    now = draw[-1]
    recent = [dict(samples[-1], t=NOW - (36 - k) * 10, draw=round(now * x, 1), batt=round(-now * x, 1))
              for k, x in enumerate(drift(rng, 37, 0.09, 3))]
    recent[-1].update(draw=now, batt=-now)
    full = FULL_WH / VOLTS * 1000
    reading = {"pct": samples[-1]["pct"], "external": False, "charging": False, "full": False, "remainingMAh": round(full * pct / 100),
               "maxMAh": round(full), "designMAh": 8579, "cycles": 128, "volts": VOLTS, "amps": round(-now / VOLTS, 2), "celsius": 31.4}
    users = (("swift-frontend", 64.0), ("WindowServer", 23.0), ("node", 19.0), ("Safari", 11.0), ("Claude Code", 8.5))
    # Every minute of the last day, and every tenth before it.
    put(home + "/battery.json", json.dumps({"reading": reading, "recent": recent, "day": samples[-1440:], "long": samples[:-1440:10],
                                            "users": [{"name": n, "power": p} for n, p in users]}))
    return reading["pct"]


def macs(home, charge):
    with open(os.path.join(ROOT, "Mac/Tests/Fixtures/macs.json")) as f:
        doc = json.load(f)
    groups = [("my-app: swift build", 287.0, 14, 2900, 8.4), ("Claude Code", 94.0, 31, 7400, 2.6), ("web: npm test", 61.0, 9, 1700, 2.2),
              ("WindowServer", 23.0, 1, 210, 1.1), ("Safari", 11.0, 8, 1900, 0.6)]
    here = LAPTOP[-1]
    # name, symbol, color, role, load per core, CPU, GPU and memory percent, CPU temperature, fan rpm
    looks = [("Laptop", "laptopcomputer", "green", "daily", here["per_core"], here["busy"] * 100, here["gpu"], here["mem_used"],
              here["cpu_temp"], here["fan_rpm"]),
             ("Studio", "macstudio", "blue", "worker", 1.2, 53, 18, 57, 58.0, 1330), ("Mini", "macmini", "purple", "worker", 2.3, 78, 9, 81, 74.0, 2710),
             ("Air", "laptopcomputer", "orange", "worker", 0.4, 13, 4, 38, 46.0, 0)]
    while len(doc["macs"]) < len(looks):
        doc["macs"].append(copy.deepcopy(doc["macs"][-1]))
    for m, (name, symbol, color, role, per_core, cpu, gpu, mem, temp, rpm) in zip(doc["macs"], looks):
        cores = m["cores"]
        # heavy's room on each Mac, as hostload's builds_state gives it: the Mini is past its load mark, with builds waiting.
        m["builds"] = {"Laptop": {"waiting": 0, "room": 2, "full": []}, "Studio": {"waiting": 0, "room": 5, "full": []},
                       "Mini": {"waiting": 2, "room": 0, "full": ["load"]}, "Air": {"waiting": 0, "room": 3, "full": []}}[name]
        m.update(key=name, name=name, host=name, symbol=symbol, color=color, role=role, ssh=None if m["here"] else name.lower(), per_core=per_core,
                 load=[per_core * cores, per_core * cores * 0.93, per_core * cores * 0.81], status="calm", level=0, load_level=0,
                 free_level=0, badge=None, heavy=[], untracked=[], low_disk=None, locks=[], sims=[], placements=None, watchdog=None,
                 power_tool=True, fans=dict(m["fans"], installed=True, mode="auto", pinned=False, up=False, forced=False))
        if name == "Laptop":
            m["heavy"] = [{"slot": 1, "pid": 4120, "cmd": "swift build", "where": "my-app", "secs": 143}]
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
        r["gpu"].update(util=gpu, usage=gpu, watts=round(gpu / 9, 1))
        r["sensors"].update(cpu_temp=temp, gpu_temp=temp - 5)
        sys_w = here["sys_w"] if m["here"] else round(7 + 0.6 * cpu + gpu / 9, 1)
        r["power"].update(cpu_w=round(0.38 * cpu, 1), gpu_w=round(gpu / 9, 1), sys_w=sys_w, sys_in_w=sys_w + 1, on_battery=m["here"],
                          battery_pct=charge)
        r["disk"].update(free=412 * 10 ** 9, read_mbps=here["disk_r"] / 1e6, write_mbps=here["disk_w"] / 1e6)
        m["disk"]["free"] = 412 * 10 ** 9
        r["network"].update(down_bps=here["net_rx"], up_bps=here["net_tx"])
        r["network"]["wifi"].update(rssi=here["wifi_rssi"], tx_mbps=1729)
        m["battery"] = {"pct": charge, "ac": not m["here"]} if m["here"] else None
        for f in r["sensors"]["fans"]:
            f["rpm"] = rpm
    # The last 3 minutes, 10 seconds apart, ending at the numbers above.
    def lately(name, now, spread):
        x = drift(random.Random(name), 18, spread, 3)
        return [round(min(100, max(1, now * v / x[-1])), 1) for v in x]
    doc["histories"] = {name: [list(p) for p in zip([NOW - (17 - i) * 10 for i in range(18)], lately(name + "cpu", cpu, 0.22),
                                                    lately(name + "gpu", gpu, 0.3), lately(name + "mem", mem, 0.015))]
                        for name, _, _, _, _, cpu, gpu, mem, _, _ in looks}
    doc.update(watchdog=None, menu="/usr/bin/false")
    put(home + "/macs.json", json.dumps(doc))
    records = {}
    for r in LAPTOP[-7 * 1440:]:
        records.setdefault(time.strftime("%Y-%m-%d", time.localtime(r["ts"])), []).append(r)
    for day, rows in records.items():
        put(home + "/.local/share/fleet/mac-load/logs/load/%s.jsonl" % day, "".join(json.dumps(r) + "\n" for r in rows))
    # The other Macs' last 3 hours, a record a minute, ending at the numbers above. Screenshots.swift reads them in
    # place of each Mac's own records, which the app gets over ssh.
    for name, _, _, _, per_core, cpu, gpu, mem, _, _ in looks[1:]:
        rng = random.Random(name + "minutes")
        c, g, x = drift(rng, 180, 0.3, 8), drift(rng, 180, 0.5, 10), drift(rng, 180, 0.04, 60)
        put(home + "/macs-minutes/%s.jsonl" % name.lower(), "".join(json.dumps({
            "ts": NOW - (179 - i) * 60, "busy": round(min(0.99, cpu / 100 * c[i] / c[-1]), 3), "per_core": round(per_core * c[i] / c[-1], 2),
            "gpu": round(min(99, gpu * g[i] / g[-1])), "mem_used": round(min(96, mem * x[i] / x[-1]), 1)}) + "\n" for i in range(180)))
    # The 30- and 90-day ranges read sample.py --hourly: one averaged row an hour, oldest first.
    hours = [LAPTOP[i:i + 60] for i in range(0, MINUTES, 60)]
    hourly = [{k: round(sum(r[k] for r in rows) / len(rows), 3) for k in rows[0]} for rows in hours]
    put(home + "/.local/share/fleet/mac-load/hourly.jsonl", "".join(json.dumps(r) + "\n" for r in hourly))
    put(home + "/.local/share/fleet/mac-load/sample.py",
        "import os, sys\nsys.stdout.write(open(os.path.join(os.path.dirname(os.path.abspath(__file__)), 'hourly.jsonl')).read())\n")


# The Pipeline's made-up projects: name, how it lands, its bar's color, merges in a busy hour.
PROJECTS = [("my-app", "prs", "blue", 8.0), ("web", "prs", "green", 4.9), ("infra", "main", "orange", 3.1)]
# The projects Other adds up, with merges in a busy hour.
OTHERS = [("docs-site", 1.3), ("dotfiles", 0.8), ("scripts", 1.0)]
MACS = [("Laptop", "laptopcomputer", "green", "daily", 7), ("Studio", "macstudio", "blue", "worker", 11),
        ("Mini", "macmini", "purple", "worker", 6), ("Air", "laptopcomputer", "orange", "worker", 2)]
# stage, minutes in it, name: what ParaDev lists on each Mac, as the stage hook files it.
WORKSPACES = {
    "Laptop": [("quick", 38, "🔧 Fix login"), ("grill", 21, "🎨 Settings redesign"), ("review", 12, "📦 Release 1.4"),
               ("running", 6, "🚀 Build wave"), ("done", 50, "📝 Onboarding copy"), ("running", 17, "🔔 Quiet hours"),
               ("running", 2, "🖼️ Image cache"), ("done", 95, "🧾 Invoice PDF"), ("parked", 1500, "🌙 Dark icons")],
    "Studio": [("running", 14, "🧪 Flaky test"), ("running", 3, "🔍 Search speed"), ("peek", 9, "📈 Usage chart"),
               ("quick", 7, "🐛 Crash on resume"), ("done", 80, "🗂️ Cache cleanup"), ("running", 22, "🌐 Offline mode"),
               ("running", 41, "🔐 Passkeys"), ("running", 8, "📤 Bulk export"), ("review", 26, "🧮 Totals row"),
               ("done", 130, "🪵 Log rotation"), ("running", 1, "🧱 Schema move"), ("running", 33, "🎯 Drag and drop")],
    "Mini": [("review", 31, "🧭 Nav bar"), ("running", 11, "⚡ Cold start"), ("parked", 600, "🧹 Old flags"),
             ("running", 19, "📱 iPad layout"), ("done", 64, "🔤 Font sizes"), ("running", 5, "🧵 Thread view")],
    "Air": [("running", 24, "📚 Docs search"), ("done", 45, "🔗 Link checker")],
}


def merge_times(name, rate):
    """Made-up merge times over the last 90 days, about `rate` in a busy hour, bunched as reviews and queues bunch them."""
    rng = random.Random("merges " + name)
    bunch = drift(rng, MINUTES, 0.5, 20)
    return [NOW - (MINUTES - i) * 60 + rng.random() * 60 for i in range(MINUTES - 90 * 1440, MINUTES - 1)
            if rng.random() < rate / 60 * WORK[i] * bunch[i]]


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
    landed = {name: merge_times(name, rate) for name, rate in [(p[0], p[3]) for p in PROJECTS] + OTHERS}
    last_day = {name: [t for t in stamps if t > NOW - DAY] for name, stamps in landed.items()}
    merges = {}
    for name, lands, _, _ in PROJECTS:
        if lands == "prs":
            stamps = last_day[name]
            merges[name] = {"hours": per_hour(stamps), "last_hour": [], "merged_at": [round(t) for t in stamps], "stale": False}
    by_repo = {name: [round(t) for t in last_day[name]] for name in [p[0] for p in PROJECTS if p[1] == "main"] + [o[0] for o in OTHERS]}
    every = sorted(t for v in by_repo.values() for t in v)
    merges["Other"] = {"hours": per_hour(every), "last_hour": [], "merged_at": every, "stale": False,
                       "repos": {k: len(v) for k, v in by_repo.items()}, "by_repo": by_repo}
    agents = lambda n: {"working": [{"name": "agent", "project": PROJECTS[i % 3][0]} for i in range(n)], "waiting": [], "idle": 1}
    put(out + "fleet.json", json.dumps({"at": iso(NOW - 40), "merges": merges, "queue": {"stopped": False, "batch": None, "waiting": []},
                                        "agents": {"This Mac": agents(7), "Other Mac": agents(19)}, "load": {}, "cloud": [], "absent": []}))
    # merges.py: 90 days by local hour, from the first midnight.
    start = time.mktime(time.localtime(NOW - 89 * DAY)[:3] + (0, 0, 0, 0, 0, -1))
    hours = int((NOW - start) // HOUR) + 1

    def history(name):
        counts = [0] * hours
        for t in landed[name]:
            if t >= start:
                counts[int((t - start) // HOUR)] += 1
        return counts
    others = {name: history(name) for name in by_repo}
    put(out + "merges.json", json.dumps({"start": start, "days": 90, "missing": [], "projects": others,
                                         "repos": dict({name: history(name) for name, *_ in PROJECTS},
                                                       Other=[sum(v[h] for v in others.values()) for h in range(hours)])}))
    # flow.py: each change's landed time and its stages in minutes (waiting, building, landing, total, lead, reviewing).
    flow = {}
    crowd = drift(rng, MINUTES, 0.35, 120)  # a queue that backs up for an hour or two slows every project
    for k, name in enumerate([p[0] for p in PROJECTS] + ["Other"]):
        rows = []
        for t in landed[name] if k < 3 else sorted(t for o, _ in OTHERS for t in landed[o]):
            b, r = rng.lognormvariate(3.5, 0.7), rng.lognormvariate(2.2, 0.6) if k < 2 else None
            l = rng.lognormvariate((2.3, 2.0, 1.5, 1.2)[k], 0.55) * crowd[int((t - NOW) // 60)]
            w = rng.lognormvariate(4.2, 1.1) if rng.random() < 0.4 else None
            lead = b + l + (r or 0)
            rows.append([round(t), w and round(w), round(b), round(l, 1), w and round(w + lead), round(lead), r and round(r)])
        flow[name] = rows
    put(out + "flow.json", json.dumps({"repos": flow, "missing": []}))
    # blockers.py --fleet: session-hours by what held them up, by day, hour and 10 minutes.
    def parts(at, width):
        b, h = work(at, width), width / HOUR
        each = lambda mean, spread: round(mean * b * h * rng.lognormvariate(-spread * spread / 2, spread), 2)
        return {"working": each(21, 0.12), "owner": each(6, 0.45), "systems": each(1.2, 0.8), "tokens": each(0.6, 1.0), "compute": each(1.8, 0.6)}
    today = datetime.date.fromtimestamp(NOW)  # By calendar day, so a daylight-saving change never repeats a date.
    days = []
    for d in range(89, -1, -1):
        day = today - datetime.timedelta(days=d)
        began = time.mktime(day.timetuple())
        days.append(dict(parts(began, min(DAY, NOW - began)), day=day.isoformat()))
    bins = lambda width, n: [dict(parts(NOW - (i + 1) * width, width), start=round(NOW - (i + 1) * width)) for i in range(n - 1, -1, -1)]
    put(out + "blockers.json", json.dumps({"days": days, "hours": bins(HOUR, 24), "slots": bins(600, 12), "first": NOW - 90 * DAY,
                                           "now": {"working": 15, "owner": 6, "systems": 1}, "replies": None, "missing": []}))
    # blockers.py --waiting: what waits on you now, and every workspace on each Mac.
    lists = [{"name": mac, "at": NOW - 30, "workspaces": [{"stage": s, "since": NOW - m * 60, "name": n} for s, m, n in WORKSPACES[mac]]}
             for mac, *_ in MACS]
    on_you = [w for m in lists for w in m["workspaces"] if w["stage"] in ("quick", "grill", "review")]
    put(out + "waiting.json", json.dumps({"count": len(on_you), "oldest": min(w["since"] for w in on_you), "until": NOW + 3600,
                                          "held": {}, "batch": {"since": NOW - 25 * 60, "new": 4, "ready": False, "ready_at": NOW + 20 * 60},
                                          "macs": lists, "missing": []}))
    # live.py on each Mac: sessions and spawned agents each minute for 2 hours, and spend.
    n = 120
    # Each Mac's part of the dollars each minute, by its sessions; the parts add up to 1.
    parts_of = {m[0]: [m[4] * x for x in drift(random.Random("share " + m[0]), 10080, 0.25, 60)] for m in MACS}
    whole = [sum(row) for row in zip(*parts_of.values())]
    for mac, _, _, _, now_working in MACS:
        rng = random.Random("live " + mac)
        pace = [w * x for w, x in zip(WORK[-n:], drift(rng, n, 0.12, 15))]
        smooth = [sum(pace[max(0, i - 7):i + 1]) / len(pace[max(0, i - 7):i + 1]) for i in range(n)]  # a session outlives a minute
        top = [round(now_working * (0.35 + 0.65 * x / smooth[-1])) for x in smooth]
        sub = [round(x * 1.5 * v) for x, v in zip(top, drift(rng, n, 0.16, 8))]
        # Cut into live.py's buckets for each window the Spend card can draw.
        share = [x / w for x, w in zip(parts_of[mac], whole)]
        codex = [s * c * x for s, c, x in zip(SPEND[-10080:], CODEX[-10080:], share)]
        claude = [s * x for s, x in zip(SPEND[-10080:], share)]
        fable = [c * f for c, f in zip(claude, FABLE[-10080:])]
        cuts = lambda row: {str(w): [round(sum(row[i:i + b]), 3) for i in range(10080 - w, 10080, b)]
                            for w, b in ((30, 2), (120, 5), (720, 30), (1440, 60), (10080, 420))}
        sums = lambda b: {k: round(sum(v), 2) for k, v in b.items()}
        buckets, fables, codexes = cuts(claude), cuts(fable), cuts(codex)
        put(out + "live-%s.json" % mac.lower(), json.dumps({
            "host": mac, "now": NOW, "start": NOW - (n - 1) * 60, "top": top, "headless": [x // 2 for x in top], "sub": sub,
            "codex": [round(x * 0.2) for x in top], "usd": [round(x, 3) for x in claude[-n:]], "usd_min": sums(buckets),
            "usd_buckets_min": buckets, "covered_min": 10140, "fable_min": sums(fables), "fable_buckets_min": fables, "fable_covered_min": 10140,
            "codex_usd": [round(x, 3) for x in codex[-n:]], "codex_usd_min": sums(codexes), "codex_usd_buckets_min": codexes,
            "codex_covered_min": 10140, "codex_unsorted": 0}))
    # starts.py on each Mac: sessions started by hour over 30 days, by kind (0 yours, 1 headless, 2 subagent).
    for k, (mac, _, _, _, size) in enumerate(MACS):
        at, kind, ids = [], [], []
        for h in range(30 * 24, 0, -1):
            t = NOW - h * HOUR
            for i in range(int(size * work(t, HOUR) * 1.7 * rng.lognormvariate(0, 0.3) + rng.random())):
                at.append(int(t // HOUR))
                kind.append(0 if i % 3 == 0 else 2 if i % 3 == 1 else 1)
                ids.append("%s%08d" % (mac[0].lower(), len(ids)))
        put(out + "starts-%s.json" % mac.lower(), json.dumps({"host": mac, "at": at, "kind": kind, "id": ids, "kb": [40] * len(at)}))


# The launcher's projects, and its workspaces: stage, minutes in it, name with its mark, project, and the line it ended on.
GARDEN = ["Garden", "my-app", "web", "infra"]
THREADS = [("✋ quick", 9, "🚨 ✋ 🐛 Crash on resume", "my-app", "Quick: ship the fix in tonight's release?"),
           ("🔥 grill", 24, "⭐ 🔥 🎨 Settings redesign", "web", "Grill: answer Q1 to Q3"),
           ("✋ quick", 38, "✋ 🔧 Fix login", "my-app", "Quick: keep the old sign-in page?"),
           ("👀 review", 12, "👀 🌱 Raised beds", "Garden", "Review: do the late beds stand out?"),
           ("👀 review", 31, "👀 🧭 Nav bar", "web", "Review: is the bar small enough?"),
           ("🏃 running", 6, "🏃 🧪 Flaky test", "infra", "Running until 4:10")]


def launcher(home):
    """ParaDev's command and the stage hook, as the launcher runs them, each printing invented sessions."""
    host = "0000-demo"
    rows = [{"id": "ws-%d" % i, "name": name, "projectId": "p-" + project, "hostId": host, "tags": stage,
             "updatedAt": iso(NOW - m * 60), "lastActivityAt": iso(NOW - m * 60), "createdAt": iso(NOW - DAY)}
            for i, (stage, m, name, project, _) in enumerate(THREADS)]
    prints(home + "/.paradev/bin/paradev", [
        ("projects list", [{"id": "p-" + name, "name": name} for name in GARDEN]), ("--archived", []), ("ws list", rows)])
    facts = [{"ws": "ws-%d" % i, "priority": "urgent" if "🚨" in name else "high", "name": name, "said_at": NOW - m * 60, "kind": "stop",
              "stage": stage.split()[1], "line": line, "mine": NOW - m * 60 - 600, "blocked": False, "due": None, "auto": None}
             for i, (stage, m, name, _, line) in enumerate(THREADS) if name[0] in "🚨⭐"]
    prints(home + "/.claude/hooks/fleet/session-stage.py", [
        ("facts", {"v": 1, "at": NOW, "rows": facts}), ("prompts", {"v": 1, "rows": {}, "said": {}, "names": {}})])
    wait = lambda i: {"id": "ws-%d" % i, "name": THREADS[i][2].split(" ", 2)[2], "ask": THREADS[i][4], "minutes_ago": THREADS[i][1]}
    put(home + "/card.json", json.dumps({"urgent": [wait(0)], "important": [wait(1)]}))


def draw_launcher(app, home, env, renders):
    """Its pictures by their name in docs/images, drawn by the launcher in `app`. None below the macOS it needs."""
    if int(platform.mac_ver()[0].split(".")[0]) < 26:
        print("The launcher needs macOS 26, so its pictures aren't drawn here.")
        return {}
    # A Debug build keeps libraries beside the program.
    inside = [f for f in glob.glob(os.path.join(app, "Contents/Helpers/*.app/Contents/MacOS/*")) if not f.endswith(".dylib")]
    if len(inside) != 1:
        sys.exit("No launcher in %s: rebuild it (scripts/test.sh)" % app)
    launcher(home)
    panels, cards = os.path.join(renders, "launcher"), os.path.join(renders, "cards")
    # On a clear background, since GitHub's page is white or nearly black.
    for folder, more in ((panels, []), (cards, ["--urgent-fixture", home + "/card.json"])):
        subprocess.run([inside[0], "--snapshot", folder, "--clear"] + more, env=env, check=True, timeout=180)
    drawn = {"launcher-switch-dark.png": os.path.join(renders, "launcher-switch-dark.png"),
             "launcher-switch-light.png": os.path.join(renders, "launcher-switch-light.png")}
    for name, folder, file in (("prompt", panels, "prompt"), ("queue", panels, "queue"), ("card", cards, "card-mixed")):
        drawn["launcher-%s-dark.png" % name] = os.path.join(folder, file + ".png")
        drawn["launcher-%s-light.png" % name] = os.path.join(folder, file + "-light.png")
    return drawn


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
    updates = None
    if "--updates" in argv:
        i = argv.index("--updates")
        if i + 1 >= len(argv):
            sys.exit("usage: scripts/screenshots.py [app] --updates <dir>")
        updates = os.path.abspath(argv[i + 1])
        del argv[i:i + 2]
    app = argv[0] if argv else APP
    out = updates or clear or os.path.join(ROOT, "docs/images")
    os.makedirs(out, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="fleet-demo-") as home:
        accounts(home)
        usage_history(home)
        macs(home, battery(home))
        pipeline(home)
        renders = os.path.join(home, "renders")
        env = dict(os.environ, HOME=home, CFFIXED_USER_HOME=home, FLEET_CODEXBAR=home + "/codexbar")
        if updates:
            os.makedirs(renders)
            subprocess.run([os.path.join(app, "Contents/MacOS/Fleet Dev"), "--snapshot-updates", renders, "-pipelineRange", "10080"], env=env, check=True, timeout=300)
            # All of them or none, so a picture that wasn't drawn never leaves an older one in its place.
            views = ("quotas", "battery", "macs", "pipeline", "macs-long-footer", "narrowest-long-footer", "battery-unread")
            drawn = [f"{view}-{row}-{look}.png" for view in views for row in ("row", "no-row") for look in ("light", "dark")]
            drawn += [f"launcher-{state}-{row}-{look}.png" for state in ("off", "starting", "on", "stopped", "another")
                      for row in ("row", "no-row") for look in ("light", "dark")]
            missing = [n for n in drawn if not os.path.exists(os.path.join(renders, n))]
            if missing:
                sys.exit("not drawn: " + ", ".join(missing))
            for n in drawn:
                shutil.copy(os.path.join(renders, n), out)
                print(os.path.join(out, n))
            return
        subprocess.run([os.path.join(app, "Contents/MacOS/Fleet Dev"), "--screenshots", renders, "-pipelineRange", "10080"], env=env, check=True, timeout=180)
        # The app draws each on a clear background too, in parts/: pop-<name> for a popover, menubar.png for the strip.
        names = ("macs.png", "quotas.png", "battery.png", "pipeline.png", "menubar.png")
        sources = {n: os.path.join(renders, "parts", n if n == "menubar.png" else "pop-" + n) if clear else os.path.join(renders, n)
                   for n in names}
        if not clear:
            sources.update(draw_launcher(app, home, env, renders))
        # All of them or none, so a build from before the clear strip leaves the folder as it was.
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
