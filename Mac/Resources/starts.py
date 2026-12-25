#!/usr/bin/env python3
"""Claude Code and Codex sessions started on this Mac, per hour, for the Pipeline popover's Sessions.

A session starts when its transcript is created: ~/.claude/projects/<project>/<session>.jsonl,
its subagents' in <session>/subagents/, and Codex's rollouts in each of its homes. A headless run (`claude -p`, the Agent
SDK, `codex exec`) is one an agent or a script started, told apart by the `entrypoint` in the transcript's
first 16 KB. A headless run whose prompt only asks RemoteTrigger for a cloud session's run log isn't listed: it reads a
log, it doesn't start work. Each transcript's birth time and kind are kept in ~/.local/state/fleet/starts-v2.json, so a
run after the first only stats files. Fleet runs it here and, piped over SSH, on the other Macs, so it is standard
library only and runs on /usr/bin/python3 (3.9).

A rollout's own first row says when it started and whose it is, read through rollout.py: the file beside this one, or
its source in base64 in `--rollout=`. They're kept in starts-codex-v1.json. A run stops reading them after
CODEX_SECONDS and the next goes on, newest first. `codex_unsorted` counts the ones not read yet or that didn't read,
which aren't listed, `codex_error` says what went wrong, and ~/.local/state/fleet/codex-unread.jsonl names each one.

Prints {"host": <LocalHostName>, "at": [...], "kind": [...], "id": [...], "kb": [...]}, one entry
per session started since SINCE (epoch seconds; default 26 weeks ago): its start in whole hours since
1970, its kind (0 a terminal session, 1 headless, 2 a subagent, 3 cloud), the last 12 characters of its session id, and
its transcript's size. A Mac set up from another keeps copies of its transcripts with their birth times, so
Fleet counts an id once, for the Mac with the larger copy. Usage: starts.py [since] [--rollout=<base64>]
"""
import base64
import glob
import json
import os
import re
import socket
import subprocess
import sys
import time
import types
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime

HOME = os.path.expanduser("~")
CACHE = os.path.join(HOME, ".local/state/fleet/starts-v2.json")
LOG_READ = re.compile(rb'"(?:content|text)":"(?:Use|Call) (?:the )?RemoteTrigger[^"]{0,40}get_run_log')
LOG_READ_KIND = 4
CODEX_CACHE = os.path.join(HOME, ".local/state/fleet/starts-codex-v1.json")
UNREAD = os.path.join(HOME, ".local/state/fleet/codex-unread.jsonl")  # live.py's too
CODEX_SECONDS = 20    # how long a run reads rollouts it hasn't seen
SINCE = next((float(a) for a in sys.argv[1:] if not a.startswith("--rollout=")), time.time() - 26 * 7 * 86400)


def headless(path):
    """1 for a headless run, LOG_READ_KIND for one that only reads a cloud session's log, 0 for a terminal session, None
    when the first bytes don't say yet."""
    try:
        with open(path, "rb") as f:
            head = f.read(16384)
    except OSError:
        return None
    if b'"entrypoint":"sdk-' in head:
        return LOG_READ_KIND if LOG_READ.search(head) else 1
    if b'"entrypoint":"' in head:
        return 0
    return None


def local_host_name():
    """The LocalHostName, which hosts.json matches, as live.py reports it."""
    try:
        name = subprocess.run(["/usr/sbin/scutil", "--get", "LocalHostName"], capture_output=True,
                              text=True, timeout=5).stdout.strip()
    except (OSError, subprocess.TimeoutExpired):
        name = ""
    return name or socket.gethostname().split(".")[0]


def rollout_reader():
    """rollout.py, from `--rollout=` or beside this file."""
    sent = next((a[10:] for a in sys.argv[1:] if a.startswith("--rollout=")), None)
    if sent:
        module = types.ModuleType("rollout")
        exec(compile(base64.b64decode(sent), "rollout.py", "exec"), module.__dict__)
        return module
    import rollout
    return rollout


def load(path):
    try:
        with open(path) as f:
            return json.load(f)
    except (OSError, ValueError):
        return {}


def save(path, found):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    tmp = path + ".%d.tmp" % os.getpid()
    with open(tmp, "w") as f:
        json.dump(found, f)
    os.replace(tmp, path)


