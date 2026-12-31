#!/usr/bin/env python3
"""A minute-by-minute load record for each Mac, and an hourly table of both.

    sample.py                  append one reading to logs/load/YYYY-MM-DD.jsonl (launchd runs this every
                               60 s, from install.sh's launch agent)
    sample.py --history [H]    an hourly table of the last H hours (default 12) for this Mac and the
                               other Macs in hosts.json, whose records it reads over ssh
    sample.py --dump [H]       this Mac's raw records for the last H hours, one JSON line each (what
                               --history runs on the other Macs)
    sample.py --hourly [H]     this Mac's records for the last H hours averaged by hour, one JSON line
                               each with the hour's start as ts and its record count as n (what Fleet
                               reads for its 30-day to 6-month graphs); a finished day's hours are kept in
                               logs/load-hourly/ so a long read parses each minute file once
    sample.py --closed [H]     each stretch of the last H hours (default 168) this laptop ran with its lid
                               closed: minutes, minutes on battery and held by Adrafinil, median watts, the
                               hottest CPU reading and the battery drop per hour

A reading costs about 0.2 s: the load average, CPU busy share from the kernel's tick counters since the
last reading, memory and swap from sysctl, free disk, GPU utilization from ioreg (never macmon), and
heavy's slots from hostload.resources(). Since 2026-11-27 it also records, for the Macs popover's section charts
(user: "the more saved the merrier"): network and disk bytes per second since the last reading (net_rx, net_tx,
disk_r, disk_w), a 0.3 s macmon sample's watts, temperatures and fan speeds (cpu_w, gpu_w, ane_w, sys_w, cpu_temp,
gpu_temp, fan_rpm), and on a laptop the watts coming in from the adapter (in_w). That adds about 1.3 s, mostly
waiting on macmon. Since 2026-11-29 a laptop's record also has lid_closed, on_battery, batt_pct, load_w (the
whole system's draw) and, where Adrafinil runs, held (its hold count) and awake_helper, about 0.1 s more, so
--closed can say what a closed-lid hour costs. Since 2026-12-30 it has ready and ready_low (ready_threads): the threads
ready to run at an ordinary priority, and at macOS's background one, about 0.3 s more. Nothing decides by them. Day files are kept forever (user, 2026-11-24), about 110 MB a
year. On the worker, each
tick also applies the fan mode set from its menu (collect.tick_fans): follow load moves the fans between
max, two lower steps and automatic by a 0.3 s macmon temperature sample and macOS's thermal state, and
pinned forces max again if anything released them. The reading then records fan_mode, fans_up,
fans_level (percent of max while follow holds the fans) and cpu_temp.
After the reading, each tick runs catchup.tick(): on the daily Mac, a deploy that waited on a battery saver mode
runs once the mode is off (catchup.py). Last, checkin.follow_tick() starts this Mac's follow of Fleet's main, which an
always-on Mac holds (docs/plans/always-on-main.md), phone_builds.tick() the iPhone build that main is due
(docs/plans/phone-builds.md), and checkin.owed_tick() a deploy some Mac is still owed.

Added 2026-11-20 so a review of a night's load reads a record instead of piecing it together from the
routing and renice logs.
"""
import base64
import datetime
import json
import os
import re
import shutil
import socket
import statistics
import struct
import subprocess
import sys
import time

HERE = os.path.dirname(os.path.realpath(__file__))
sys.path.insert(0, HERE)
import hostload  # noqa: E402

LOG_DIR = os.environ.get("MAC_LOAD_SAMPLE_DIR") or os.path.join(HERE, "logs", "load")
TICKS = os.path.join(hostload.STATE, "sample-ticks.json")
RATES = os.path.join(hostload.STATE, "sample-rates.json")
SPEED_SEEN = os.path.join(hostload.STATE, "sample-speedtest.json")
DATA_VOLUME = "/System/Volumes/Data"
REMOTE_PY = "/usr/bin/python3"
# mac-load's folder, relative to home: the source the sampler, heavy and the hooks run from.
MACLOAD_REL = ".local/share/fleet/mac-load"
REMOTE_SCRIPT = "~/%s/sample.py" % MACLOAD_REL
_GPU = re.compile(r'"Device Utilization %"=(\d+)')


