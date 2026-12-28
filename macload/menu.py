#!/usr/bin/python3
"""WorkerStats' menu: the menu bar item and the dropdown for both Macs.

WorkerStats (~/.local/share/worker-stats/) runs stats.sh every 10 s, and
stats.sh runs the installed copy of this file. Its first line is
the H2 line WorkerStats draws (the worker's CPU, GPU and memory history as
three lines in one graph, CPU % above memory % beside it, and disk and battery
only when they need attention);
see first_line(). WorkerStats still reads an H1 line and the older grid of
"text:level" cells, as main.swift.bak-20261120 did, if it ever gets one.

The rest are SwiftBar-style lines. WorkerStats reads font=, size=, color=,
bash= with param1..N, refresh=, checked=true, and "--" for a submenu item.

One ssh round trip per refresh: collect.py goes to the worker over stdin
with --macmon, and this Mac's collect runs in process meanwhile.

    menu.py                      print the menu
    menu.py act HOST ACTION ...  run one clicked action (HOST is local or the
                                 worker's ssh alias) and log it
    menu.py copy-fan-install     put the one-time fan install command on the clipboard
    menu.py json                 the same reading as JSON, for the Quotas app's Macs item, with every
                                 hosts.json Mac in "macs" (see mac_entry)
    menu.py json --only KEY      one Mac's entry, fast, for the open popover

The worker's Fans row has three radio items, Follow load, Pin at max and
Automatic, each `act WORKER fans follow|pinned|auto` (collect.action_fans).
Under DISK_WARN_GB free, a Mac's disk rows add a warning line with reap.py's
last low-disk cleanup. It posts no notification.

Source: the mac-load folder (MACLOAD_REL). install.sh copies it beside collect.py into
~/.local/share/worker-stats/mac-load/, outside ~/Desktop, so WorkerStats needs
no Desktop folder permission.
"""
import datetime
import fcntl
import json
import math
import os
import shlex
import subprocess
import sys
import time

HERE = os.path.dirname(os.path.realpath(__file__))
sys.path.insert(0, HERE)
import collect  # noqa: E402
import hostload  # noqa: E402  install.sh copies it, and hosts.json, beside this file

COLLECT = os.path.join(HERE, "collect.py")
STATE_DIR = os.path.expanduser("~/.local/state/mac-load")
# mac-load's folder, relative to home: the source the sampler, heavy and the hooks run from.
MACLOAD_REL = ".local/share/fleet/mac-load"
LOG_FOLDER = os.path.join(os.path.expanduser("~"), MACLOAD_REL, "logs")
WORKER = "ember"   # worker Mac on Tailscale
WORKER_FAN_INSTALL = "ssh -t %s '%s'" % (WORKER, collect.FAN_INSTALL)
PY = "/usr/bin/python3"
SSH = ["/usr/bin/ssh"] + hostload.SHARED_SSH + ["-o", "ConnectTimeout=3", WORKER]
WORKER_TIMEOUT = 4.5             # seconds; macmon alone samples for 0.8 s
LOAD_AMBER, LOAD_RED = 2.0, 4.0  # load per core

# Pairs are light,dark.
TEXT, MUTED = "#1D1D1F,#F5F5F7", "#6E6E73,#AEAEB2"
LEVEL_COLORS = (TEXT, "#A85B00,#FFB340", "#C62828,#FF6961")
GIB = 1024 ** 3


def level(val, warn, crit):
    return 2 if val >= crit else 1 if val >= warn else 0


def clean(text):
    return str(text).replace("|", "/").replace("\n", " ")


def heading(text):
    print("%s | size=11 color=%s" % (text, MUTED))


def row(text, lvl=0, prefix=""):
    print("%s%s | font=Menlo size=12 trim=false color=%s" % (prefix, clean(text), LEVEL_COLORS[lvl]))


def action(text, host, *args):
    params = " ".join("param%d=%s" % (i + 1, a) for i, a in
                      enumerate((os.path.realpath(__file__), "act", host) + args))
    print("--%s | bash=%s %s terminal=false refresh=true" % (clean(text), PY, params))


def meter(pct, width=12):
    filled = min(width, int(round(pct / 100 * width)))
    return "█" * filled + "░" * (width - filled)


def ago(ts):
    mins = int((time.time() - ts) / 60)
    return "%d min" % mins if mins < 120 else "%.1f h" % (mins / 60.0)


# ---------------------------------------------------------------- sections

HISTORY = os.path.join(STATE_DIR, "worker-history.json")
HIST_MAX, HIST_AGE = 18, 200     # 3 minutes at one sample per 10 s refresh
DISK_AMBER_GB, DISK_RED_GB = 60, 25
DISK_WARN_GB = 50   # reap.WARN_DISK_GB: the dropdown's warning line
SWAP_AMBER = 2 * GIB


def load_history(path=HISTORY):
    try:
        with open(path) as f:
            hist = json.load(f)
        # [time, cpu, gpu, mem]; samples saved before 2026-11-20 have no memory and get None.
        return [h + [None] * (4 - len(h)) for h in hist if isinstance(h, list) and len(h) in (3, 4)]
    except (OSError, ValueError, TypeError):
        return []


def save_history(hist, path=HISTORY):
    try:
        os.makedirs(os.path.dirname(path), exist_ok=True)
        tmp = path + ".%d" % os.getpid()
        with open(tmp, "w") as f:
            json.dump(hist, f)
        os.replace(tmp, path)
    except OSError:
        pass


def update_history(hist, now, cpu=None, gpu=None, mem=None):
    """Appends [time, cpu %, gpu %, memory %] when the worker answered, then keeps the last HIST_MAX
    samples no older than HIST_AGE seconds."""
    if cpu is not None:
        hist = hist + [[round(now, 1), round(cpu, 1), round(gpu or 0.0, 1),
                        None if mem is None else round(mem, 1)]]
    return [h for h in hist if -5 <= now - h[0] <= HIST_AGE][-HIST_MAX:]


def mem_level(pct, swap_used):
    return max(level(pct, 80, 90), 1 if (swap_used or 0) > SWAP_AMBER else 0)


def disk_cell(disk):
    """(GB free, level) when disk is worth showing in the menu bar, else None."""
    if not disk:
        return None
    gb = disk["free"] / 1e9
    if gb >= DISK_AMBER_GB:
        return None
    return int(gb), 2 if gb < DISK_RED_GB else 1