def codex(out, seconds=CODEX_SECONDS):
    """Adds Codex's starts to `out`, and returns how many rollouts aren't sorted and what went wrong, or None."""
    reader = rollout_reader()
    cache, kept, new, unsorted, wrong = load(CODEX_CACHE), {}, [], 0, set()
    # A rollout last written before SINCE started before it too.
    for path in reversed(reader.rollouts(since=SINCE, archived=True)):
        key = path[:-4] if path.endswith(".zst") else path
        kept[key] = cache.get(key) or [None, None]
        if kept[key][0] is None:
            new.append((key, path))
    until = time.monotonic() + seconds

    def first(item):
        return reader.thread(item[1]) if time.monotonic() < until else None

    # Unpacking is a process for each, so a few run at once.
    with ThreadPoolExecutor(8) as pool:
        for (key, path), got in zip(new, pool.map(first, new)):
            if got and got["whose"] != "unknown" and got["started"]:
                kept[key] = [got["started"], got["whose"]]
                continue
            try:
                st = os.stat(path)
            except OSError:
                unsorted += 1  # Moved since the listing: the next run finds it.
                continue
            if not st.st_size or time.time() - st.st_mtime < 60:
                continue  # Its first row may still be on its way. One left empty holds no session.
            unsorted += 1
            if got:
                why = "a first row that didn't read"
                wrong.add(why)
                if kept[key][1] is None:
                    os.makedirs(os.path.dirname(UNREAD), exist_ok=True)
                    with open(UNREAD, "a") as f:
                        f.write(json.dumps({"at": int(time.time()), "file": os.path.basename(path), "why": why}) + "\n")
                kept[key] = [None, "unknown"]
    for key, (started, whose) in kept.items():
        if started is None or started < SINCE:
            continue
        try:
            size = os.stat(key if os.path.exists(key) else key + ".zst").st_size
        except OSError:
            size = 0
        out["at"].append(int(started // 3600))
        out["kind"].append({"home": 0, "exec": 1, "subagent": 2}[whose])
        out["id"].append(os.path.basename(key)[:-6][-12:])
        out["kb"].append(size // 1024)
    save(CODEX_CACHE, {k: v for k, v in kept.items() if v[1]})
    return unsorted, "; ".join(sorted(wrong)) or None


def main():
    cache = load(CACHE)
    # Claude only: codex() lists Codex's.
    paths = glob.glob(os.path.join(HOME, ".claude/projects/*/*.jsonl"))
    subagents = glob.glob(os.path.join(HOME, ".claude/projects/*/*/subagents/*.jsonl"))
    kept = {}
    out = {"host": local_host_name(), "at": [], "kind": [], "id": [], "kb": []}
    for path in subagents:
        try:
            st = os.stat(path)
            born = st.st_birthtime
        except (OSError, AttributeError):
            continue
        if born < SINCE:
            continue
        out["at"].append(int(born // 3600))
        out["kind"].append(2)
        out["id"].append(os.path.basename(path)[:-6][-12:])
        out["kb"].append(st.st_size // 1024)
    for path in paths:
        try:
            st = os.stat(path)
            born = st.st_birthtime
        except (OSError, AttributeError):
            continue
        known = cache.get(path)
        kind = known[1] if known else None
        if kind is None and born >= SINCE:
            kind = headless(path)
        kept[path] = [born, kind]
        if born < SINCE or kind == LOG_READ_KIND:
            continue
        out["at"].append(int(born // 3600))
        out["kind"].append(1 if kind else 0)
        out["id"].append(os.path.basename(path)[:-6][-12:])
        out["kb"].append(st.st_size // 1024)
    for path in glob.glob(os.path.join(HOME, ".local/state/*-cloud/sessions.json")):
        try:
            with open(path) as f:
                recs = json.load(f)
        except (OSError, ValueError):
            continue
        for rec in recs if isinstance(recs, list) else []:
            try:
                born = datetime.fromisoformat(rec["started"].replace("Z", "+00:00")).timestamp()
                sid = rec.get("session") or rec["url"]
            except (KeyError, TypeError, ValueError, AttributeError):
                continue
            if born < SINCE:
                continue
            out["at"].append(int(born // 3600))
            out["kind"].append(3)
            out["id"].append(str(sid)[-12:])
            out["kb"].append(0)
    save(CACHE, kept)
    try:
        out["codex_unsorted"], error = codex(out)
    except Exception as e:  # Codex's starts are unknown then; the others stand.
        error = "%s: %s" % (type(e).__name__, e)
    if error:
        out["codex_error"] = error
    print(json.dumps(out, separators=(",", ":")))


if __name__ == "__main__":
    main()