def busy_share(ticks, path=None, now=None):
    """(busy, nice): the shares of CPU time since the last reading spent at normal priority (user and
    system) and at lowered priority (nice: heavy's and the renice watchdog's work), each from 0 to 1, or
    (None, None) when there is no reading from 10 s to 10 min ago. Saves `ticks` as the next reading's
    start. Ticks are (user, system, idle, nice)."""
    now = time.time() if now is None else now
    path = path or TICKS
    busy = nice = None
    try:
        with open(path) as f:
            saved = json.load(f)
        if 10 <= now - saved["ts"] <= 600 and len(saved["ticks"]) == 4:
            delta = [b - a for a, b in zip(saved["ticks"], ticks)]
            total = sum(delta)
            if total > 0 and min(delta) >= 0:
                busy, nice = round((delta[0] + delta[1]) / total, 3), round(delta[3] / total, 3)
    except (OSError, ValueError, KeyError, TypeError):
        pass
    try:
        os.makedirs(os.path.dirname(path), exist_ok=True)
        tmp = f"{path}.{os.getpid()}"
        with open(tmp, "w") as f:
            json.dump({"ts": now, "ticks": ticks}, f)
        os.replace(tmp, path)
    except OSError:
        pass
    return busy, nice


def rates(counts, path=None, now=None):
    """{name: per-second rate} for each counter in `counts` ({name: running total}) since the last reading 10 s to
    10 min ago; a counter that went backwards (a reboot) or is missing is left out. Saves `counts` for the next."""
    now = time.time() if now is None else now
    path = path or RATES
    out = {}
    try:
        with open(path) as f:
            saved = json.load(f)
        secs = now - saved["ts"]
        if 10 <= secs <= 600:
            for k, v in counts.items():
                old = saved["counts"].get(k)
                if v is not None and old is not None and v >= old:
                    out[k] = round((v - old) / secs)
    except (OSError, ValueError, KeyError, TypeError, AttributeError):
        pass
    try:
        os.makedirs(os.path.dirname(path), exist_ok=True)
        tmp = f"{path}.{os.getpid()}"
        with open(tmp, "w") as f:
            json.dump({"ts": now, "counts": counts}, f)
        os.replace(tmp, path)
    except OSError:
        pass
    return out


def macmon_fields(text):
    """The record's fields from one line of `macmon pipe`: watts, temperatures and fan speeds."""
    mm = json.loads(text[text.index("{"):].splitlines()[0])
    temp = mm.get("temp") or {}
    r2 = lambda v: None if v is None else round(v, 1)
    out = {"cpu_w": r2(mm.get("cpu_power")), "gpu_w": r2(mm.get("gpu_power")), "ane_w": r2(mm.get("ane_power")),
           "sys_w": r2(mm.get("sys_power")), "cpu_temp": r2(temp.get("cpu_temp_avg")),
           "gpu_temp": r2(temp.get("gpu_temp_avg"))}
    rpm = [f.get("rpm") for f in mm.get("fans") or [] if f.get("rpm") is not None]
    if rpm:
        out["fan_rpm"] = round(max(rpm))
    return {k: v for k, v in out.items() if v is not None}


def macmon_sample(macmon="/opt/homebrew/bin/macmon"):
    if not os.path.exists(macmon):
        return {}
    try:
        r = subprocess.run([macmon, "pipe", "-s", "1", "-i", "300"], stdin=subprocess.DEVNULL,
                           stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=10, check=False)
        return macmon_fields(r.stdout.decode(errors="replace"))
    except (OSError, ValueError, KeyError, TypeError, AttributeError, subprocess.TimeoutExpired):
        return {}


ADRAFINIL = "/Applications/Adrafinil.app/Contents/Helpers/adrafinil"
ADRAFINIL_SOCK = os.path.expanduser("~/Library/Application Support/Adrafinil/cli.sock")
ADRAFINIL_WAIT = 20  # seconds, in all
ADRAFINIL_LINGER = 900  # seconds a read that gave up leaves its connection open
_CLAMSHELL = re.compile(r'"AppleClamshellState" = (Yes|No)')