def cleanup_text(rec):
    """What reap.py's last low-disk cleanup did, from its low-disk.json record."""
    if not rec or not rec.get("ts"):
        return "No low-disk cleanup has run yet."
    n = len(rec.get("derived_data") or [])
    return "Cleanup at %s removed %d Xcode build folder%s (%.1f GB) and unavailable simulators." % (
        time.strftime("%H:%M", time.localtime(rec["ts"])), n, "" if n == 1 else "s", rec.get("derived_data_gb") or 0)


def batt_cell(batt):
    """(percent, level) when on battery, else None."""
    if not batt or batt.get("ac", True):
        return None
    return batt["pct"], 2 if batt["pct"] < 20 else 0


def readings(mm):
    """cpu %, gpu %, memory %, swap bytes from a macmon sample."""
    m = mm["memory"]
    return (mm["cpu_usage_pct"] * 100, mm["gpu_usage"][1] * 100, m["ram_usage"] / m["ram_total"] * 100,
            m.get("swap_usage", 0))


def first_line(mm, worker, hist):
    """H2 cpu=59:0 gpu=13:0 mem=57:0 cpuh=30,36,... gpuh=12,14,... memh=57,57,... [disk=22:2] [batt=64:0] off=0

    WorkerStats draws the three histories as lines in one graph and colors each line by its level;
    the numbers themselves are only in the dropdown. memh can be shorter than cpuh (older samples
    without memory); the graph lines up each series at its newest end."""
    hc = ",".join("%d" % round(h[1]) for h in hist)
    hg = ",".join("%d" % round(h[2]) for h in hist)
    hm = ",".join("%d" % round(h[3]) for h in hist if len(h) > 3 and h[3] is not None)
    parts = ["H2"]
    if mm:
        cpu, gpu, mem, swap = readings(mm)
        parts += ["cpu=%d:%d" % (min(99, round(cpu)), level(cpu, 70, 90)), "gpu=%d:%d" % (min(99, round(gpu)), level(gpu, 70, 90)),
                  "mem=%d:%d" % (min(99, round(mem)), mem_level(mem, swap))]
    else:
        parts += ["cpu=--:0", "gpu=--:0", "mem=--:0"]
    parts += ["cpuh=" + hc, "gpuh=" + hg, "memh=" + hm]
    d = disk_cell((worker or {}).get("disk"))
    if d:
        parts.append("disk=%d:%d" % d)
    bt = batt_cell((worker or {}).get("battery"))
    if bt:
        parts.append("batt=%d:%d" % bt)
    parts.append("off=%d" % (0 if mm else 1))
    return " ".join(parts)


CPU_BUSY = 85  # % of CPU in use at which a Mac reads busy whatever its load per core


def status(per_core, mem=None, cpu=None):
    """(word, level): overloaded when hostload.overloaded() says so (4 per core with its CPU saturated, or 10 per
    core) or at 90% memory, busy at 2 per core, 80% memory or CPU_BUSY% of its CPU in use. The CPU came in on
    2026-11-25, when Nova read calm at 1.8 per core with every core at 100%. On 2026-11-26 Ember read
    overloaded at 4.8 per core with half its CPU idle while heavy still sent it work; without a CPU reading,
    load decides, as in hostload."""
    busy = None if cpu is None else cpu / 100
    mem, cpu = mem or 0, cpu or 0
    if hostload.overloaded({"per_core": per_core, "cpu_busy": busy}) or mem >= 90:
        return "overloaded", 2
    if per_core >= LOAD_AMBER or mem >= 80 or cpu >= CPU_BUSY:
        return "busy", 1
    return "calm", 0


def trend(load):
    l1, _, l15 = load
    if l1 > l15 * 1.15:
        return "rising"
    if l1 < l15 * 0.85:
        return "falling"
    return "steady"


def per_core(data):
    """max(1-minute, 5-minute) load per core, as hostload.py reads a Mac. It decides the status word."""
    return max(data["load"][0], data["load"][1]) / data["cores"]


def load_now(data):
    """1-minute load per core, the number Fleet draws beside each Mac's CPU bar. The 5-minute load keeps a burst's
    number up for minutes after it ends: on 2026-12-22 Ember's row read 11 with its CPU 57% busy and a 1-minute
    load of 2 per core."""
    return data["load"][0] / data["cores"]


def load_row(data):
    pc = per_core(data)
    row("%-9s%.1f per core on %d cores, %s" % ("Load", pc, data["cores"], trend(data["load"])),
        level(pc, LOAD_AMBER, LOAD_RED))


def disk_battery_rows(data, always_battery):
    d = data.get("disk")
    if d:
        gb = d["free"] / 1e9
        row("%-9s%.0f GB free of %.0f GB" % ("Disk", gb, d["total"] / 1e9),
            2 if gb < DISK_RED_GB else 1 if gb < DISK_AMBER_GB else 0)
        if gb < DISK_WARN_GB:
            row("Low disk: under %d GB free. %s" % (DISK_WARN_GB, cleanup_text(data.get("low_disk"))), 2)
    b = data.get("battery")
    if b and (always_battery or not b["ac"]):
        row("%-9s%d%%, %s" % ("Battery", b["pct"], "plugged in" if b["ac"] else "on battery"),
            2 if not b["ac"] and b["pct"] < 20 else 0)


def worker_rows(mm, data):
    cpu, gpu, mem, swap = readings(mm)
    m = mm["memory"]
    row("%-9s%3.0f%%  %s" % ("CPU", cpu, meter(cpu)), level(cpu, 70, 90))
    row("%-9s%3.0f%%  %s" % ("GPU", gpu, meter(gpu)), level(gpu, 70, 90))
    row("%-9s%3.0f%%  %s  %.1f of %.0f GiB%s" % ("Memory", mem, meter(mem), m["ram_usage"] / GIB,
                                                  m["ram_total"] / GIB,
                                                  ", swap %.1f GiB" % (swap / GIB) if swap > 0.1 * GIB else ""),
        mem_level(mem, swap))
    disk_battery_rows(data, always_battery=True)
    load_row(data)
    temp, gtemp = mm["temp"]["cpu_temp_avg"], mm["temp"]["gpu_temp_avg"]
    row("Sensors", max(level(temp, 75, 90), level(gtemp, 75, 90)))
    row("%-8s%6.1f°C %6.1f W" % ("CPU", temp, mm["cpu_power"]), level(temp, 75, 90), prefix="--")
    row("%-8s%6.1f°C %6.1f W" % ("GPU", gtemp, mm["gpu_power"]), level(gtemp, 75, 90), prefix="--")
    row("%-8s%15.1f W" % ("System", mm["sys_power"]), level(mm["sys_power"], 60, 90), prefix="--")
    for f in mm.get("fans", []):
        row("%-8s%s of %s rpm" % ("Fan " + f["name"][-1], f["rpm"], f["max_rpm"]), prefix="--")
    fan_rows(mm, data.get("fans"))


