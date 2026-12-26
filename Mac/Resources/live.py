#!/usr/bin/env python3
"""Fleet's live reading of this Mac's agents and spend, minute by minute.

Prints one JSON object: for each of the last 120 minutes, how many Claude Code
and Codex sessions wrote to their transcript in that minute or the one before
(`top` and `codex`: the ones somebody types in; `headless`: `claude -p`, Agent SDK
and `codex exec` runs; `sub`: both's subagents), and the API-equivalent dollars of
every reply that finished in it: `usd` is Claude's alone and `codex_usd` Codex's.
It reads only what transcripts gained since its last run, keeping offsets and a
week of per-minute spend in ~/.local/state/fleet/live-state-v2.json. Fleet runs it
every 30 seconds here and, piped over SSH, on the other Macs, so it is standard
library only and runs on the worker's /usr/bin/python3 (3.9).

Codex's rollouts are read through rollout.py: the file beside this one, or its
source in base64 in `--rollout=`, which Fleet passes since a script sent over SSH
has no file beside it. The first read of a week of them is about 7 GB, so a run
stops reading them after CODEX_SECONDS and the next goes on, newest first;
`codex_covered_min` says how far back Codex's dollars are whole. `codex_unsorted` counts
the rollouts of the minutes printed that aren't in any count, `codex_error` says what
couldn't be read, and ~/.local/state/fleet/codex-unread.jsonl keeps each one.
Usage: live.py [ledger name] [--rollout=<base64>]
"""
import base64
import calendar
import contextlib
import fcntl
import glob
import json
import os
import re
import socket
import subprocess
import sys
import tempfile
import time
import types

HOME = os.path.expanduser("~")
# Fleet Dev passes a name of its own, so it never moves the installed Fleet's offsets.
# The file name carries the state's version: an older Fleet (Ember's runs one) reads these Macs
# with the old script and its own file, and the two never reset each other's offsets.
NAME = next((a for a in sys.argv[1:] if not a.startswith("--rollout=")), "")
STATE = os.path.join(HOME, ".local/state/fleet/live-state-v2%s.json" % ("-" + NAME if NAME else ""))
UNREAD = os.path.join(HOME, ".local/state/fleet/codex-unread.jsonl")  # a line for each rollout that didn't read, and why
NEW_KIND, NEW_COUNT = "a thread of a new kind", "a token count of a new shape"
TURN_SECONDS = 60     # how long a run waits for the one before it, then reads without saving
CODEX_SECONDS = 8     # how long a run reads rollouts before it leaves the rest to the next one
WINDOW = 120          # minutes printed
ACTIVE = 2            # a session counts as active for this many minutes after it writes
FIRST = 3 * 60        # minutes read back from a transcript Fleet has never seen
KEEP_SPEND = 7 * 1440 + 60  # minutes of spend kept for the window sums and buckets
# Spend buckets for each window the Quotas popover can show (Fleet's TimeRange, keyed by minutes):
# minutes per bucket, and how many.
BUCKETS = {30: (2, 15), 120: (5, 24), 720: (30, 24), 1440: (60, 24), 10080: (420, 24)}

