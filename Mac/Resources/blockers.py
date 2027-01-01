#!/usr/bin/env python3
"""What holds the agent sessions up each day: you, systems, tokens, or compute.

    python3 Mac/Resources/blockers.py [--days N] [--all-hours] [--json]
    python3 Mac/Resources/blockers.py --replies [--days N] [--json]   what your replies did (replies.py)
    python3 Mac/Resources/blockers.py --fleet     the JSON Fleet's Pipeline popover reads (fleet_reading)
    python3 Mac/Resources/blockers.py --waiting   the sessions waiting on you now, for the Pipeline item (waiting_reading),
                                                  and whether what's new since you left makes a batch (batch_now)

A bottleneck is where work waits, so this counts session-hours by what each session waited on, in 5-minute ticks:

- working: the session's turn runs, or it ended "Running until" or "Peek until" on anything but a land queue wait.
- owner: it stopped on Quick, Grill or Review and you haven't answered, for its first 24 hours there (PARKED). One
  left longer is parked and counts nowhere.
- systems: it stopped on an API error or a lapsed login, or a dialog holds it mid-turn (the stage log's
  `failed` and `blocked` lines), or it ended "Running until" or "Peek until" only waiting to land (land_wait).
- tokens: Claude reported a usage limit or session-watch saw one during the same stop.
- compute: the time heavy runs waited to start (build_waits): for a slot here (`waited`) and from the send to the
  start on another Mac (`queued`, the copy included). They fall inside working time, so the column is "of which", and
  a 5-minute tick counts at most the sessions working in it: a session whose two builds wait at once isn't held up
  twice. A wait shows once its run ends.

Done and Later sessions count nowhere. The stage log doesn't say when a workspace was deleted, so a deleted
workspace's last state ends at its last line of any kind (ParaDev's list says which still exist), and a working
stretch or land wait counts 6 hours at most (MAX_WORKING), the longest "Running until" the hook takes. By default only the hours
you were answering sessions count, since you aren't a bottleneck while asleep; --all-hours counts every hour, which is
when tokens and compute show. The largest of owner, systems, tokens and compute is the day's bottleneck. Each Mac's
stage hook logs only the sessions it runs, so the sessions read every Mac's log in hosts.json (stage_lines).
Builds started on another Mac log only there, since heavy's receiving side of a sent run logs nothing, so the
other Macs' placements that name a workspace count too (worker_waits).
"""
import argparse
import collections
import datetime as dt
import fcntl
import glob
import gzip
import hashlib
import json
import math
import os
import re
import socket
import subprocess
import threading
import time
import zlib

HOME = os.path.expanduser("~")
STAGE_LOG = os.path.join(HOME, ".local/state/session-stage/log")
OWNER_MARKS = os.path.join(HOME, ".local/state/session-stage")
BLOCKED = os.path.join(HOME, ".local/state/session-watch/blocked.jsonl")
# heavy's placement archive, a file a day, beside heavy where macload/install.sh puts it.
PLACEMENTS = os.path.join(HOME, ".local/share/fleet/mac-load/logs/placements")
TICK = 300
MAX_WORKING = 6 * 3600
PARKED = 24 * 3600  # leverage.py's WAIT_CAP
# ParaDev's folder moved from ~/.superset to ~/.paradev: a Mac that had the old one keeps a link there, and one set up since
# has only the new one.
PARADEV = next((p for p in (os.path.join(HOME, d, "bin/paradev") for d in (".superset", ".paradev")) if os.access(p, os.X_OK)),
               os.path.join(HOME, ".paradev/bin/paradev"))
HOSTS = [os.path.join(HOME, ".local/share/fleet/mac-load/hosts.json")]
OWNER = {"Quick", "Grill", "Review"}
ANY = re.compile(r"(\S+ \S+) ([0-9a-f]{8}) ")
EVENT = re.compile(r"(\S+ \S+) ([0-9a-f]{8}) (submit|stop|failed|blocked|resume|start) -> \S+ (\w+)")

# The closing text of a stop -> Running or Peek line, after the workspace's name and the "until" time.
CLOSING = re.compile(r"\S+ \S+ \S+ stop -> \S+ (?:Running|Peek) \| .*? \| (?:changed|same) \| ((?:Running|Peek) until .*?: +(.+))")
CLOSING_CUT = 80  # the stage hook logs this much of the closing line
_QUEUE = r"(?:(?:the|its|our|\w+'s) )?(?:land|landing|merge) queue"
_COUNT = r"(?:the|both|all|this|these|my|two|three|four|five|six|seven|eight|nine|ten|\d+)"
_LANDS = rf"(?:{_COUNT} ){{0,2}}(?:lands?|landings?|merges?)"
# A change without a verb must be a simple noun phrase. "The reviewer checks both PRs" is work.
_SUBJECT = (rf"(?:(?:{_COUNT} ){{1,2}}(?:prs?|pull requests?|changes?|fix(?:es)?|branch(?:es)?|commits?|lands?|batch)"
            r"|(?:pr |slice )?#?\d+|it|they|both)")
_CHANGE = (rf"(?:{_SUBJECT}|the (?:[\w-]+ ){{1,2}}(?:pr|fix|change|batch)(?: \(#?\d+\))?)")
_IS = r"(?:(?:is|are) (?:still |now |back )?(?:waiting |queued )?|waits? )"
_BEHIND = r"(?: behind (?:about )?\d+(?: \w+){1,2})?"
LAND_WAIT = re.compile("|".join((
    _QUEUE,
    rf"(?:(?:i'm|still) )?waiting (?:for|on|in) (?:{_QUEUE}|the next land batch|{_LANDS}|{_CHANGE} to (?:land|merge))",
    rf"waiting in {_QUEUE} with {_CHANGE}",
    rf"waiting for {_QUEUE} to merge {_CHANGE}",
    rf"{_CHANGE} (?:(?:is|are) )?(?:waiting|queued) to (?:land|merge)",
    rf"(?:{_CHANGE} {_IS}|{_SUBJECT} )in {_QUEUE}{_BEHIND}",
    rf"{_LANDS} (?:{_IS})?in the queue{_BEHIND}",
    rf"{_LANDS} (?:is|are) (?:still |now )?queued{_BEHIND}",
    rf"{_CHANGE} (?:is|are) (?:still |now )?queued for (?:{_QUEUE}|the next land batch)",
)), re.I)
# What may follow the wait: the step after it, or that nothing is needed. Anything else may be work under way.
AFTER_WAIT = re.compile(
    r"(?:nothing(?: else)? needed(?: from you)?|i'll check then|then (?:the |i )?"
    r"(?:deploy|check|install)(?:ing)?(?: it)?(?: to (?:the )?[\w-]+)?)", re.I)


def land_wait(line):
    """Whether a stage log line is a stop whose closing text says the session only waits to land."""
    m = CLOSING.match(line.replace("\u2019", "'"))
    if not m or len(m[1]) >= CLOSING_CUT:
        return False  # even a period at the cutoff can hide another sentence
    first, *rest = re.split(r"[.;,] +", m[2].strip().rstrip("."))
    return bool(LAND_WAIT.fullmatch(first)) and all(AFTER_WAIT.fullmatch(part) for part in rest)


def clock(stamp, minutes):
    """The epoch of a stage line's local "2026-12-29 08:23:50", or ValueError. `minutes` keeps each minute's epoch across
    one read's lines. The logs held 298,000 lines on 2026-12-29 and strptime took most of this read's time."""
    if len(stamp) != 19 or stamp[16] != ":" or not stamp[17:].isdecimal() or stamp[17:] > "59":
        raise ValueError(stamp)
    at = minutes.get(stamp[:16])
    if at is None:
        at = minutes[stamp[:16]] = dt.datetime.fromisoformat(stamp[:16]).timestamp()
    return at + int(stamp[17:])