FAN_ITEMS = (("follow", "Follow load"), ("pinned", "Pin at max"), ("auto", "Automatic"))


def fan_rows(mm, fans):
    """The Fans row (rpm and what the mode is doing now) and three radio items: Follow load, Pin at max,
    Automatic, with a checkmark on the current one."""
    rpm = ", ".join(str(f["rpm"]) for f in mm.get("fans", []))
    if not fans or not fans.get("installed"):
        if rpm:
            row("%-9s%s rpm, automatic" % ("Fans", rpm))
        print("Fan control not installed | size=12 color=%s" % MUTED)
        print("--Run once on Laptop, with your password: | size=11 color=%s" % MUTED)
        print("--%s | font=Menlo size=11 trim=false color=%s" % (clean(WORKER_FAN_INSTALL), TEXT))
        print("--Copy the command | bash=%s param1=%s param2=copy-fan-install terminal=false" %
              (PY, os.path.realpath(__file__)))
        return
    mode = fans.get("mode") or ("pinned" if fans.get("pinned") else "auto")
    forced = fans.get("forced")
    lvl = 0
    if mode == "pinned":
        state = "pinned at max" if forced else "pinning..."
        lvl = 0 if forced else 1
    elif mode == "follow":
        since = " since %s" % time.strftime("%H:%M", time.localtime(fans["since"])) if fans.get("since") else ""
        if fans.get("up"):
            level = fans.get("level") or 100
            at = "max" if level >= 100 else "%d%%" % level
            state = ("follow load, at %s%s" if forced else "follow load, going to %s%s") % (at, since)
        else:
            state = "follow load, automatic%s" % since
    else:
        state = "automatic"
    row("%-9s%s rpm, %s" % ("Fans", rpm, state), lvl)
    for key, label in FAN_ITEMS:
        params = " ".join("param%d=%s" % (n + 1, a) for n, a in
                          enumerate((os.path.realpath(__file__), "act", WORKER, "fans", key)))
        print("%s | bash=%s %s terminal=false refresh=true%s" % (label, PY, params,
                                                                 " checked=true" if key == mode else ""))


def heavy_rows(data):
    jobs = data.get("heavy") or []
    other = data.get("untracked") or []
    title = "%d RUNNING" % len(jobs) if jobs else "NONE RUNNING"
    if other:
        title += ", %d UNTRACKED" % len(other)
    heading("HEAVY JOBS: %s" % title)
    for j in jobs:
        row(j["cmd"])
        row("%s%s, slot %d, pid %d" % (j["where"] + ", " if j["where"] else "",
                                       ago(time.time() - j["secs"]) if j.get("secs") is not None else "age unknown",
                                       j["slot"], j["pid"]), prefix="--")
    for j in other:
        row(j["cmd"], 1)
        row("not started by heavy, takes a slot: %d%% CPU, %s, pid %d" % (
            j["cpu"], ago(time.time() - j["secs"]) if j.get("secs") is not None else "age unknown", j["pid"]),
            prefix="--")


def process_rows(data, host):
    heading("WHAT'S USING IT")
    for g in data.get("groups", []):
        row("%5.0f%%  %s" % (g["cpu"], g["label"]))
        row("%d busy process%s, %d MB" % (g["procs"], "" if g["procs"] == 1 else "es", g["rss_mb"]), prefix="--")
        for s in g.get("stop", []):
            action("Stop %s (pid %d, %d processes, %.0f%%)" % (s["desc"], s["pid"], s["procs"], s["cpu"]),
                   host, "stop", str(s["pid"]), str(s["start"]))
    sims = data.get("sims", [])
    if sims:
        heading("SIMULATORS: %d BOOTED" % len(sims))
        for s in sims:
            row("%s, %s" % (s["name"], s["runtime"]))
            action("Shut down %s" % s["name"], host, "sim-shutdown", s["udid"])
        row("Shut down all simulators")
        action("Shut down all %d" % len(sims), host, "sim-shutdown", "all")
    for lk in data.get("locks", []):
        h = lk.get("holder")
        name = "%s %s" % (lk["project"], lk["label"])
        if h and h["alive"]:
            row("%s: %s, pid %d, %s" % (name, h["phase"], h["pid"], ago(h["since"])))
        elif h:
            row("%s lock: stale, pid %d is gone (%s)" % (name, h["pid"], h["phase"]), 1)
        else:
            row("%s lock: free" % name)
        if lk.get("waiting"):
            row("%d waiting for the %s lock" % (lk["waiting"], name))


def watchdog_rows():
    try:
        with open(os.path.join(STATE_DIR, "nice-state.json")) as f:
            s = json.load(f)
    except (OSError, ValueError):
        row("Renice watchdog: no ticks yet")
        return
    above = s["per_core"] > s["threshold"]
    row("Renice watchdog: %s, %d in the last hour" % (
        "renicing above %.1f per core" % s["threshold"] if above else "idle below %.1f per core" % s["threshold"],
        s.get("last_hour", 0)))
    row("Last tick %s ago. Log in ~/%s/logs" % (ago(s["ts"]), MACLOAD_REL), prefix="--")
    print("--Open the log folder | bash=/usr/bin/open param1=%s terminal=false" % LOG_FOLDER)


# ---------------------------------------------------------------- actions

# The outcome protocol's version, as collect.py's OUTCOME: a caller that needs the kind checks the worker's installed
# menu.py for this text and runs nothing while it lacks it.
OUTCOME = "act --outcome 2"