# $ per million tokens: input, output, cache read. Cache writes are 1.25x input
# for 5 minutes and 2x for an hour. First match wins, so longer names go first.
PRICES = [
    ("claude-fable-5-2", 8.0, 40.0, 0.20), ("claude-mythos-5-2", 8.0, 40.0, 0.20),
    ("claude-fable", 10.0, 50.0, 1.00), ("claude-mythos", 10.0, 50.0, 1.00),
    ("claude-opus-5-6", 4.0, 20.0, 0.20), ("claude-opus-5-5", 4.0, 20.0, 0.20), ("claude-opus", 5.0, 25.0, 0.50),
    ("claude-sonnet-5-6", 2.0, 10.0, 0.10), ("claude-sonnet-5-5", 2.0, 10.0, 0.10), ("claude-sonnet-5", 2.0, 10.0, 0.20),
    ("claude-sonnet", 3.0, 15.0, 0.30),
    ("claude-haiku-5", 0.10, 0.50, 0.01), ("claude-haiku", 1.0, 5.0, 0.10),
]
DEFAULT = (4.0, 20.0, 0.20)
FABLE = ("claude-fable", "claude-mythos")
# Codex's API-equivalent prices, $ per million tokens: (input, cached input, output). The one table the spend
# ledger and build-arms both read (docs/plans/one-builder-pool.md, decision 6). Astra's are OpenAI's Standard rates
# (developers.openai.com, 2026-12-17; gpt-6.2-astra's and gpt-6-astra's read there 2026-12-22, which shows no earlier
# rate, so the baseline's turns of them count at today's: the user, 2026-12-22, "y"); a turn over 272k input tokens
# costs more, so a long turn's figure reads low. An unpriced model's cost is unknown (codex_cost gives None), never zero.
CODEX_PRICES = {"gpt-6.2-sol": (2.00, 0.10, 10.00), "gpt-6.3-astra": (8.00, 0.40, 40.00),
                "gpt-6.2-astra": (8.00, 0.40, 40.00), "gpt-6-astra": (10.00, 1.00, 50.00),
                # Older ones, for the ledger's past days: the same page, read 2026-12-24.
                "gpt-6.1-sol": (2.00, 0.10, 10.00), "gpt-6-sol": (2.00, 0.20, 10.00), "gpt-6.1-terra": (1.00, 0.05, 5.00),
                "gpt-6-luna": (0.10, 0.01, 0.50), "gpt-5.6-sol": (5.00, 0.50, 30.00), "gpt-5.6-terra": (2.00, 0.20, 12.00),
                "gpt-5.6-luna": (0.20, 0.02, 1.20)}

TS = re.compile(rb'"timestamp":"(\d{4}-\d\d-\d\dT\d\d:\d\d)')
ENTRY = re.compile(rb'"entrypoint":"([^"]+)"')
# A headless run that only reads a cloud session's log for `npm run cloud -- result` or the cloud board, as starts.py
# tells it apart: its spend counts, but it isn't a session at work.
LOG_READ = re.compile(rb'"(?:content|text)":"(?:Use|Call) (?:the )?RemoteTrigger[^"]{0,40}get_run_log')


def price(model):
    for name, i, o, r in PRICES:
        if model.startswith(name):
            return i, o, r
    return DEFAULT


def codex_cost(model, input_tokens, cached_tokens, output_tokens):
    """API-equivalent dollars of Codex tokens as its usage counts them (input includes the cached part, output the
    reasoning), or None for a model CODEX_PRICES lacks."""
    p = CODEX_PRICES.get(model or "")
    if not p:
        return None
    fresh = max((input_tokens or 0) - (cached_tokens or 0), 0)
    return (fresh * p[0] + (cached_tokens or 0) * p[1] + (output_tokens or 0) * p[2]) / 1e6


def cost(msg):
    u = msg.get("usage") or {}
    i, o, r = price(msg.get("model") or "")
    cc = u.get("cache_creation") or {}
    w1h = cc.get("ephemeral_1h_input_tokens")
    w5m = cc.get("ephemeral_5m_input_tokens")
    if w1h is None and w5m is None:
        w5m, w1h = u.get("cache_creation_input_tokens") or 0, 0
    usd = ((u.get("input_tokens") or 0) * i + (u.get("output_tokens") or 0) * o
           + (u.get("cache_read_input_tokens") or 0) * r
           + (w5m or 0) * i * 1.25 + (w1h or 0) * i * 2) / 1e6
    return usd * 2 if u.get("speed") == "fast" else usd


_minutes = {}


def minute(ts):
    m = _minutes.get(ts)
    if m is None:
        m = calendar.timegm(time.strptime(ts.decode(), "%Y-%m-%dT%H:%M")) // 60
        _minutes[ts] = m
    return m


def first_minute(line):
    t = TS.search(line)
    return minute(t.group(1)) if t else None