def clamshell():
    """True with the lid closed, False with it open, None where there's no lid or ioreg fails. About 10 ms."""
    try:
        out = subprocess.run(["/usr/sbin/ioreg", "-r", "-k", "AppleClamshellState", "-d", "1"], capture_output=True,
                             text=True, timeout=2, stdin=subprocess.DEVNULL).stdout
    except (subprocess.SubprocessError, OSError):
        return None
    m = _CLAMSHELL.search(out)
    return None if m is None else m.group(1) == "Yes"


def adrafinil_linger(s):
    """Leave a reader on a connection the daemon still owes an answer, since closing it is what kills the daemon. It ends
    when the daemon answers, which closes its side, or stops, or after ADRAFINIL_LINGER s."""
    try:
        s.setblocking(True)  # the reader shares the socket's flags, and would give up at once on a nonblocking one
        subprocess.Popen(["/usr/bin/perl", "-e", "alarm shift; 1 while sysread STDIN, $_, 65536", str(ADRAFINIL_LINGER)],
                         stdin=s, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
    except OSError:
        pass


def adrafinil_holds(cli=ADRAFINIL, sock=ADRAFINIL_SOCK):
    """How many holds Adrafinil keeps on this Mac, or None where it isn't installed or its daemon doesn't answer.
    It asks over the CLI's own socket and waits ADRAFINIL_WAIT: the CLI hangs up after 2 s, and the daemon dies
    answering a closed connection (docs/facts.md, 2026-12-29). A few ms with the daemon up."""
    if not os.path.exists(cli):
        return None
    ask = b'{"op":"status"}'
    try:
        with socket.socket(socket.AF_UNIX) as s:
            deadline, got, size = time.monotonic() + ADRAFINIL_WAIT, b"", None
            s.settimeout(ADRAFINIL_WAIT)
            s.connect(sock)
            try:
                s.sendall(struct.pack(">I", len(ask)) + ask)
                while size is None or len(got) < 4 + size:
                    left = deadline - time.monotonic()
                    if left <= 0:
                        raise socket.timeout("out of time")
                    s.settimeout(left)
                    more = s.recv(65536)
                    if not more:
                        return None
                    got += more
                    if size is None and len(got) >= 4:
                        size = struct.unpack(">I", got[:4])[0]
                        if size > 1 << 20:
                            raise ValueError("%d bytes is no status" % size)
            except ConnectionError:
                return None
            except (OSError, ValueError):
                adrafinil_linger(s)
                return None
        d = json.loads(base64.b64decode(json.loads(got[4:])["statusJSON"]))
    except (OSError, ValueError, KeyError, TypeError, struct.error):
        return None
    if not isinstance(d, dict):
        return None
    return {"held": len(d.get("assertions") or []), "awake_helper": bool(d.get("helperConnected"))}


def lid_fields(batt, closed, holds):
    """A laptop's lid and battery facts for the closed-lid summary (--closed): lid_closed, on_battery, batt_pct,
    load_w (the whole system's draw, SystemLoad), and Adrafinil's held and awake_helper. Unread ones are left out."""
    tele = batt.get("PowerTelemetryData") or {}
    out = {}
    if batt.get("BatteryInstalled") is not False:  # a Mac Studio's entry has no battery, only its watts
        out = {"on_battery": not batt.get("ExternalConnected"), "batt_pct": batt.get("CurrentCapacity")}
    if tele.get("SystemLoad") is not None:
        out["load_w"] = round(tele["SystemLoad"] / 1000.0, 1)
    if closed is not None:
        out["lid_closed"] = closed
    if holds:
        out.update(holds)
    return {k: v for k, v in out.items() if v is not None}


def extras(now):
    """The readings added 2026-11-27: network and disk rates, macmon's watts, temperatures and fans, and a laptop's
    adapter input. Each is left out when it can't be read; never raises."""
    out = {}
    try:
        import collect
        net, disk = collect.net_bytes(), collect.disk_bytes()
        counts = {"net_rx": net[0] if net else None, "net_tx": net[1] if net else None,
                  "disk_r": disk[0] if disk else None, "disk_w": disk[1] if disk else None}
        out.update(rates(counts, now=now))
        batt = collect.smart_battery()
        if batt:
            tele = batt.get("PowerTelemetryData") or {}
            if batt.get("ExternalConnected") and tele.get("SystemPowerIn") is not None:
                out["in_w"] = round(tele["SystemPowerIn"] / 1000.0, 1)
            out.update(lid_fields(batt, clamshell(), adrafinil_holds()))
    except Exception:  # noqa: BLE001 - the load record comes first
        pass
    out.update(wifi_fields())
    out.update(macmon_sample())
    return out


def wifi_fields(path=None, link=None, result=None):
    """The Wi-Fi signal (dBm) and link rate (Mbps) while joined, and a speed test's down and up (bits per second) in
    the one record after it ran, so each test is counted once. Added 2026-12-11; never raises."""
    out = {}
    try:
        import collect
        w = link if link is not None else collect.wifi_link()
        if w and w.get("joined"):
            out["wifi_rssi"], out["wifi_tx"] = w.get("rssi"), w.get("tx_mbps")
        t = result if result is not None else collect.speedtest_result()
        if t and not t.get("error") and t.get("down_bps") is not None:
            path = path or SPEED_SEEN
            try:
                with open(path) as f:
                    seen = json.load(f).get("t") or 0
            except (OSError, ValueError, AttributeError):
                seen = 0
            if t["t"] > seen:
                out["speed_down"], out["speed_up"] = t["down_bps"], t.get("up_bps")
                os.makedirs(os.path.dirname(path), exist_ok=True)
                with open(path + ".tmp", "w") as f:
                    json.dump({"t": t["t"]}, f)
                os.replace(path + ".tmp", path)
    except Exception:  # noqa: BLE001 - the load record comes first
        pass
    return {k: v for k, v in out.items() if v is not None}


def gpu_percent():
    try:
        out = subprocess.run(["/usr/sbin/ioreg", "-r", "-d", "1", "-c", "IOAccelerator"], capture_output=True,
                             text=True, timeout=5, stdin=subprocess.DEVNULL).stdout
    except (subprocess.SubprocessError, OSError):
        return None
    found = [int(v) for v in _GPU.findall(out)]
    return max(found) if found else None


# A `ps -M` row from its start: user, pid and terminal on a process's first row, only the pid on the rest, then %CPU, the
# thread's state, and its priority with its policy's letter ("R     4T"). A command's own words can't match.
_THREAD = re.compile(r"^(?:\S+\s+\d+\s+\S+|\s+\d+)\s+[\d.,]+\s+([A-Z])\S*\s+(\d+)[A-Z]\s")
BACKGROUND = 4  # macOS's lowest band: a thread at this priority or under runs only on time nothing else wants


def ready_threads(text=None):
    """The threads running or ready to run right now, which is what the load average counts, as (ordinary, background):
    those over BACKGROUND, and those at it or under. (None, None) when they can't be read. A booting simulator adds
    hundreds of background ones, which can close the Mac to builds at the load cap (docs/plans/background-load.md)."""
    if text is None:
        try:
            text = subprocess.run(["/bin/ps", "-axM"], capture_output=True, text=True, errors="replace", timeout=10,
                                  check=True, stdin=subprocess.DEVNULL).stdout
        except (subprocess.SubprocessError, OSError):
            return None, None
    found = [m for m in map(_THREAD.match, text.splitlines()) if m]
    if not found:
        return None, None
    ready = [int(m[2]) for m in found if m[1] == "R"]
    low = sum(1 for priority in ready if priority <= BACKGROUND)
    return len(ready) - low, low


def reading(now=None):
    now = time.time() if now is None else now
    one, five, fifteen = os.getloadavg()
    cores = os.cpu_count() or 1
    rec = {"time": datetime.datetime.fromtimestamp(now).astimezone().isoformat(timespec="seconds"),
           "ts": round(now, 1), "host": hostload.this_mac() or os.uname()[1].split(".")[0],
           "load": [round(one, 2), round(five, 2), round(fifteen, 2)], "cores": cores,
           "per_core": round(one / cores, 2)}
    ticks = hostload.cpu_ticks()
    rec["busy"], rec["nice"] = busy_share(ticks, now=now) if ticks else (None, None)
    try:
        res = hostload.resources()
    except Exception:  # noqa: BLE001 - a reading without slots still counts
        res = dict(hostload.memory())
    rec["mem_used"] = res.get("used_pct")
    # Memory macOS can't compress or swap: an app's leaked graphics memory shows here and not in its own footprint (docs/facts.md, 2026-12-22).
    rec["wired_gb"] = res.get("wired_gb")
    rec["swap_gb"] = res.get("swap_gb")
    rec["pressure"] = res.get("pressure")
    try:
        rec["disk_free_gb"] = round(shutil.disk_usage(DATA_VOLUME if os.path.isdir(DATA_VOLUME) else "/").free / 1e9)
    except OSError:
        rec["disk_free_gb"] = None
    rec["gpu"] = gpu_percent()
    for key in ("slots", "slots_used", "slots_untracked"):
        rec[key] = res.get(key)
    rec["ready"], rec["ready_low"] = ready_threads()
    rec.update(extras(now))
    return rec


def day_path(ts, folder=LOG_DIR):
    return os.path.join(folder, datetime.datetime.fromtimestamp(ts).strftime("%Y-%m-%d") + ".jsonl")


def record(rec, folder=LOG_DIR):
    os.makedirs(folder, exist_ok=True)
    with open(day_path(rec["ts"], folder), "a") as f:
        f.write(json.dumps(rec) + "\n")


def records(hours, folder=LOG_DIR, now=None):
    """This Mac's readings from the last `hours`, oldest first."""
    now = time.time() if now is None else now
    since = now - hours * 3600
    out = []
    day = datetime.date.fromtimestamp(since)
    while day <= datetime.date.fromtimestamp(now):
        try:
            with open(os.path.join(folder, day.isoformat() + ".jsonl")) as f:
                for line in f:
                    try:
                        r = json.loads(line)
                    except ValueError:
                        continue
                    if r.get("ts", 0) >= since:
                        out.append(r)
        except OSError:
            pass
        day += datetime.timedelta(days=1)
    return out


def remote_records(mac, hours):
    host = (hostload.MACS.get(mac) or {}).get("ssh") or mac
    try:
        out = subprocess.run(["/usr/bin/ssh"] + hostload.SSH_OPTS + [host, REMOTE_PY, REMOTE_SCRIPT, "--dump",
                                                                      str(hours)],
                             capture_output=True, text=True, timeout=20, stdin=subprocess.DEVNULL).stdout
    except (subprocess.SubprocessError, OSError):
        return None
    recs = []
    for line in out.splitlines():
        try:
            recs.append(json.loads(line))
        except ValueError:
            continue
    return recs


def hourly(recs):
    """{"YYYY-MM-DD HH": summary} for one Mac's readings."""
    by_hour = {}
    for r in recs:
        hour = datetime.datetime.fromtimestamp(r["ts"]).strftime("%Y-%m-%d %H")
        by_hour.setdefault(hour, []).append(r)
    out = {}
    for hour, rs in by_hour.items():
        pc = [r["per_core"] for r in rs if r.get("per_core") is not None]
        busy = [r["busy"] + (r.get("nice") or 0) for r in rs if r.get("busy") is not None]
        swap = [r["swap_gb"] for r in rs if r.get("swap_gb") is not None]
        heavy = [(r.get("slots_used") or 0) + (r.get("slots_untracked") or 0) for r in rs]
        out[hour] = {"n": len(rs), "pc_med": statistics.median(pc) if pc else None, "pc_max": max(pc) if pc else None,
                     "busy": statistics.median(busy) if busy else None, "swap": max(swap) if swap else None,
                     "heavy": max(heavy) if heavy else None}
    return out


def _cell(s):
    if not s:
        return "%-27s" % "    -"
    f = lambda v, fmt: fmt % v if v is not None else "-"
    return "%5s %5s %4s %5s %3s " % (f(s["pc_med"], "%.1f"), f(s["pc_max"], "%.1f"),
                                       f(s["busy"] * 100 if s["busy"] is not None else None, "%.0f%%"),
                                       f(s["swap"], "%.1f"), f(s["heavy"], "%d"))


def history(hours, here_recs, others):
    """The table: one row per hour, a column group per Mac. others is [(name, records or None)]."""
    macs = [(hostload.mac_name(hostload.this_mac()) if hostload.this_mac() else "this Mac", here_recs)] + others
    macs = [(name[:1].upper() + name[1:], recs) for name, recs in macs]
    tables = [(name, hourly(recs) if recs is not None else None) for name, recs in macs]
    hours_seen = sorted(set().union(*[t.keys() for _, t in tables if t]))
    head1 = "%-14s" % "" + "".join("| %-27s" % name for name, _ in tables)
    head2 = "%-14s" % "hour" + ("| " + "%5s %5s %4s %5s %3s " % ("load", "max", "busy", "swap", "hvy")) * len(tables)
    lines = [head1, head2]
    for hour in hours_seen:
        lines.append("%-14s" % hour + "".join("| " + _cell((t or {}).get(hour)) for _, t in tables))
    for name, t in tables:
        if t is None:
            lines.append(f"{name}: couldn't read its records over ssh.")
    lines.append("load, max: median and max of the 1-minute load per core. busy: median share of CPU time in use, niced work included. "
                 "swap: max GB. hvy: max heavy jobs, its own plus untracked.")
    return "\n".join(lines)


def closed_stretches(recs, gap=180):
    """The stretches this Mac ran with its lid closed, from the minute records: each one's start and end ts,
    minutes, minutes on battery and minutes Adrafinil held, the median whole-system watts (load_w), the hottest
    CPU reading, and the battery percent at its first and last minute. A gap of more than `gap` seconds between
    readings (the Mac asleep) ends a stretch."""
    out, cur, last = [], None, None
    for r in recs:
        if r.get("lid_closed") is not True:
            cur = None
            continue
        if cur is None or r["ts"] - last > gap:
            cur = {"start": r["ts"], "rows": []}
            out.append(cur)
        cur["rows"].append(r)
        last = r["ts"]
    result = []
    for c in out:
        rows = c["rows"]
        watts = [r["load_w"] for r in rows if r.get("load_w") is not None]
        temps = [r["cpu_temp"] for r in rows if r.get("cpu_temp") is not None]
        pcts = [r["batt_pct"] for r in rows if r.get("batt_pct") is not None]
        result.append({"start": rows[0]["ts"], "end": rows[-1]["ts"], "minutes": len(rows),
                       "battery_min": sum(1 for r in rows if r.get("on_battery")),
                       "held_min": sum(1 for r in rows if (r.get("held") or 0) > 0),
                       "median_w": round(statistics.median(watts), 1) if watts else None,
                       "max_temp": max(temps) if temps else None,
                       "pct": (pcts[0], pcts[-1]) if pcts else None})
    return result


def closed_summary(stretches):
    """One line per closed-lid stretch, for sample.py --closed."""
    if not stretches:
        return "No minute with the lid closed and the Mac awake."
    fmt = lambda t: datetime.datetime.fromtimestamp(t).strftime("%m-%d %H:%M")
    lines = []
    for s in stretches:
        hours = s["minutes"] / 60.0
        pct = s["pct"]
        drop = "" if not pct or s["battery_min"] == 0 else ", battery %d%% to %d%% (%.0f%%/h)" % (
            pct[0], pct[1], (pct[0] - pct[1]) / hours if hours else 0)
        lines.append("%s for %d min: %d on battery, %d held by Adrafinil, median %s W, CPU up to %s C%s" % (
            fmt(s["start"]), s["minutes"], s["battery_min"], s["held_min"],
            "?" if s["median_w"] is None else s["median_w"], "?" if s["max_temp"] is None else s["max_temp"], drop))
    return "\n".join(lines)


def hourly_rows(rows):
    """`rows` averaged by local clock hour, oldest first: each numeric field's mean over the records that have it,
    with ts the hour's start and n the hour's record count. Flags and text fields are left out."""
    groups = {}
    for r in rows:
        t = r.get("ts")
        if not isinstance(t, (int, float)):
            continue
        h = datetime.datetime.fromtimestamp(t).replace(minute=0, second=0, microsecond=0).timestamp()
        groups.setdefault(h, []).append(r)
    out = []
    for h in sorted(groups):
        sums, counts = {}, {}
        for r in groups[h]:
            for k, v in r.items():
                if k != "ts" and isinstance(v, (int, float)) and not isinstance(v, bool):
                    sums[k] = sums.get(k, 0.0) + v
                    counts[k] = counts.get(k, 0) + 1
        row = {"ts": h, "n": len(groups[h])}
        row.update({k: round(sums[k] / counts[k], 4) for k in sums})
        out.append(row)
    return out


def hourly_kept(hours, folder=LOG_DIR, cache=None, now=None):
    """This Mac's hourly rows for the last `hours`, oldest first. A day before today is rolled up once into
    `cache` and read from there after, unless its minute file changed since."""
    now = time.time() if now is None else now
    cache = cache or os.path.join(os.path.dirname(folder), "load-hourly")
    since = now - hours * 3600
    today = datetime.date.fromtimestamp(now)
    out, day = [], datetime.date.fromtimestamp(since)
    while day <= today:
        src = os.path.join(folder, day.isoformat() + ".jsonl")
        kept = os.path.join(cache, day.isoformat() + ".jsonl")
        rows = None
        if day < today and os.path.exists(kept) and os.path.exists(src) and os.path.getmtime(kept) >= os.path.getmtime(src):
            try:
                with open(kept) as f:
                    rows = [json.loads(line) for line in f if line.strip()]
            except (OSError, ValueError):
                rows = None
        if rows is None and os.path.exists(src):
            start = datetime.datetime.combine(day, datetime.time()).timestamp()
            rows = hourly_rows(records(24, folder=folder, now=start + 86399.999))
            rows = [r for r in rows if r["ts"] >= start]
            if day < today:
                try:
                    os.makedirs(cache, exist_ok=True)
                    tmp = kept + ".tmp"
                    with open(tmp, "w") as f:
                        f.write("".join(json.dumps(r) + "\n" for r in rows))
                    os.replace(tmp, kept)
                except OSError:
                    pass
        out += [r for r in rows or [] if r["ts"] + 3600 > since]
        day += datetime.timedelta(days=1)
    return out


def main(argv):
    if "--closed" in argv:
        i = argv.index("--closed")
        hours = float(argv[i + 1]) if len(argv) > i + 1 else 168.0
        print(closed_summary(closed_stretches(records(hours))))
        return 0
    if "--hourly" in argv:
        i = argv.index("--hourly")
        hours = float(argv[i + 1]) if len(argv) > i + 1 else 24.0 * 30
        for r in hourly_kept(hours):
            print(json.dumps(r))
        return 0
    if "--dump" in argv or "--history" in argv:
        flag = "--dump" if "--dump" in argv else "--history"
        i = argv.index(flag)
        hours = float(argv[i + 1]) if len(argv) > i + 1 else 12.0
        if flag == "--dump":
            for r in records(hours):
                print(json.dumps(r))
            return 0
        others = [(hostload.mac_name(mac), remote_records(mac, hours)) for mac in hostload.others()]
        print(history(hours, records(hours), others))
        return 0
    rec = reading()
    try:  # the worker menu's fan mode: follow load, pinned at max, or automatic
        import collect
        kw = {"temp": rec["cpu_temp"]} if rec.get("cpu_temp") is not None else {}
        msg, info = collect.tick_fans(rec["per_core"], **kw)
        if info:
            rec["fan_mode"] = info["mode"]
            rec["fans_up"] = info.get("up")
            if info.get("level") is not None:
                rec["fans_level"] = info["level"]
            if info.get("temp") is not None:
                rec["cpu_temp"] = info["temp"]
        if msg:
            print("%s fans: %s" % (time.strftime("%Y-%m-%d %H:%M:%S"), msg), flush=True)
    except Exception as e:  # never lose the load record over the fans
        print("fan step failed: %s" % e, flush=True)
    record(rec)
    try:  # the daily Mac's packet loss to each worker, which heavy ranks Macs by
        hostload.link_tick()
    except Exception as e:  # never lose the load record over it
        print("link tick failed: %s" % e, flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