def act(argv):
    """`act HOST ACTION ...` (HOST is local or an ssh alias), or `act powermode KEY MODE [SOURCE]`, which finds
    the Mac by its hosts.json key. Prints the action's line, as Fleet's popover and SwiftBar show it.

    `act --outcome HOST ACTION ...`, for a caller that needs the kind and not only the line, prints one JSON line
    instead: collect.py's outcome_of, {"outcome": "ran" | "refused" | "unsure", "line"}, or {"outcome": "unknown",
    "line", "exit"} when no outcome came back (ssh's or Python's exit and what it printed, so the caller can tell a Mac
    that was never reached), or {"outcome": "unsure", "line": "timed out"}."""
    outcome = argv[:1] == ["--outcome"]
    if outcome:
        argv = argv[1:]
    if argv[0] == "powermode":
        host, why = powermode_host(argv[1:])
        if host is None:
            print(json.dumps({"outcome": "refused", "line": why}) if outcome else why)
            sys.exit(2)
        argv = [host, "powermode"] + argv[2:]
    host, args = argv[0], argv[1:]
    sent = (["--outcome"] if outcome else []) + args
    if host == "local":
        cmd, stdin = [PY, COLLECT] + sent, None
    else:
        cmd, stdin = SSH[:-1] + [host, PY, "-"] + [shlex.quote(a) for a in sent], open(COLLECT, "rb")
    code = None
    try:
        r = subprocess.run(cmd, stdin=stdin or subprocess.DEVNULL, stdout=subprocess.PIPE,
                           stderr=subprocess.STDOUT, timeout=90, check=False)
        result, code = r.stdout.decode(errors="replace").strip(), r.returncode
    except subprocess.TimeoutExpired:
        result = "timed out"
    finally:
        if stdin:
            stdin.close()
    answer = act_outcome(result, code) if outcome else None
    entry = {"time": datetime.datetime.now().astimezone().isoformat(timespec="seconds"), "host": host, "action": args,
             "result": answer["line"] if answer else result}
    if answer:
        entry["outcome"] = answer["outcome"]
    try:
        os.makedirs(STATE_DIR, exist_ok=True)
        with open(os.path.join(STATE_DIR, "actions.jsonl"), "a") as f:
            f.write(json.dumps(entry) + "\n")
    except OSError:
        pass
    print(json.dumps(answer) if answer else result)


def act_outcome(result, code):
    """`act --outcome`'s answer from what collect.py printed and its exit (None when it timed out): collect.py's own
    outcome line, the last one that reads (ssh may print warnings before it), else "unknown" with the exit."""
    if code is None:
        return {"outcome": "unsure", "line": "timed out"}
    for line in reversed(result.splitlines()):
        try:
            got = json.loads(line)
        except ValueError:
            continue
        if isinstance(got, dict) and got.get("outcome") in ("ran", "refused", "unsure") \
                and isinstance(got.get("line"), str):
            return {"outcome": got["outcome"], "line": got["line"]}
    return {"outcome": "unknown", "line": result, "exit": code}


def powermode_host(args, macs=None):
    """(host for act, None) for `act powermode KEY MODE [SOURCE]`: "local" for this Mac, else its ssh alias.
    (None, why) when KEY isn't in hosts.json, has no alias, or the mode or source isn't one fleet-powermode takes."""
    if not 2 <= len(args) <= 3:
        return None, "usage: menu.py act powermode KEY low|auto|high [battery|charger]"
    key, mode, source = args[0], args[1], (args[2] if len(args) == 3 else None)
    if mode not in collect.POWER_MODES or (source is not None and source not in collect.POWER_SOURCES):
        return None, "usage: menu.py act powermode KEY low|auto|high [battery|charger]"
    macs = mac_list(here=hostload.this_mac()) if macs is None else macs
    mac = next((m for m in macs if m["key"] == key), None)
    if mac is None:
        return None, "no Mac %r in hosts.json" % key
    if mac["here"]:
        return "local", None
    if not mac.get("ssh"):
        return None, "no ssh alias for %s in hosts.json" % key
    return mac["ssh"], None


# ---------------------------------------------------------------- main

def worker_collect():
    """The worker's reading over ssh, stopped there too once WORKER_TIMEOUT is over (hostload.bounded)."""
    with open(COLLECT, "rb") as f:
        return subprocess.Popen(SSH + [hostload.bounded(WORKER_TIMEOUT, PY + " - --macmon")], stdin=f,
                                stdout=subprocess.PIPE,
                                stderr=subprocess.PIPE)


def worker_result(proc, deadline, timeout=WORKER_TIMEOUT):
    try:
        out, err = proc.communicate(timeout=max(0.1, deadline - time.time()))
    except subprocess.TimeoutExpired:
        proc.kill()
        try:
            proc.communicate(timeout=1)  # reap it; a stuck pipe doesn't hold the menu past the deadline
        except subprocess.TimeoutExpired:
            pass
        return None, "timed out after %.1f s" % timeout
    if proc.returncode != 0:
        lines = err.decode(errors="replace").strip().splitlines()
        return None, lines[-1] if lines else "exit %d" % proc.returncode
    try:
        return json.loads(out.decode()), None
    except ValueError:
        return None, "bad output"


def flat_readings(mm):
    """A flat summary of one macmon sample, for the status word's memory share. Raises on a macmon sample
    that lacks a field."""
    cpu, gpu, mem, swap = readings(mm)
    m = mm["memory"]
    return {
        "cpu": round(cpu, 1), "gpu": round(gpu, 1), "mem": round(mem, 1), "swap": swap,
        "ram_used": m["ram_usage"], "ram_total": m["ram_total"],
        "cpu_temp": mm["temp"]["cpu_temp_avg"], "gpu_temp": mm["temp"]["gpu_temp_avg"],
        "cpu_w": mm["cpu_power"], "gpu_w": mm["gpu_power"], "sys_w": mm["sys_power"],
        "fans": [{"name": f["name"], "rpm": f["rpm"], "max_rpm": f["max_rpm"]} for f in mm.get("fans", [])],
    }


def mac_json(data, mm=None):
    """One Mac's reading: collect.py's data plus the status word, load per core and trend. The status counts
    memory from the flat macmon summary (flat_readings), left in "readings"; mac_entry swaps collect.py's
    structured readings back in. Without a usable macmon sample, readings_error says why."""
    out = dict(data)
    out.pop("macmon", None)
    out.pop("readings", None)
    out.pop("readings_error", None)
    flat, err = None, data.get("macmon_error")
    if mm:
        try:
            flat = flat_readings(mm)
        except Exception as e:  # noqa: BLE001 - a macmon that drops a field leaves this one Mac's readings out
            err = ("macmon output unreadable: %s: %s" % (type(e).__name__, e))[:120]
    pc = per_core(data)
    out["status"], out["level"] = status(pc, flat["mem"] if flat else None, flat["cpu"] if flat else None)
    out["per_core"], out["trend"] = round(load_now(data), 2), trend(data["load"])
    if flat:
        out["readings"] = flat
    elif err:
        out["readings_error"] = err
    return out


# ---------------------------------------------------------------- every Mac in hosts.json
# `json` reads every Mac in hosts.json: this one in process, the others over ssh in parallel, each with macmon.
# "macs" lists them, the daily Mac first, then the rest in file order. `json --only KEY` reads one Mac, for the
# open popover's 2-second sampling, and leaves the histories alone.