def seek_to(f, size, since):
    """The offset of the first whole line written at `since` (a minute) or later."""
    lo, hi = 0, size
    while hi - lo > 1 << 16:
        mid = (lo + hi) // 2
        f.seek(mid)
        f.readline()
        m = None
        for _ in range(50):
            line = f.readline()
            if not line:
                break
            m = first_minute(line)
            if m is not None:
                break
        if m is None or m >= since:
            hi = mid
        else:
            lo = mid
    if lo:
        f.seek(lo)
        f.readline()
        return f.tell()
    return 0


def transcripts(now_min):
    since = (now_min - KEEP_SPEND) * 60
    # Claude only: read_codex() reads Codex's.
    claude = os.path.join(HOME, ".claude/projects")
    for path in glob.glob(os.path.join(claude, "*", "*.jsonl")):
        yield path, "top", since
    for path in glob.glob(os.path.join(claude, "*", "*", "subagents", "*.jsonl")):
        yield path, "sub", since


def rollout_reader():
    """rollout.py, from `--rollout=` or beside this file, or None when there is neither."""
    sent = next((a[10:] for a in sys.argv[1:] if a.startswith("--rollout=")), None)
    if sent:
        module = types.ModuleType("rollout")
        exec(compile(base64.b64decode(sent), "rollout.py", "exec"), module.__dict__)
        return module
    try:
        import rollout
    except ImportError:
        return None
    return rollout


def unread(path, why):
    """Logs a rollout that didn't read, once for each reason."""
    line = {"at": int(time.time()), "file": os.path.basename(path), "why": why}
    try:
        os.makedirs(os.path.dirname(UNREAD), exist_ok=True)
        with open(UNREAD, "a") as f:
            f.write(json.dumps(line) + "\n")
    except OSError:
        pass


def gained(reader, path, off, carry, now_min):
    """What a rollout gained since byte `off`: (the byte it ends at, its carry, the minutes of the last FIRST it wrote in,
    {minute: dollars}, {a model with no price: {minute: tokens}}). ValueError when no row ends at `off`."""
    end, carry, minutes, dollars, tokens = off, dict(carry or {}), set(), {}, {}
    for row, end in reader.since(path, off, ("turn_context", "token_count", "task_started")):
        stamp = row.get("timestamp")
        m = minute(stamp[:16].encode()) if isinstance(stamp, str) else now_min
        if m >= now_min - FIRST:
            minutes.add(m)
        if row["type"] == "passed":
            continue
        if row["type"] == "unreadable":
            carry["odd"] = 1
        for t in reader.tokens([row], carry):
            if m < now_min - KEEP_SPEND:
                continue
            c = codex_cost(t["model"], t["input"], t["cached"], t["output"])
            into = dollars if c is not None else tokens.setdefault(t["model"] or "unnamed", {})
            into[str(m)] = into.get(str(m), 0) + (t["input"] + t["output"] if c is None else c)
    return end, carry, minutes, dollars, tokens


def add(into, more):
    """Adds {minute: number} into another."""
    for m, n in more.items():
        into[m] = into.get(m, 0) + n