def stage_events(lines):
    """({workspace: [(epoch, event, state)]} from the stage log's transition lines, {workspace: epoch of its
    last line of any kind})."""
    out, seen, minutes = collections.defaultdict(list), {}, {}
    for line in lines:
        m = ANY.match(line)
        if not m:
            continue
        try:
            t = clock(m[1], minutes)
        except ValueError:
            continue
        seen[m[2]] = max(t, seen.get(m[2], t))
        m = EVENT.match(line)
        if m:
            event = m[3]
            if event == "failed" and line.rstrip().endswith((" | changed | usage_limit_reached", " | same | usage_limit_reached")):
                event = "limit"
            elif event == "stop" and m[4] in ("Running", "Peek") and land_wait(line):
                event = "landing"
            out[m[2]].append((t, event, m[4]))
    for es in out.values():  # A workspace moved between Macs has lines in two logs.
        es.sort(key=lambda e: e[0])
    return out, seen


def other_macs(hostname=None):
    """[(label, ssh alias)] for every Mac in hosts.json but this one, or None when no hosts.json reads."""
    short = (hostname or socket.gethostname()).split(".")[0].lower()
    for path in HOSTS:
        try:
            with open(path) as f:
                hosts = json.load(f)
        except (OSError, ValueError):
            continue
        return [(h.get("shown") or h.get("label") or key, h["ssh"]) for key, h in hosts.items()
                if h.get("ssh") and short not in [n.lower() for n in h.get("hostnames") or [key]]]
    return []  # Without hosts.json this Mac is the only one, so its own log and marks are the whole count.


def build_only():
    """The ParaDev host ids of the Macs hosts.json keeps sessions off (`"sessions": false`, unless `"rented_projects": true`
    opens a rented one): they take builds, so an empty workspace list there isn't an idle Mac. Empty when no hosts.json
    reads."""
    for path in HOSTS:
        try:
            with open(path) as f:
                return {h["host_id"] for h in json.load(f).values()
                        if isinstance(h, dict) and h.get("sessions") is False
                        and not (h.get("rented") is True and h.get("rented_projects") is True)
                        and isinstance(h.get("host_id"), str)}
        except (OSError, ValueError, AttributeError):
            continue
    return set()


def zone_name(link):
    """The IANA name in /etc/localtime's target ("/var/db/timezone/zoneinfo/America/Los_Angeles"), or None."""
    return link.split("zoneinfo/", 1)[1].strip() if "zoneinfo/" in link else None


def local_clock(lines, zone, here=None):
    """Another Mac's stage lines with their times moved from its time zone to this Mac's, each at its own date's
    offset, so a workspace that moved between Macs in two zones sorts in order. A laptop travels; a desktop doesn't."""
    from zoneinfo import ZoneInfo
    here = here or zone_name(os.path.realpath("/etc/localtime"))
    if zone == here:
        return lines
    there, local = ZoneInfo(zone), ZoneInfo(here) if here else None
    out, minutes = [], {}  # a zone's offset is whole minutes, so one minute's lines all move alike and keep their seconds
    for line in lines:
        if ANY.match(line):
            minute = line[:16]
            moved = minutes.get(minute)
            if moved is None:
                try:
                    moved = dt.datetime.fromisoformat(minute).replace(tzinfo=there).astimezone(local).strftime("%Y-%m-%d %H:%M")
                except ValueError:
                    moved = minute
                minutes[minute] = moved
            line = moved + line[16:]
        out.append(line)
    return out


# The batch's commands still running, so --waiting can end them before it exits; None once it has.
READS = set()
READS_LOCK = threading.Lock()


def tracked(cmd, capture_output=True, text=True, timeout=None):
    """subprocess.run for the batch's reads, which --waiting may leave before their timeouts: end_reads kills them."""
    with READS_LOCK:
        if READS is None:
            raise OSError("leaving")
        p = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=text)
        READS.add(p)
    try:
        out, err = p.communicate(timeout=timeout)
        return subprocess.CompletedProcess(cmd, p.returncode, out, err)
    except BaseException:
        p.kill()
        p.wait()
        raise
    finally:
        with READS_LOCK:
            if READS is not None:
                READS.discard(p)


def end_reads():
    """Kills the batch's reads still running and starts no more, so leaving early leaves nothing behind."""
    global READS
    with READS_LOCK:
        left, READS = READS or set(), None
    for p in left:
        try:
            p.kill()
        except OSError:
            pass


REMOTE_LOGS = os.path.join(HOME, ".local/state/fleet/stage-logs")  # each other Mac's log as last read here
# Prints its time zone, how many of the reader's bytes still start this log (all or none), then the rest, gzipped. It
# opens the log once, so a log replaced meanwhile never mixes two files, and any failed read exits nonzero. A Mac with no
# session-stage folder has run no session yet, which is an empty log, unless one was read there before.
REMOTE_TAIL = """/usr/bin/python3 -c '
import gzip, hashlib, os, sys
n, log, folder = %d, b"", os.path.expanduser("~/.local/state/session-stage")
if n or os.path.exists(folder):
    with open(os.path.join(folder, "log"), "rb") as f:
        log = f.read()
if hashlib.md5(log[:n]).hexdigest() != "%s":
    n = 0
sys.stdout.buffer.write(("%%s\\n%%d\\n" %% (os.readlink("/etc/localtime"), n)).encode() + gzip.compress(log[n:], 1))'"""


def remote_lines(alias, timeout=30):
    """One other Mac's stage log lines on this Mac's clock, or None when it doesn't answer or names no time zone. The
    log only grows, so a read fetches what came after the copy kept from the last one: Atlas's was 1.5 MB on
    2026-12-19, and over a busy connection the whole of it ran past the timeout."""
    kept = os.path.join(REMOTE_LOGS, re.sub(r"[^\w.-]", "_", alias))
    try:
        with open(kept, "rb") as f:
            have = f.read()
    except OSError:
        have = b""
    try:
        r = tracked(["ssh", "-o", "ConnectTimeout=8", "-o", "BatchMode=yes", alias,
                     REMOTE_TAIL % (len(have), hashlib.md5(have).hexdigest())], text=False, timeout=timeout)
        if r.returncode != 0:
            return None
        link, start, more = r.stdout.split(b"\n", 2)
        zone, more = zone_name(link.decode()), gzip.decompress(more)
        log = have[:int(start)] + more
    except (OSError, EOFError, ValueError, KeyError, zlib.error, subprocess.SubprocessError):
        return None
    if more:
        mine = f"{kept}.{os.getpid()}.{threading.get_ident()}"
        try:
            os.makedirs(REMOTE_LOGS, exist_ok=True)
            with open(mine, "wb") as f:
                f.write(log)
            os.replace(mine, kept)
        except OSError:
            pass
    try:
        return local_clock(log.decode(errors="replace").splitlines(keepends=True), zone) if zone else None
    except (KeyError, ValueError):
        return None