HISTORIES = os.path.join(STATE_DIR, "histories.json")
REMOTE_TIMEOUT = 7.0                 # seconds for a remote Mac's whole round trip (4.5 until 2026-12-01: a
                                     # relayed ssh handshake to a Mac at load 30 took up to 4.4 s)
REMOTE_LAST = os.path.join(STATE_DIR, "remote-last.json")  # {key: {"ts", "data"}}: each Mac's last good reading
HOLD_SECS = 60.0                     # a missed reading shows the last good one when it's at most this old
PATIENT_SECS = 75.0                  # how long a patient read waits (patient_main)
REACH = os.path.join(STATE_DIR, "remote-reach.json")  # {key: [[time, answered, asked]]}, REACH_BUCKET apart
REACH_BUCKET, REACH_SECS = 600, 86400
PALETTE = ("green", "teal", "orange", "purple", "pink", "indigo")
FREE_AMBER_GB, FREE_RED_GB = 16, 8   # the menu bar's free-memory number turns amber (two heavy jobs), then red (one)
SWAP_GROWTH_AMBER = 0.5 * GIB         # ... and amber when swap grew this much in 5 minutes


# away's off switch for the spread (away/away's SPREAD_OFF): while it's there, away sends every session to the ui worker.
SPREAD_OFF = os.path.expanduser("~/.local/state/away-spread-off")


def mac_list(hosts=None, here=None, spread_off=None):
    """[{"key", "name", "role", "color", "symbol", "ssh", "here", "ui", "away"}] for hosts.json's Macs: the daily ones
    first, then the rest, each in file order. name is the label (Atlas) when set, else the name, else the key. role
    defaults to worker for a Mac marked "ui" and daily otherwise; color and symbol fall back by position. away is
    True for a Mac that `away` may move sessions to (hostload.takes_sessions: a worker that isn't spare or marked
    "sessions": false, or a rented Mac with "rented_projects": true), and only for the "ui" one while away's spread is
    off; whether it answers decides the rest."""
    hosts = hostload.MACS if hosts is None else hosts
    spread_off = os.path.exists(SPREAD_OFF) if spread_off is None else spread_off
    out = []
    for i, (key, f) in enumerate(hosts.items()):
        role = f.get("role") or ("worker" if f.get("ui") else "daily")
        out.append({"key": key, "name": f.get("shown") or f.get("label") or f.get("name") or key, "role": role,
                    "color": f.get("color") or PALETTE[i % len(PALETTE)],
                    "symbol": f.get("symbol") or ("laptopcomputer" if role == "daily" else "desktopcomputer"),
                    "ssh": f.get("ssh"), "here": key == here, "ui": f.get("ui") is True,
                    "away": hostload.takes_sessions(dict(f, role=role), rented=True)
                    and (not spread_off or f.get("ui") is True)})
    out = [m for m in out if m["role"] == "daily"] + [m for m in out if m["role"] != "daily"]
    return out




def legacy_worker(macs):
    """The Mac the text menu calls "Worker": the first other Mac marked "ui",
    else the first other Mac."""
    others = [m for m in macs if not m["here"]]
    ui = [m for m in others if (hostload.MACS.get(m["key"]) or {}).get("ui")]
    return (ui or others or [None])[0]


def ssh_for(alias, connect=3):
    return ["/usr/bin/ssh"] + hostload.SHARED_SSH + ["-o", "ConnectTimeout=%d" % connect, alias]


def remote_collect(alias, connect=3, wait=None):
    """One Mac's reading over ssh, stopped there too once the caller's wait (REMOTE_TIMEOUT unless given) is over
    (hostload.bounded)."""
    wait = REMOTE_TIMEOUT if wait is None else wait
    with open(COLLECT, "rb") as f:
        return subprocess.Popen(ssh_for(alias, connect) + [hostload.bounded(wait, PY + " - --macmon")], stdin=f,
                                stdout=subprocess.PIPE,
                                stderr=subprocess.PIPE)


LOCAL_GROUPS = os.path.join(STATE_DIR, "macs-local-groups.json")
REUSE_SECS = 10.0  # `json --only` reuses this Mac's process groups from a full reading this recent


def local_read(only=False, path=LOCAL_GROUPS, now=None, read=None):
    """This Mac's reading for `json`. A full reading saves its process groups (collect.REUSED) to path; with
    only (`json --only`, polled every 2 s while the popover is open), a full reading under REUSE_SECS old
    lends its groups, and this one skips the process table, grouping, energy and ps (collect's reuse)."""
    read = read or collect.collect
    now = time.time() if now is None else now
    if only:
        try:
            with open(path) as f:
                saved = json.load(f)
            age = now - float(saved["ts"])
            if 0 <= age < REUSE_SECS and isinstance(saved.get("groups"), dict):
                data = read(with_macmon=True, reuse=saved["groups"])
                data["groups_age"] = round(age, 1)
                return data
        except (OSError, ValueError, KeyError, TypeError):
            pass
    data = read(with_macmon=True)
    try:
        os.makedirs(os.path.dirname(path), exist_ok=True)
        tmp = "%s.%d" % (path, os.getpid())
        with open(tmp, "w") as f:
            json.dump({"ts": now, "groups": dict((k, data.get(k)) for k in collect.REUSED)}, f)
        os.replace(tmp, path)
    except OSError:
        pass
    return data


def read_macs(macs, local_collect=None, start=None, timeout=REMOTE_TIMEOUT):
    """{key: (data or None, error or None)}: the remote Macs over ssh in parallel, this one in process. Each remote
    read stops on its Mac once timeout is over."""
    start = start or (lambda alias: remote_collect(alias, wait=timeout))
    t0 = time.time()
    procs = {}
    for m in macs:
        if m["here"]:
            continue
        if not m.get("ssh"):
            procs[m["key"]] = None
            continue
        try:
            procs[m["key"]] = start(m["ssh"])
        except OSError as e:
            procs[m["key"]] = e
    found = {}
    for m in macs:
        if m["here"]:
            try:
                found[m["key"]] = ((local_collect or local_read)(), None)
            except Exception as e:  # noqa: BLE001 - never leave the menu blank over this Mac
                found[m["key"]] = (None, str(e)[:120])
    for key, proc in procs.items():
        if proc is None:
            found[key] = (None, "no ssh alias in hosts.json")
        elif isinstance(proc, OSError):
            found[key] = (None, str(proc)[:120])
        else:
            found[key] = worker_result(proc, t0 + timeout, timeout)
    return found


def read_json(path):
    """The dict in path, or {}."""
    try:
        with open(path) as f:
            data = json.load(f)
    except (OSError, ValueError):
        return {}
    return data if isinstance(data, dict) else {}


