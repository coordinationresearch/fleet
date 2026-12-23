#!/usr/bin/env python3
"""Fleet's live reading of this Mac's agents and spend, minute by minute.

Prints one JSON object: for each of the last 120 minutes, how many Claude Code
sessions wrote to their transcript in that minute or the one before (top-level
terminal sessions, headless `claude -p` and Agent SDK runs, subagents, and Codex
sessions apart), and the API-equivalent dollars of every Claude reply that
finished in it. It reads only what transcripts gained since its last run,
keeping offsets and 73 hours of per-minute spend in
~/.local/state/fleet/live-state-v2.json. Fleet runs it every 30 seconds here and,
piped over SSH, on the other Macs, so it is standard library only and runs on
the worker's /usr/bin/python3 (3.9).
"""
import calendar
import glob
import json
import os
import re
import socket
import subprocess
import sys
import tempfile
import time

HOME = os.path.expanduser("~")
# Fleet Dev passes a name of its own, so it never moves the installed Fleet's offsets.
# The file name carries the state's version: an older Fleet (Ember's runs one) reads these Macs
# with the old script and its own file, and the two never reset each other's offsets.
STATE = os.path.join(HOME, ".local/state/fleet/live-state-v2%s.json" % ("-" + sys.argv[1] if len(sys.argv) > 1 else ""))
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
                "gpt-6.2-astra": (8.00, 0.40, 40.00), "gpt-6-astra": (10.00, 1.00, 50.00)}

TS = re.compile(rb'"timestamp":"(\d{4}-\d\d-\d\dT\d\d:\d\d)')
ENTRY = re.compile(rb'"(?:entrypoint|originator)":"([^"]+)"')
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
    claude = os.path.join(HOME, ".claude/projects")
    for path in glob.glob(os.path.join(claude, "*", "*.jsonl")):
        yield path, "top", since
    for path in glob.glob(os.path.join(claude, "*", "*", "subagents", "*.jsonl")):
        yield path, "sub", since
    for d in (0, 1):
        day = time.strftime("%Y/%m/%d", time.localtime((now_min - d * 1440) * 60))
        for path in glob.glob(os.path.join(HOME, ".codex/sessions", day, "*.jsonl")):
            yield path, "codex", since


def backfill_fable(now_min):
    """Fable's dollars over the last day, for a ledger that kept dollars before it split Fable out:
    one pass over the transcripts written since, reading only the replies Fable wrote."""
    since = now_min - 1440
    fable, seen = {}, set()
    for path, kind, _ in transcripts(now_min):
        if kind == "codex":
            continue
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


def main():
    now_min = int(time.time()) // 60
    try:
        with open(STATE) as f:
            state = json.load(f)
    except Exception:
        state = {}
    # The state keeps dollars, not tokens: a new price table starts it afresh, so the days it holds are priced again.
    if state.get("prices") != repr(PRICES):
        state = {}
    files = state.get("files", {})
    act = {int(k): v for k, v in state.get("act", {}).items()}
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
                rec["head"] = v.startswith(b"sdk-") or v == b"codex_exec"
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
            if k in ("top", "codex") and rec.get("head"):
                k = "headless"
            if m >= act_floor and not rec.get("read"):
                ids = act.setdefault(m, {}).setdefault(k, [])
                if fid not in ids:
                    ids.append(fid)
            if k != "codex" and b'"usage"' in line and b'"type":"assistant"' in line:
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
             "fable_since": max(fable_covered, now_min - KEEP_SPEND)}
    os.makedirs(os.path.dirname(STATE), exist_ok=True)
    tmp = STATE + ".tmp"
    with open(tmp, "w") as f:
        json.dump(state, f)
    os.replace(tmp, STATE)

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
    out["usd_min"] = {str(w): round(sum(v for m, v in usd.items() if m > now_min - w), 2) for w in BUCKETS}
    # Each window's buckets, oldest first; the last ends with the minute in progress.
    out["usd_buckets_min"] = {str(h): [round(sum(usd.get(m, 0.0) for m in range(now_min - (n - b) * size + 1,
                                                                              now_min - (n - b - 1) * size + 1)), 4)
                                   for b in range(n)]
                          for h, (size, n) in BUCKETS.items()}
    # Fable's part of the same dollars, the same way.
    out["fable_min"] = {str(w): round(sum(v for m, v in fable.items() if m > now_min - w), 2) for w in BUCKETS}
    out["fable_buckets_min"] = {str(h): [round(sum(fable.get(m, 0.0) for m in range(now_min - (n - b) * size + 1,
                                                                                now_min - (n - b - 1) * size + 1)), 4)
                                     for b in range(n)]
                                for h, (size, n) in BUCKETS.items()}
    out["covered_min"] = now_min - state["since"]
    out["fable_covered_min"] = now_min - state["fable_since"]
    json.dump(out, sys.stdout)


if __name__ == "__main__":
    main()