def stage_lines(macs=None, read=remote_lines):
    """(every Mac's stage log lines, this Mac's first, or None when no Mac's log reads; the names `missing` gets for
    the logs that didn't read). The Macs are read at once, so a sleeping one costs its timeout, not more."""
    from concurrent.futures import ThreadPoolExecutor
    try:
        with open(STAGE_LOG) as f:
            lines = f.readlines()
    except OSError:
        lines = None
    known = other_macs() if macs is None else macs
    macs = known or []
    with ThreadPoolExecutor(max_workers=max(1, len(macs or []))) as pool:
        got = list(pool.map(lambda m: read(m[1]), macs or []))
    missing = ([] if lines is not None else ["this Mac's stage log"]) + ([] if known is not None else ["hosts.json"])
    for (label, _), more in zip(macs or [], got):
        if more is None:
            missing.append(f"{label} stage log")
        else:
            lines = (lines or []) + more
    return lines, missing


def live_workspaces():
    """The first 8 characters of every workspace ParaDev lists on any host, or None when it doesn't answer."""
    try:
        hosts = json.loads(tracked([PARADEV, "hosts", "list", "--json"], capture_output=True, text=True,
                                          timeout=60).stdout)
        ids = set()
        for h in hosts:
            out = tracked([PARADEV, "ws", "list", "--host", h.get("machineId") or h["id"], "--quiet"],
                                 capture_output=True, text=True, timeout=60).stdout
            ids |= {line[:8] for line in out.split()}
        return ids or None
    except (OSError, ValueError, KeyError, subprocess.SubprocessError):
        return None


def bucket(event, state):
    """What a workspace is doing after this event: working, owner, systems, or None (Done, Later)."""
    if event in ("submit", "resume", "start"):
        return "working"
    if event in ("failed", "blocked", "limit", "landing"):
        return "systems"
    if state in ("Running", "Peek"):
        return "working"
    return "owner" if state in OWNER else None