def edit_json(path, change):
    """change(the dict in path), saved and returned. One process at a time, since a full read, the popover's read
    and a patient read write these files at once."""
    try:
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path + ".lock", "w") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            data = read_json(path)
            change(data)
            tmp = "%s.%d" % (path, os.getpid())
            with open(tmp, "w") as f:
                json.dump(data, f)
            os.replace(tmp, path)
            return data
    except OSError:
        data = read_json(path)
        change(data)
        return data


def last_good(last, key):
    """(time, data) of a Mac's last good reading in REMOTE_LAST's dict, or (None, None)."""
    seen = last.get(key)
    if isinstance(seen, dict) and isinstance(seen.get("data"), dict) and seen.get("ts"):
        return float(seen["ts"]), seen["data"]
    return None, None


def hold_last(found, path=REMOTE_LAST, now=None):
    """found with each missed remote reading replaced by that Mac's last good one, marked "stale_s" (its age) and
    "stale_error" (why this one missed), so a slow round trip doesn't read as a Mac that's gone. A last reading
    over HOLD_SECS old leaves the miss as it is. Remembers each remote Mac's last good reading in path; this Mac's
    own reading never misses this way."""
    now = time.time() if now is None else now

    def remember(last):
        for key, (data, _) in found.items():
            if data is not None:
                last[key] = {"ts": now, "data": data}
    last = edit_json(path, remember)
    out = dict(found)
    for key, (data, err) in found.items():
        ts, seen = last_good(last, key)
        if data is None and ts is not None and 0 <= now - ts <= HOLD_SECS:
            out[key] = (dict(seen, stale_s=round(now - ts), stale_error=err), None)
    return out


def patient_main(key, path=REMOTE_LAST):
    """`patient KEY`: one read of a Mac that missed, given a minute where the usual read gets 3 s to connect and 7 s
    in all. On 2026-12-06 a relayed Ember took 8 s on average to answer a ping, so every connection was killed
    before it opened. The one this opens stays open (hostload.SHARED_SSH), and the usual reads use it. One runs at
    a time per Mac."""
    mac = next((m for m in mac_list(here=hostload.this_mac()) if m["key"] == key), None)
    if mac is None or mac["here"] or not mac.get("ssh"):
        return
    os.makedirs(STATE_DIR, exist_ok=True)
    with open(os.path.join(STATE_DIR, "patient-%s.lock" % key), "w") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            return
        data, _ = worker_result(remote_collect(mac["ssh"], connect=60, wait=PATIENT_SECS), time.time() + PATIENT_SECS,
                                PATIENT_SECS)
        if data is not None:
            edit_json(path, lambda last: last.update({key: {"ts": time.time(), "data": data}}))


