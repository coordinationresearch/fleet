#!/usr/bin/env python3
"""Claude Code and Codex sessions started on this Mac, per hour, for the Pipeline popover's Sessions.

A session starts when its transcript is created: ~/.claude/projects/<project>/<session>.jsonl,
its subagents' in <session>/subagents/, and ~/.codex/sessions/**/*.jsonl. A headless run (`claude -p`, the Agent SDK,
`codex exec`) is one an agent or a script started, told apart by the `entrypoint` or `originator` in the transcript's
first 16 KB. A headless run whose prompt only asks RemoteTrigger for a cloud session's run log isn't listed: it reads a
log, it doesn't start work. Each transcript's birth time and kind are kept in ~/.local/state/fleet/starts-v2.json, so a
run after the first only stats files. Fleet runs it here and, piped over SSH, on the other Macs, so it is standard
library only and runs on /usr/bin/python3 (3.9).

Prints {"host": <LocalHostName>, "at": [...], "kind": [...], "id": [...], "kb": [...]}, one entry
per session started since SINCE (epoch seconds; default 26 weeks ago): its start in whole hours since
1970, its kind (0 a terminal session, 1 headless, 2 a subagent, 3 cloud), the last 12 characters of its session id, and
its transcript's size. A Mac set up from another keeps copies of its transcripts with their birth times, so
Fleet counts an id once, for the Mac with the larger copy. Usage: starts.py [since]
"""
import glob
import json
import os
import re
import socket
import subprocess
import sys
import time
from datetime import datetime

HOME = os.path.expanduser("~")
CACHE = os.path.join(HOME, ".local/state/fleet/starts-v2.json")
LOG_READ = re.compile(rb'"(?:content|text)":"(?:Use|Call) (?:the )?RemoteTrigger[^"]{0,40}get_run_log')
LOG_READ_KIND = 4
SINCE = float(sys.argv[1]) if len(sys.argv) > 1 else time.time() - 26 * 7 * 86400


def headless(path):
    """1 for a headless run, LOG_READ_KIND for one that only reads a cloud session's log, 0 for a terminal session, None
    when the first bytes don't say yet."""
    try:
        with open(path, "rb") as f:
            head = f.read(16384)
    except OSError:
        return None
    if b'"entrypoint":"sdk-' in head or b'"originator":"codex_exec"' in head:
        return LOG_READ_KIND if LOG_READ.search(head) else 1
    if b'"entrypoint":"' in head or b'"originator":"' in head:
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


def main():
    try:
        with open(CACHE) as f:
            cache = json.load(f)
    except (OSError, ValueError):
        cache = {}
    paths = glob.glob(os.path.join(HOME, ".claude/projects/*/*.jsonl"))
    paths += glob.glob(os.path.join(HOME, ".codex/sessions/**/*.jsonl"), recursive=True)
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
    os.makedirs(os.path.dirname(CACHE), exist_ok=True)
    tmp = CACHE + ".%d.tmp" % os.getpid()
    with open(tmp, "w") as f:
        json.dump(kept, f)
    os.replace(tmp, CACHE)
    print(json.dumps(out, separators=(",", ":")))


if __name__ == "__main__":
    main()