def awake_ticks(events):
    """Ticks in hours when the user answered a session waiting on him."""
    hours = set()
    for es in events.values():
        for (_, _, s1), (t2, e2, _) in zip(es, es[1:]):
            if e2 == "submit" and s1 in OWNER:
                hours.add(int(t2 // 3600))
    return hours


def limit_ticks(rows):
    """Keep observation times intact so a scan cannot move before the failure it saw."""
    limits, down = collections.defaultdict(list), set()
    for r in rows:
        tick = int(r["t"] // TICK)
        if r.get("api_down"):
            down.add(tick)
        for s in r.get("stops", []):
            if s.get("kind") == "limit":
                limits[s["ws"][:8]].append(r["t"])
    return limits, down


# What a systems hour waited on, by the stage log's event. ledger_causes adds "loadcap", and more "queue", from the waits.
SYSTEM_CAUSES = {"landing": "queue", "failed": "failures", "blocked": "dialogs"}


def ledger(*args, **kw):
    """ledger_causes' hours by bucket alone."""
    return ledger_causes(*args, **kw)[0]


def ledger_causes(events, limits=None, down=frozenset(), waits=(), start=None, end=None, all_hours=False,
                  live=None, seen=None, width=None):
    """({day: {bucket: session-hours}}, {day: {cause: session-hours}}) over [start, end), or keyed by each
    `width`-second bin's start epoch when width is given. waits are (start epoch, seconds[, workspace[, cause]]) of
    compute waits (compute_waits), "build" when they name no cause, and of the load cap's ("cap") and the land queue's ("queue"). live is
    the workspaces that still exist (None: all of them) and seen each one's last line. The causes split the same hours:
    "queue", "failures", "dialogs" and "loadcap" add up to systems, and "build" is compute. Compute stays inside
    working; the cap's and the queue's hours move from working to systems. Time several held counts once, as build,
    then cap, then queue. A land holds a session only between turns: mid-turn it may be working on something else."""
    key = (lambda t: dt.date.fromtimestamp(t).isoformat()) if width is None else (lambda t: int(t // width) * width)
    days = collections.defaultdict(lambda: collections.Counter())
    causes = collections.defaultdict(collections.Counter)
    working = collections.defaultdict(collections.Counter)  # hours by tick, then workspace
    between = set()  # the (tick, workspace) of those after a stop, not in a turn
    awake = awake_ticks(events)
    for ws, es in events.items():
        asked = None  # when this stretch of waiting on him began: a second stop in it doesn't start his day over
        for i, (t, event, state) in enumerate(es):
            b = bucket(event, state)
            asked = (t if asked is None else asked) if b == "owner" else None
            if b is None:
                continue
            if i + 1 < len(es):
                stop = es[i + 1][0]
            else:
                stop = end if live is None or ws in live else (seen or {}).get(ws, t)
            if b == "working" or event == "landing":
                stop = min(stop, t + MAX_WORKING)
            elif b == "owner":
                stop = min(stop, asked + PARKED)
            failed = event in ("failed", "blocked")  # a land wait is independent of outages and limits
            if event == "limit" or (failed and limits and any(t <= at < stop for at in limits.get(ws, ()))):
                b = "tokens"
            for tick in range(int(max(t, start) // TICK) + 1, int(min(stop, end) // TICK) + 1):
                # A tick ends at tick * TICK: a day counts it there, a bin by the 5 minutes before, and the awake
                # test reads the same hour the bin does.
                stamp = tick * TICK if width is None else tick * TICK - 1
                if not all_hours and int(stamp // 3600) not in awake:
                    continue
                kind = b
                if failed and tick in down:
                    kind = "tokens"
                days[key(stamp)][kind] += TICK / 3600
                if kind == "systems":
                    causes[key(stamp)][SYSTEM_CAUSES[event]] += TICK / 3600
                if kind == "working":
                    working[tick][ws] += TICK / 3600
                    if event == "stop":
                        between.add((tick, ws))
    waits = list(waits)
    cause = lambda w: w[3] if len(w) > 3 else "build"  # noqa: E731
    # Each step adds the next cause's waits to the ones before, so what it adds is that cause's alone.
    builds = wait_ticks([w for w in waits if cause(w) == "build"], start, end)
    held = wait_ticks([w for w in waits if cause(w) != "queue"], start, end)
    every = wait_ticks(waits, start, end)
    for tick, waiting in every.items():
        here = working.get(tick)
        if not here:  # he was answering then, or every hour counts: working holds only those ticks
            continue
        at = key(tick * TICK if width is None else tick * TICK - 1)
        before = held.get(tick, collections.Counter())
        waiting = collections.Counter({ws: h if (tick, ws) in between else before[ws] for ws, h in waiting.items()})
        so_far = 0
        for bucket_, name, ticks in (("compute", "build", builds.get(tick)), ("systems", "loadcap", before),
                                     ("systems", "queue", waiting)):
            total = held_up(ticks, here) if ticks else 0
            hours, so_far = total - so_far, max(total, so_far)
            if hours < 1e-9:  # none, or the rounding of two sums
                continue
            days[at][bucket_] += hours
            causes[at][name] += hours
            if bucket_ == "systems":
                days[at]["working"] -= hours
    return days, causes


def wait_ticks(waits, start, end):
    """{tick: {workspace: hours}} of the waits inside [start, end), a workspace's overlapping ones joined. The waits
    that name no workspace (None) add up."""
    spans = collections.defaultdict(list)
    for t, secs, *more in waits:
        spans[more[0] if more else None].append((t, t + secs))
    out = collections.defaultdict(collections.Counter)
    for ws, held in spans.items():
        for t, stop in merged(held) if ws else held:
            at, stop = max(t, start), min(stop, end)
            while at < stop:  # a piece a tick, so a long wait counts in each hour it spans
                tick = int(at // TICK) + 1
                to = min(stop, tick * TICK)
                out[tick][ws] += (to - at) / 3600
                at = to
    return out


def held_up(waiting, here):
    """The session-hours one tick's waits held up, of the hours each workspace worked in it (`here`): a session at most
    the time it worked, and a wait with no workspace what those leave."""
    known = sum(min(h, here[ws]) for ws, h in waiting.items() if ws)
    return known + min(waiting[None], sum(here.values()) - known)


def merged(spans):
    """[(start, stop)] with the overlaps joined: two waits at once hold one session once."""
    out = []
    for a, b in sorted(spans):
        if out and a <= out[-1][1]:
            out[-1] = (out[-1][0], max(out[-1][1], b))
        else:
            out.append((a, b))
    return out


def workspace_key(r):
    """A row's workspace as the stage log writes it, its first 8 characters, or None when the row names none."""
    ws = r.get("workspace")
    return ws[:8] if isinstance(ws, str) and ws else None


def build_waits(rows):
    """(start epoch, seconds, workspace) of each placement's wait to start. A row is written when its run ends (`t`) and
    `secs` holds the whole run, waits first. heavy names the workspace since 2026-12-19; before, it's None."""
    out = []
    for r in rows:
        secs = (r.get("waited") or 0) + (r.get("queued") or 0)
        if secs > 0:
            out.append((r["t"] - max(r.get("secs") or 0, secs), secs, workspace_key(r)))
    return out


def compute_waits():
    """Every wait this Mac's heavy and load cap logged, for `ledger`."""
    files = lambda d: read_jsonl(sorted(glob.glob(os.path.join(d, "*.jsonl"))))  # noqa: E731
    waits = build_waits(files(PLACEMENTS))
    return waits


# Prints [end, secs, waited, queued, workspace] of each run in another Mac's archive that waited, named its workspace and
# ended after an epoch, gzipped. Commands stay there. A folder or file that doesn't read exits nonzero.
REMOTE_WAITS = """/usr/bin/python3 -c '
import gzip, json, os, sys
folder, first, since = os.path.expanduser("~/%s"), "%s", %d
out = []
for name in sorted(os.listdir(folder)):
    if not name.endswith(".jsonl") or name[:10] < first:
        continue
    with open(os.path.join(folder, name), errors="replace") as f:
        for line in f:
            try:
                r = json.loads(line)
                if r["t"] > since and (r.get("waited") or 0) + (r.get("queued") or 0) > 0 and r.get("workspace"):
                    out.append([r["t"], r.get("secs"), r.get("waited"), r.get("queued"), r["workspace"][:8]])
            except (AttributeError, KeyError, TypeError, ValueError, OverflowError):
                pass
sys.stdout.buffer.write(gzip.compress(json.dumps(out).encode()))'"""


def remote_waits(alias, since, timeout=30):
    """build_waits of one other Mac's runs that ended after `since` and name a workspace, or None when it doesn't
    answer. A run that names none can't be told from this Mac's sessions, so it stays out."""
    first = (dt.date.fromtimestamp(since) - dt.timedelta(days=1)).isoformat()  # its files are named in its own zone
    try:
        r = tracked(["ssh", "-o", "ConnectTimeout=8", "-o", "BatchMode=yes", alias,
                     REMOTE_WAITS % (os.path.relpath(PLACEMENTS, HOME), first, since)], text=False, timeout=timeout)
        if r.returncode != 0:
            return None
        rows = json.loads(gzip.decompress(r.stdout))
        # Compare before conversion. An oversized JSON integer can overflow math.isfinite itself.
        number = lambda v: type(v) in (int, float) and 0 <= v < 2**53  # noqa: E731
        return build_waits([{"t": t, "secs": secs, "waited": waited, "queued": queued, "workspace": ws}
                            for t, secs, waited, queued, ws in rows
                            if number(t) and all(v is None or number(v) for v in (secs, waited, queued))
                            and isinstance(ws, str) and ws])
    except (OSError, EOFError, TypeError, ValueError, zlib.error, subprocess.SubprocessError):
        return None


def worker_waits(since, macs=None, read=remote_waits):
    """(the build waits every other Mac logged since then, the names `missing` gets for the Macs that didn't read). A
    run is logged once, by the Mac that placed it, so these add to compute_waits without counting one twice. The Macs
    are read at once. Without a hosts.json there are none to read, and stage_lines names it."""
    from concurrent.futures import ThreadPoolExecutor
    macs = (other_macs() if macs is None else macs) or []
    with ThreadPoolExecutor(max_workers=max(1, len(macs))) as pool:
        got = list(pool.map(lambda m: read(m[1], since), macs))
    return ([w for more in got for w in more or []],
            [f"{label} build waits" for (label, _), more in zip(macs, got) if more is None])


MORE_DAYS = 3  # recent enough that a Mac bought this week already shows
DRY_HOURS = 48
def more_of(days, ahead=None, missing=()):
    """What to get more of, from the last MORE_DAYS days' ledgers ([{bucket: session-hours}]): the one that held
    sessions up longest, or tokens when the accounts run dry within DRY_HOURS, since that stops every session. None
    without any hours. It says which, never how much: nothing here measures what an hour of each would buy.

    `sure` is "clear" when it led on every day with twice the next one's hours, five times when a Mac's log didn't read,
    "close" when the next one is within a quarter of it, else "likely"."""
    names = ("owner", "systems", "tokens", "compute")
    hours = {k: sum(d.get(k, 0) for d in days) for k in names}
    ranked = sorted(names, key=lambda k: -hours[k])
    dry = (ahead or {}).get("dry")
    if dry is not None and dry <= DRY_HOURS:
        pick, sure = "tokens", "likely"  # a forecast
    elif hours[ranked[0]] > 0:
        pick, following = ranked[0], hours[ranked[1]]
        led = all(d.get(pick, 0) > 0 and d.get(pick, 0) == max(d.get(k, 0) for k in names) for d in days)
        sure = "close" if following > 0.75 * hours[pick] else \
            "clear" if led and following * (5 if missing else 2) <= hours[pick] else "likely"
    else:
        return None
    return {"pick": pick, "sure": sure, "days": len(days), "hours": {k: round(v, 1) for k, v in hours.items()},
            "dry": None if dry is None else round(dry, 1),
            "burn": (ahead or {}).get("burn"), "ceiling": (ahead or {}).get("ceiling")}


def now_counts(events, live, landing=()):
    """{bucket: sessions} for the workspaces that exist now, by each one's last state; None without ParaDev's list.
    `landing` are the workspaces with a PR in the land queue now, which holds a Running or Peek one, as in the ledger."""
    if live is None:
        return None
    out = collections.Counter()
    for ws, es in events.items():
        if ws in live and es:
            b = bucket(es[-1][1], es[-1][2])
            if b == "working" and es[-1][1] == "stop" and ws in landing:
                b = "systems"
            if b:
                out[b] += 1
    return {k: out[k] for k in ("working", "owner", "systems")}


STALE_REVIEW = 24 * 3600
WAITING_LAST = os.path.join(HOME, ".local/state/fleet/waiting-last.json")  # {host id: {"name", "at", "waits", "workspaces"}}
HOLD = 600  # A Mac ParaDev calls online but didn't list keeps its last reading this long.
# The stage hook's folders and icons (hooks/session-stage.py) that wait on him; hooks/tests/test_waiting_stages.py
# fails when the hook's names and these part.
WAITING_STAGES = {"🔥 grill": "grill", "✋ quick": "quick", "👀 review": "review"}
OTHER_STAGES = {"🏃 running", "⚙️ running", "🔍 peek", "✅ done", "💤 later", "💤 parked", "🕒 scheduled", "⏸ standby"}
RENAMED = {"later": "parked", "standby": "scheduled"}  # those stages' names until 2026-12-30
MARKS = {"🚨": "urgent", "⭐": "high"}  # The stage hook's priority marks, and the word each goes out as.
WAITED = re.compile(r"\s⏳\s+(\d+(?:\.\d)?)([mhd])(?:(\d+)m)?$")


# Each stage icon's stage, for a workspace whose tag isn't a stage folder. Running was ⚙️ until 2026-11-22.
ICON_STAGES = {"🔥": "grill", "✋": "quick", "👀": "review", "🏃": "running", "⚙": "running", "🔍": "peek",
               "✅": "done", "💤": "parked", "🕒": "scheduled", "⏸": "scheduled"}


def stage_of(ws):
    """The workspace's stage as the sidebar shows it ("grill", "running", "done", ...), or None with none: its stage
    folder, or the stage icon before its name where it has none (a pinned workspace, or a project without stage
    folders)."""
    tag = " ".join((ws.get("tags") or "").split()).lower()
    if tag in WAITING_STAGES or tag in OTHER_STAGES:
        return RENAMED.get(tag.split()[1], tag.split()[1])
    words = [w.replace("\ufe0f", "") for w in (ws.get("name") or "").split()]
    while words and words[0] in MARKS:
        words.pop(0)
    return ICON_STAGES.get(words[0]) if words else None


def waiting_stage(ws):
    """"grill", "quick" or "review" when the sidebar shows the workspace waiting on him, else None."""
    stage = stage_of(ws)
    return stage if stage in WAITING_STAGES.values() else None


def waiting_since(ws):
    """About when it began to wait: ParaDev's last change to it, less the wait the hook wrote in its name then."""
    at = dt.datetime.fromisoformat(ws["updatedAt"].replace("Z", "+00:00")).timestamp()
    m = WAITED.search(ws.get("name") or "")
    since = at - (float(m[1]) * {"m": 60, "h": 3600, "d": 86400}[m[2]] + int(m[3] or 0) * 60 if m else 0)
    return since if math.isfinite(since) else at  # JSON has no word for infinity, so one would cost every list


# The tags the stage hook writes after a name (its NAME_CLOCK, less the bare clock times it wrote for one day, so a name of
# his own that ends in a time keeps it): a run's countdown, a wait, and the usage limit's.
_SPAN = r"(?:\d+(?:\.\d)?[mhd](?:\d+m)?(?: late)?|due now)"
NAME_TAG = re.compile(rf"\s+(?:[🟢🟠🔴]\s+{_SPAN}(?:\s+·\s+done\s+~\d{{1,2}}:\d\d)?|⏳\s+{_SPAN}|⚠️ limit)$")
COUNTDOWN = re.compile(r"\s[🟢🟠🔴]\s+(?:(\d+(?:\.\d)?)([mhd])(?:(\d+)m)?( late)?|due now)(?:\s+·\s+done\s+~\S+)?$")
UNITS = {"m": 60, "h": 3600, "d": 86400}
COUNTS_DOWN = {"running", "peek", "scheduled"}  # A wait's tag can count down too, to something else (the hook's step_by).
WORKSPACE_ID = re.compile(r"[A-Za-z0-9_-]{1,128}")


def starts_with_emoji(text):
    """The hook's mark_emoji: an arrow, symbol or dingbat, where every stage icon is, or a code point from U+1F000 on."""
    return bool(text) and (0x2190 <= ord(text[0]) <= 0x2BFF or ord(text[0]) >= 0x1F000)


def marked(name):
    """(the priority marks that lead a name as words, the rest). A mark counts only before another emoji, so "🚨 Alarm fix"
    keeps 🚨 as its own."""
    found = []
    while True:
        head, _, rest = name.partition(" ")
        level = MARKS.get(head.replace("\ufe0f", ""))
        if not level or not starts_with_emoji(rest):
            return found, name
        found.append(level)
        name = rest


def clean_name(ws):
    """(priority or None, the name less its mark, stage icon and tag), as the stage hook takes a name apart (split_mark and
    split_name). The icon goes when it's what says the stage (stage_of), or when another emoji follows it; in a stage's
    folder "🔥 Hot path" keeps its own."""
    name = ws.get("name")
    # The tag first, so its 🟢 is never taken for the emoji that follows an icon: "🔥 🟢 25m" is 🔥, running.
    marks, name = marked(NAME_TAG.sub("", name.strip() if isinstance(name, str) else "").strip())
    head, _, rest = name.partition(" ")
    if head.replace("\ufe0f", "") in ICON_STAGES and rest:
        more, after = marked(rest)  # A mark typed after the icon counts too.
        tag = " ".join((ws.get("tags") or "").split()).lower()
        if starts_with_emoji(after) or tag not in WAITING_STAGES and tag not in OTHER_STAGES:
            name = after
        else:
            name = f"{head} {after}"
        marks += more
    return marks[0] if marks else None, name.strip()


def epoch_of(stamp):
    """A ParaDev time as epoch seconds, or None when it doesn't read."""
    try:
        return dt.datetime.fromisoformat(stamp.replace("Z", "+00:00")).timestamp()
    except (AttributeError, TypeError, ValueError, OverflowError):
        return None


def due_at(ws, stage):
    """When a run said it would be done, or None where nothing says: no countdown in its name, or a stage that has none.
    The hook rounds the countdown up as it writes it, so ParaDev's last change plus the countdown came 0 to 4.4 minutes late
    for 30 runs on 2026-12-31. The hook's own file has the exact time for a session on this Mac. It's taken only when the
    tag it last drew is the one in the name and it's early by no more than that rounding, since a session that moved to
    another Mac leaves its file behind."""
    m = COUNTDOWN.search(ws.get("name") or "") if stage in COUNTS_DOWN else None
    at = epoch_of(ws.get("updatedAt")) if m else None
    if at is None:
        return None
    length = float(m[1]) * UNITS[m[2]] + int(m[3] or 0) * 60 if m[1] else 0
    due = at - length if m[4] else at + length
    if not math.isfinite(due):
        return None
    try:
        if WORKSPACE_ID.fullmatch(ws["id"]):
            with open(os.path.join(OWNER_MARKS, ws["id"] + ".name.json")) as f:
                drawn = json.load(f)
            exact, tag = drawn["due_at"], drawn["tag"]
            if tag and ws["name"].endswith(tag) and -60 <= due - exact <= max(300, UNITS.get(m[2], 0) / 10):
                return exact
    except (OSError, ValueError, KeyError, TypeError):
        pass
    return due


def row_facts(ws, stage):
    """What the iPhone's list draws of a workspace besides host_waits' keys, all from the listing already read: a value that
    doesn't read is None and costs nothing else. The branch, the worktree's path and the web addresses stay here."""
    word = lambda k: ws[k] if isinstance(ws.get(k), str) and ws[k] else None  # noqa: E731
    try:
        priority, title = clean_name(ws)
        due = due_at(ws, stage)
    except (AttributeError, KeyError, TypeError, ValueError, OverflowError):
        priority, title, due = None, None, None
    return {"title": title or None, "project": word("projectName"), "project_id": word("projectId"), "priority": priority,
            "created": epoch_of(ws.get("createdAt")), "due": due}


def paradev_json(*args):
    """A ParaDev command's list, or None when it failed: an offline Mac exits 1, which is no reading, not no sessions."""
    try:
        r = subprocess.run([PARADEV, *args, "--json"], capture_output=True, text=True, timeout=25)
        got = json.loads(r.stdout) if r.returncode == 0 else None
        return got if isinstance(got, list) else None
    except (OSError, ValueError, subprocess.SubprocessError):
        return None


def since_or_none(ws):
    """waiting_since, or None when ParaDev's time doesn't read: a workspace that isn't waiting on him never costs the
    count."""
    try:
        return waiting_since(ws)
    except (AttributeError, KeyError, TypeError, ValueError):
        return None


def host_waits(host):
    """{"waits": [[stage, since, id, bare]], "workspaces": [{"stage", "since", "name", "id" and row_facts}]} for one Mac, or
    None when ParaDev didn't list it. `waits` are the workspaces waiting on him; `bare`: the name has no wait in it, so `since` is
    only its last change (carried). `workspaces` is every workspace, its stage None when it has none (the Pipeline
    popover's Workspaces, user, 2026-12-18), with the wait the hook writes in its name moved to `since`: None when it
    doesn't read, and for a stage not waiting on him, whose `updatedAt` is only the last redraw of its name's tag. A project's
    own checkout (type "local") with no stage is left out: each project has one, and it holds no session."""
    rows = paradev_json("ws", "list", "--host", host)
    try:
        return None if rows is None else {
            "waits": [[s, waiting_since(w), w["id"], not WAITED.search(w.get("name") or "")]
                      for w in rows for s in [waiting_stage(w)] if s],
            "workspaces": [{"stage": s, "since": since_or_none(w) if s in WAITING_STAGES.values() else None, "name": WAITED.sub("", n if isinstance(n, str) else ""),
                            "id": w.get("id"), **row_facts(w, s)}
                           for w in rows for s, n in [(stage_of(w), w.get("name"))] if s or w.get("type") != "local"]}
    except (AttributeError, KeyError, TypeError, ValueError):
        return None


def kept(entry):
    """Whether one Mac's saved reading is whole, so a damaged file reads as that Mac unread."""
    number = lambda v: isinstance(v, (int, float)) and not isinstance(v, bool)  # noqa: E731
    return (isinstance(entry, dict) and number(entry.get("at")) and isinstance(entry.get("waits"), list)
            and all(isinstance(w, list) and len(w) in (2, 3) and w[0] in WAITING_STAGES.values() and number(w[1])
                    and (len(w) == 2 or isinstance(w[2], str)) for w in entry["waits"]))


STAGE_NAMES = set(WAITING_STAGES.values()) | {s.split()[1] for s in OTHER_STAGES}


def listed(rows):
    """Whether a saved list of workspaces is whole: a damaged one drops the list alone, not the Mac's count."""
    number = lambda v: isinstance(v, (int, float)) and not isinstance(v, bool) and math.isfinite(v)  # noqa: E731
    stage = lambda v: v is None or isinstance(v, str) and v in STAGE_NAMES  # noqa: E731
    return isinstance(rows, list) and all(isinstance(w, dict) and stage(w.get("stage")) and isinstance(w.get("name"), str)
                                          and all(w.get(k) is None or number(w[k]) for k in ("since", "created", "due"))
                                          for w in rows)


def shown(rows):
    """A saved list as printed: one saved before 2026-12-18's change still has redraw times on stages that don't wait."""
    return [w if w.get("stage") in WAITING_STAGES.values() else dict(w, since=None) for w in rows]


def titled(rows):
    """A saved list with the titles one saved before 2026-12-31 lacks. It has no folders, so an icon that isn't its row's
    stage is the name's own: in a stage's folder the hook writes none."""
    def title(w):
        words = [x for x in (x.replace("\ufe0f", "") for x in w["name"].split()) if x not in MARKS]
        own = bool(words) and w.get("stage") is not None and ICON_STAGES.get(words[0]) != w["stage"]
        return clean_name({"name": w["name"], "tags": next(iter(WAITING_STAGES)) if own else ""})[1] or None
    return [w if "title" in w else dict(w, title=title(w)) for w in rows]


def carried(rows, was):
    """host_waits' rows as saved, [stage, since, id]. A name with no wait in it (a rename can drop it for a day) keeps
    the start saved for the same workspace in the same stage, so the rename isn't when it began to wait."""
    before = {(w[2], w[0]): w[1] for w in (was or {}).get("waits", []) if len(w) > 2}
    out = []
    for stage, since, *rest in rows:
        if len(rest) > 1 and rest[1] and (rest[0], stage) in before:
            since = min(since, before[(rest[0], stage)])
        out.append([stage, since, *rest[:1]])
    return out


def current(hosts, read_at=None):
    """ParaDev's Macs with one host per name: the online one, else the one read last (`read_at`: host id to its saved
    reading's epoch). Two hosts named alike are a Mac and the install it moved off: after a Mac moves to a new ParaDev
    install, ParaDev keeps listing the old host, offline, beside the new one, so its last reading would count its waits
    a second time. While the Mac sleeps both read offline, and the one read last is the live one."""
    read_at = read_at or {}
    rank = lambda i: (hosts[i].get("online", "yes") != "no", read_at.get(hosts[i].get("id")) or 0, i)
    best = {}
    for i, h in enumerate(hosts):
        if h.get("name") not in best or rank(i) > rank(best[h.get("name")]):
            best[h.get("name")] = i
    return [hosts[i] for i in sorted(best.values())]


def saved_times(path):
    """{host id: when its saved reading was taken}, for current() to pick between hosts named alike."""
    try:
        with open(path) as f:
            return {k: v["at"] for k, v in json.load(f).items() if isinstance(v, dict) and isinstance(v.get("at"), (int, float))}
    except (OSError, ValueError, AttributeError):
        return {}


def waiting_reading(now, hosts=None, read=host_waits, path=None):
    """{"count", "oldest", "until", "held", "missing", "macs"}: the sessions the sidebar shows on Quick, Grill or Review, and
    the epoch the longest of them stopped. `macs` is [{"id", "name", "at", "workspaces"}] for every Mac in ParaDev's order:
    its list and when it was read, now or held, or both None for a Mac with no list (unread, or held from before lists),
    so a partial total never reads as the whole. An unread Mac with a saved list also has it as `last`, {"at",
    "workspaces"}, for the iPhone, which shows its rows with their age. A Mac that takes builds and no sessions also has
    `"builds_only": true`. A Review over a day old is left out of the count: an open review he never closed would hold it
    up for good (user, 2026-12-11).

    It reads ParaDev alone. Until 2026-12-17 it copied every Mac's stage log over SSH, so one Mac asleep or on a slow
    link made the count unknown. An offline Mac's sessions can't move, so its last reading stands, named in `held`
    with its time; an online one's stands for HOLD. A Mac with neither is in `missing`, and the count is None: it may
    hold the only session waiting on him. `until` is when the count goes stale without a newer one: HOLD after the
    oldest reading of an online Mac in it. Polls that overlap merge under a lock, and a newer poll's reading of a Mac
    wins over an older one's."""
    from concurrent.futures import ThreadPoolExecutor
    path = path or WAITING_LAST
    hosts = current(paradev_json("hosts", "list") or [] if hosts is None else hosts, saved_times(path))
    if not hosts:
        return {"count": None, "oldest": None, "until": None, "held": {}, "missing": ["ParaDev"]}
    with ThreadPoolExecutor(max_workers=len(hosts)) as pool:
        got = list(pool.map(lambda h: read(h["id"]), hosts))
    os.makedirs(os.path.dirname(path), exist_ok=True)
    # Load, judge and save under one lock: a slower poll that failed a Mac would otherwise write its older copy over
    # a newer poll's reading of it.
    try:
        lock = open(f"{path}.lock", "a")
        fcntl.flock(lock, fcntl.LOCK_EX)
    except OSError:
        lock = None
    try:
        try:
            with open(path) as f:
                last = json.load(f)
            last = {k: v for k, v in last.items() if kept(v)}
            for v in last.values():
                if "workspaces" in v and not listed(v["workspaces"]):
                    del v["workspaces"]
        except (OSError, ValueError, AttributeError):
            last = {}
        keep, held, missing, waits, until, macs = dict(last), {}, [], [], now + HOLD, []
        for h, w in zip(hosts, got):
            was = last.get(h["id"])
            if w is not None and not (was and was["at"] > now):
                rows = carried(w["waits"], was)
                # A waiting workspace's start is the one carried past a rename, so its square says the same wait.
                starts = {(r[2], r[0]): r[1] for r in rows if len(r) > 2}
                keep[h["id"]] = {"name": h["name"], "at": now, "waits": rows,
                                 "workspaces": [dict(x, since=starts.get((x.get("id"), x.get("stage")), x.get("since")))
                                                for x in w["workspaces"]]}
            # Online is anything but "no", as current() reads it: ParaDev may call this Mac "local".
            elif was and (w is not None or h.get("online", "yes") == "no" or now - was["at"] <= HOLD):
                if was["at"] < now:
                    held[h["name"]] = was["at"]
                if h.get("online", "yes") != "no":
                    until = min(until, was["at"] + HOLD)
            else:
                missing.append(h["name"])
                macs.append({"id": h["id"], "name": h["name"], "at": None, "workspaces": None})
                if was and was.get("workspaces") is not None:
                    macs[-1]["last"] = {"at": was["at"], "workspaces": titled(shown(was["workspaces"]))}
                continue
            waits += keep[h["id"]]["waits"]
            listing = keep[h["id"]].get("workspaces")
            if listing is not None:
                listing = shown(listing) if keep[h["id"]]["at"] == now else titled(shown(listing))
            macs.append({"id": h["id"], "name": h["name"], "at": None if listing is None else keep[h["id"]]["at"],
                         "workspaces": listing})
        try:
            with open(f"{path}.{os.getpid()}", "w") as f:
                json.dump(keep, f)
            os.replace(f"{path}.{os.getpid()}", path)
        except OSError:
            pass
    finally:
        if lock:
            lock.close()
    builds = build_only()
    macs = [dict(m, builds_only=True) if m["id"] in builds else m for m in macs]
    stops = [t for stage, t, *_ in waits if not (stage == "review" and now - t >= STALE_REVIEW)]
    return {"count": None if missing else len(stops), "oldest": min(stops) if stops and not missing else None,
            "until": None if missing else until, "held": held, "missing": missing, "macs": macs}


def waits(es, now):
    """Whether a workspace's last event leaves it waiting on the user, a Review over a day old aside."""
    t, event, state = es[-1]
    return bucket(event, state) == "owner" and not (state == "Review" and now - t > STALE_REVIEW)


# A batch of his is messages with no silence over this between them (rhythm.py's BATCH_GAP).
BATCH_GAP = 20 * 60
# New workspaces that make the next batch worth starting: about as long as a typical break takes to gather.
# What waits in all never empties, so it says nothing about when to come back; what's new since you left does.
BATCH_READY = 8
RATE_WINDOW = 3 * 3600
# How long --waiting waits on the batch's SSH reads before printing the count without it.
BATCH_WAIT = 35


# Prints the newest mark as "<epoch> <name>", "0 -" without one, and fails when the folder is there but doesn't read.
NEWEST_MARK = ("d=~/.local/state/session-stage; [ -e $d ] || { echo 0 -; exit 0; }; cd $d && l=$(ls -t) || exit 1; "
               "f=$(printf '%s\\n' \"$l\" | grep -m 1 '[.]owner$'); if [ -n \"$f\" ]; then stat -f '%Fm %N' \"$f\"; else echo 0 -; fi")


def last_prompt(macs=None, run=tracked):
    """(epoch, workspace) of his last prompt to a session on any Mac, from the stage hook's <workspace>.owner marks, or
    None when a Mac doesn't answer or no Mac has a mark: an older time would count asks he has already seen as new."""
    from concurrent.futures import ThreadPoolExecutor
    macs = other_macs() if macs is None else macs
    if macs is None:
        return None
    try:
        with os.scandir(OWNER_MARKS) as files:
            here = max(((f.stat().st_mtime, f.name[:8]) for f in files if f.name.endswith(".owner")), default=(0, ""))
    except FileNotFoundError:
        here = (0, "")
    except OSError:
        return None

    def read(alias):
        try:
            r = run(["ssh", "-o", "ConnectTimeout=8", "-o", "BatchMode=yes", alias, NEWEST_MARK],
                    capture_output=True, text=True, timeout=30)
            at, name = r.stdout.split()
            return (float(at), name[:8]) if r.returncode == 0 else None
        except (OSError, ValueError, subprocess.SubprocessError):
            return None
    with ThreadPoolExecutor(max_workers=max(1, len(macs))) as pool:
        marks = [here] + list(pool.map(read, [alias for _, alias in macs]))
    if None in marks:
        return None
    return max(marks) if max(marks)[0] else None


def batch_now(events, live, last, now):
    """{"since", "new", "ready", "ready_at"} from `last`, last_prompt's mark: when he last typed to a session, the
    workspaces that came to wait on him since, whether they make a batch (BATCH_READY), and about when they will at the
    rate workspaces came to him over the last RATE_WINDOW, before he left included, None once ready or with none coming. None when either source is unknown. A workspace that already
    waited when he left isn't new, even if its agent has stopped again since, and that stop adds nothing to the rate."""
    if live is None or last is None:
        return None
    last, answered = last
    new, came = 0, set()
    for ws, es in events.items():
        if not es:
            continue
        onhim = [bucket(e, s) == "owner" for _, e, s in es]
        past = sum(t <= last for t, _, _ in es)
        waited = past > 0 and waits(es[:past], last) and ws[:8] != answered
        if any(o and not was and now - RATE_WINDOW < t <= now and not (waited and t > last)
               for (t, _, _), o, was in zip(es, onhim, [False] + onhim)):
            came.add(ws)
        new += ws in live and past < len(es) and not waited and waits(es, now)
    ready = new >= BATCH_READY
    eta = now + (BATCH_READY - new) * RATE_WINDOW / len(came) if came and not ready else None
    return {"since": last, "new": new, "ready": ready, "ready_at": eta}


def waiting_with_batch(now, patience=None):
    """waiting_reading's count, with "batch" from batch_now. The count reads ParaDev alone; the batch reads the stage
    logs and the last-prompt marks over SSH, so a slow or sleeping Mac costs only the batch: it's None when they
    haven't all read within `patience` (BATCH_WAIT), and the item's 60-second read still gets the count."""
    from concurrent.futures import ThreadPoolExecutor, wait
    pool = ThreadPoolExecutor(max_workers=3)
    logs, live, last = pool.submit(stage_lines), pool.submit(live_workspaces), pool.submit(last_prompt)
    pool.shutdown(wait=False)
    got = waiting_reading(now)
    done, _ = wait([logs, live, last], timeout=max(0, (BATCH_WAIT if patience is None else patience) - (time.time() - now)))
    batch = None
    if len(done) == 3 and not any(f.exception() for f in done):
        lines, missing = logs.result()
        # A Mac whose log didn't read may hold what's new since he left, so the batch is unknown, not partial.
        if lines is not None and not missing:
            batch = batch_now(stage_events(lines)[0], live.result(), last.result(), now)
    return dict(got, batch=batch)


def fleet_reading(days=90, now=None):
    """Fleet's reading: session-hours by bucket in the hours the user was answering, for each of the last `days`
    days, the last 24 clock hours and the last 12 ten-minute slots, so the chart follows the Pipeline's picked range;
    when the stage log begins; the sessions in each state now; and the reply rates for the last 7 days and the 7
    before, how often he acts on each kind of alert (responses.py), his batches and breaks (rhythm.py), what to get more of (more_of). `missing`
    names what couldn't be read, so the popover shows it as unknown rather than as zero. Each day, hour and slot has
    `causes`, the unrounded hours of each cause in it (ledger_causes), without the ones at zero."""
    from concurrent.futures import ThreadPoolExecutor

    import replies
    import rhythm
    began = time.monotonic()
    # The reads that wait on other Macs, ParaDev and the transcripts run at once: one after another they took 80 of
    # the 430 seconds on 2026-12-19, beside the transcripts' 340.
    pool = ThreadPoolExecutor(max_workers=7)
    alerts = pace = None
    got_lines, got_live, got_rows = pool.submit(stage_lines), pool.submit(live_workspaces), pool.submit(replies.collect, 14)
    # A day more than the ledgers below reach back, for a day the clocks change.
    since = (now or time.time()) - (max(days, MORE_DAYS) + 1) * 86400
    got_waits = pool.submit(worker_waits, since)
    got_lands = None
    pool.shutdown(wait=False)
    alerts = alerts and alerts.result()
    end = now or dt.datetime.now().timestamp()
    today = dt.date.fromtimestamp(end)
    start = dt.datetime.combine(today - dt.timedelta(days=days - 1), dt.time()).timestamp()
    lines, missing = got_lines.result()
    if lines is None:
        missing.append("stage log")
    events, seen = stage_events(lines or [])
    live = got_live.result()
    if live is None:
        missing.append("ParaDev")
    limits, down = limit_ticks(read_jsonl([BLOCKED]))
    lands, landing, unread = got_lands.result() if got_lands else ([], (), [])
    missing += unread
    # A Mac that didn't answer may hold sessions in any state, so the counts are unknown, not partial.
    counts = None if missing else now_counts(events, live, landing)
    more_waits, unread = got_waits.result()
    missing += unread  # after the counts: only compute's hours are short without them
    waits = compute_waits() + more_waits + lands
    cols = ("working", "owner", "systems", "tokens", "compute")
    row = lambda c: {k: round(c.get(k, 0), 2) for k in cols}  # noqa: E731
    ledger_days, causes = ledger_causes(events, limits, down, waits, start, end, False, live, seen)
    out_days = []
    for i in range(days):
        day = (today - dt.timedelta(days=days - 1 - i)).isoformat()
        out_days.append(dict({"day": day}, **row(ledger_days.get(day, {})), causes=dict(causes.get(day, {}))))
    bins = {}
    for name, width, n in (("hours", 3600, 24), ("slots", 600, 12)):
        first = int(end // width) * width - width * (n - 1)
        got, causes = ledger_causes(events, limits, down, waits, first, end, False, live, seen, width=width)
        bins[name] = [dict({"start": at}, **row(got.get(at, {})), causes=dict(causes.get(at, {})))
                      for at in (first + width * i for i in range(n))]
    # The last MORE_DAYS times 24 hours, so this morning isn't judged on a few hours.
    recent = [dict(sum(ledger(events, limits, down, waits, end - 86400 * (i + 1), end - 86400 * i, False, live, seen).values(),
                       collections.Counter())) for i in reversed(range(MORE_DAYS))]
    ahead = None
    logs = [m for m in missing if m.endswith(("stage log", "build waits", "land queue", "land sessions"))]
    more = None if lines is None else more_of(recent, ahead, logs)
    rows = got_rows.result()
    spent = None
    week = end - 7 * 86400
    return {"days": out_days, **bins, "first": min((es[0][0] for es in events.values() if es), default=None),
            "now": counts,
            "replies": {"week": replies.rates([r for r in rows if r["t"] >= week]),
                        "prior": replies.rates([r for r in rows if r["t"] < week])},
            "more": more, "friction": spent, "alerts": alerts, "rhythm": rhythm.reading(today), "missing": missing}


def read_jsonl(paths):
    for path in paths:
        try:
            with open(path) as f:
                for line in f:
                    try:
                        row = json.loads(line)
                    except ValueError:
                        continue
                    if isinstance(row, dict):
                        yield row
        except OSError:
            pass


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--days", type=int, default=7)
    ap.add_argument("--all-hours", action="store_true")
    ap.add_argument("--json", action="store_true")
    ap.add_argument("--replies", action="store_true", help="sort your replies instead (replies.py)")
    ap.add_argument("--fleet", action="store_true", help="print the reading Fleet's Pipeline popover draws")
    ap.add_argument("--waiting", action="store_true", help="print the sessions waiting on him now, as JSON")
    args = ap.parse_args(argv)
    if args.waiting:
        print(json.dumps(waiting_with_batch(dt.datetime.now().timestamp())), flush=True)
        # The batch's reads still running would outlive os._exit, which skips their timeouts: end them first.
        end_reads()
        os._exit(0)
        return
    if args.fleet:
        import sys
        sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
        print(json.dumps(fleet_reading()))
        return
    if args.replies:
        import sys
        sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
        import replies
        rows = replies.collect(args.days)
        print(json.dumps(replies.rates(rows)) if args.json else "\n".join(replies.report(rows)))
        return
    end = dt.datetime.now().timestamp()
    start = (dt.datetime.combine(dt.date.today(), dt.time()) - dt.timedelta(days=args.days - 1)).timestamp()
    from concurrent.futures import ThreadPoolExecutor
    with ThreadPoolExecutor(max_workers=2) as pool:
        got_waits = pool.submit(worker_waits, start)
        got_lands = None
        lines, missing = stage_lines()
    if lines is None:
        raise SystemExit(f"can't read {STAGE_LOG}")
    more_waits, unread = got_waits.result()
    lands, _, unread_lands = got_lands.result() if got_lands else ([], (), [])
    missing += unread + unread_lands
    events, seen = stage_events(lines)
    live = live_workspaces()
    limits, down = limit_ticks(read_jsonl([BLOCKED]))
    waits = compute_waits() + more_waits + lands
    days = ledger(events, limits, down, waits, start, end, args.all_hours, live, seen)
    if args.json:
        print(json.dumps({d: {k: round(v, 1) for k, v in c.items()} for d, c in sorted(days.items())}))
        return
    cols = ["working", "owner", "systems", "tokens", "compute"]
    print(f"session-hours, {'all hours' if args.all_hours else 'hours the user was answering'}"
          " (compute is inside working)" + ("" if live else "; ParaDev didn't list workspaces, so deleted ones"
                                             " count until now") + "".join(f"; {m} unread" for m in missing))
    print(f"{'day':<11}" + "".join(f"{c:>9}" for c in cols) + "  bottleneck")
    for day, c in sorted(days.items()):
        top = max(("owner", "systems", "tokens", "compute"), key=lambda k: c[k])
        print(f"{day:<11}" + "".join(f"{c[k]:>9.1f}" for k in cols) + f"  {top if c[top] else '-'}")


if __name__ == "__main__":
    main()
