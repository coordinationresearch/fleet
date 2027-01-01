#!/usr/bin/python3
"""The Mac Fleet runs on, read by the collector inside the app, for someone who downloaded Fleet and has no clone.

Fleet runs this copy only while neither the installed collector nor its hosts.json is there (MacsStore.swift's `Menu`).
It prints menu.py's JSON with one Mac in it, marked "alone", and takes the actions menu.py takes for this Mac.

    alone.py json              this Mac's reading
    alone.py json --only KEY   the same, fast, for the open popover
    alone.py act ...           menu.py's act

An "alone" Mac has no "heavy", "untracked", "builds", "placements" or "locks", since heavy and the logs behind them come
with the clone, so Fleet can say that instead of reading them as none. Without macmon its CPU and memory come from
macOS's own counters, and its GPU and temperatures stay unknown.

Written for Apple's Python 3.9. It runs from inside a signed app, so nothing here may write beside it: Fleet passes -B,
and the environment below carries that to the Python this starts.
"""
import json
import os
import subprocess
import sys
import time

sys.dont_write_bytecode = True
os.environ["PYTHONDONTWRITEBYTECODE"] = "1"
sys.path.insert(0, os.path.dirname(os.path.realpath(__file__)))
import collect  # noqa: E402
import hostload  # noqa: E402
import menu  # noqa: E402

KEY = "this-mac"
# Its own file: the installed collector replaces histories.json whole, so a second writer would drop its samples.
HISTORY = os.path.join(menu.STATE_DIR, "this-mac-history.json")
NEEDS_CLONE = ("heavy", "untracked", "builds", "placements", "locks", "watchdog")


def computer_name(run=subprocess.run):
    """The name in System Settings > Sharing, or "This Mac"."""
    for which in ("ComputerName", "LocalHostName"):
        try:
            name = run(["/usr/sbin/scutil", "--get", which], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                       timeout=2, check=False).stdout.decode(errors="replace").strip()
        except (OSError, subprocess.SubprocessError):
            continue
        if name:
            return name
    return "This Mac"


def set_up(name=None, laptop=None):
    """hosts.json's place taken by one Mac, this one, whatever it's called."""
    laptop = collect.battery() is not None if laptop is None else laptop
    hostload.MACS = {KEY: {"hostnames": [""], "label": name or computer_name(), "role": "daily",
                           "symbol": "laptopcomputer" if laptop else "desktopcomputer"}}
    menu.PY = sys.executable  # /usr/bin/python3 can be the stub that opens macOS's installer
    # Both read heavy's slots and other Macs' files, which only a clone has.
    collect.untracked_jobs = lambda: []
    collect.builds_state = lambda: None


def in_use(entry):
    """(CPU %, memory %) from macOS's counters, each None when it wasn't read."""
    readings = entry.get("readings") or {}
    cpu, memory = readings.get("cpu") or {}, readings.get("memory") or {}
    idle, total = cpu.get("idle"), memory.get("total")
    parts = [memory.get(k) for k in ("app", "wired", "compressed")]
    return (cpu["usage"] if cpu.get("usage") is not None else None if idle is None else round(100.0 - idle, 1),
            None if not total or None in parts else round(100.0 * sum(parts) / total, 1))


def finish(entry, data):
    """mac_entry's entry as an "alone" Mac's."""
    entry["alone"] = True
    for key in NEEDS_CLONE:
        entry.pop(key, None)
    entry["fan_install"] = entry["power_install"] = None  # both are scripts in the clone
    if not data or entry.get("per_core") is None:
        return entry
    cpu, memory = in_use(entry)
    readings = entry.get("readings")
    if readings:
        # A part with nothing read goes whole, since Fleet draws a missing number inside one as 0.
        readings["cpu"] = dict(readings.get("cpu") or {}, usage=cpu) if cpu is not None else None
        readings["memory"] = readings.get("memory") if memory is not None else None
        if (readings.get("gpu") or {}).get("util") is None:
            readings["gpu"] = None
    # menu.py's word counts CPU and memory only from macmon.
    word, level = menu.status(menu.per_core(data), memory, cpu)
    if level > (entry.get("level") or 0):
        entry["status"], entry["level"] = word, level
    return entry


def add_point(points, entry, now):
    """The Mac's short history with this reading: [time, CPU %, GPU %, memory %], each None when it wasn't read."""
    cpu, memory = in_use(entry)
    gpu = ((entry.get("readings") or {}).get("gpu") or {}).get("usage")
    if any(v is not None for v in (cpu, gpu, memory)):
        points = points + [[round(now, 1), cpu, gpu, memory]]
    return [p for p in points if -5 <= now - p[0] <= menu.HIST_AGE][-menu.HIST_MAX:]


def reading(only=False, read=None, now=None):
    """The document `json` prints."""
    t0 = time.time()
    macs = menu.mac_list(here=KEY)
    data, err = menu.read_macs(macs, local_collect=lambda: menu.local_read(only=only, read=read))[KEY]
    entry = finish(menu.mac_entry(macs[0], data, err), data)
    hists = {KEY: menu.load_histories(HISTORY).get(KEY, [])}
    if not only:
        hists[KEY] = add_point(hists[KEY], entry, time.time() if now is None else now)
        menu.save_history(hists, HISTORY)
    doc = {"macs": [entry], "histories": hists, "quiet": {}, "menu": os.path.realpath(__file__), "python": menu.PY,
           "elapsed": round(time.time() - t0, 2)}
    if only:
        doc["only"] = KEY
    return doc


def main(argv):
    set_up()
    if argv[:1] == ["json"]:
        only = "--only" in argv
        if only and argv[argv.index("--only") + 1:] != [KEY]:
            print(json.dumps({"error": "this copy reads only %s" % KEY, "macs": []}))
            return 2
        print(json.dumps(reading(only)))
        return 0
    if argv[:1] == ["act"] and len(argv) > 2:
        words = argv[2:] if argv[1] == "--outcome" else argv[1:]
        if words[:1] not in (["local"], ["powermode"]):
            print("this copy acts only on this Mac")
            return 2
        menu.act(argv[1:])
        return 0
    print(__doc__)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