def chase(found, macs):
    """Starts a patient read of each remote Mac that missed, apart from this process, which doesn't wait for it."""
    for m in macs:
        if not m["here"] and m.get("ssh") and found.get(m["key"], (True, None))[0] is None:
            try:
                subprocess.Popen([PY, "-I", os.path.realpath(__file__), "patient", m["key"]], stdin=subprocess.DEVNULL,
                                 stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
            except OSError:
                pass


def count_reach(found, path=REACH, now=None):
    """Adds this read of each remote Mac in found to its 10-minute bucket, for the popover's 24-hour strip."""
    now = time.time() if now is None else now
    start = int(now // REACH_BUCKET * REACH_BUCKET)

    def add(reach):
        for key, (data, _) in found.items():
            rows = [r for r in reach.get(key, []) if r[0] > now - REACH_SECS - REACH_BUCKET]
            if not rows or rows[-1][0] != start:
                rows.append([start, 0, 0])
            rows[-1][1] += data is not None
            rows[-1][2] += 1
            reach[key] = rows
    edit_json(path, add)


TAILSCALE = ("/Applications/Tailscale.app/Contents/MacOS/Tailscale", "/opt/homebrew/bin/tailscale",
             "/usr/local/bin/tailscale")


def tailnet():
    """`tailscale status --json`, or None."""
    exe = next((p for p in TAILSCALE if os.path.exists(p)), None)
    if exe is None:
        return None
    try:
        out = subprocess.run([exe, "status", "--json"], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=2,
                             check=False, env=dict(os.environ, TAILSCALE_BE_CLI="1")).stdout
        data = json.loads(out.decode())
    except (OSError, ValueError, subprocess.SubprocessError):
        return None
    return data if isinstance(data, dict) else None


SSH_WHY = (("could not resolve", "this Mac can't find its address"), ("refused", "it refuses SSH"),
           ("permission denied", "SSH turned down this Mac's key"), ("host key", "its SSH key changed"),
           ("no route", "there's no route to it"), ("unreachable", "there's no route to it"),
           ("timed out", "SSH times out"), ("timeout", "SSH times out"))


def why_quiet(mac, err, net):
    """One sentence on why a Mac didn't answer, saying only what was checked: Tailscale's view of it (net, from
    tailnet) and the SSH error. Never "off": a Mac off Tailscale may be asleep, off or without internet."""
    low = (err or "").lower()
    ssh = next((words for part, words in SSH_WHY if part in low), err or "it gave no reading")
    plain = ssh[:1].upper() + ssh[1:].rstrip(".") + "."
    name = ((hostload.MACS.get(mac["key"]) or {}).get("tailscale") or "").lower()
    if not name or not net:
        return plain
    if net.get("BackendState") != "Running" or (net.get("Self") or {}).get("Online") is False:
        return "This Mac isn't connected to Tailscale."
    peer = next((p for p in (net.get("Peer") or {}).values()
                 if str(p.get("DNSName") or "").lower().split(".")[0] == name), None)
    if peer is None:
        return plain
    if not peer.get("Online"):
        return "Off Tailscale: asleep, shut down or without internet."
    return "Online on Tailscale, but %s." % ssh.rstrip(".")


def quiet(found, macs, now=None):
    """{key: {"ts", "entry", "why", "reach"}} for each remote Mac with no reading: when it last answered, what it
    said then as mac_entry reads it, why it's quiet, and its last 24 hours. Both of the first two are None for a Mac
    that never answered."""
    now = time.time() if now is None else now
    missed = [m for m in macs if not m["here"] and found.get(m["key"], (True, None))[0] is None]
    if not missed:
        return {}
    last, reach, net = read_json(REMOTE_LAST), read_json(REACH), tailnet()
    out = {}
    for m in missed:
        ts, data = last_good(last, m["key"])
        out[m["key"]] = {"ts": ts, "entry": mac_entry(m, data, None, live=False) if data else None,
                         "why": why_quiet(m, found[m["key"]][1], net),
                         "reach": [r for r in reach.get(m["key"], []) if r[0] > now - REACH_SECS]}
    return out


def badge(readings):
    """"throttling" at thermal state serious or above, "over adapter" while the Mac draws more than its
    adapter gives (hostload.ADAPTER_MARGIN_W), else None."""
    if not readings:
        return None
    if (readings.get("sensors") or {}).get("thermal") in ("serious", "critical"):
        return "throttling"
    deficit = (readings.get("power") or {}).get("adapter_deficit")
    if deficit is not None and deficit > hostload.ADAPTER_MARGIN_W:
        return "over adapter"
    return None


POWER_BUSY_W = 100  # a Mac drawing this much on two readings in a row reads busy, even under its charger
POWER_HIGH = os.path.join(STATE_DIR, "power-high.json")  # {mac key: whether its last reading was at POWER_BUSY_W}


def power_high(key, watts, path=None):
    """Whether this reading and the Mac's last one both drew POWER_BUSY_W or more (macmon's sys_w), so one spike
    doesn't flip the word. Added 2026-11-25: Nova read calm at 118 to 130 W, when an idle Mac draws 15 to 30."""
    if watts is None:
        return False
    path = path or POWER_HIGH
    try:
        with open(path) as f:
            seen = json.load(f)
        seen = seen if isinstance(seen, dict) else {}
    except (OSError, ValueError):
        seen = {}
    hit = watts >= POWER_BUSY_W
    was = bool(seen.get(key))
    if seen.get(key) != hit:
        seen[key] = hit
        try:
            os.makedirs(os.path.dirname(path), exist_ok=True)
            tmp = "%s.%d" % (path, os.getpid())
            with open(tmp, "w") as f:
                json.dump(seen, f)
            os.replace(tmp, path)
        except OSError:
            pass
    return hit and was


def mac_entry(mac, data, err, live=True):
    """One entry of "macs": the Mac's identity, its status and free GB as hostload reads them, its load per core
    now (load_now), the structured readings, and collect.py's groups, jobs, locks, sims, fans and watchdog. A reading this
    can't read marks only this Mac's entry, with status "error". live is False for a reading from before the Mac
    went quiet, which power_high doesn't count."""
    out = {k: mac[k] for k in ("key", "name", "role", "color", "symbol", "here")}
    out["ui"] = mac.get("ui") is True  # the worker away sends pinned projects' sessions to, and UI work runs on
    out["away"] = mac.get("away") is True  # a worker away and Check-in may move sessions to
    out.update(install_commands(mac))
    if data is None:
        out.update({"status": "unreachable", "level": 1, "per_core": None, "load_level": None, "free_gb": None,
                    "free_level": None, "trend": None, "badge": None, "error": err or "no reading",
                    "readings": None, "powermode": None, "power_modes": None, "power_tool": None})
        return out
    try:
        return _mac_entry(out, data, err, live)
    except Exception as e:  # noqa: BLE001 - one Mac's bad reading doesn't empty the others
        out.update({"status": "error", "level": 1, "per_core": None, "load_level": None, "free_gb": None,
                    "free_level": None, "trend": None, "badge": None, "readings": None,
                    "error": ("unreadable reading: %s: %s" % (type(e).__name__, e))[:120]})
        return out


FAN_INSTALL_CMD = "~/%s/fans/install-fans.sh" % MACLOAD_REL


def install_commands(mac):
    """{"ssh", "fan_install", "power_install"}: the Mac's ssh alias (None for this Mac) and the one-time root
    installs the user pastes into a terminal on this Mac, through `ssh -t` for another Mac."""
    ssh = None if mac["here"] else mac.get("ssh")

    def command(script):
        if mac["here"]:
            return "sudo " + script
        return "ssh -t %s 'sudo %s'" % (ssh, script) if ssh else None
    return {"ssh": ssh, "fan_install": command(FAN_INSTALL_CMD), "power_install": command(collect.POWER_INSTALL_CMD)}


def free_level(free_gb, pressure, swap_5m):
    """The menu bar's available-memory color: red under one heavy job's memory or at warning pressure or worse,
    amber under two jobs' or with swap growing; None without a reading. Swap used alone stays put after the
    squeeze is over, so only its growth counts."""
    if free_gb is None:
        return None
    if free_gb < FREE_RED_GB or (pressure or 1) >= 2:
        return 2
    return 1 if free_gb < FREE_AMBER_GB or (swap_5m or 0) >= SWAP_GROWTH_AMBER else 0


def _mac_entry(out, data, err, live=True):
    body = mac_json(data, data.get("macmon"))
    body.pop("readings", None)
    body["readings"] = data.get("readings")
    if data.get("readings_error") and not body.get("readings_error"):
        body["readings_error"] = data["readings_error"]
    out.update(body)
    pc = out["per_core"]
    free_gb = ((data.get("readings") or {}).get("memory") or {}).get("free_gb")
    out["load_level"] = level(pc, LOAD_AMBER, LOAD_RED)
    out["free_gb"] = free_gb
    out["free_level"] = free_level(free_gb, data.get("pressure"),
                                   ((data.get("readings") or {}).get("memory") or {}).get("swap_5m"))
    out["badge"] = badge(data.get("readings"))
    if out["badge"] and out.get("status") != "overloaded":
        # heavy sends no work to a Mac that's throttling or over its adapter, so its word says so too.
        out["status"] = "throttling" if out["badge"] == "throttling" else "busy"
        out["level"] = max(out.get("level") or 0, 1)
    watts = ((data.get("readings") or {}).get("power") or {}).get("sys_w")
    if live and power_high(out["key"], watts) and out.get("status") == "calm":
        out["status"], out["level"] = "busy", 1
    out["error"] = err
    for key in ("powermode", "power_modes", "power_tool"):
        out.setdefault(key, None)
    return out


def history_point(data):
    """(cpu %, gpu %, memory %) from a Mac's macmon sample, or None."""
    mm = (data or {}).get("macmon")
    if not mm or (data or {}).get("stale_s") is not None:  # a held reading would repeat its point
        return None
    try:
        cpu, gpu, mem, _ = readings(mm)
    except Exception:  # noqa: BLE001 - a macmon that drops a field adds a gap, not an error
        return None
    return cpu, gpu, mem


def load_histories(path=HISTORIES):
    try:
        with open(path) as f:
            data = json.load(f)
    except (OSError, ValueError):
        return {}
    if not isinstance(data, dict):
        return {}
    return dict((k, [h + [None] * (4 - len(h)) for h in v if isinstance(h, list) and len(h) in (3, 4)])
                for k, v in data.items() if isinstance(v, list))


def update_histories(hists, found, now):
    """Every Mac's history with this reading appended (update_history), for the Macs in found."""
    out = {}
    for key, (data, _) in found.items():
        point = history_point(data)
        out[key] = update_history(hists.get(key, []), now, *(point or ()))
    return out


def print_macs_json(found, macs, hists, t0, only=None):
    """The JSON for `json`, or for `json --only KEY` (only that Mac in "macs", and no watchdog)."""
    try:
        with open(os.path.join(STATE_DIR, "nice-state.json")) as f:
            watchdog = json.load(f)
    except (OSError, ValueError):
        watchdog = None
    doc = {"macs": [mac_entry(m, *found[m["key"]]) for m in macs if m["key"] in found], "histories": hists,
           "quiet": quiet(found, macs)}
    if only is None:
        doc["watchdog"] = watchdog
    else:
        doc["only"] = only
    doc.update({"menu": os.path.realpath(__file__), "python": PY, "elapsed": round(time.time() - t0, 2)})
    print(json.dumps(doc))


def remote_held(found, macs):
    """hold_last over the remote Macs in found; this Mac's reading passes through."""
    here = set(m["key"] for m in macs if m["here"])
    held = hold_last(dict((k, v) for k, v in found.items() if k not in here))
    return dict(found, **held)


def json_main(argv, t0):
    """`json` and `json --only KEY`."""
    here = hostload.this_mac()
    macs = mac_list(here=here)
    if "--only" in argv:
        i = argv.index("--only")
        key = argv[i + 1] if i + 1 < len(argv) else None
        pick = [m for m in macs if m["key"] == key]
        if not pick:
            print(json.dumps({"error": "no Mac %r in hosts.json" % key, "macs": [], "only": key}))
            sys.exit(2)
        found = read_macs(pick, local_collect=lambda: local_read(only=True))
        chase(found, pick)
        found = remote_held(found, pick)
        print_macs_json(found, pick, load_histories(), t0, only=key)
        return
    found = read_macs(macs)
    chase(found, macs)
    count_reach(dict((m["key"], found[m["key"]]) for m in macs if not m["here"]))
    found = remote_held(found, macs)
    now = time.time()
    hists = update_histories(load_histories(), found, now)
    save_history(hists, HISTORIES)
    print_macs_json(found, macs, hists, t0)


def main():
    if len(sys.argv) > 2 and sys.argv[1] == "act":
        act(sys.argv[2:])
        return
    if len(sys.argv) > 1 and sys.argv[1] == "copy-fan-install":
        subprocess.run(["/usr/bin/pbcopy"], input=WORKER_FAN_INSTALL.encode(), check=False)
        return
    if len(sys.argv) > 2 and sys.argv[1] == "patient":
        patient_main(sys.argv[2])
        return
    t0 = time.time()
    if len(sys.argv) > 1 and sys.argv[1] == "json":
        json_main(sys.argv[2:], t0)
        return
    wp = worker_collect()
    try:
        local = collect.collect()
    except Exception as e:  # never leave the menu blank over this Mac's half
        local, local_err = None, str(e)[:120]
    else:
        local_err = None
    worker, worker_err = worker_result(wp, t0 + WORKER_TIMEOUT)
    mm = (worker or {}).get("macmon")

    now = time.time()
    hist = load_history()
    if mm:
        cpu, gpu, mem, _ = readings(mm)
        hist = update_history(hist, now, cpu, gpu, mem)
    else:
        hist = update_history(hist, now)
    save_history(hist)
    line = first_line(mm, worker, hist)
    print(line)

    print("---")
    if worker is None:
        print("Worker Mac · unreachable | size=14 color=%s" % LEVEL_COLORS[1])
        print("ember-mac | size=11 color=%s" % MUTED)
        print("---")
        print("Can't reach it over SSH | color=%s" % TEXT)
        print("%s | size=11 color=%s" % (clean(worker_err), MUTED))
    else:
        mem = readings(mm)[2] if mm else None
        word, lvl = status(per_core(worker), mem)
        print("Worker Mac · %s | size=14 color=%s" % (word, LEVEL_COLORS[lvl]))
        print("ember-mac | size=11 color=%s" % MUTED)
        print("---")
        if mm:
            worker_rows(mm, worker)
        else:
            row("macmon: %s" % worker.get("macmon_error", "not installed"))
            disk_battery_rows(worker, always_battery=True)
            load_row(worker)
        print("---")
        heavy_rows(worker)
        print("---")
        process_rows(worker, WORKER)

    print("---")
    if local is None:
        print("Laptop | size=14 color=%s" % TEXT)
        print("---")
        row("Couldn't read this Mac: %s" % local_err, 1)
    else:
        word, lvl = status(per_core(local))
        print("Laptop · %s | size=14 color=%s" % (word, LEVEL_COLORS[lvl]))
        print("---")
        load_row(local)
        sw = local.get("swap")
        if sw:
            row("%-9s%.1f of %.1f GiB used" % ("Swap", sw["used"] / GIB, sw["total"] / GIB),
                1 if sw["used"] > 8 * GIB else 0)
        disk_battery_rows(local, always_battery=False)
        print("---")
        heavy_rows(local)
        print("---")
        process_rows(local, "local")
        watchdog_rows()

    print("---")
    heading("MENU BAR")
    print("Graph: the worker's last 3 minutes | size=11 color=%s" % MUTED)
    print("CPU blue (filled), GPU green, memory orange | size=11 color=%s" % MUTED)
    print("Top number CPU %%, bottom memory %% | size=11 color=%s" % MUTED)
    print("Disk shows under %d GB free, battery when unplugged | size=11 color=%s" % (DISK_AMBER_GB, MUTED))
    print("A line turns amber when high, red when critical. Collected in %.1f s | size=11 color=%s" % (time.time() - t0, MUTED))
    print("---")
    print("Screen Share worker | bash=/usr/bin/open param1=vnc://ember-mac terminal=false")
    print("Refresh | refresh=true")
    # A heartbeat, so a refresh inside WorkerStats can be checked without looking at it.
    try:
        os.makedirs(STATE_DIR, exist_ok=True)
        with open(os.path.join(STATE_DIR, "menu-last.json"), "w") as f:
            json.dump({"time": datetime.datetime.now().astimezone().isoformat(timespec="seconds"),
                       "elapsed": round(time.time() - t0, 2), "parent_pid": os.getppid(),
                       "line": line, "worker_error": worker_err,
                       "local_error": local_err}, f)
    except OSError:
        pass


if __name__ == "__main__":
    main()