def read_codex(state, now_min, new_id, seconds=CODEX_SECONDS):
    """Reads what Codex's rollouts gained into state["codex"], and returns ({minute: {kind: ids}} of the sessions that
    wrote, how many that wrote in the last WINDOW minutes are in no count, what couldn't be read or None). Raises when no
    rollout can be read at all. state["codex"] holds:
      files     {a rollout's home and name, the same once it's packed or archived: {"id", "whose", "off", "carry", "mtime",
                "read" and "inode" (its mtime and inode at the last read), "usd" and "unpriced" (its own part of the two
                below)}, with "odd" (when a token count of a new shape was last read), "logged" (its kind is new and in the
                log) and "failed" ([why, when]) for one whose dollars aren't whole}
      usd       {minute: dollars}, and `unpriced` {model: {minute: tokens}} for a model CODEX_PRICES lacks: the files' sums
      since     the first minute from which every rollout's dollars are in `usd`"""
    reader = rollout_reader()
    if reader is None:
        raise LookupError("rollout.py is missing")
    floor = now_min - KEEP_SPEND
    kept = state.get("codex")
    if not kept or kept["prices"] != repr(CODEX_PRICES):
        # The first read, or new prices: every rollout is read again, under the id it had.
        old = (kept or {}).get("files", {})
        kept = {"prices": repr(CODEX_PRICES), "files": {p: {"id": r["id"]} for p, r in old.items() if "id" in r}}
    files = kept["files"]
    act, until, behind, late = {}, time.time() + seconds, 0, set()
    for path in reversed(reader.rollouts(since=floor * 60, archived=True)):
        key = re.sub(r"/(sessions/\d+/\d+/\d+|archived_sessions)/(?=[^/]+$)", "/", path)
        key = key[:-4] if key.endswith(".zst") else key
        try:
            st = os.stat(path if os.path.exists(path) else path + ".zst")
        except OSError:  # Moved since the listing, maybe with new calls in it: the next run finds it.
            behind = time.time()
            late.add(key)
            continue
        if not st.st_size and not files.get(key, {}).get("off"):
            continue  # Its run hasn't written a row, or ended before it did: there's no session in it.
        rec = files.setdefault(key, {})
        rec["mtime"] = st.st_mtime
        off = rec.get("off") or 0
        if off and rec.get("read") == st.st_mtime:
            continue  # Nothing new, and packing one keeps its time.
        if rec.get("inode") != st.st_ino:
            off = 0  # Another file, as a packed copy is: its count starts over.
        if time.time() > until:
            behind = max(behind, st.st_mtime)
            late.add(key)
            continue
        if "id" not in rec:
            rec["id"] = new_id()
        try:
            if rec.get("whose", "unknown") == "unknown":
                rec["whose"] = reader.thread(path)["whose"]
                if rec["whose"] == "unknown" and time.time() - st.st_mtime < 60:
                    continue  # Its first row may still be on its way.
            try:
                end, carry, minutes, dollars, tokens = gained(reader, path, off, rec.get("carry") if off else None, now_min)
            except ValueError:
                if not off:
                    raise
                # No row ends where the last read did, so this isn't the file it was: its count starts over.
                off = 0
                end, carry, minutes, dollars, tokens = gained(reader, path, 0, None, now_min)
        except Exception as e:  # One that doesn't read must not lose the others, or Claude's reading. It's tried again.
            why = "%s: %s" % (type(e).__name__, getattr(e, "strerror", None) or e)
            if why != (rec.get("failed") or [None])[0]:
                unread(path, why)
            rec["failed"] = [why, st.st_mtime]
            continue
        rec.pop("failed", None)
        if not off:
            for gone in ("usd", "unpriced", "odd"):
                rec.pop(gone, None)
        if rec["whose"] == "unknown" and "logged" not in rec:
            unread(path, NEW_KIND)
            rec["logged"] = 1
        if carry.pop("odd", 0):
            if "odd" not in rec:
                unread(path, NEW_COUNT)
            rec["odd"] = st.st_mtime
        rec.update(off=end, carry=carry, read=st.st_mtime, inode=st.st_ino)
        kind = dict(home="codex", exec="headless", subagent="sub").get(rec["whose"])
        for m in minutes if kind else ():
            act.setdefault(m, {}).setdefault(kind, []).append(rec["id"])
        rec["usd"] = {m: v for m, v in (rec.get("usd") or {}).items() if int(m) >= floor}
        add(rec["usd"], dollars)
        for model, by in tokens.items():
            add(rec.setdefault("unpriced", {}).setdefault(model, {}), by)
    files = {p: r for p, r in files.items() if r.get("mtime", 0) >= floor * 60}
    usd, unpriced = {}, {}
    for r in files.values():
        add(usd, r.get("usd") or {})
        for model, by in (r.get("unpriced") or {}).items():
            add(unpriced.setdefault(model, {}), by)
    unpriced = {model: {m: n for m, n in by.items() if int(m) >= floor} for model, by in unpriced.items()}
    wrong = {r["failed"][0] for r in files.values() if "failed" in r}
    wrong |= {NEW_COUNT for r in files.values() if "odd" in r}
    wrong |= {NEW_KIND for r in files.values() if r.get("whose") == "unknown" and "failed" not in r}
    unsorted = sum(p in late or "failed" in r or r.get("whose") == "unknown" for p, r in files.items()
                   if r["mtime"] > (now_min - WINDOW) * 60)
    # A rollout holds nothing written after its modified time, so every minute past the newest unread one is whole.
    behind = max([behind] + [r["failed"][1] for r in files.values() if "failed" in r] + [r.get("odd", 0) for r in files.values()])
    state["codex"] = {"prices": kept["prices"], "files": files, "usd": {m: v for m, v in usd.items() if int(m) >= floor},
                      "unpriced": {model: by for model, by in unpriced.items() if by},
                      "since": max(floor, int(behind // 60) + 1)}
    return act, unsorted, "; ".join(sorted(wrong)) or None


def backfill_fable(now_min):
    """Fable's dollars over the last day, for a ledger that kept dollars before it split Fable out:
    one pass over the transcripts written since, reading only the replies Fable wrote."""
    since = now_min - 1440
    fable, seen = {}, set()
    for path, _, _ in transcripts(now_min):
        try:
            if os.stat(path).st_mtime < since * 60:
                continue
            f = open(path, "rb")
        except OSError:
            continue
        with f:
            f.seek(seek_to(f, os.fstat(f.fileno()).st_size, since))
            data = f.read()
        for line in data.split(b"\n"):
            if b"claude-fable" not in line and b"claude-mythos" not in line:
                continue
            t = TS.search(line)
            if not t or b'"usage"' not in line or b'"type":"assistant"' not in line:
                continue
            m = minute(t.group(1))
            if m < since:
                continue
            try:
                d = json.loads(line)
            except ValueError:
                continue
            msg = d.get("message") or {}
            key = (msg.get("id") or "") + (d.get("requestId") or "")
            if not key or key in seen or not (msg.get("model") or "").startswith(FABLE):
                continue
            seen.add(key)
            fable[m] = fable.get(m, 0.0) + cost(msg)
    return fable




def local_host_name():
    """The LocalHostName (Laptop-MacBook-Pro), which hosts.json matches; gethostname can be a
    different HostName (Laptop-MBP)."""
    try:
        name = subprocess.run(["/usr/sbin/scutil", "--get", "LocalHostName"], capture_output=True,
                              text=True, timeout=5).stdout.strip()
    except (OSError, subprocess.TimeoutExpired):
        name = ""
    return name or socket.gethostname().split(".")[0]


def windows(by, now_min):
    """({window: total}, {window: [each bucket's total, oldest first]}) of {minute: dollars}, for each window in BUCKETS.
    The last bucket ends with the minute in progress."""
    total = {str(w): round(sum(v for m, v in by.items() if m > now_min - w), 2) for w in BUCKETS}
    buckets = {str(w): [round(sum(by.get(m, 0.0) for m in range(now_min - (n - b) * size + 1, now_min - (n - b - 1) * size + 1)), 4)
                        for b in range(n)] for w, (size, n) in BUCKETS.items()}
    return total, buckets


@contextlib.contextmanager
def turn():
    """This run's turn at STATE: True while it holds the lock, False when it waited TURN_SECONDS for a run that hangs. Without
    a turn it prints its reading and saves nothing, so the hung one can't later put an older state over a newer. Every
    other Mac's Fleet runs this here at once under one name ("peer"). Side by side they cut each other's JSON short, and
    the next run, finding no state, read the whole week again: 28 s of CPU and 2 GB in place of 1 s and 50 MB
    (2026-12-25)."""
    os.makedirs(os.path.dirname(STATE), exist_ok=True)
    until = time.monotonic() + TURN_SECONDS
    with open(STATE + ".lock", "w") as lock:
        while True:
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                mine = True
                break
            except BlockingIOError:
                mine = False
                if time.monotonic() >= until:
                    break
                time.sleep(0.1)
        yield mine


def save(state):
    """Writes STATE whole, through a file of this run's own: a Mac on an older Fleet takes no turn and writes STATE.tmp."""
    text = json.dumps(state)
    fd, tmp = tempfile.mkstemp(prefix=os.path.basename(STATE) + ".", suffix=".tmp", dir=os.path.dirname(STATE))
    try:
        with os.fdopen(fd, "w") as f:
            f.write(text)
        os.replace(tmp, STATE)
    except BaseException:
        os.unlink(tmp)
        raise


def main():
    with turn() as mine:
        read(mine)


def read(saves):
    now_min = int(time.time()) // 60
    try:
        with open(STATE) as f:
            state = json.load(f)
    except Exception:
        state = {}
    # The state keeps dollars, not tokens: a new price table starts it afresh, so the days it holds are priced again.
    if state.get("prices") != repr(PRICES):
        # Codex's part has prices of its own, so it stays, with the minutes its sessions wrote in.
        state = {k: state[k] for k in ("codex", "act", "next_id") if "codex" in state and k in state}
        mine = {r.get("id") for r in state.get("codex", {}).get("files", {}).values()}
        state["act"] = {m: {k: [i for i in ids if i in mine] for k, ids in row.items()} for m, row in state.get("act", {}).items()}
    files = state.get("files", {})
    act = {int(k): v for k, v in state.get("act", {}).items()}
    if "codex" not in state:
        # Until 2026-12-24 Codex's rollouts were in `files`, filed by who started them, and with no dollars.
        gone = {r["id"] for r in files.values() if r["kind"] == "codex"}
        files = {p: r for p, r in files.items() if r["kind"] != "codex"}
        act = {m: {k: [i for i in ids if i not in gone] for k, ids in row.items()} for m, row in act.items()}
    usd = {int(k): v for k, v in state.get("usd", {}).items()}
    fable = {int(k): v for k, v in state.get("fable", {}).items()}
    seen = state.get("seen", {})
    last_run = state.get("last_run")
    next_id = state.get("next_id", 1)
    # A ledger from before the split reads Fable's last day back once, so the split shows today, not tomorrow.
    if last_run is not None and "fable_since" not in state:
        fable = backfill_fable(now_min)
        state["fable_since"] = now_min - 1440
    # A fresh state reads spend back KEEP_SPEND (about 6 s for 72 hours here); sessions only FIRST.
    floor = now_min - KEEP_SPEND if last_run is None else max(now_min - FIRST, last_run - 5)
    act_floor = now_min - FIRST

    for path, kind, since in transcripts(now_min):
        try:
            st = os.stat(path)
        except OSError:
            continue
        rec = files.get(path)
        if st.st_mtime < since and rec is None:
            continue
        if rec is None:
            rec = files[path] = {"id": next_id, "kind": kind, "off": None}
            next_id += 1
        if rec["off"] is not None and st.st_size == rec["off"]:
            rec["mtime"] = st.st_mtime
            continue
        if rec["off"] is not None and st.st_size < rec["off"]:
            rec["off"] = 0
        try:
            f = open(path, "rb")
        except OSError:
            continue
        with f:
            off = rec["off"]
            if off is None:
                off = seek_to(f, st.st_size, floor)
            f.seek(off)
            data = f.read()
        end = data.rfind(b"\n")
        if end < 0:
            rec["off"] = off
            continue
        # A headless run's first lines (session-owner, queue-operation) carry no entrypoint, so the
        # whole chunk decides the kind before any line counts; per line, each fork counted as a
        # session too until its entrypoint arrived (79 forks drew as 153 on 2026-11-25).
        if "head" not in rec and kind != "sub":
            e = ENTRY.search(data, 0, end)
            if e:
                v = e.group(1)
                rec["head"] = v.startswith(b"sdk-")
                if rec["head"] and LOG_READ.search(data, 0, end):
                    rec["read"] = True
        # A file under a minute old may not have reached its entrypoint yet; read it again next run.
        if "head" not in rec and kind != "sub" and time.time() - getattr(st, "st_birthtime", 0) < 60:
            continue
        rec["off"] = off + end + 1
        rec["mtime"] = st.st_mtime
        fid = rec["id"]
        for line in data[:end].split(b"\n"):
            t = TS.search(line)
            if not t:
                continue
            m = minute(t.group(1))
            if m < floor:
                continue
            k = rec["kind"]
            if k == "top" and rec.get("head"):
                k = "headless"
            if m >= act_floor and not rec.get("read"):
                ids = act.setdefault(m, {}).setdefault(k, [])
                if fid not in ids:
                    ids.append(fid)
            if b'"usage"' in line and b'"type":"assistant"' in line:
                try:
                    d = json.loads(line)
                except ValueError:
                    continue
                msg = d.get("message") or {}
                key = (msg.get("id") or "") + (d.get("requestId") or "")
                if not key or key in seen:
                    continue
                seen[key] = m
                c = cost(msg)
                usd[m] = usd.get(m, 0.0) + c
                if (msg.get("model") or "").startswith(FABLE):
                    fable[m] = fable.get(m, 0.0) + c

    def new_id():
        nonlocal next_id
        next_id += 1
        return next_id - 1

    try:
        wrote, unsorted, codex_error = read_codex(state, now_min, new_id)
        codex = state["codex"]
    except Exception as e:  # Codex's reading is unknown then; Claude's stands.
        wrote, codex, codex_error = {}, None, "%s: %s" % (type(e).__name__, e)
    for m, row in wrote.items():
        for k, ids in row.items():
            was = act.setdefault(m, {}).setdefault(k, [])
            was.extend(i for i in ids if i not in was)

    keep = now_min - WINDOW - ACTIVE - 5
    act = {m: v for m, v in act.items() if m >= keep}
    usd = {m: v for m, v in usd.items() if m >= now_min - KEEP_SPEND}
    fable = {m: v for m, v in fable.items() if m >= now_min - KEEP_SPEND}
    seen = {k: m for k, m in seen.items() if m >= now_min - FIRST - 10}
    files = {p: r for p, r in files.items() if r.get("mtime", 0) >= (now_min - KEEP_SPEND) * 60}
    covered = state.get("since", floor)
    # Fable's ledger starts when this script first ran with it, later than the dollars'.
    fable_covered = state.get("fable_since", floor)
    state = {"files": files, "act": act, "usd": usd, "fable": fable, "seen": seen, "last_run": now_min,
             "next_id": next_id, "prices": repr(PRICES), "since": max(covered, now_min - KEEP_SPEND),
             "fable_since": max(fable_covered, now_min - KEEP_SPEND), **({"codex": state["codex"]} if "codex" in state else {})}
    if saves:
        save(state)

    out = {"host": local_host_name(), "now": now_min * 60,
           "start": (now_min - WINDOW + 1) * 60}
    for k in ("top", "headless", "sub", "codex"):
        row = []
        for m in range(now_min - WINDOW + 1, now_min + 1):
            ids = set()
            for back in range(ACTIVE):
                ids.update(act.get(m - back, {}).get(k, ()))
            row.append(len(ids))
        out[k] = row
    out["usd"] = [round(usd.get(m, 0.0), 4) for m in range(now_min - WINDOW + 1, now_min + 1)]
    out["usd_min"], out["usd_buckets_min"] = windows(usd, now_min)
    # Fable's part of the same dollars, the same way.
    out["fable_min"], out["fable_buckets_min"] = windows(fable, now_min)
    # Codex's dollars, apart from Claude's. They're left out when no rollout could be read: unknown, not zero.
    if codex:
        spent = {int(m): v for m, v in codex["usd"].items()}
        out["codex_usd"] = [round(spent.get(m, 0.0), 4) for m in range(now_min - WINDOW + 1, now_min + 1)]
        out["codex_usd_min"], out["codex_usd_buckets_min"] = windows(spent, now_min)
        out["codex_covered_min"] = max(0, now_min - codex["since"])
        out["codex_unsorted"] = unsorted
        # The models CODEX_PRICES lacks that each window's turns ran on: their dollars aren't in the sums.
        out["codex_unpriced_min"] = {str(w): sorted(model for model, by in codex["unpriced"].items()
                                                    if any(int(m) > now_min - w for m in by)) for w in BUCKETS}
    if codex_error:
        out["codex_error"] = codex_error
    out["covered_min"] = now_min - state["since"]
    out["fable_covered_min"] = now_min - state["fable_since"]
    json.dump(out, sys.stdout)


if __name__ == "__main__":
    main()
