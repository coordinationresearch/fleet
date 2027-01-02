#!/usr/bin/env python3
"""Files each ParaDev workspace by the opening of the agent's last line, so the sidebar shows what every session
waits on: a folder per stage for the projects listed under `folders` in the config, or every project when it says
"all", and an icon before the name for every other project ("🏃 🔧 Fix login 🟢 12m").

Claude Code runs it as a hook (wiring.json):
  UserPromptSubmit -> `session-stage.py submit`: the agent works, so the stage is Running. A task notification that
      wakes an agent waiting in Grill, Quick, Review or Peek leaves it there.
  Stop -> `session-stage.py stop`: the opening of the reply's last line picks the stage ("Quick: merge #412?" ->
      ✋ Quick). "Running until 2:10" (and Peek) counts down to 2:10 at the end of the name ("🟢 12m", 🟠 within 5
      minutes, then "🔴 8m late"), with "· done ~3:30" when the line gives a finish. "Scheduled until tomorrow 5:41 PM"
      counts down too: nothing of the session's own runs, and a timer or cron job wakes it. A Running line whose wake is
      3 hours off or more, with nothing of its own running, files there as well (asleep_or_not). Every other stage shows
      how long it has waited on the user ("⏳ 40m"). An ending that breaks one of the config's `rules` goes back to the agent
      once, with the reason, at most every 30 minutes (the "Ending a turn" rule the openings come from).
      A Done doesn't file while another session in the workspace is mid-turn or waits on a Running time still ahead.
  PermissionRequest, PreToolUse on AskUserQuestion or ExitPlanMode, and Elicitation -> `blocked`: a dialog waits on
      the user mid-turn, so the stage is Quick until every waiting tool runs or he writes himself.
  PostToolUse, PostToolUseFailure and ElicitationResult -> `resume`, only while a dialog is open: that tool ran,
      failed or was answered. After the turn ended it was a background subagent's, so the workspace goes back to
      what the turn ended on.
  PostToolUse on Bash running `pages publish` -> `page`: opens the page in the workspace's sidebar, and once the
      agent stops as Done or Parked the stage is Review until he replies.
  StopFailure -> `failed`: an API error or a usage limit ended the turn ("⚠️ limit" for the second).

Commands:
  `session-stage.py sweep`, every 2 minutes: redraws the tags as time passes, files a stop no event filed, clears
      a dialog refused after the turn ended, files a session whose Claude process died as Quick, and gives ⭐ to a
      workspace stuck 10 minutes on a dialog or an API error until it runs again.
  `session-stage.py priority <urgent|important|normal> [--workspace <id>] [--json]`: puts 🚨 or ⭐ before the name, as
      in "🚨 👀 🚀 Launch post", and pins a foldered workspace. The name is the setting: a mark typed by hand counts.
  `session-stage.py name "<emoji and title>" [--workspace <id>]`: a session renames its own workspace when its subject
      changes. The mark, stage and clock stay, and search still finds the old name.
  `session-stage.py facts [<ws id>…]` and `session-stage.py prompts`: read-only, for the launcher. Each prints one JSON
      line: what every marked workspace waits on, and the words of each workspace's thread for its search.

A long run gets a check-in: a "Running until" stop goes back for a four-line summary when the user last wrote to
the workspace 6 hours ago, or a "done ~H:MM" it gave passed an hour ago, while he's around (he wrote to any
workspace in the last 30 minutes). After his reply Haiku renames a workspace whose work moved to something else
(`rename`), judging only by his words.

Config: ~/.config/fleet/stage.json, or the file STAGE_CONFIG names (load_config). The parent returns at once and a
forked child calls the ParaDev CLI, so a turn never waits on it. Nested `claude` runs (a Bash tool calling
`claude -p`) are skipped. State and log: ~/.local/state/session-stage.
"""
import calendar
import concurrent.futures
import contextlib
import datetime
import fcntl
import glob
import hashlib
import itertools
import functools
import json
import os
import math
import re
import shlex
import shutil
import signal
import stat
import subprocess
import sys
import threading
import time
import zoneinfo

# ParaDev's folder moved from ~/.superset to ~/.paradev: a Mac that had the old one keeps a link there, and one set up since
# has only the new one.
PARADEV = next((p for p in (os.path.join(os.path.expanduser("~"), d, "bin/paradev") for d in (".superset", ".paradev")) if os.access(p, os.X_OK)),
               os.path.join(os.path.expanduser("~"), ".paradev/bin/paradev"))
STATE = os.path.expanduser("~/.local/state/session-stage")
REAL_STATE = STATE
# Each session's clock: [[its TZ, "" for none, when it last wrote on it], ...] in <session id>.json, oldest first, for
# readers outside the session (the sweep here, session-watch's resume.py), since a session that resumes may start on
# another TZ than it wrote its last reply on (a worker's sessions run on your zone).
ZONES = os.path.expanduser("~/.local/state/session-zone")
ZONE_RUNS = 20  # the most runs a session's file keeps
ZONE_KEEP = 7 * 86400  # a file nobody wrote to for this long goes at the sweep
# What a user sets in ~/.config/fleet/stage.json; every key is optional and falls back to CONFIG_DEFAULT.
#   folders: the ParaDev projects whose workspaces file into a folder per stage, or "all" for every project. Every
#       other project shows the stage as an icon before the name.
#   rules: which endings send a turn back (RULES_ALL).
#   rename: whether Haiku names and renames workspaces (it runs `claude -p`, on the user's quota).
#   archive: a folder that keeps every log line in a file per day, or null.
CONFIG_PATH = os.path.expanduser("~/.config/fleet/stage.json")
ALL = "all"
RULES_ALL = ("format", "waker", "timers", "verify", "mock", "checkin")
CONFIG_DEFAULT = {"folders": [], "rules": list(RULES_ALL), "rename": True, "archive": None}


def load_config(path=None):
    """The config: stage.json's keys over CONFIG_DEFAULT. A missing or unreadable file, or a key of the wrong type,
    falls back to the default for it."""
    path = path or os.environ.get("STAGE_CONFIG") or CONFIG_PATH
    try:
        with open(path) as f:
            got = json.load(f)
    except (OSError, ValueError, RecursionError):
        got = {}
    got = got if isinstance(got, dict) else {}
    out = dict(CONFIG_DEFAULT)
    for key in ("folders", "rules"):
        if isinstance(got.get(key), list) and all(isinstance(v, str) for v in got[key]):
            out[key] = got[key]
    if got.get("folders") == ALL:
        out["folders"] = ALL
    if isinstance(got.get("rename"), bool):
        out["rename"] = got["rename"]
    archive = got.get("archive")
    if archive is None and "archive" in got or isinstance(archive, str) and archive and "\0" not in archive:
        out["archive"] = archive
    return out


CONFIG = load_config()
FOLDERED = ALL if CONFIG["folders"] == ALL else set(CONFIG["folders"])
RULES = set(CONFIG["rules"])
RENAME = CONFIG["rename"]


def archive_path(path):
    """The archive folder, absolute, else None: "~nobody/log" stays as written, relative to whatever folder ran the
    hook, and a path expanduser can't read would stop the hook at import."""
    try:
        path = os.path.expanduser(path) if path else None
    except Exception:
        return None
    return path if path and os.path.isabs(path) else None


# A path that can't be one falls back to the default's, as any other bad setting does.
ARCHIVE = archive_path(CONFIG["archive"]) if CONFIG["archive"] else None
if CONFIG["archive"] and not ARCHIVE:
    ARCHIVE = archive_path(CONFIG_DEFAULT["archive"])
# A workspace he drags into a Pinned folder stays there, so he can keep close tabs on it while
# the Running folder is collapsed; its stage shows as an icon, as in other
# projects. Any folder he makes by hand counts as pinned too: ParaDev names a new folder "New
# group", and the hook used to file workspaces he dragged there back into a stage.
# Dragging it into a stage folder unpins it.
PINNED = "📌 Pinned"
# Release workspaces ("🚀 Cut release") pin themselves once, the first time the hook sees the
# name; dragged out, they stay out.
RELEASE = re.compile(r"\brelease\b", re.I)
# ParaDev automations tag each run's workspace "automation", and a tag is a sidebar folder. That
# folder isn't one he made, so a run files into the stage folders like any other workspace, and a run that files as an
# icon (a pin) loses the tag once the hook has noted it. The tag stays on the automations themselves: it is
# how the hook tells a run's first prompt from his.
AUTOMATION = "automation"


# The company's workstreams, one session each. The fork shows this folder first and sorts it by each name's
# emoji (WORKSTREAM_ORDER in its orderSidebar.ts), so a name here changes only when he asks.
WORKSTREAMS = "🧭 workstreams"


def in_workstreams(ws):
    return (ws.get("tags") or "").replace("\ufe0f", "").strip().lower() == WORKSTREAMS


def in_folders(ws):
    """True when the stage files this workspace into a folder, not an icon before its name:
    it has no folder yet, sits in a stage folder, or sits in the folder an automation gave it.
    Any other folder is one he pinned it to."""
    tag = (ws.get("tags") or "").split()
    return foldered_project(ws) and (not tag or tag[0] in FOLDER_ICONS or tag == [AUTOMATION]
                                     or " ".join(tag).lower() in EXACT_FOLDERS)


def foldered_project(ws):
    """True when the workspace's project files into stage folders (the config's `folders`)."""
    return FOLDERED == ALL or ws.get("projectName") in FOLDERED

# Parked was Later until 2026-12-30: only the user parks a workspace, and "later" read as a time (docs/adr/sessions-and-turns.md).
GRILL, QUICK, REVIEW, RUN, DONE, LATER = (
    "🔥 Grill", "✋ Quick", "👀 Review", "🏃 Running", "✅ Done", "💤 Parked")
# A stage no opening files in this copy: a `Standby:` line reads as one with no opening.
STANDBY = "⏸ Standby"
# A look while the agent keeps working: pages or a build ready for his feedback, nothing blocked on him. It counts
# down like Running, so Review holds only finished work he can close after a look.
PEEK = "🔍 Peek"
# Asleep until a time it names, with nothing of its own running: a timer, a cron job or a trigger wakes it.
SCHEDULED = "🕒 Scheduled"
# The stage folders that count only by their whole name, since he may name one of his own "🕒 Ideas".
EXACT_FOLDERS = (SCHEDULED.lower(), STANDBY.lower())
# A folder's older name and the stage it is. The sweep gives such a folder its new name (rename_folders).
RENAMED = {"💤 later": LATER, STANDBY.lower(): SCHEDULED}
# The stages whose line promises a time and whose agent goes on by itself. In Scheduled it sleeps until then.
RUNS = (RUN, PEEK, SCHEDULED)
STAGES = (GRILL, QUICK, REVIEW, RUN, PEEK, SCHEDULED, DONE, LATER)
OPENINGS = [
    (re.compile(r"^grill"), GRILL),
    (re.compile(r"^(quick( yes)?\b|waiting on (you|your|the owner|him)\b)"), QUICK),
    (re.compile(r"^review"), REVIEW),
    # "Waiting on the test run" is the agent's own wait, not his.
    # "Running vs. waiting on a face: should..." is a question about a feature, not a state.
    (re.compile(r"^(status: )?(running|waiting)\b(?!\s+(vs\b|versus\b|or\b))"), RUN),
    (re.compile(r"^peek\b"), PEEK),
    (re.compile(r"^scheduled(?=\s+until\b|:)"), SCHEDULED),
    (re.compile(r"^(done|closable)"), DONE),
    # Only the user parks a workspace. An agent's "Later: parked until you say" asks him, so it is Quick.
    (re.compile(r"^(later|parked)"), QUICK),
]
# Running was ⚙️ until 2026-11-22 (user: "I like moving from gear to running emoji"); names
# and tags that still carry it read as Running until the hook next files them.
OLD_RUN = "⚙️"
ICONS = [f.split()[0] for f in STAGES] + [OLD_RUN]
# A folder whose first word is one of these is a stage folder. 🕒 and ⏸ aren't: a folder he named "⏸ Paused" stays his, so
# only the exact names are the stages (EXACT_FOLDERS).
FOLDER_ICONS = [i for i in ICONS if i not in [f.split()[0] for f in EXACT_FOLDERS]]
# A new stage is written at once: keeping a row in its place for a moment is the sidebar's job.
# Only these wait, in seconds, since a retry or bypass mode often answers them: 11% of failures were over within 5.
MOVE_WAITS = {"failed": 5, "blocked": 1.5}
CLAUDE = os.path.expanduser("~/.local/bin/claude")
CHECK_EVERY = 2  # user replies between rename checks.
RETRY_WAITS = (0, 30, 90, 240)  # Seconds before each try of a failed update.
FIT_TRIES = 3  # Stops at which a name is looked at once more, when Haiku gives no answer.
HOLD = 2 * 3600  # A name stays at least this long before another rename.
NAME_MAX = 18  # A name's longest, its emoji included and the stage, mark and clock left out: the title policy's limit.
SETTLE = 600  # Name changes this soon after the hook first sees a workspace are the title policy's.
# Words that announce a new focus. Length isn't one: dictated replies run long.
SHIFT = re.compile(r"\b(actually|instead|switch(ing)? (to|gears)|mov(e|ing) on|unrelated|"
                   r"different (thing|feature|bug|problem|issue)|new (task|thing|feature|bug)|"
                   r"let'?s (work on|look at|turn to|move to|try|build|do)|new goal|next (goal|step)|"
                   r"hill.?climb|now (let'?s|we|can)|(can|could) (you|we) (also )?(try|build|set up|start|do)|"
                   r"do you want to (do|try|build))\b", re.I)
# A reply that asks for a new name for this workspace: the ask has to point at it ("rename this", "a better name for
# the session"), and Haiku still decides whether it meant the workspace. A bare "better name" or "new name" isn't one:
# on 2026-12-15 "Let's do a better name ... I like <first> <last>", his pick for a test Apple account, renamed a Mac
# setup workspace after the account's made-up owner.
_THIS = r"(this|it|(the|this|our|my) (session|workspace|tab|chat)|this one)"
ASK_RENAME = re.compile(rf"\bre-?name {_THIS}\b|\b(better|new|different) name for {_THIS}\b|"
                        rf"\bgive {_THIS} a (better |new |different )?name\b|\bname (this|the|our|my) (session|workspace|tab|chat)\b|"
                        r"\b(session|workspace)'?s name\b|\bcall (this|the) (session|workspace|tab|chat)\b", re.I)
# Messages in his seat that he didn't write: watchers, the orchestrator, compaction, a teammate
# subagent's message and `away`'s move notice. The last two counted as his replies until 2026-12-13,
AUTOMATED = re.compile(r"^This session is being continued|^\[Request interrupted", re.I)
# Whole notices only, so a reply he writes after quoting one's opening words still counts as his.
NOTICES = (
    # Claude Code's envelope for a teammate, subagent or other session's message, and the note it appends.
    re.compile(r"\AAnother Claude session sent a message:\s*<(teammate-message|cross-session-message|agent-message)\b"
               r"[^>]*>.*</\1>\s*(This came from another Claude session|That \"other Claude session\" is an agent)"
               r"[^<]*?that['’]s permission laundering\.\s*\Z", re.S),
)
# 12- or 24-hour: agents write "Running until 2:10" and "Running until 17:47".
CLOCK = re.compile(r"\b(2[0-3]|[01]?\d):([0-5]\d)\b")
# `page publish` is the CLI's own alias. A `pages publish --help` publishes nothing.
PAGE = re.compile(r"\b(superset|paradev)\b[^|;&\n]*\bpages?\s+publish\b(?![^|;&\n]*\s(--help|-h)\b)")
# A Plan page shows progress, not the options a visual question asks about.
PLAN_PAGE = re.compile(r"(?!)")
_HM = r"(?:2[0-3]|[01]?\d):[0-5]\d"
# The tag after a name says how long. Running counts down to the time its
# line promised, "🟢 12m", 🟠 within DUE_SOON, then "🔴 8m late", with "· done ~3:30" when the line
# gives a finish. Every other stage shows how long it has waited on him, "⏳ 40m".
ON_TRACK, DUE_SOON_DOT, OVERDUE, WAITING = "🟢", "🟠", "🔴", "⏳"
# A turn a usage limit cut off files as Quick, since nothing continues it here, and its tag says why.
LIMIT_TAG = "⚠️ limit"
USAGE_LIMIT = "usage_limit_reached"
PROMPT_HOOKS = 10  # seconds his prompt's hooks can take before Claude Code writes its row: their longest set timeout
PROMPT_LAG = 2  # seconds his prompt's hook can start after the prompt's own row
USAGE_ROW_WAIT = 3.0  # seconds usage_failure waits for a limit row written after the hook ran
DUE_SOON = 5 * 60
_SPAN = r"(?:\d+(?:\.\d)?[mhd](?:\d+m)?(?: late)?|due now)"
# Strips every tag the hook has written: today's, and the clock forms of earlier on 2026-12-08.
NAME_CLOCK = re.compile(
    rf"(?:\s+[{ON_TRACK}{DUE_SOON_DOT}{OVERDUE}]\s+{_SPAN}(?:\s+·\s+done\s+~{_HM})?"
    rf"|\s+{WAITING}\s+{_SPAN}|\s+{LIMIT_TAG}"
    rf"|(?:\s+[{ON_TRACK}{DUE_SOON_DOT}{OVERDUE}])?(?:\s+{_HM}(?:\s+·\s+{_HM})?\s+→(?:\s+{_HM})?|\s+{_HM}))$")
# "Running until 2:10, done ~3:30:": the finish the agent expects, besides its next report.
DONE_AT = re.compile(rf"\bdone\s+(?:by\s+|at\s+|around\s+)?~?\s*({_HM})", re.I)

def us_clock(m):
    """A CLOCK match as the user reads time: 12-hour, no AM or PM ("17:47" -> "5:47")."""
    return f"{int(m.group(1)) % 12 or 12}:{m.group(2)}"


_MAC_ZONE = []


def mac_zone():
    """This Mac's own zone, whatever TZ the session runs on, or None when it won't read."""
    if not _MAC_ZONE:
        try:
            _MAC_ZONE.append(zoneinfo.ZoneInfo(os.readlink("/etc/localtime").split("/zoneinfo/", 1)[1]))
        except (OSError, IndexError, ValueError, zoneinfo.ZoneInfoNotFoundError):
            _MAC_ZONE.append(None)
    return _MAC_ZONE[0]


def session_tz():
    """The clock this session runs on by name: its TZ, else this Mac's zone, so a reply keeps its clock when the Mac's
    zone changes later; "" when neither reads."""
    zone = mac_zone()
    return os.environ.get("TZ") or (zone.key if zone else "")


def mac_clock():
    """Now on this Mac's own clock, whatever TZ the session runs on: the log's readers (blockers.py) read its stamps as
    the Mac's zone, and a worker's sessions run on your."""
    zone = mac_zone()
    return datetime.datetime.now(zone).strftime("%Y-%m-%d %H:%M:%S") if zone else time.strftime("%Y-%m-%d %H:%M:%S")


def log(msg):
    line = mac_clock() + " " + msg + "\n"
    with open(os.path.join(STATE, "log"), "a") as f:
        f.write(line)
    if STATE != REAL_STATE or not ARCHIVE:  # a test's folder: its lines aren't history
        return
    try:
        os.makedirs(ARCHIVE, exist_ok=True)
        with open(os.path.join(ARCHIVE, line[:10] + ".log"), "a") as f:
            f.write(line)
    except (OSError, ValueError):
        pass




def nested(pid):
    """True when this hook's claude was started by another claude: one sits above it, or
    its own environment has CLAUDECODE=1, which a Bash tool passes to what it starts. A
    background `cswap run … -p` builder is reparented to launchd, so only the second shows."""
    seen, own = 0, ""
    for _ in range(30):
        out = subprocess.run(["ps", "-o", "ppid=,comm=", "-p", str(pid)],
                             capture_output=True, text=True).stdout.split(None, 1)
        if len(out) < 2:
            break
        ppid, comm = int(out[0]), os.path.basename(out[1].strip())
        # Claude only: this asks whether one Claude Code started another.
        if comm == "claude" or comm.startswith("claude"):
            seen += 1
            env = subprocess.run(["ps", "eww", "-o", "command=", "-p", str(pid)],
                                 capture_output=True, text=True).stdout
            own = own or env
            if seen == 1 and re.search(r"(^|\s)CLAUDECODE=1(\s|$)", env):
                return True
        if ppid <= 1:
            break
        pid = ppid
    return seen > 1


def headless(event=None):
    """True in a `claude -p` run, which nobody types into. A detached one, such as a cloud-lane
    reader that a land job started, carries the workspace ID of whatever shell started the job, so
    its prompts moved a workspace the user had parked to Quick."""
    return os.environ.get("CLAUDE_CODE_ENTRYPOINT") == "sdk-cli"


# The CLI whose hook this is: Claude Code's entries pass no flag, wire.py's Codex entries pass `--agent codex`.
AGENT = "claude"


def reply_text(event):
    text = event.get("last_assistant_message")
    if not text and event.get("transcript_path"):
        with open(event["transcript_path"], "rb") as f:
            f.seek(0, 2)
            f.seek(max(0, f.tell() - 1_000_000))
            lines = f.read().decode(errors="ignore").splitlines()
        for raw in reversed(lines):
            try:
                o = json.loads(raw)
            except ValueError:
                continue
            if o.get("type") != "assistant":
                continue
            parts = o.get("message", {}).get("content") or []
            texts = [p.get("text", "") for p in parts if isinstance(p, dict) and p.get("type") == "text"]
            if any(t.strip() for t in texts):
                text = "\n".join(texts)
                break
    return text or ""


def plain(line):
    """A reply's line as last_line reads it: no Markdown marks, no leading symbols."""
    return re.sub(r"^[^\w]+", "", re.sub(r"[*_`#>]", "", line)).strip()


def raw_line(line, text):
    """The reply's own line that last_line made `line` from, backticks and all, else `line`."""
    for l in reversed((text or "").splitlines()):
        if plain(l) == line:
            return l
    return line


def last_line(event, text=None):
    text = reply_text(event) if text is None else text
    # The opening starts the last line, or the paragraph whose questions end the reply.
    # Leading marks go too, emoji included: an agent may copy the sidebar's "🏃 Running until 8:23".
    lines = [plain(l) for l in (text or "").splitlines()]
    lines = [l for l in lines if l][-15:]
    for line in reversed(lines):
        if any(p.search(line.lower()) for p, _ in OPENINGS):
            return line
    return lines[-1] if lines else ""


def owners(prompt):
    """True for a prompt the user wrote himself."""
    p = (prompt or "").strip()
    if not p or p.startswith("<") or AUTOMATED.search(p) or any(n.search(p) for n in NOTICES):
        return False
    return True


# Prompts in his seat that another session typed with `paradev terminals send` ("The user replied
# …", "user reported …"). owners() still counts them for names; the check-in's clock doesn't.
FROM_SESSION = re.compile(r"^\[?(the owner\b|owner (reported|reports|wants)\b|"
                          r"owner's answer, given \d{4}-\d\d-\d\d\b|"
                          r"from (the )?[\w .#-]{1,40} (session|workspace|agent)\b)|"
                          # How the IDE ends a message that another session's agent sent.
                          r"(?-i:(?<=\S\s\s)\(Sent by an agent, not by the user: paradev://workspace/[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\)\s*\Z)", re.I)


def owner_wrote(prompt):
    """True for a prompt the user typed into this workspace himself, for the check-in's clock."""
    p = (prompt or "").strip()
    if not owners(prompt) or FROM_SESSION.search(p):
        return False
    return True


def says_the_work(prompt):
    """True for a prompt that can tell what its thread is about."""
    return owners(prompt)


ROW_TEXT = re.compile(rb'"type": ?"text"')  # A tool result's row can hold his words too.
TAIL_REACH = 64_000_000  # How far back a transcript is read for his messages and the agent's.


def rows_back(path, reach=TAIL_REACH):
    """The transcript's user and assistant rows, newest first, those with only a tool result left out. Read a piece at
    a time, so a caller that stops early reads little. The last 1 MB alone held none of his messages in 54 of 88 rename checks (2026-12-26):
    one turn's tool output is often longer, and the check kept every name it had no messages to judge by."""
    with open(path, "rb") as f:
        at = f.seek(0, 2)
        stop, rest = max(0, at - reach), []  # `rest`: the pieces of a line whose start is further back, newest first.
        while at > stop:
            size = min(1_000_000, at - stop)
            at -= size
            f.seek(at)
            lines = f.read(size).split(b"\n")
            if len(lines) == 1 and at:
                rest.append(lines[0])
                continue
            lines[-1] = b"".join([lines[-1], *reversed(rest)])
            rest = [lines.pop(0)] if at else []
            for raw in reversed(lines):
                if b'"user"' not in raw and b'"assistant"' not in raw or b'"tool_use_id"' in raw and not ROW_TEXT.search(raw):
                    continue
                try:
                    o = json.loads(raw)
                except ValueError:
                    continue
                if isinstance(o, dict) and o.get("type") in ("user", "assistant"):
                    yield o


def row_text(o):
    """What a transcript row says, or ""; a machine's row in his seat says nothing."""
    if o.get("isMeta") or o.get("isCompactSummary"):
        return ""
    c = (o.get("message") or {}).get("content")
    if isinstance(c, list):
        c = "\n".join(p.get("text", "") for p in c if isinstance(p, dict) and p.get("type") == "text")
    return c.strip() if isinstance(c, str) else ""


def owner_prompts(path, counts=owners, reach=TAIL_REACH, latest=3):
    """The session's first prompt and its `latest` last ones, from the transcript, of those `counts` accepts."""
    first, at = "", 0
    with open(path, "rb") as f:
        while not first and at < reach and (raw := f.readline()):  # Whole rows: a screenshot makes one of megabytes.
            at += len(raw)
            if b'"user"' not in raw or b'"tool_use_id"' in raw and not ROW_TEXT.search(raw):
                continue
            try:
                o = json.loads(raw)
            except ValueError:
                continue
            if isinstance(o, dict) and o.get("type") == "user" and counts(row_text(o)):
                first = row_text(o)
    said = (row_text(o) for o in rows_back(path, reach) if o["type"] == "user")
    return first, list(itertools.islice((p for p in said if counts(p)), latest))[::-1]


def agent_around(path):
    """The agent's words before your newest prompt, and those since. The first show what that prompt answers: a
    name he picks for an account or a person in reply to the agent's question isn't a name for the workspace."""
    parts = [[]]  # Newest first: since his newest prompt, then before it.
    try:
        for o in rows_back(path):
            text = row_text(o)
            if o["type"] == "assistant":
                parts[-1] += [text] if text else []
            elif owners(text):
                if len(parts) == 2:
                    break
                parts.append([])
    except OSError:
        return "", ""
    since, before = ("\n".join(reversed(p)) for p in (parts + [[]])[:2])
    return before, since


def agent_before(path):
    return agent_around(path)[0]


def lifted(n, first, last):
    """True when a name's topic is a proper noun lifted from his latest messages, like a person he named in passing:
    two words or more that he wrote each capitalized, in his latest messages and never in the session's first prompt.
    Work names are sentence case ("🔐 iOS login bug"), so "Jane Doe" names someone, not the work, and so does
    Haiku's "Jane doe": the capitals that count are his."""
    topic = n.split(" ", 1)[1].strip() if has_emoji(n) and " " in n else n.strip()
    words = topic.split()
    if len(words) < 2:
        return False
    said = re.compile(r"\b" + r"\s+".join(map(re.escape, words)) + r"\b", re.I)
    if said.search(first or ""):
        return False
    return any(all(w[:1].isupper() for w in m.group(0).split()) for p in last for m in said.finditer(p))


def haiku(prompt):
    if not RENAME:  # Off in the config: no name, no emoji, no repair, and no `claude -p` on the user's quota.
        return ""
    env = {k: v for k, v in os.environ.items() if not k.startswith("SUPERSET_")}
    try:
        out = subprocess.run([CLAUDE, "-p", "--model", "haiku", "--no-session-persistence",
                              "--tools", "", "--strict-mcp-config", "--setting-sources", "", prompt],
                             capture_output=True, text=True, timeout=60, env=env, cwd="/tmp")
    except (OSError, subprocess.TimeoutExpired):
        return ""
    if out.returncode:  # "Not logged in · Please run /login" comes on stdout.
        return ""
    return out.stdout.strip().splitlines()[-1].strip() if out.stdout.strip() else ""


def retry_name(prompt, n):
    """Haiku runs long or names the product; one retry with the reason, as the policy does."""
    if not n or n.lower() == "keep" or valid_name(n):
        return n
    why = f"\"{n}\" is {len(n)} characters" + (", over the 18 allowed" if len(n) > 18 else "")
    drop = "drop the product name first"
    n = haiku(f"{prompt}\n\nYour answer {why} or breaks a rule above. Give a shorter, valid "
              f"name; {drop}. Reply with only the name.")
    return n if valid_name(n) else None


def has_emoji(name):
    return bool(name) and ord(name[0]) > 0x2000


def policy_path():
    return os.path.expanduser("~/.superset/title-policy/name.py")


def policy():
    import importlib.util
    spec = importlib.util.spec_from_file_location("title_policy", policy_path())
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def placeholder(name):
    """The title policy's failure labels: 💬 words, or an offline topic like "🎨 Interface"."""
    if name.startswith("💬"):
        return True
    try:
        return name in {f"{e} {label}" for _, e, label in policy().TOPICS}
    except Exception:
        return False


def long_own(ws, base):
    """Whether base is too long for a policy name and sits on a branch ParaDev named itself, which ends in the
    workspace's id."""
    return len(base) > 18 and str(ws.get("branch") or "").endswith("-" + ws["id"][:8])


def prompt_title(ws, base, first):
    """Whether base is the prompt's own opening, which ParaDev uses as the title when its naming call fails, with or
    without the emoji add_emoji once put before it (2026-12-20)."""
    asked, name = " ".join(first.split()), " ".join(base.split())
    topic = name.partition(" ")[2] if has_emoji(name) else name
    return long_own(ws, base) and (asked.startswith(name) or len(topic) > 18 and asked.startswith(topic))


def unchosen(ws, base, first):
    """Whether nobody picked this name: it's the raw prompt (prompt_title), or ParaDev titled the workspace itself (its
    branch then ends in the workspace's id, and the title runs past the policy's 18 characters: a short one could be
    the user's own), or it's exactly the prompt's first five words or 18 characters, as a tool that starts a session
    without a title cuts it. A name given to `ws create`, such as an automation's "Nightly triage", is none of these,
    and nor is one that only begins like the prompt."""
    if has_emoji(base):
        return prompt_title(ws, base, first)
    if base == ws.get("branch"):
        return False
    cuts = (" ".join(first.split()[:5])[:60].rstrip(), " ".join(first[:18].split()))
    return long_own(ws, base) or " ".join(base.split()) in cuts


def valid_name(n):
    """The installed title policy's check: one emoji, a topic, 18 characters at most."""
    try:
        return policy().valid(n) and not placeholder(n)
    except Exception:
        return has_emoji(n) and len(n) <= 18 and "keep" not in n.lower()


def add_emoji(base, first):
    e = haiku(f"Pick one emoji for a coding workspace named \"{base}\". The work began with: "
              f"{first[:400]!r}. Never 💬 or 📝: the title policy keeps those for failed names. Never 🚨 "
              "or ⭐: they mark priority. Reply with only the emoji.")
    e = e.split()[0] if e else ""
    ok = has_emoji(e) and len(e) <= 4 and not e.startswith(("💬", "📝", *MARKS.values()))
    return f"{e} {base}" if ok else base


def typed(ws, last_set, base, first):
    """Whether a long name that replaced last_set soon after the workspace was made is one the user typed. The title
    policy writes none that long, so where it runs, or once its failure label stood, only the prompt's own opening
    comes from ParaDev. Without the policy (the rented Mac) ParaDev writes long titles itself, so it can't tell there."""
    return (len(base) > NAME_MAX and bool(first) and not prompt_title(ws, base, first)
            and (placeholder(last_set) or os.path.exists(policy_path())))


FILLER = set("a an and at by for from in into is it its of on or our please so that the their this to we with".split())


def own_emoji(name):
    """The emoji a name starts with, on its own before a space, or ""; "🚀Launch pad" has none."""
    head = name.partition(" ")[0]
    return head if has_emoji(name) and " " in name and not re.search(r"\w", head) else ""


def clipped(name):
    """name cut to its first telling words, whole ones, that fit NAME_MAX with its emoji. A plain name leaves room for
    the emoji it gets later. Needs no model, so a long name never stays because Haiku didn't answer."""
    head = own_emoji(name)
    rest = name[len(head):]
    room = NAME_MAX - (len(head) + 1 if head else 3)
    words = [w for w in rest.split() if w.lower() not in FILLER] or rest.split()
    kept = ""
    for w in words:
        longer = f"{kept} {w}".strip()
        if len(longer.rstrip(",:;.-")) > room:
            break
        kept = longer
    kept = kept.rstrip(",:;.-") or words[0][:room]
    return f"{head} {kept}".strip()


def shortened(name, first):
    """(a name of NAME_MAX characters at most that says what the long one does, whether it was only cut). A name's own
    emoji stays, since he finds workspaces by it."""
    prompt = (
        f"Shorten a coding workspace's name for a narrow sidebar: \"{name}\". The session began with: "
        f"{first[:600]!r}\n\nKeep the name's own most telling words: one emoji that fits, a space, and a short noun "
        f"phrase, {NAME_MAX} characters at most including the emoji and aiming for 10 to 14, like \"⚡ Scroll perf\" or "
        "\"🔐 iOS login bug\". Never use 💬, 📝, 🚨 or ⭐, the product name, or umbrella words like update, fixes, "
        "issues, UI or stuff. Reply with only the name.")
    n = retry_name(prompt, haiku(prompt))
    if n and own_emoji(name):
        n = f"{own_emoji(name)} {topic(n)}"
    if n and has_emoji(n) and len(n) <= NAME_MAX and n.lower() != "keep" and not n.startswith(tuple(MARKS.values())):
        return n, False
    return clipped(name), True


FORMER_MAX = 10


def note_former(st, name):
    """Keeps a name the workspace just lost, the newest last, for search (prompts_command)."""
    if name and not placeholder(name):
        st["history"] = ([n for n in st.get("history", []) if n != name] + [name])[-FORMER_MAX:]


def former_names(st):
    """The names search also finds the workspace by, oldest first."""
    history = st.get("history")
    return [n for n in history if isinstance(n, str) and n and n != st.get("last_set")] if isinstance(history, list) else []


def renamed(base, first, last, manual, history, before=""):
    held = ("The user picked this name himself, so the bar is higher still. ") if manual else ""
    earlier = (f"Earlier names: {', '.join(history)}. " if history else "")
    asks = "\n".join(f"- {p[:600]!r}" for p in last)
    context = f"The agent's message his newest one answers: {before[-600:]!r}\n" if before else ""
    prompt = (
        f"A coding workspace in a sidebar is named \"{base}\". {earlier}{held}"
        f"The session began with: {first[:600]!r}\n{context}Your latest messages:\n{asks}\n\n"
        "Names are sticky: the user finds workspaces by name, so rename only when the session's "
        "main job is now a different feature or problem. These are not moves, so keep the name: "
        "a nit or small fix while there (\"slight nit\", \"while you're at it\"); a follow-up bug "
        "in the same feature; narrowing to one detail or setting of it; a phase of the same work "
        "(testing, review, landing, merging, deploying, a release); work he hands to another "
        "session or workspace (\"start a new session for X\"); and a side question while the work "
        "goes on (what to call an account, which cable or device to use, a person or product he "
        "mentions). A workspace named for a job, like a release, keeps that name while side fixes "
        "happen in it. Never name it after a person, an account or another proper noun from his "
        "messages.\n"
        "One name is never worth keeping: one built on a typo or a misheard word of his, which names "
        "something the work was never about.\n"
        "First, in one short line, say what the session's main job is now, judging only by the "
        "user's messages. Then, on the last line, answer. If the name still fits, write: keep. "
        "If the main job is clearly something else, write a new name: one emoji that fits, a "
        "space, and a short noun phrase naming the specific thing, 18 characters at most "
        "including the emoji and aiming for 10 to 14, like \"⚡ Scroll perf\", \"🔐 iOS login "
        "bug\" or \"🐢 Slow sync job\". Never use 💬, 📝, 🚨 or ⭐, the product name, or umbrella words "
        "like update, fixes, issues, UI or stuff. When unsure, keep.")
    n = retry_name(prompt, haiku(prompt))
    if n and n.lower() != "keep" and lifted(n, first, last):
        # One retry, so a real new focus that he named in capitals ("switch to GitHub Actions") still gets a name.
        n = retry_name(prompt, haiku(
            f"{prompt}\n\nYour answer \"{n}\" is a proper noun from his messages, like a person, an account or "
            "a product he mentioned, not the work. If the main job really is something else now, name that work "
            "as a sentence-case noun phrase; otherwise write: keep. Reply with only the answer."))
    return n if n and n.lower() != "keep" and n != base and not lifted(n, first, last) else None


MISTYPED = "The prompts are dictated or typed fast, so words are often misspelled or misheard. "


def refit(base, first, last, said):
    """A better name when the one a model wrote from the first prompt alone is misread or says nothing, the same name
    when it's fine, and None when Haiku gave no usable answer. A typo in that
    prompt can name a workspace for something it isn't about."""
    asks = "\n".join(f"- {p[:600]!r}" for p in last)
    prompt = (
        f"A coding workspace in a sidebar is named \"{base}\". A model wrote that name from your first prompt "
        f"alone, before any work was done. {MISTYPED}\n"
        f"His first prompt: {first[:600]!r}\nHis latest messages:\n{asks}\nThe agent's latest reply, which knows what "
        f"the work is: {said[:1500]!r}\n\n"
        "Replace the name only if one of these is true:\n"
        "1. It has a word or acronym that is really a typo of his or a misreading, so it names something the work was "
        "never about.\n"
        "2. It names no subject at all, like \"Unclear task\", \"Unknown items\", \"Wrong line\" or \"This one\", or "
        "only what he sent or asked for, like \"X post lookup\", \"Tweet insights\" or \"Link check\", and not what the post, "
        "link or question is about.\n"
        "Otherwise keep it. He finds workspaces by name, so a name that is loose, partial, or that you could word "
        "better stays, and so does one whose work has since grown.\n"
        "First write his first prompt's opening words spelled right, then in one short line say what the work is and whether "
        "1 or 2 is true. Then, on the last line, answer: "
        "keep, or one emoji that fits, a space, and a short noun phrase naming the specific thing the work is about "
        "now, 18 characters at most including the emoji and aiming for 10 to 14, like \"⚡ Scroll perf\" or "
        "\"🔐 iOS login bug\". Never use 💬, 📝, 🚨 or ⭐, the product name, or umbrella words like update, fixes, "
        "issues, UI or stuff.")
    n = retry_name(prompt, haiku(prompt))
    if not n:
        return None
    return base if n.lower() == "keep" or lifted(n, first, last) else n


def asked_name(base, last, before=""):
    """A new name when your latest message asks for one, else None."""
    asks = "\n".join(f"- {p[:600]!r}" for p in last)
    context = f"The agent's message his newest one answers: {before[-600:]!r}\n" if before else ""
    prompt = (
        f"A coding workspace in a sidebar is named \"{base}\". {context}Your latest messages, "
        f"newest last:\n{asks}\n\nIf the newest message asks to rename this workspace or session "
        "(not code, a file, an account, a person, or some other thing the agent asked him to name), "
        "name it for what the session works on now, judging by his messages; if he gives a name for "
        "the workspace, use his words. Otherwise write: keep. "
        "First, in one short line, say what the session works on now. Then, on the last line, "
        "answer: keep, or one emoji that fits, a space, and a short noun phrase, 18 characters "
        "at most including the emoji and aiming for 10 to 14, like \"⚡ Scroll perf\" or "
        "\"🔐 iOS login bug\". Never use 💬, 📝, 🚨 or ⭐, the product name, or umbrella words like "
        "update, fixes, issues, UI or stuff.")
    n = retry_name(prompt, haiku(prompt))
    return n if n and n.lower() != "keep" and n != base else None


def titled(first):
    """The installed title policy's own name for the session's first prompt, or None without one or when it only has
    a failure label. Run as ParaDev runs it: name.py ends itself after 16 seconds."""
    if not RENAME or not os.path.exists(policy_path()):
        return None
    try:
        ask = f"{policy().MARKER}\n<user-prompt>\n{first[:4000]}\n</user-prompt>"
        out = subprocess.run(["/usr/bin/python3", policy_path(), "claude", ask], capture_output=True, text=True,
                             timeout=20).stdout
        n = json.loads(out)["title"]
    except Exception:
        return None
    return n if valid_name(n) else None


def repaired(first, last):
    """A real name for a workspace the title policy left on its 💬 failure label."""
    asks = "\n".join(f"- {p[:300]!r}" for p in last)
    prompt = (
        "Name a coding workspace for a sidebar. Its naming step failed, so it has no name yet. "
        f"The session began with: {first[:800]!r}\nThe user's latest messages:\n{asks}\n\n"
        f"{MISTYPED}Name the specific thing the work is about now: one emoji that fits, a space, and a "
        "short noun phrase, 18 characters at most including the emoji and aiming for 10 to 14, "
        "like \"⚡ Scroll perf\", \"🔐 iOS login bug\" or \"🐢 Slow sync job\". Never use 💬, 📝, "
        "🚨 or ⭐, the product name, or umbrella words like update, fixes, issues, UI or stuff. Reply "
        "with only the name.")
    return retry_name(prompt, haiku(prompt))


SESSION_NAME = re.compile(r"[A-Za-z0-9_-]{1,80}")


def zone_runs(sid):
    """A session's clocks as ZONES keeps them, [[TZ, first seen, last seen], ...]; [] when it has none or it won't
    read."""
    if not isinstance(sid, str) or not SESSION_NAME.fullmatch(sid):
        return []
    try:
        with open(os.path.join(ZONES, sid + ".json")) as f:
            runs = json.load(f)
        return [[r[0], float(r[1]), float(r[2])] for r in runs
                if len(r) == 3 and isinstance(r[0], str) and all(isinstance(x, (int, float)) for x in r[1:])]
    except (OSError, ValueError, TypeError):
        return []


def note_zone(sid, at):
    """Keeps the clock this session runs on (session_tz()) as the one it wrote on at `at`. Under the folder's one lock,
    which nothing removes, so a hook of the process a resume replaced can't drop the new process's run, or the other
    way round."""
    if not isinstance(sid, str) or not SESSION_NAME.fullmatch(sid):
        return
    os.makedirs(ZONES, exist_ok=True)
    with open(os.path.join(ZONES, ".lock"), "a+") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        tz, runs = session_tz(), zone_runs(sid)
        if runs and runs[-1][0] == tz:
            runs[-1][2] = max(runs[-1][2], at)
        else:
            runs.append([tz, at, at])
        tmp = os.path.join(ZONES, f"{sid}.json.{os.getpid()}")
        with open(tmp, "w") as f:
            json.dump(runs[-ZONE_RUNS:], f)
        os.replace(tmp, os.path.join(ZONES, sid + ".json"))


def zone_at(sid, at):
    """The TZ a session wrote on at `at` ("" for the Mac's own), or None when nothing kept says: the last run begun by
    then. A process's first hook (its SessionStart) runs before its first reply, so a reply before a run began is the
    run before's; before the first run began nothing was kept (a reply from before this record)."""
    return next((tz for tz, first, _ in reversed(zone_runs(sid)) if first <= at), None)


def set_clock(tz):
    """Puts this process on a TZ's clock; "" or None is the Mac's own."""
    if tz:
        os.environ["TZ"] = tz
    else:
        os.environ.pop("TZ", None)
    time.tzset()


def hm(ts):
    """An epoch time as the user reads clocks: 12-hour, no AM or PM."""
    t = time.localtime(ts)
    return f"{t.tm_hour % 12 or 12}:{t.tm_min:02d}"


def track_run(st, kind, line, mine, now):
    """Keeps what the name's tag counts from: a Running stop's due time and finish, and when any
    other stop (or a failed turn) began waiting on him. His reply clears both; an agent woken by a
    notification keeps them."""
    for old in ("run_since", "checked_at", "turn_at", "tone"):  # 2026-12-08's clock times.
        st.pop(old, None)
    if kind in ("stop", "submit", "failed"):
        st.pop("limit", None)  # A turn, or a failure for another reason, ends the wait for a reset.
    if kind == "failed" and line == USAGE_LIMIT:
        for k in ("due_at", "done", "waiting_since"):
            st.pop(k, None)
        st["limit"] = True
    elif mine:
        for k in ("due_at", "done", "waiting_since"):
            st.pop(k, None)
    elif kind == "stop" and stage_of(line) in RUNS:
        st.pop("waiting_since", None)
        st["due_at"] = due_at(line, said_from(st, line, now))
        done = DONE_AT.search(line or "")
        st["done"] = us_clock(CLOCK.search(done.group(1))) if done else None
    elif kind in ("stop", "failed"):
        st.pop("due_at", None)
        st.pop("done", None)
        st["waiting_since"] = now


@functools.lru_cache(maxsize=None)
def duetime_py():
    """hooks/duetime.py, which reads the time a closing line names, for this hook and session-watch alike."""
    import importlib.util
    path = os.path.join(os.path.dirname(os.path.realpath(__file__)), "duetime.py")
    spec = importlib.util.spec_from_file_location("fleet_duetime", path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def due_at(line, now):
    """The epoch time a Running line names, said at `now` (duetime.due), or None."""
    try:
        return duetime_py().due(line, now)
    except Exception as e:  # A hook must never break the session.
        log(f"duetime.py: {type(e).__name__}: {e}")
        return None


# Under an hour, waits and lateness move in these steps (minutes), so a name doesn't change every sweep.
STEPS = (1, 2, 3, 4, 5, 10, 15, 20, 30, 45)
HOURS_MAX = 90  # The last whole hour shown before days.


def span(minutes):
    """A wait as "45m", then tenths of an hour to "9.9h", whole hours to "90h", then days, "3d" (user, 2026-12-26)."""
    if minutes < 60:
        return f"{max([m for m in STEPS if m <= minutes] or [0])}m"
    hours = int(minutes // 60)
    if hours < 10:
        return f"{int(minutes // 6) / 10:g}h"
    return f"{hours}h" if hours <= HOURS_MAX else f"{hours // 24}d"


def left(minutes):
    """Time to a due time: exact to 10 minutes, then in 5s, then tenths of an hour ("1.3h", never "1h15m": user,
    2026-12-27), whole hours from 10 to 90, then the nearest day, as `span` writes a wait."""
    m = math.ceil(minutes)
    if 10 < m < 60:
        m = math.ceil(m / 5) * 5
    if m < 60:
        return f"{m}m"
    tenths = math.ceil(m / 6)
    hours = math.ceil(m / 60)
    return f"{tenths / 10:g}h" if tenths < 100 else f"{hours}h" if hours <= HOURS_MAX else f"{(m + 720) // 1440}d"


# Each due time gets its own color.
def tone(st, now):
    """The dot for a run's due time, or "" with none."""
    due = st.get("due_at")
    if not due:
        return ""
    return OVERDUE if now >= due else DUE_SOON_DOT if due - now <= DUE_SOON else ON_TRACK


def name_tag(st, now):
    """The tag after the name: "🟢 12m · done ~3:30", "🔴 8m late", "⏳ 40m", "⚠️ limit", or ""."""
    if st.get("limit"):
        return LIMIT_TAG
    due = st.get("due_at")
    if due:
        dot, gap = tone(st, now), (due - now) / 60
        when = left(gap) if gap > 0 else ("due now" if gap > -1 else f"{span(-gap)} late")
        return f"{dot} {when}" + (f" · done ~{st['done']}" if st.get("done") else "")
    since = st.get("waiting_since")
    if since:  # From the first second: the sweep's next redraw can be minutes away.
        return f"{WAITING} {span(max(0, now - since) / 60)}"
    return ""


def split_name(name, icon):
    """(stage icon, base name, clock suffix). A stage emoji is the hook's icon only when the
    hook put it there or another emoji follows it, so "🔥 Hot path" keeps its own."""
    head = ""
    for i in ICONS:
        rest = name[len(i) + 1:]
        if name.startswith(i + " ") and rest and (has_emoji(rest) or i == icon):
            head, name = i, rest
            break
    base = NAME_CLOCK.sub("", name)
    return head, base, name[len(base):]


# Priority marks before the stage icon (docs/plans/pinned-priority.md, decision 1): "🚨 👀 🐦 Launch post" is
# urgent, "⭐ 👀 …" important. The name is the setting. A mark counts only when an emoji follows it, so "🚨 Alarm fix"
# keeps 🚨 as its own emoji. ⭐ was called high until 2026-12-23, and state files, notices and --json still say "high".
MARKS = {"urgent": "🚨", "high": "⭐"}


def mark_emoji(text):
    """Whether text starts with an emoji, as a priority mark needs after its space: a code point in U+2190 to U+2BFF
    (every stage icon is there) or from U+1F000 on. Narrower than has_emoji, so "🚨 東京" keeps 🚨 as its own emoji."""
    return bool(text) and (0x2190 <= ord(text[0]) <= 0x2BFF or ord(text[0]) >= 0x1F000)


def _lead_mark(name):
    """(level, the rest) when name starts with a mark (U+FE0F allowed), a space and an emoji, else (None, name)."""
    for level, mark in MARKS.items():
        for head in (mark + "️ ", mark + " "):
            if name.startswith(head) and mark_emoji(name[len(head):]):
                return level, name[len(head):]
    return None, name


def split_mark(name):
    """(priority or None, the name without its marks). Runs before split_name. A mark typed after the stage icon
    ("👀 🚨 🐦 X") counts too and moves to the front. Marks on both sides of the icon all go, and the first one
    wins, so clearing one never leaves another behind."""
    name = name or ""
    level, rest = None, name
    while True:
        again, after = _lead_mark(rest)
        if not again:
            break
        level, rest = level or again, after
    for icon in ICONS:
        if rest.startswith(icon + " "):
            after = rest[len(icon) + 1:]
            while True:
                again, more = _lead_mark(after)
                if not again:
                    break
                level, after = level or again, more
            rest = f"{icon} {after}"
            break
    return level, rest


def compose(mark, icon, base, tag):
    """The name the hook writes: "[mark] [stage icon] <base> [tag]"."""
    return " ".join(p for p in (MARKS.get(mark or ""), icon, base, tag) if p)


def load_names(ws_id):
    try:
        return json.load(open(os.path.join(STATE, ws_id + ".name.json")))
    except (FileNotFoundError, ValueError):
        return {}


def save_names(ws_id, st):
    """Writes <id>.name.json whole: a reader sees the last file or this one, never one half written."""
    path = os.path.join(STATE, ws_id + ".name.json")
    tmp = f"{path}.tmp.{os.getpid()}"
    with open(tmp, "w") as f:
        json.dump(st, f)
    os.replace(tmp, path)


def opened(line):
    """True when the line starts with one of the stage openings."""
    return any(p.search((line or "").lower()) for p, _ in OPENINGS)


# How long a Running line holds through quiet wakes (see apply).
RUN_HOLD = 3 * 3600


SEND_BACK_GAP = 30 * 60


def eta_problem(line, now=None):
    """Why a Running, Peek or Scheduled line's time can't stand, else None. A Scheduled one may be any time off."""
    try:
        return duetime_py().problem(line, time.time() if now is None else now, far=stage_of(line or "") == SCHEDULED)
    except Exception as e:  # A hook must never break the session.
        log(f"duetime.py: {type(e).__name__}: {e}")
        return None




# Grill and Quick are what he reads first, so they stay tight.
QUICK_MAX = 2  # sentences
SENTENCE = re.compile(r"(?<=[.?!])[\"')]*\s+(?=[\"'(]?[A-Z0-9])")
# Words quoted for him to approve ("may I post \"One line. Another line.\"?") count as part of the sentence around them.
QUOTED = re.compile(r"\"[^\"\n]{1,600}\"|“[^”\n]{1,600}”")


def shape_problem(line, text):
    """Why a Grill or Quick ending isn't in its format, else None."""
    low = line.lower()
    if low.startswith("grill") and not re.search(r"❓|\*\*Q\d+\*\*", text) and not re.search(r"\bQ\d+\b", line):
        return ("this is a Grill, so put each question in the grilling skill's round format: "
                "`❓ **Q1** - **<title>**: <question>`, then `➡️ <your recommendation>`, with `---` "
                "between questions, worded so \"yes\" takes the recommendation, and a `You give up: <what goes away>` line "
                "above the ➡️ when something does. "
                "Then end with one "
                "short line such as `Grill: answer Q1 to Q3, or say yes to take every recommendation.`")
    if low.startswith("quick") and len(SENTENCE.split(QUOTED.sub("it", line.strip()))) > QUICK_MAX:
        return (f"its Quick line runs past {QUICK_MAX} sentences. Keep the Quick line to the one "
                "question and how to answer it (\"Say yes or no.\"). Move the context, reasons and "
                "recommendation above it, as short bullets.")
    if low.startswith("quick") and CHOICE.search(OR_TELL.sub("", QUOTED.sub("<said>", ANSWER_OR.sub("", low)))) and not YES_NO.search(low) and not RECOMMEND.search(text):
        return ("its Quick line offers a choice (\"X or Y\") and the reply never says which one you'd "
                "pick. Add a short bullet above the Quick line with your recommendation and why, such as "
                "\"- I'd land it now: the fix is tested and Devin passed it.\"")
    return None


# What each section means: Grill is two or more decisions, all in this reply; Quick is one decision or one step only his
# hands can do; Review is finished work he closes after a look; Peek is a look while the agent keeps going;
# Done leaves nothing to look at, test or decide, and nothing for the agent. These send a stop back once.
QUESTION = re.compile(r"❓\s*\*{0,2}Q(\d+)\b|^[\s>*-]*\*{0,2}Q(\d+)\b(?!\s+(?:to|and)\b)", re.M)
NAMED_QS = re.compile(r"\bQ(\d+)(?:\s*(?:to|-|–|through)\s*Q?(\d+))?\b")
# An open question named instead of restated: 7 of 70 Grills, and Quicks and Reviews too.
POINTER = re.compile(r"\b(my|the) (last|previous|earlier|first|other) (message|reply|turn)\b|\bfrom (my )?earlier\b|"
                     r"\basked (you )?(earlier|before)\b|\b(two|three|\d+) messages? (back|ago)\b|\bfrom before\b")
# A post's own first reply, on X: "post this now, with the table as the first reply?" went back twice.
POST_REPLY = re.compile(r"\b(?:add|with (?:the|a|its) \w+(?: \w+){0,3} as) the first reply\b")
ASKS = re.compile(r"\?|\b(questions?|answer|decide|decision|say|reply|q\d+)\b")
# A Quick that hands him a step the rules say the agent runs: 13 of 70 Quicks.
DIY = re.compile(r"\brun (the|these|this|those|both|two|three) (\w+ )?(commands?|steps?)\b|\bpaste (what|the output|its "
                 r"output)\b|\btype /\w+")
# A Quick that says the agent tried, or that names a device no agent reaches, asks fairly.
TRIED = re.compile(r"\b(can't|cannot|couldn't|failed|tried|no access|only you|your (phone|iphone|watch|ipad))\b")
# A Quick that offers "fix" against "leave" or "wait" while the reply already recommends the fix: the Quick bullet says a fix his question found, or a reversible one with a way back, is made, then reported.
_Q = r"[\"'`*‘’“”]*"
_OR = r"(?:\s*[,/]\s*(?:or\s+)?|\s+or\s+)"
# "Should I find and fix …?" offers the same choice.
FIX_OR_LEAVE = re.compile(rf"\bfix(?: it)?{_Q}{_OR}{_Q}(?:leave(?: it)?|wait)\b|\b(?:leave(?: it)?|wait){_Q}{_OR}{_Q}fix(?: it)?\b|"
                          r"\b(?:should|can|shall) i (?:find (?:and|out) |go )?(?:fix|look into|investigate|dig into|diagnose|trace)\b")
FIX_PICKED = re.compile(r"\bi'?d (?:make the |go with the )?fix\b|\bi would (?:make the )?fix\b|"
                        r"\brecommend(?:ation)?\b\W{0,4}(?:is |would be )?(?:to )?(?:make the fix|fix(?:ing)?\b|the fix\b)|"
                        r"➡️\W{0,4}(?:make the fix|fix)\b|\bmy (?:pick|rec)\W{0,4}(?:make the fix|fix)\b|"
                        r"\b(?:go with|i lean (?:to|toward)s?) (?:the )?fix\b|\bi'?d (?:look into|dig into|investigate)\b", re.I)
# A pick with a condition in the rest of its sentence ("I'd fix it once the backup completes") isn't one to act on now.
CONDITION = re.compile(r"\b(once|after|when|until|unless|if|but|later|tomorrow)\b", re.I)


# The reasons the send-back below accepts for keeping the Quick. On 2026-12-25 one session gave them four times and was
# sent back each time.
KEEP_QUICK = re.compile(r"\bchanges? (?:what|(?:\w+ ){1,4}?)\s*you(?:['’]ll)? see\b|"
                        r"\bfix(?:es)? (?:(?:to|must|have to|has to) )?waits? for your (?:go|yes)\b", re.I)
DENIED = re.compile(r"n['’]t\b|\b(?:not|no|nothing|never|none)\b", re.I)


def keeps_quick(text):
    """True when the reply says the fix changes something he sees, or waits on his go."""
    for m in KEEP_QUICK.finditer(text or ""):
        if not DENIED.search(re.split(r"[.?!:,;\n]", text[:m.start()])[-1] + m.group(0)):
            return True
    return False


def fix_picked(text):
    """True when the reply recommends making the fix, with no condition on it in the same sentence, before or after."""
    text = text or ""
    for m in FIX_PICKED.finditer(text):
        before = re.split(r"[.?!\n]", text[:m.start()])[-1]
        after = re.split(r"[.?!\n]", text[m.end():], maxsplit=1)[0]
        if not CONDITION.search(before + " " + after):
            return True
    return False
# A Done that still asks him to look, test or choose, or still waits on something: 28 of 60 Dones. An offer
# counts anywhere in the last lines; a step for him only on the Done line, as an instruction.
OFFER = re.compile(r"\bif you('d)? (want|like)\b(?! to (go back|revert|undo|roll back))|\btell me if\b|\bwant me to\b|\bsay (if|the word)\b")
HIS_STEP = re.compile(r"\bis yours\b|\bfor you to (look|check|test|try|decide|pick|open)\b|\bwhen you're (there|back)\b|"
                      r"(^done:\s*|[;.]\s+)(open|try|test|tap|press|check|look at|delete|record|install) ")
DONE_WAIT = re.compile(r"\bwaits? (on|for|in)\b|\b(still|now|is|are) waiting\b|\bonce \w+ (wakes|is back|comes back|returns|lands|finishes)\b|"
                       r"\bwhen \w+ (wakes|is back|comes back|returns)\b|\bstill (queued|pending)\b")
NEGATED = re.compile(r"\b(nothing|no one|none|not)\b[^.;:]*$")
UNVERIFIED = re.compile(r"(?m)^\W*Unverified:")
# The same line when it names something. "Unverified: none", or a blank one, leaves him nothing to
# look at, so it doesn't file as Review, nor stand in for a Verify page.
LEFT_UNVERIFIED = re.compile(r"(?mi)^\W*Unverified:(?!\W*(?:none|nothing)?\W*$)")
# A Review that hands him the check its own `Unverified:` line names. A device no agent reaches is his to try.
HIS_CHECK = re.compile(r"\b(send yourself|tell me if|open a few)\b")
HIS_DEVICE = re.compile(r"\b(iphone|ipad|phone|watch)\b")
# Words any two such lines share whatever they're about.
CHECK_FILLER = {"that", "this", "with", "from", "your", "real", "needs", "need", "unverified", "review", "tell", "open",
                "should", "still", "when", "after", "what", "them", "they", "have", "because", "into", "until", "fixture",
                "before", "screen", "page"}


# Where the page is, and an ask that names nothing to check: a Review can share words such as "chat" and "look" with its
# `Unverified:` line through these alone.
NO_CHECK = re.compile(r"\bbeside (?:this|the) chat\b|\btell me if anything (?:looks|seems|is) (?:off|wrong)\b"
                      r"(?=\s*(?:[.,;!?\n]|$))", re.I)
PAGE_TITLE = re.compile(r"\bpages?,? [\"“][^\"”]+[\"”]|[\"“][^\"”]+[\"”] page\b", re.I)


def hands_him_the_check(line, text):
    """True when a Review asks him to run the check an `Unverified:` line in the same reply names: the two share at
    least two words of their own. Over 12-14 to 12-17 five of the six real pairs did."""
    def words(s):
        return {w.rstrip("s") for w in re.findall(r"[a-z]{4,}", s.lower()) if w not in CHECK_FILLER}
    low = line.lower()
    if not HIS_CHECK.search(low) or HIS_DEVICE.search(low):
        return False
    asked = NO_CHECK.sub("", PAGE_TITLE.sub("page", line))  # A page's title says what it shows, not what he should check.
    return any(len(words(l) & words(asked)) >= 2 for l in (text or "").splitlines() if UNVERIFIED.search(l))


def asked_numbers(line):
    """The question numbers a closing line names: "answer Q1 to Q3" -> {1, 2, 3}."""
    out = set()
    for a, b in NAMED_QS.findall(line):
        lo, hi = int(a), int(b or a)
        if hi < lo or hi - lo > 20:
            hi = lo
        out |= set(range(lo, hi + 1))
    return out


def unnegated(pattern, text):
    """True when the pattern matches somewhere that no "nothing" or "not" earlier in its clause undoes."""
    return any(not NEGATED.search(text[:m.start()]) for m in pattern.finditer(text))


# A question inside a Running or Peek line files as a countdown, so it never reaches him as a question.
# A `?` counts where it ends a question, outside code, a URL or a quotation; the other shapes are asks wherever they
# sit. "I'll fold in anything you flag" asks nothing.
# "Reply with" asks where it opens a clause, or follows an instruction in its clause ("look at the marks and reply with
# a name"): "waiting for the workers to finish and reply with a code" doesn't.
_START = r"(?:^|[.;:,!?–—(]\s*|\b(?:please|just)\s+)"
_LOOK = r"(?:review|look|read|open|check|see|try|watch|go|pick|choose|confirm|approve|decide|settle|answer|say|send|reply)"
HIDDEN_ASK = re.compile(r"\banswers? (?:to )?q\d+\b|\bsay yes\b|\b(?:say|reply) [\"'“‘]"
                        rf"|{_START}(?:or )?reply with\b|{_START}{_LOOK}\b[^.;:?!]{{0,80}}?\b(?:and|or) reply with\b", re.I)
# An answer to type in backticks, with each code span read as one token (hidden_ask), and "answer those two if you have a minute": 15 lines in
# two sessions said these on 2026-12-22 and 12-23 and filed as countdowns. "Answer those two findings, then land" is the
# session's own work.
TYPE_ASK = re.compile(rf"(?:{_START}(?:or )?|{_START}{_LOOK}\b[^.;:?!]{{0,80}}?\b(?:and|or) )(?:reply|say) ‹code›", re.I)
# "Say A or B for the under-load card" sat under a Peek for four hours, six times over, and "say A, B, or C" on
# 12-25. Capitals only, so "pick a or the" asks nothing.
PICK_LETTER = re.compile(rf"(?i:{_START}(?:or )?(?:say|reply|pick|choose|answer))(?: with)? \*{{0,2}}[A-H]\b\*{{0,2}}"
                         r"(?:, \*{0,2}[A-H]\b\*{0,2}){0,6},? or \*{0,2}[A-H]\b")
ANSWER_THOSE = re.compile(rf"{_START}answer (?:those|these|the) (?:two|three|four|five|six|seven|eight|nine|ten|\d{{1,3}})"
                          r"(?: questions?\b|(?=\s*(?:[.;,!)]|$))|(?= (?:if|when|whenever|please)\b)"
                          r"|(?= (?:on|in) (?:the|this|that) (?:[\w'’-]+ ){0,3}page\b))", re.I)
# A code span, opened and closed by the same number of backticks.
CODE_SPAN = re.compile(r"(?<!`)(`{1,3})(?!`)[^\n]{1,400}?(?<!`)\1(?!`)")
HANDS = re.compile(r"\bneeds? your hands\b", re.I)
# What undoes it, read in its own clause: "no builds failed, but account 7 needs your hands" still asks.
NO_HANDS = re.compile(r"\b(?:nothing|nobody|no one|none|neither|not|no|never|hardly|rarely)\b|n['’]t\b", re.I)
CLAUSE = re.compile(r"[.;:,]|\b(?:but|and|while|though|yet)\b", re.I)
# A range of questions is an ask beside a word that asks for them ("pick from Q1 to Q3", "Q2 to Q4 are still open"),
# unless the line says they're settled ("Q1–Q6 are approved"). "The page shows Q1 to Q3" asks nothing.
_QS = r"\bq\d{1,3}\s{0,3}(?:to|-|–|through)\s{0,3}q?\d+\b"
Q_RANGE = re.compile(rf"(?:{_START}{_LOOK}|\b(?:needs?|your|waits? on|waiting on))\b[^.;:,?!]{{0,25}}?{_QS}"
                     rf"|{_QS}[^.;:,?!]{{0,20}}?\b(?:open|unanswered|undecided|pending|yours?|waits?|waiting|needs?)\b"
                     rf"|{_QS},? please\b", re.I)
SETTLED = re.compile(r"\b(?:approved|answered|settled|decided|agreed|accepted|you (?:said|picked|chose))\b", re.I)
QUESTION_MARK = re.compile(r"\?(?=[\"'”’)\]*]*(?:\s|$))")
# A URL stops before the punctuation that ends its sentence, so "open https://example.com/verify?" still asks.
NOT_ASKED = re.compile(r"`[^`]*`|\b\w+://\S*?(?=[?.,;:!)\]\"'”’]*(?:\s|$))|\"[^\"]*\"|“[^”]*”")


def his_hands(words):
    """The match saying something needs his hands, else None. Only the clause's last 120 characters are read back."""
    for m in HANDS.finditer(words):
        if not NO_HANDS.search(CLAUSE.split(words[max(0, m.start() - 120):m.start()])[-1]):
            return m
    return None


def hidden_ask(line, text):
    """The ask a Running or Peek line hides, else None."""
    raw = raw_line(line, text)
    letters = re.sub(r"`([A-Za-z])`", r"\1", raw)  # An option's letter is a word: "pick `A` or `B`".
    words = re.sub(r"`[^`]*`", " ", letters)  # Code asks nothing: "checking the `say yes` fixture".
    # One word for each span: what a span holds never asks, and "answer those two `findings`" keeps its noun.
    spans = CODE_SPAN.sub("‹code›", raw)
    m = TYPE_ASK.search(spans) or HIDDEN_ASK.search(words) or ANSWER_THOSE.search(spans) or PICK_LETTER.search(words) \
        or his_hands(words) \
        or QUESTION_MARK.search(NOT_ASKED.sub(" ", raw)) \
        or (not SETTLED.search(words) and Q_RANGE.search(words))
    return m and m.group(0)




def ending_problem(line, text):
    """Why a closing line misfiles the turn, else None: the section definitions above."""
    low = line.lower()
    tail = "\n".join([l for l in (text or "").splitlines() if l.strip()][-4:]).lower()
    stage = stage_of(line)
    asked = {int(a or b) for a, b in QUESTION.findall(text or "")}
    if stage in RUNS and hidden_ask(line, text):
        return ("hidden question", f"your {stage.split()[-1]} line asks the user something, but it files as a "
                "countdown, so he never sees it as a question. Put the question in a `Quick:` or `Grill:` ending "
                "instead (work you started in the background still wakes you), or decide it yourself and drop the "
                "question. Then end the turn again.")
    if stage in (GRILL, QUICK, REVIEW, PEEK):
        # A long closing line carries its question itself ("Grill: answer Q1, how the window uses its width: A, B...").
        missing = asked_numbers(line) - asked if stage == GRILL and len(line) <= 140 else set()
        # A pointer defers a question only on a line that asks one ("the layout from my last message is live" doesn't).
        if (POINTER.search(POST_REPLY.sub("", low)) and ASKS.search(low)) or missing:
            what = f"Q{min(missing)}" if missing else "a question"
            return ("pointer", f"your ending points at {what} from an earlier message instead of asking it here. The "
                    "user reads only this reply. Restate each open question in this reply, in the round format "
                    "with its recommendation, then end the turn again.")
    if stage == GRILL and len(asked) == 1:
        return ("one question", "this Grill holds one question. A Grill is two or more decisions; one decision, "
                "or one step only his hands can do, ends on `Quick:` with your recommendation in a bullet above "
                "it. End the turn again on `Quick:`.")
    if stage == QUICK and DIY.search(low) and not TRIED.search(low + "\n" + tail):
        steps = "commands, pasting output, or a slash command"
        return ("his step", f"your Quick hands the user a step you can run yourself: {steps}. Do it, then "
                "end the turn again. Ask him only after it failed, and say what failed.")
    if stage == QUICK and FIX_OR_LEAVE.search(low) and fix_picked(text) and not keeps_quick(text):
        return ("fix offered", "your Quick asks whether to make a fix your own reply recommends. The Quick bullet in "
                "~/.claude/CLAUDE.md says a Quick never asks to fix what his question found broken, or to make a "
                "reversible fix with a way back: make the fix, then report it. Make it now, then end the turn again "
                "on the opening that fits. Keep the Quick only if the fix spends money, changes something he sees, or "
                "has to wait on something first, and say which in a bullet above it.")
    if stage == REVIEW and hands_him_the_check(line, text):
        return ("his check", "your Review asks the user to run the check your `Unverified:` line names. Build the "
                "fixture and run it yourself (a two-account send, a UI test that taps, invented data), or say which "
                "part only his hands or accounts can do. Then end the turn again.")
    if stage == DONE:
        if unnegated(DONE_WAIT, low):
            return ("waits", "your Done still waits on something. Done leaves nothing for you to do. If an event "
                    "has to happen first (a Mac waking, a queued build, a deploy), stay on `Running until H:MM:` "
                    "with a waker that checks for it, then end the turn again.")
        if unnegated(OFFER, tail) or (unnegated(HIS_STEP, low) and not re.search(r"\bany ?time\b|\bwhenever\b", low)):
            return ("asks", "your Done still asks the user to look, test or choose. Done means nothing left for "
                    "him and nothing left for you. If he should look or test, end on `Review:`. For one decision, "
                    "end on `Quick:` with your recommendation. If the offer is optional work you'd recommend, do "
                    "it now. Otherwise drop the offer. Then end the turn again.")
    return None


def unseen_look(ws_id, line, text, transcript=None):
    """What a Done leaves for him to look at, which files it as Review (file_event), as words that finish "but", else
    None. The chat shows the agent's own word, so a Done here reads Done in the chat and Review in the sidebar."""
    if stage_of(line) != DONE:
        return None
    if LEFT_UNVERIFIED.search(text or ""):
        return "your reply has an `Unverified:` line, which leaves him something to look at"
    known = load_names(ws_id)
    if known.get("automation") and not known.get("answered"):
        return None  # A report he never wrote to: its page holds nothing.
    up = known.get("page")
    if up and known.get("page_seen") and page_open(ws_id) is False:
        up = False  # He had it open and closed it, but a newer one may have gone up since.
    if not up and transcript and os.path.exists(transcript):
        # The page event's own child may still be running, or lost to this stop, so the state doesn't have it yet.
        pages = shown_pages(transcript, last_owner_prompt(transcript) or 0, artifacts=False)
        up = bool(pages) and pages[-1][0] > (known.get("page_at") or 0)
    return "you published a page here that he hasn't answered or closed yet" if up else None


def nudge_ask(words):
    return (f"Your last line says Done, but \"{words}\" reads as asking the user for an answer, so the sidebar files "
            "this session in Quick while the chat says Done. If you do need an answer, end the turn again on `Quick:` "
            "with the question. If you don't, end on `Done:` without those words. Change nothing else, and don't redo "
            "any work. (session-stage hook)")


def unseen_ask(why):
    return (f"Your last line says Done, but {why}, so the sidebar files this session in Review while the chat says Done. "
            "Done means he has nothing new to look at. End the turn again on `Review:` with what to judge, in one "
            "sentence. If it needs no decision, say so there (`Review: the numbers behind the answer, nothing to "
            "decide.`). Change nothing else, and don't redo any "
            "work. (session-stage hook)")


# A Done that names a defect it left open, with nothing filed or handed off, loses it when he closes the workspace.
# Everything the agent said since his last prompt counts, so a defect named two replies before the Done does too.
LEFT_OPEN = re.compile(r"\bstill open\s*[:—–]\s*(?:[-•]\s*)?(?!(?:nothing|none|no|n/?a)\b)\w|"
                       r"\bhaven'?t (?:yet )?fixed\b|\bi (?:have not|didn'?t|did not) (?:yet )?fix(?:ed)?\b|"
                       r"\bnot fixed yet\b|\bleft (?:it|both|them) alone\b(?! (?:as|like) (?:you )?(?:asked|requested|said)| on purpose)",
                       re.I)
# "I checked the running jobs and left them alone": work that goes on is no defect. Only right after it is named, since
# "I checked the running jobs and found that the header overlaps, but left it alone" is one.
AT_WORK = re.compile(r"\b(?:running|live|queued) (?:jobs?|builds?|tests?|runs?|sessions?|process(?:es)?)"
                     r"(?:,? (?:and|so|but))?(?: i(?:'ve| have)?)?\s+$", re.I)
# Where it went, named after the defect: a PR's number ("Merged PR #412. Still open: …") files nothing.
FILED = re.compile(r"\.scratch/\S|\bissues/\S|\b(?:ran|used|via|with|through)\s+`?gh issue create\b|/issues/\d+|(?<![\w&#])(?<!pr )(?<!pull request )#\d+\b|"
                   r"\bissue #?\d+\b|"
                   r"(?<!not )(?<!n't )(?<!never )(?<!nothing )\bfiled\b(?! nothing)|\bws create\b|"
                   r"\bhanded (?:it |this |that |them |both )?off\b|\bhand-?off (?:to|in)\b|"
                   # Or it closed after all: fixed later in the turn.
                   r"\bnow fixed\b|\b(?:i|i've|i have) (?:now |since |also |then )?fixed\b|"
                   r"\bstill open\s*[:—–]\s*(?:nothing|none)\b|\bnothing (?:is )?(?:still |left )open\b", re.I)


def said_since_prompt(path):
    """The agent's own words since his last prompt, oldest first. It reads as far back as ship_running does, since a
    long build's output can sit between a `Still open:` and the Done."""
    out, lines = [], tail_rows(path, RUNNING_TAIL)
    for l in lines:
        if l is None:
            return []
        if '"tool_result"' in l or ('"assistant"' not in l and '"user"' not in l):
            continue
        try:
            o = json.loads(l)
        except ValueError:
            continue
        if not isinstance(o, dict) or o.get("isSidechain"):
            continue
        c = (o.get("message") or {}).get("content") if isinstance(o.get("message"), dict) else None
        if isinstance(c, list):
            c = "\n".join(p["text"] for p in c
                          if isinstance(p, dict) and p.get("type") == "text" and isinstance(p.get("text"), str))
        if not isinstance(c, str):
            continue
        if o.get("type") == "assistant" and c.strip():
            out.append(c)
        elif o.get("type") == "user" and not o.get("isMeta") and not o.get("isCompactSummary") and owners(c):
            out = []
    return out


def unfiled_problem(ws_id, text, transcript=None):
    """Why a Done can't stand on a defect it left open, as ending_problem's (problem, why), else None."""
    said = said_since_prompt(transcript) if transcript and os.path.exists(transcript) else []
    words = re.sub(r"```.*?```", " ", "\n".join(said + [text or ""]), flags=re.S).replace("*", "")
    found = [m for m in LEFT_OPEN.finditer(words)
             if not (m.group(0).lower().startswith("left ") and AT_WORK.search(words, 0, m.start()))]
    if not found or FILED.search(words, found[-1].start()):
        return None
    m = found[-1]
    return ("unfiled", f"you named a defect you left open (\"{m.group(0).strip()}…\") and no filed issue or handoff, "
            "so it's lost once he closes this workspace. Before you end on Done, file the issue or hand it off: an "
            "issue in the repo's private tracker (its `.scratch/` issues, or `gh issue create` on a private repo, since "
            "anyone can read a public one's) or a session that owns it, "
            "and name it in the reply. Then end the turn again.")




# A Quick that offers "X or Y" with no pick drew "your rec" back in three sessions on 2026-11-25.
# A yes-or-no Quick proposes its yes, so it needs no separate pick.
CHOICE = re.compile(r"\bor\b")
# `Say "good", or tell me which sheet to reprint`: how to answer, not a second option.
# So is `Say "post", or send your edits`. "Build 178 or higher" is one number. Nine Quicks went back over these on 2026-12-27.
ANSWER_OR = re.compile(r"\b(?:say|reply|answer) [\"“][^\"”]{1,30}[\"”](?:(?! or )[^.?!])*, or (?:"
                       r"(?:tell me|say) (?:what|which|who|when|where|why|how)\b|"
                       r"(?:send|give)(?: me)? (?:your|any) (?:edits?|changes?|corrections?|fixes|wording)\b)|"
                       r"\b\d[\d.:,]* or (?:higher|lower|later|newer|older|earlier|above|below|more|fewer|less)\b"
                       r"(?! (?:the|a|an|it|its|that|this|these|those|my|your|our)\b)")  # not "178 or lower the target"
# The same with no quoted answer before it, read once quoted words are out: "…, or tell me which account it shows", "then tell me "got
# it" or what went wrong". Four Quicks went back over these on 2026-12-28.
OR_TELL = re.compile(r", or (?:tell me|say) (?:(?:what|which|who|when|where|why|how)\b|<said>)|"
                     r"\btell me <said> or (?:what|which|who|when|where|why|how)\b")
YES_NO = re.compile(r"\b(yes|no|ok|okay|go|go ahead)\b|\bor not\b")
RECOMMEND = re.compile(r"recommend|\bmy pick\b|\bi'd\b|\bi would\b|\bi lean\b|\bi suggest\b|\bi'll go with\b|"
                       r"\bgo with\b|\bmy rec\b|\brec:|➡️|\bbetter\b|\bbest\b|\bprefer\b|\bdefault\b", re.I)


def held(known, line):
    """The line a stop stands on. A background event (a task notification, a Monitor's event)
    woke the agent and it stopped without an opening, as in "I'm still waiting on builders 02 and
    03": it is still on the run its last Running line named, so that line and its time stand.
    A turn the user started still falls to Quick, and so does a Running line
    older than RUN_HOLD. A Scheduled line stands until its own time, however near or far."""
    if not opened(line) and known.get("woke") and known.get("run_line"):
        ran, at, now = known["run_line"], known.get("run_at", 0), time.time()
        due = due_at(ran, at) if stage_of(ran) == SCHEDULED else None
        if due > now if due else now - at < RUN_HOLD:
            return ran
    return line


def said_from(known, line, now):
    """When the time in `line` counts from. A turn that a wake started may end on the very line the one before it did, and
    "tomorrow" said again after midnight is still the day it was first said for. His own prompt starts afresh."""
    at, same = known.get("run_at"), lambda s: re.sub(r"^(status: )?(running|scheduled)\b", "", (s or "").strip(), flags=re.I)
    if known.get("woke") and at and same(line) == same(known.get("run_line")) and (due_at(line, at) or 0) > now:
        return at
    return now


CHECKIN_EVERY = 6 * 3600
OWNER_AROUND = 30 * 60
DONE_OVERRUN = 3600
RUNNING_UNTIL = re.compile(r"^(status: )?(running|peek) until\b")
ASLEEP_OR_RUNS = re.compile(r"^(?:status: )?(?:running|scheduled)(?= until\b)", re.I)
# A Review that names the agent's own next check isn't finished work: "Review: this check-in; slice 7 is still
# building, and I'll next check at 8:20.". "I'll check back when you reply" names no time.
NEXT_CHECK = re.compile(rf"\bi(?:['’]ll| will)?(?: (?:next|then|also))? (?:check|confirm|act)\b[^.;]*?"
                        rf"\b(?:at|by|around) ~?({_HM})(?:\s?([ap])\.?m\b)?", re.I)
# A Review that turns on his answer waits on him, whatever time it names: "I'll act at 8:20 if you approve", "pending
# your sign-off". An offer doesn't: "the log is there if you want an early look" (Codex on this change).
TURNS_ON_HIM = re.compile(
    r"\?|\b(?:please|approve|pending you(?:r)?|(?:waits?|waiting) (?:on|for) you(?:r)?"
    r"|(?:if|when|once|after|until|unless|whether) (?:your?\b(?!(?:['’]d)? (?:want|like|prefer|need|care|feel)\b(?! me\b))(?!['’]re (?:curious|interested)\b))"
    r"|(?:say|reply|answer) (?!to\b)|tell me|let me know"
    r"|your (?:yes|go|ok|okay|call|answer|reply|decision|sign-?off|approval|permission|confirmation|choice|pick|word))\b", re.I)


def as_peek(line, said=None, held=False):
    """A Review line that names the agent's next check, as the Peek line it should have been, while that time is
    still ahead; any other line as it is. `said` is when the line was said, if not now. The time is written in
    24 hours when the line gave AM or PM (10, 11 and 12 keep theirs), with its day; the rest of the line stays. With `held` (a check-in
    holds the workspace for his look), a "Running until" or "Scheduled until" line is that Peek too: its work still runs, and Peek names
    what to look at."""
    if held and ASLEEP_OR_RUNS.search(line or "") and stage_of(line) in (RUN, SCHEDULED):
        return ASLEEP_OR_RUNS.sub("Peek", line)
    m = NEXT_CHECK.search(line or "") if stage_of(line or "") == REVIEW else None
    if not m or TURNS_ON_HIM.search(line):
        return line
    clock, half = m.groups()
    try:  # "at 8:33 AM tomorrow" and "Thursday at 8:33 PM" keep their day beside the clock, where it counts.
        got = duetime_py().at(line, m.start(1)) or {}
    except Exception as e:  # A hook must never break the session.
        log(f"duetime.py: {type(e).__name__}: {e}")
        got = {}
    day, half = got.get("day"), half or got.get("half")
    if half:
        hour, minute = clock.split(":")
        hour = int(hour) % 12 + (12 if half.lower() == "p" else 0)
        # "12:00" alone could be midnight, and "10:00" tonight.
        clock = f"{hour}:{minute} {half.upper()}M" if hour in (10, 11, 12) else f"{hour:02d}:{minute}"
    if day:
        clock += " " + (day if day in ("today", "tomorrow") else day.title())
    peek = f"Peek until {clock}: {re.sub(r'^review:?[ ]*', '', line, flags=re.I)}"
    # Past it, the session has likely stopped, and a late countdown would say it still works.
    return peek if (due_at(peek, said or time.time()) or 0) > time.time() else line


def mark_time(path):
    try:
        return os.path.getmtime(path)
    except OSError:
        return None


def touch(path, when):
    with open(path, "a"):
        pass
    os.utime(path, (when, when))


def note_owner(ws_id, when):
    """His own prompt to ws_id at `when`: the workspace's check-in clock, and that he's around."""
    owner_wrote_at(ws_id, when)
    touch(os.path.join(STATE, "owner.last"), when)


def owner_wrote_at(ws_id, when):
    """Moves `.owner` forward to `when`, never back: the time a move brings can cross a prompt of his in the new
    workspace. The lock is this file's own, held for a stat and a touch, so a prompt never waits on ParaDev."""
    path = os.path.join(STATE, ws_id + ".owner")
    with open(path + ".lock", "a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        if when > (mark_time(path) or 0):
            touch(path, when)


def owner_around(now):
    """Whether he wrote to any workspace this Mac's hook sees in the last OWNER_AROUND."""
    last = mark_time(os.path.join(STATE, "owner.last"))
    return last is not None and now - last < OWNER_AROUND


def last_owner_prompt(transcript):
    """The epoch time of his last own prompt in a transcript, else the session's first row's
    time (a session another agent started counts from its start), else None."""
    last = first = None
    with open(transcript, "rb") as f:
        lines = f
        for raw in lines:
            if first is None and b'"timestamp"' in raw:
                try:
                    first = stamp_of(json.loads(raw).get("timestamp"))
                except ValueError:
                    pass
            if b'"type":"user"' not in raw or b'"tool_result"' in raw:
                continue
            try:
                o = json.loads(raw)
            except ValueError:
                continue
            if o.get("isMeta") or o.get("isCompactSummary"):
                continue
            c = (o.get("message") or {}).get("content")
            if isinstance(c, list):
                c = "\n".join(p.get("text", "") for p in c if isinstance(p, dict) and p.get("type") == "text")
            if isinstance(c, str) and owner_wrote(c):
                last = stamp_of(o.get("timestamp")) or last
    return last or first


def owner_time(ws_id, transcript=None):
    """When he last wrote to this workspace. A workspace from before 2026-12-11 has no
    `.owner` mark, so its transcript is read once and the answer kept as the mark."""
    path = os.path.join(STATE, ws_id + ".owner")
    t = mark_time(path)
    if t is None and transcript and os.path.exists(transcript):
        t = last_owner_prompt(transcript)
        if t:
            touch(path, t)
    return t


def checkin_mark(ws_id):
    """The last check-in: {"at": epoch, "pending": True until the stop that answers it}."""
    try:
        with open(os.path.join(STATE, ws_id + ".checkin")) as f:
            return json.load(f)
    except (FileNotFoundError, ValueError):
        return {}


def save_checkin(ws_id, mark):
    path = os.path.join(STATE, ws_id + ".checkin")
    tmp = f"{path}.tmp.{os.getpid()}"
    with open(tmp, "w") as f:
        json.dump(mark, f)
    os.replace(tmp, path)


def next_at(clock, now):
    """The next time a clock ("11:00", "17:30") comes round after `now`."""
    m = CLOCK.search(clock or "")
    if not m:
        return None
    hour, minute = int(m.group(1)), int(m.group(2))
    t = time.localtime(now)
    options = [hour] if hour > 12 or m.group(1).startswith("0") else [hour % 12, hour % 12 + 12]
    ahead = min((o * 60 + minute - t.tm_hour * 60 - t.tm_min) % 1440 for o in options)
    return now + ahead * 60 - t.tm_sec


def track_done(st, ws_id, line, now):
    """Keeps the earliest "done ~H:MM" this run gave, read as its next occurrence when first given:
    a later line that repeats "done ~11:00" at 12:05 still means the 11:00 that passed. A run starts
    at his prompt or the last check-in."""
    m = DONE_AT.search(line or "")
    if not m:
        return
    start = max(owner_time(ws_id) or 0, checkin_mark(ws_id).get("at", 0))
    clock = m.group(1)
    # "done ~20:00 tomorrow" means tomorrow's, not tonight's.
    tomorrow = re.match(r"\s*(?:[ap]\.?m\.?)?\s*,?\s*tomorrow\b", line[m.end():], re.I)
    first = due_at(line[m.start(1):], now) if tomorrow else next_at(clock, now)
    if st.get("done_given", 0) < start or not st.get("done_first"):
        st.update(done_first=first, done_clock=clock, done_last=clock, done_given=now)
    elif clock != st.get("done_last") or first < st["done_first"]:  # or the same clock, moved up from tomorrow
        # The check-in counts from the earliest finish, so its notice names that one, and the
        # later one it slipped to.
        if first < st["done_first"]:
            st.update(done_first=first, done_clock=clock)
        st["done_last"] = clock


def checkin_reason(ws_id, known, line, transcript, now):
    """Why a Running stop gets a check-in now, else None."""
    if known.get("automation") or not RUNNING_UNTIL.search((line or "").lower()) or not owner_around(now):
        return None
    owner = owner_time(ws_id, transcript)
    if held_for_look(ws_id):
        return None  # The last one still waits on him, in Peek.
    last = checkin_mark(ws_id).get("at")
    if last and now < max(owner or 0, last) + CHECKIN_EVERY:
        return None  # Once per window.
    if owner and now - owner >= CHECKIN_EVERY:
        return f"the user last wrote to this session {span((now - owner) / 60)} ago"
    done = known.get("done_first")
    if done and known.get("done_given", 0) >= max(owner or 0, last or 0) and now - done > DONE_OVERRUN:
        first, last = known.get("done_clock"), known.get("done_last")
        moved = f" (since moved to ~{last})" if last and last != first else ""
        return f"the first finish you gave, done ~{first}, passed {span((now - done) / 60)} ago{moved}"
    return None


def waker_words():
    """What wakes this agent by a time it names."""
    return "a background command or Monitor that wakes you by then"


def waker_name():
    return "waker"


def checkin_ask(why, now_text):
    return (f"Check-in: {why}, and he's at his desk now. Post a short check-in in four lines: what "
            "shipped, what's left, the new ETA, and anything you need from him. While any work still runs, end this "
            f"turn on `Peek until H:MM:` (or `Peek until H:MM, done ~H:MM:`), with your {waker_name()} "
            "running, and keep working after it: the check-in only reports and never pauses the work. If you need an "
            "answer from him, end on `Quick:` or `Grill:` instead, since a Peek line never shows him a question. End on "
            "`Review:` only when nothing is left to do, since he closes a workspace from Review. Until he replies, "
            "end every turn the same way: say what's new and where things stand now, and never point to an earlier "
            "message, since it has scrolled out of view. After his "
            "reply, go back to `Running until H:MM:`. "
            f"It is {now_text} now. Don't redo any work. (session-stage hook)")


def held_ask(where, now_text):
    return (f"He hasn't answered your check-in yet, so the sidebar keeps this workspace in {where}, and "
            "your last line has to tell him what to look at. End the turn again with a last line that starts "
            "`Review:` and says what's new and where things stand now, or what's ready for him; never point to an "
            f"earlier message. Use `Peek until H:MM:` with your {waker_name()} while any work runs, and `Review:` once "
            f"nothing is left. After his reply, go back to `Running until H:MM:`. It is {now_text} now. Don't redo any work. "
            "(session-stage hook)")


def held_for_look(ws_id):
    """Whether a check-in still holds the workspace in Peek or Review: he hasn't written since it was answered."""
    since = checkin_mark(ws_id).get("review") if "checkin" in RULES else None
    return bool(since) and (owner_time(ws_id) or 0) < since


def answer_checkin(ws_id, line, when):
    """At the stop after a check-in fired: one that ends on Peek or Review holds the workspace there
    from `when` until his next prompt (the mark's "review"). Clears "pending" either way."""
    mark = checkin_mark(ws_id)
    if not mark.get("pending"):
        return
    mark["pending"] = False
    if stage_of(line) in (PEEK, REVIEW) and when - mark.get("at", 0) < SEND_BACK_GAP:
        mark["review"] = when
    save_checkin(ws_id, mark)




# "Done: compact, then say build wave" still waits on his nudge, but "Done: answer it in the other workspace"
# leaves nothing here for him, and neither does an optional ask: "Done: closable. To get a firm number later, say
# measure". Only an ask: "then say X", "or reply Y". A bare noun ("its log showed the reply on
# one line") put a Done in Quick, and so did a description: "agents now have to say Review",
# "the new way to answer", "agents read past misheard words and say how". So "to say" counts
# only when it's him who has to, and "and say" not after who says it.
DONE_NUDGE = re.compile(
    r"(?:^|[:,;.]\s*|\b(?:then|or|just|please)\s+)(?:say|reply|tell me|answer)\b|"
    r"\band\s+tell me\b|"
    # "sign in and answer Q2" asks. "The agents check it and say Review" doesn't: its clause opens on who does it, a word
    # like "the" or a plural, which an instruction almost never ends as ("press", "focus" and the like aside).
    r"(?:^\W*done\b\W*|[:,;.]\s*)(?=\w)(?!(?:the|an?|it|its|they|their|we|i|he|she|each|every|all|both|this|that|these|those|new|"
    r"now the|(?!focus\b|discuss\b)\w+(?<!s)s)\s)[^,;:.]*?\band\s+(?:say|reply|answer)\b|"
    r"\byou(?:'ll|'d|\s+(?:will|would|do|may|might|can|should))?\s+(?:(?:just|only|still|then|also)\s+)?"
    r"(?:(?:have|need|get|want)\s+)?to\s+(?:say|reply|tell me|answer)\b|"
    r"\b(?:left(?:\s+for you)?(?:\s+is)?|remember)\s+to\s+(?:say|reply|tell me|answer)\b")
NOT_HERE = re.compile(r"\b(workspace|session|closable|later|anytime|whenever|if you (want|like|'d like))\b")


def done_nudge(line):
    """The words of a Done that ask him to say something, else None. A quoted title or command asks nothing."""
    low = line.lower().replace("’", "'")
    asks = DONE_NUDGE.search(NOT_ASKED.sub("‹quote›", low))
    return asks.group(0).strip(" :,;.") if asks and not NOT_HERE.search(low) else None


def stage_of(line):
    low = line.lower()
    for pattern, folder in OPENINGS:
        if pattern.search(low):
            return QUICK if folder == DONE and done_nudge(line) else folder
    # An agent that skipped the opening has still stopped for the user.
    return QUICK


def cli(*args, once=False):
    """The CLI's answer. RuntimeError means it refused, so nothing was written. TimeoutExpired means a write may have
    landed, also when the second try was refused. With `once` there's no second try: the caller reads again first."""
    late = None
    try:
        out = subprocess.run([PARADEV, *args, "--json"], capture_output=True, text=True, timeout=30)
    except subprocess.TimeoutExpired as e:  # A loaded Mac can stall the CLI; try once more.
        if once:
            raise
        late = e
        out = subprocess.run([PARADEV, *args, "--json"], capture_output=True, text=True, timeout=60)
    if out.returncode:
        refused = RuntimeError(out.stderr.strip()[:300])
        if late:
            raise late from refused
        raise refused
    return json.loads(out.stdout) if out.stdout.strip() else None


def mark_of(name, tool_input):
    """A waiting tool's key. Dialogs whose input changes once he answers (AskUserQuestion
    gains the answers, a plan's approval its mode) and MCP elicitations match by name alone."""
    by_name = name in ("AskUserQuestion", "ExitPlanMode") or name.startswith("Elicitation:")
    return json.dumps([name, None if by_name else tool_input], sort_keys=True), by_name


REFUSER = os.path.join(os.path.dirname(os.path.abspath(__file__)), "answer-removal-check.py")


def refused_for_him(event):
    """Whether the removal check's hook refuses this ask itself, by its own rule (answer-removal-check.py answer), so no
    dialog waits on the user. Both hooks hear the same PermissionRequest at once, and a refused call fires no
    PostToolUse: this filed a working session under Quick for 12 minutes (2026-12-27)."""
    if event.get("hook_event_name") != "PermissionRequest":
        return False
    import importlib.util
    try:
        spec = importlib.util.spec_from_file_location("removal_check", REFUSER)
        refuser = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(refuser)
        return refuser.answer(event) is not None
    except Exception:  # Not on this Mac, or broken: the dialog waits on him.
        return False


def resolved(waiting, transcript):
    """The marks whose tool has a result in the session's transcript or its subagents'.
    A refused call never fires PostToolUse, so this is what clears it."""
    if not waiting or not transcript:
        return set()
    paths = [transcript] + glob.glob(os.path.join(transcript[:-len(".jsonl")], "subagents", "*.jsonl"))
    uses, done = {}, set()
    for path in paths:
        try:
            # The whole file: a 3 MB tail missed calls made early in a long session, and their
            # marks pinned the workspace in Quick for good.
            with open(path, "rb") as f:
                raw = [l for l in f.read().decode(errors="ignore").splitlines() if '"tool_' in l]
        except OSError:
            continue
        for line in raw:
            try:
                entry = json.loads(line)
                # Only the conversation's own rows. An api-request-blob repeats each call under
                # the same id with its input in wire form, and overwrote the real key, so no
                # mark ever matched.
                if entry.get("type") not in ("assistant", "user"):
                    continue
                parts = entry.get("message", {}).get("content") or []
            except (ValueError, AttributeError):
                continue
            for part in parts if isinstance(parts, list) else []:
                if not isinstance(part, dict):
                    continue
                if part.get("type") == "tool_use":
                    uses[part.get("id")] = mark_of(part.get("name") or "", part.get("input"))[0]
                elif part.get("type") == "tool_result":
                    done.add(part.get("tool_use_id"))
    finished = {k for i, k in uses.items() if i in done}
    pending = {k for i, k in uses.items() if i not in done}

    def same(mark, keys):
        # A repo's PreToolUse hook can prefix a Bash command, so the hook sees a longer command than the
        # transcript records.
        if mark in keys:
            return True
        name, inp = json.loads(mark)
        cmd = name == "Bash" and isinstance(inp, dict) and inp.get("command")
        if not cmd:
            return False
        for k in keys:
            n, i = json.loads(k)
            if n == "Bash" and isinstance(i, dict) and i.get("command") and cmd.endswith(i["command"]):
                return True
        return False

    return {w for w in waiting if same(w, finished) and not same(w, pending)}


def page_open(ws_id):
    """Whether a page shows in the workspace's right sidebar; this copy can't say, so a published page holds
    Review until the user replies."""
    return None


def pages_open(ws_ids):
    return {}


SLUG = re.compile(r'"slug"\s*:\s*"([\w-]+)"|/page/([\w-]+)')




# Agents often published a page and never opened it, so he never saw it.
def open_page(ws_id, response):
    """Show the page just published in the workspace's sidebar."""
    text = response if isinstance(response, str) else json.dumps(response or {})
    m = SLUG.search(text.replace('\\"', '"'))
    slug = m and (m.group(1) or m.group(2))
    if not slug:  # Output we can't read: take the workspace's newest page.
        res = cli("pages", "list", "--workspace", ws_id, "--limit", "200") or {}
        items = res.get("items", res) if isinstance(res, dict) else res
        # Published last: ParaDev moves updatedAt on pages nobody published.
        items = sorted((p for p in items or [] if p.get("publishedAt", "") is not None), key=lambda p: p.get("publishedAt") or p.get("createdAt") or "", reverse=True)
        slug = items[0].get("slug") if items else None
    else:  # A command that only mentions publishing, such as a test run, can print a made-up page: its tab was dead.
        try:
            cli("pages", "get", slug)
        except RuntimeError as e:
            if "page not found" in str(e).lower():
                log(f"{ws_id[:8]} page not opened: ParaDev has no {slug}")
                return
        except (subprocess.TimeoutExpired, OSError, ValueError):
            pass  # Nobody can tell, so it opens as before.
    if not slug:
        return
    cli("panes", "open", "pages", "--workspace", ws_id, "--slug", slug)
    log(f"{ws_id[:8]} page opened: {slug}")


# A Verify page is due after UI edits. Files under tests, docs, pages and scratch folders aren't UI, nor a report's working files in a .raw
# folder, nor any page the session
# publishes: a file in a folder it ran `pages publish` on is that page, not app UI.
UI_FILE = re.compile(r"\.(swift|tsx|jsx|css|scss|html)$")
NOT_UI = re.compile(r"(/|^)(tests?|Tests|UITests|__tests__|docs|\.pages|\.scratch|scratchpad|"
                    r"\.claude|guides|tmp|\.raw)(/|$)|\.(test|spec)\.|Tests?\.swift$|^/(private/)?tmp/")
VERIFY = re.compile(r"\bverify\b", re.I)


# A heredoc's body is a file or a program's input, not commands, unless a shell reads it: a test written with
# `cat > x.py <<'PY'` that quotes the publish command publishes nothing.
HEREDOC = re.compile(r"^(.*)(?<!<)<<-?[ \t]*(['\"]?)(\w+)\2(.*)\n((?:.*\n)*?)[ \t]*\3[ \t]*$", re.M)
SHELL_READS = re.compile(r"(?:^|[\s/;&|(])(?:sh|bash|zsh|ssh)(?=\s|$)")


def commands_only(command):
    """A Bash command without the bodies of its heredocs that no shell runs."""
    return HEREDOC.sub(lambda m: m.group(0) if SHELL_READS.search(m.group(1)) else m.group(1) + m.group(4), command) \
        if "<<" in command else command


def verify_due(transcript):
    """The newest UI file edit (time, path) in the session or its subagents with no Verify page
    published after it, or None."""
    edit, page, _ = verify_scan(transcript)
    return edit if edit and edit[0] > page else None


def verify_scan(transcript):
    """(newest UI edit as (time, path) or None, time of the last Verify publish, that page's path)."""
    paths = [transcript] + [p for p in glob.glob(os.path.join(transcript[:-len(".jsonl")], "subagents", "*.jsonl"))
                            if time.time() - os.path.getmtime(p) < 2 * 86400]
    edits, published, page, where = [], set(), "", None
    asked = []  # (when, tool id, command, its folder, whether it's a Verify page) of each publish
    answers = {}  # tool id: (when, its answer)
    for path in paths:
        try:
            with open(path, "rb") as f:
                f.seek(0, 2)
                f.seek(max(0, f.tell() - 3_000_000))
                raw = f.read().decode(errors="ignore").splitlines()
        except OSError:
            continue
        for row in raw:
            if '"tool_use"' not in row:
                continue
            try:
                entry = json.loads(row)
            except ValueError:
                continue
            ts, cwd = entry.get("timestamp") or "", entry.get("cwd") or ""
            for part in (entry.get("message") or {}).get("content") or []:
                if not isinstance(part, dict) or part.get("type") != "tool_use":
                    continue
                args = part.get("input") or {}
                command = commands_only(str(args.get("command") or ""))
                if part.get("name") in ("Edit", "Write", "MultiEdit", "NotebookEdit"):
                    fp = str(args.get("file_path") or "")
                    if UI_FILE.search(fp) and not NOT_UI.search(fp):
                        edits.append((ts, fp))
                elif part.get("name") == "Bash" and PAGE.search(command):
                    target = publish_target(command, cwd)
                    if target:
                        published.add(target)
                    asked.append((ts, part.get("id"), str(args.get("command")), target, verify_page(command, cwd)))
    for ts, use, command, target, verify in asked:
        if verify and ts > page:
            page, where = ts, target
    in_page = lambda fp: any(os.path.normpath(fp) == p or os.path.normpath(fp).startswith(p.rstrip("/") + "/") for p in published)
    edit = max((e for e in edits if not in_page(e[1])), default=None)
    return edit, page, where


# A question about how something looks or moves comes with a mock in the same turn, however scrappy.
# The pages guide said so since 2026-11-24, but a session reads it only
# once it's building a page. A question that names a look and a thing on screen, and a third of either, asks about
# appearance (two size words alone can be about a database); a Grill or Quick that asks one and published no page since his last prompt,
# or since the session's last other ask about a look (a changed recommendation; reflect 2026-12-19), goes back once.
# Measured on 30 days of this Mac's endings: it flags 6.7% of Grill and Quick endings that had no page,
# and nearly half of those after which he asked for a mock or to be shown.
LOOK = re.compile(
    r"\b(?:look(?:s|ed)? (?:like|right|off|better|worse|cleaner|busy|cramped|heavy|light)|how (?:it|they|this|that|the \w+) "
    r"(?:looks?|reads?|moves?)|appearance|visual(?:ly|s)?|mock(?:-?ups?|s)?|layouts?|laid out|colou?r(?:s|ed)?|(?<!command )palette|hue|"
    r"tint(?:ed)?|fonts?|typeface|typography|bold|italic|spacing|padding|margins?|align(?:ed|ment)?|centered|"
    r"glyphs?|animat(?:e|es|ed|ion|ions|ing)|motion|easing|fade[sd]?(?: in| out)?|slides? (?:in|out|up|down)|gradients?|"
    r"shadows?|opacity|translucen(?:t|cy)|blur(?:red)?|render(?:s|ed|ing)?|shader|pixels?|\d+(?:\.\d+)?\s?(?:px|pt)|"
    r"wid(?:th|er)|narrow(?:er)?|taller|bigger|smaller|sizes?|dark mode|light mode|themes?|contrast|borders?|"
    r"rounded|corner radius|denser|cramped|(?<!-)style[sd]?|styling|sketch(?:es)?|lighter|darker|softer|sharper|"
    r"blue|white|black|gr[ae]y|amber|orange|red|green|purple|pink|yellow|solid|glassy?|frosted|bouncy|springy?|pops? in|"
    r"peek(?:s|ing)?|dim(?:med)?|bright(?:er)?|quiet(?:er)?|subtle|full (?:width|height)|outline[sd]?|highlight(?:ed)?|"
    r"drift(?:s|ing)?)\b", re.I)
SCREEN_THING = re.compile(
    r"\b(?:icons?|badges?|pills?|chips?|sidebar|menu ?bar|popover|tooltip|toolbar|navbar|buttons?|header|cards?|tiles?|"
    r"thumbnails?|sparklines?|charts?|rows?|columns?|panel|pane|sheet|banner|hero|sky|dock|ring|disc|bubbles?|"
    r"dots?|bars?|screen|window|page|box|stack|stepper|strip|rail|modal|dialog|label|caption|avatar|faces?|logo|"
    r"arrow|grid|composer|tabs?|menu)\b", re.I)
NO_MOCK = re.compile(r"(?m)^\W*No mock:[ \t]*\w")


def visual_ask(text):
    """(the first line of the first question in a Grill or Quick reply that asks how something looks, every such
    question with its recommendation, whitespace folded and code kept, as one key), else None. The questions are the
    reply's ❓ blocks up to their ➡️ recommendation, else its last line. Code and paths don't count as a look."""
    raw = re.sub(r"```.*?```", " ", text or "", flags=re.S)
    lines = [l for l in raw.splitlines() if l.strip()]
    if not lines:
        return None
    blocks = [b for b in re.split(r"(?=❓)", raw) if b.startswith("❓")] or [lines[-1]]
    first, keys = None, []
    for block in blocks:
        q, _, rec = block.partition("➡️")
        plain = re.sub(r"```.*?```|`[^`\n]*`", " ", q, flags=re.S)
        looks = {m.group(0).lower() for m in LOOK.finditer(plain)}
        things = {m.group(0).lower() for m in SCREEN_THING.finditer(plain)}
        if looks and things and len(looks) + len(things) >= 3:
            first = first or plain.strip().splitlines()[0][:120]
            # The recommendation is its first paragraph: the footer and a stage line after it aren't the ask.
            rec = "\n".join(l for l in rec.strip().split("\n\n")[0].splitlines()
                            if not any(p.search(l.strip().lower()) for p, _ in OPENINGS))
            keys.append(" ".join((q + "➡️" + rec if rec else q).split()))
    return (first, "\n".join(keys)) if first else None


def visual_question(text):
    """The first line of the first question in a Grill or Quick reply that asks how something looks, else None."""
    ask = visual_ask(text)
    return ask and ask[0]


def last_visual_ask(transcript, since, block):
    """When the session last ended a turn on a Grill or Quick that asked how something looks, other than `block`
    itself restated, at or after `since`, else None (mock check 01): a recommendation that
    changes after the only mock needs a new one."""
    last = None
    with open(transcript, "rb") as f:
        for raw in f:
            if b'"assistant"' not in raw or b'"text"' not in raw:
                continue
            try:
                entry = json.loads(raw)
            except ValueError:
                continue
            when = stamp_of(entry.get("timestamp")) or 0
            if when < since:
                continue
            for part in (entry.get("message") or {}).get("content") or []:
                if not isinstance(part, dict) or part.get("type") != "text":
                    continue
                lines = [l for l in (part.get("text") or "").splitlines() if l.strip()]
                if not lines or stage_of(lines[-1].strip()) not in (GRILL, QUICK):
                    continue
                ask = visual_ask(part["text"])
                if ask and ask[1] != block:
                    last = max(last or 0, when)
    return last


def shown_pages(transcript, since, artifacts=True, proof=None):
    """Each page or artifact the session or a subagent published at or after `since` (epoch seconds), as (time, its
    folder or file, None for an artifact, its title or ""), oldest first. Only one whose tool result isn't an error counts:
    a publish still pending or one that failed shows him nothing. It reads whole files: a long turn's output can push
    the publish out of any tail. proof(what the command printed, when it began, when it ended): only the private pages it's
    true of."""
    out = []
    paths = [transcript] + glob.glob(os.path.join(transcript[:-len(".jsonl")], "subagents", "*.jsonl"))
    for path in paths:
        published, done, commands = {}, {}, {}
        try:
            if os.path.getmtime(path) < since:
                continue
            with open(path, "rb") as f:
                for raw in f:
                    if b'"tool_use"' not in raw and b'"tool_result"' not in raw:
                        continue
                    try:
                        entry = json.loads(raw)
                    except ValueError:
                        continue
                    for part in (entry.get("message") or {}).get("content") or []:
                        if not isinstance(part, dict):
                            continue
                        if part.get("type") == "tool_result" and not part.get("is_error"):
                            done[part.get("tool_use_id")] = (stamp_of(entry.get("timestamp")), part.get("content")) \
                                if part.get("tool_use_id") in commands else None
                        if part.get("type") != "tool_use" or (stamp_of(entry.get("timestamp")) or 0) < since:
                            continue
                        args = part.get("input") or {}
                        command = commands_only(str(args.get("command") or ""))
                        # A Plan page shows progress, not the options a visual question asks about.
                        if (part.get("name") == "Bash" and PAGE.search(PLAN_PAGE.sub("", command))) or \
                                (artifacts and part.get("name") == "Artifact" and args.get("action", "publish") == "publish"):
                            title = re.search(r"--title[ =]+(['\"])(.*?)\1", command)
                            published[part.get("id")] = (
                                stamp_of(entry.get("timestamp")) or 0,
                                publish_target(command, entry.get("cwd") or "") if command else None,
                                title.group(2) if title else "")
                            if part.get("name") == "Bash":
                                commands[part.get("id")] = command
        except OSError:
            continue
        out += [page for i, page in published.items() if i in done]
    return sorted(out, key=lambda page: page[0])


def mock_shown(transcript, since, artifacts=True):
    """Whether a page or an artifact went up at or after `since`."""
    return bool(shown_pages(transcript, since, artifacts))


def mock_due(text, transcript):
    """(the time a mock must follow, the visual question) when this Grill or Quick asks how something looks and no page
    went up since his last prompt or since the session's last other ask on how something looks, else None."""
    if NO_MOCK.search(re.sub(r"```.*?```", " ", text or "", flags=re.S)):
        return None
    ask = visual_ask(text)
    if not ask:
        return None
    since = last_owner_prompt(transcript) or 0
    since = max(since, last_visual_ask(transcript, since, ask[1]) or 0)
    return None if mock_shown(transcript, since) else (since, ask[0])












# A Running time needs a timer that wakes the agent by then, and the work itself (a land, a
# deploy, a `heavy` run) is never one, since a hung run never ends. A timer is a background Bash that waits on the clock, a Monitor, a cron job, or a
# ScheduleWakeup, still running: no completion notice and no TaskStop for it yet.
TIMER = re.compile(r"date \+%s|^\s*sleep\s+(?:\d|\$\(\()|\$\(date \+%H:?%M\)[\"']? (?:-g[et]|=)")
# The same loop kept in a script file, which would read as no timer.
# A script that times its work, or stops working at a deadline, reads the clock too, so the loop on it has to sleep.
TIMER_FILE = re.compile(r"(?:^|[;&\n])\s*(?:(?:/bin/)?(?:zsh|bash|sh)\s+)?([\"']?)((?:/|~/|\$)[^\s\"';&|<>]*\.sh)\1(?=[\s;&|<>]|$)")
TIMER_LOOP = re.compile(r"\b(?:until|while)\b[^\n]*?\$\(date \+%s\)")


# A comment or a quoted string, whichever starts first: a "#1" in quotes is no comment, and "don't" in a comment opens no quote.
SH_ASIDE = re.compile(r"""(?:^|(?<=[\s;&|]))\#[^\n]*|'[^']*'|"(?:\\.|[^"\\])*\"""", re.M | re.S)


def sh_words(script):
    """The script with its comments gone and nothing in quotes that could read as a word of the shell's, but the clock."""
    return SH_ASIDE.sub(lambda m: "" if m.group().startswith("#") else "$(date +%s)" if "$(date +%s)" in m.group() else "_", script)


def clock_loop(script):
    """Whether a script has a loop on the clock that sleeps, before the `done` that ends that loop. Loops inside it, over
    builders or Macs, end with their own (2026-12-30: four such timers read as none)."""
    script = sh_words(script)
    for loop in TIMER_LOOP.finditer(script):
        depth, begun = 0, False
        for part in re.split(r"[;&|\n]", script[loop.end():]):
            word = part.strip()
            while re.match(r"(?:do|then|else)(?=\s|$)", word):
                depth += word.startswith("do")
                begun = begun or depth > 0
                word = re.sub(r"^\w+\s*", "", word)
            if not begun:
                continue  # still in the loop's condition, which can take several lines
            if re.match(r"sleep\s", word):
                return True
            depth -= bool(re.match(r"done(?![\w-])", word))
            if depth <= 0:
                break
    return False


BG_ID = re.compile(r"background with ID: (\w+)|moved to the background \(ID: (\w+)\)")
BASH_BG = re.compile(r"\s*Command (?:running in background with ID: (\w+)|[^\n]*?moved to the background \(ID: (\w+)\))")
CRON_BG = re.compile(r"\bScheduled (recurring|one-shot|one-time) (?:job|task) (\w+)")
CRON_ENDS = re.compile(r"\bAuto-expires after (\d+) days?\b")
FIRED = re.compile(r'"scheduledTaskId":\s*"(\w+)"')
AGENT_BG = re.compile(r"Async agent launched successfully\.[^\n]*\nagentId: (\w+)")
# One notice can name several tasks, as after a killed session: reading only the first kept a dead land "running" for a
# day and sent two Reviews back. Each id looks ahead to its own notice's status.
ENDED = re.compile(r"<task-id>(\w+)</task-id>(?=(?:(?!</task-notification>).)*?<status>(?:completed|failed|killed|stopped)</status>)")




# How far back running_tasks reads. At 5 MB it lost a land started 2 hours earlier, 15.6 MB back: a busy
# session writes about 5 MB an hour.
RUNNING_TAIL = 100_000_000


def tail_rows(path, size):
    """The rows in the file's last `size` bytes, read one at a time so a long transcript never sits in memory whole.
    A lone None when the file can't be read."""
    try:
        with open(path, "rb") as f:
            f.seek(0, 2)
            f.seek(max(0, f.tell() - size))
            for row in f:
                yield row.decode(errors="ignore")
    except OSError:
        yield None


def task_said(text):
    """A Bash result's own sentence, taken out of the JSON the harness can wrap it in (seen 2026-12-23)."""
    if text.lstrip().startswith("{"):
        try:
            said = json.loads(text)
        except (ValueError, RecursionError):  # Output of its own, nested past the decoder's limit.
            return text
        if said.get("resultType") == "task":
            return str(said.get("statusMessage") or "")
    return text


def running_tasks(transcript, ids=False):
    """What the session started in the background and hasn't ended, from the transcript's tail: a (tool, command)
    pair for each, ("Cron", "") for each cron job it still has, and ("ScheduleWakeup", "") once it scheduled one. None when
    the transcript can't be read. With ids, a (tool, command, task id) triple for each, and ("ScheduleWakeup", "", "")."""
    started, ended, wakeup = {}, set(), False  # tool_use id -> [tool, command, task id (None until its result names one)]
    lists = set()  # CronList calls
    for row in tail_rows(transcript, RUNNING_TAIL):
        if row is None:
            return None
        ended.update(ENDED.findall(row))
        ended.update("once " + job for job in FIRED.findall(row))
        if '"tool_use"' not in row and '"tool_result"' not in row:
            continue
        try:
            entry = json.loads(row)
        except ValueError:
            continue
        # Only the conversation's own rows. An api-request-blob repeats a call under the same id, and one written
        # after the call's result reset its task id, so a live waker read as a foreground command (2026-12-14: a
        # Peek with its timer 20 seconds old went back for "no timer").
        if entry.get("type") not in ("assistant", "user"):
            continue
        for part in (entry.get("message") or {}).get("content") or []:
            if not isinstance(part, dict):
                continue
            if part.get("type") == "tool_use":
                name, inp = part.get("name"), part.get("input") or {}
                if name == "ScheduleWakeup" and not inp.get("stop"):
                    wakeup = True
                # Every Bash: a foreground call that runs long is moved to the background, and its result says so.
                if name in ("Monitor", "Bash"):
                    started[part.get("id")] = [name, str(inp.get("command") or ""), None]
                # A background subagent: its notice names it by the agentId its result gives.
                if name in ("Agent", "Task") and inp.get("run_in_background"):
                    started[part.get("id")] = ["Agent", str(inp.get("description") or ""), None]
                if name == "CronCreate":
                    started[part.get("id")] = ["Cron", "", None]
                if name == "CronList":
                    lists.add(part.get("id"))
                if name == "CronDelete":
                    ended.update(p + str(inp.get("id") or "") for p in ("", "once "))
                if name == "TaskStop":
                    ended.add(str(inp.get("task_id") or inp.get("shell_id") or ""))
            elif part.get("type") == "tool_result" and part.get("tool_use_id") in lists | started.keys():
                text = part.get("content")
                if isinstance(text, list):
                    text = " ".join(p.get("text", "") for p in text if isinstance(p, dict))
                text = str(text or "")
                if part["tool_use_id"] in lists:  # What it names is alive now, and what it leaves out is gone.
                    for job in started.values() if not part.get("is_error") else ():
                        if job[0] == "Cron" and job[2]:
                            named = re.search(rf"\b{job[2].split()[-1]}\b", text)
                            job[1:] = [str(entry.get("timestamp") or ""), job[2]] if named else ["", ""]
                    continue
                # A Bash result names its task in the harness's opening words; output that echoes an old ID doesn't count.
                kind = started[part["tool_use_id"]][0]
                if kind == "Cron":  # One that runs once is over as soon as it fired.
                    m, days, seen = CRON_BG.search(text), CRON_ENDS.search(text), str(entry.get("timestamp") or "")
                    over = days and seen and time.time() - row_time(seen) > int(days.group(1)) * 86400
                    # Its command is when it was last known to be alive (cron_lives).
                    started[part["tool_use_id"]][1:] = [seen, ("" if m.group(1) == "recurring" else "once ") + m.group(2)
                                                        if m and not over else ""]
                    continue
                if kind == "Agent":
                    m = AGENT_BG.search(text)
                    started[part["tool_use_id"]][2] = m.group(1) if m else ""
                    continue
                m = BASH_BG.match(task_said(text)) if kind == "Bash" else BG_ID.search(text)
                started[part["tool_use_id"]][2] = (m.group(1) or m.group(2)) if m else ""
    # A task whose result named no task id ran in the foreground or failed to start.
    tasks = [(name, command, task) for name, command, task in started.values() if task and task not in ended]
    tasks += [("ScheduleWakeup", "", "")] if wakeup else []
    return tasks if ids else [t[:2] for t in tasks]


def row_time(stamp):
    """The epoch of a transcript row's timestamp, or now when it has none that reads."""
    try:
        return datetime.datetime.fromisoformat(stamp.replace("Z", "+00:00")).timestamp()
    except ValueError:
        return time.time()


def claude_began(pid):
    """When the Claude process at or above `pid` started, or None when ps can't say."""
    for _ in range(30):
        try:
            out = subprocess.run(["/bin/ps", "-o", "ppid=,lstart=,comm=", "-p", str(pid)], capture_output=True, text=True, timeout=10,
                                 env=dict(os.environ, TZ="UTC", LC_ALL="C")).stdout.split(None, 6)
            if len(out) < 7:
                return None
            # Claude only: Codex has no cron jobs.
            if os.path.basename(out[6].strip()) == "claude":
                return calendar.timegm(time.strptime(" ".join(out[1:6]), "%a %b %d %H:%M:%S %Y"))
            pid = int(out[0])
        except (OSError, ValueError, subprocess.SubprocessError):
            return None
        if pid <= 1:
            return None
    return None


def cron_lives(seen, began):
    """Whether a cron job last known alive at `seen` can still be: it lives in the Claude process, so one from before this
    process began counts only once CronList has named it since."""
    return not seen or not began or row_time(seen) >= began




def timed(command):
    """Whether a background command is a timer: it waits on the clock itself, or runs a script on this Mac that does."""
    if TIMER.search(command) or clock_only(command):  # clock_only: "date; sleep 5400; date", with nothing else beside it.
        return True
    for m in TIMER_FILE.finditer(command):
        path = m.group(2)
        for name, value in re.findall(r"(?:^|[;&\s])(\w+)=[\"']?(/[^\s\"';&|]+)", command[:m.start(2)]):
            path = re.sub(r"\$(?:%s\b|\{%s\})" % (name, name), lambda _: value, path)
        path = os.path.expanduser(path)
        try:
            # Nonblocking, and checked once open: a named pipe with no writer would hold the hook.
            with open(os.open(path, os.O_RDONLY | os.O_NONBLOCK), errors="ignore") as f:
                if stat.S_ISREG(os.fstat(f.fileno()).st_mode) and clock_loop(f.read(64_000)):
                    return True
        except OSError:
            continue
    return False


def waker_running(transcript, parent=None):
    """Whether a timer the session started is still running, from the transcript's tail. `parent` is the hook's own."""
    tasks = running_tasks(transcript)
    if tasks is None:
        return True  # Nothing to judge by: let the stop stand.
    if any(name in ("Monitor", "ScheduleWakeup", "Wake") or name == "Bash" and timed(command) for name, command in tasks):
        return True
    jobs = [seen for name, seen in tasks if name == "Cron"]
    began = claude_began(parent) if jobs and parent else None
    return any(cron_lives(seen, began) for seen in jobs)




# A timer that only waits on the clock, with nothing to test: `end=$((...)); until [ $(date +%s) -ge $end ]; do
# sleep 20; done`, or `sleep 1800`, with a `date` or `echo` around it. A loop that also tests for an event (a PR's
# state, a commit on main) is a watcher, not this.
CLOCK_PART = re.compile(r"^\s*(?:end=\$\(\( ?\$\(date \+%s\) \+ \d+ ?\)\)|until \[ \"?\$\(date \+%s\)\"? -ge \"?\$\{?end\}?\"? \]"
                        r"|do sleep \d+|done|sleep \d+|(?:TZ=[\w/+-]+ )?date(?: -u)?(?: ['\"]?\+[^;&|$`<>()]*)?|(?:echo|printf)(?: [^;&|$`<>()]*)?|)\s*$")


def clock_only(command):
    """Whether a background command is a timer that waits on the clock alone."""
    parts = re.split(r";|&&|\n", command)
    return any(TIMER.search(p) for p in parts) and all(CLOCK_PART.match(p) for p in parts)


def idle_timers(transcript):
    """The task ids of the clock-only timers still running when nothing else the session started is (no other
    background command, subagent, Monitor or ScheduleWakeup), else []. [] too when the transcript can't be read."""
    tasks = [t for t in running_tasks(transcript, ids=True) or [] if t[0] != "Cron"]
    timers = [task for name, command, task in tasks if name == "Bash" and clock_only(command)
              or name == "Wake" and (not command or clock_only(command))]
    return timers if len(timers) == len(tasks) else []


# What a session has going, for the question whether it sleeps (docs/plans/session-statuses.md). Anything only_waits can't
# read counts as work, so its mistakes leave a session in Running.
# The innermost loop: no other `do` inside it.
LOOP = re.compile(r"\b(until|while|for)\b(?:(?!\bdo\b|\b(?:until|while|for)\b).)*\bdo\b(?:(?!\bdo\b).)*?[;\n]\s*done\b(?=\s*(?:[;&|<>)}\n]|2>|$))",
                  re.S)
CLOCK_SUM = re.compile(r"\$\(\(.*?\)\)")
SLEEPS = re.compile(r"\bsleep\s+[\d.\"$]")
# A build, a test run or an agent, where the shell runs it: "claude" in a log's path is none, and nor is a server, which never
# ends (`npm run dev`, `npx vite`).
WORKS = re.compile(r"(?:^|[;&|(\n]|\b(?:do|then|else|exec|time|env)\b)\s*(?:\w+=\S*\s+)*(?:\S*/)?"
                   r"(?:heavy|ui-hold|pool\s+run|codex|claude|make|xcodebuild|swift|pytest"
                   r"|(?:npm|npx|bun|bunx)(?!(?:\s+(?:--(?:prefix|cwd|filter)[ =]\S+|-\S+|run|x))*\s+(?:next\s+)?"
                   r"(?:dev|start|serve|server|preview|watch|vite(?!\s+build)|http-server|storybook)\b))(?=\s|$)")
# What may stand before and after the wait: words that read or print, and end at once.
READS = {"date", "echo", "printf", "sleep", "cat", "tail", "head", "grep", "rg", "cut", "wc", "ls", "true", "exit", "cd", "[", "[[",
         "test", ":", "sort", "uniq", "jq", "tr", "break"}
# What a loop may also run each time round to look for its event.
LOOKS = READS | {"git", "gh", "curl", "ps", "pgrep", "kill", "stat", "then", "else", "fi", "}", "continue", "set"}
SHELL_QUOTED = re.compile(r"""'[^']*'|"(?:[^"$`\\]|\\.|\$(?!\())*\"""", re.S)
SUBSHELL = re.compile(r"\$\(([^()]*)\)")


def only_looks(said):
    """Whether a piece of a loop only looks and sleeps: every command in it, a `$(…)` one too, is a word in LOOKS. Any other counts
    as work, a script that may be the loop's own test among them."""
    said, inner = SHELL_QUOTED.sub("x", said), True
    while inner:
        inner = SUBSHELL.search(said)
        if inner:
            if not only_looks(inner.group(1)):
                return False
            said = SHELL_QUOTED.sub("x", said[:inner.start()] + "x" + said[inner.end():])
    for part in re.split(r"[;\n|&()`]+", re.sub(r"\d?>&\d|&>", ">", said)):
        part = re.sub(r"^[\s!{]*(?:(?:then|else|do|if|elif)\s+[\s!{]*)*", "", part)
        word = re.match(r"\S*", part).group()
        if word and word not in LOOKS and not re.match(r"\w+=", word):
            return False
    return True


def loop_stands_for(m):
    """The word a loop turns into for only_waits: one that waits or only reads is the shell's no-op, and any other isn't in READS."""
    test, body = re.split(r"\bdo\b", m.group(), maxsplit=1)
    looks = only_looks(body.rsplit("done", 1)[0])
    if m.group(1) == "for":
        return ":" if looks and not SLEEPS.search(body) else "a-loop"
    return ":" if looks and SLEEPS.search(m.group()) and only_looks(test.split(None, 1)[1]) else "a-loop"


def only_waits(command):
    """Whether a background command does nothing but wait: a `sleep`, or an `until` or `while` loop with one in it, which may
    look for an event. Around it stand only assignments and words that read or print."""
    command = re.sub(r"(?m)^\s*#.*$", "", command or "")
    if not SLEEPS.search(command) or WORKS.search(command) or "`" in command:
        return False
    command, left = CLOCK_SUM.sub("0", command), None
    while command != left:
        left = command
        command = LOOP.sub(loop_stands_for, command, count=1)
    for line in command.splitlines():
        try:
            lex = shlex.shlex(line, posix=True, punctuation_chars=True)
            lex.whitespace_split = True
            words = list(lex)
        except ValueError:
            return False
        first = True  # The next word is a command's own.
        aside = False  # The next word is a redirect's file.
        for word in words:
            if re.fullmatch(r"[();<>|&]+", word):
                aside = bool(set(word) & set("<>"))
                first = first if aside else True
            elif aside:
                aside = False
            elif re.search(r"\$\((?!\(|date\b)", word):  # Another command inside quotes.
                return False
            elif first and not re.fullmatch(r"\w+=[^\n]*|[-+*/%\d]+|&&|!", word):
                if word not in READS:
                    return False
                first = False
    return True


def own_work(transcript, parent=None):
    """What of the session's own still runs: "none", "some" (a background command that isn't only a wait), "most" (a subagent,
    a build, a land or a deploy), or None when that can't be read. Timers, Monitors and cron jobs only wait."""
    tasks = running_tasks(transcript) if transcript else None
    if tasks is None:
        return None
    left = [command for name, command in tasks if name in ("Bash", "Shell") and not only_waits(command)
            or name == "Wake" and command and not only_waits(command)]
    if any(name == "Agent" for name, _ in tasks) or any(WORKS.search(c) for c in left):
        return "most"
    return "some" if left else "none"


SLEEP_AFTER = 3 * 3600  # A Running line with nothing running files as Scheduled when its time is at least this far off.


def asleep_or_not(known, line, transcript, now, parent=None):
    """The stop's line, or the one it stands on, opening on Scheduled when the session sleeps until its time and on Running
    when work of its own goes on. The verdict is in the word, so whatever reads the saved line later agrees."""
    stands = held(known, line)
    said, low = stage_of(stands), stands.lower()
    try:
        if said == SCHEDULED:
            if own_work(transcript, parent) == "most":
                return re.sub(r"^scheduled", "Running", stands, flags=re.I)
        elif said == RUN and ASLEEP_OR_RUNS.search(low):
            start = said_from(known, stands, now)
            again = start != now and stage_of(known.get("run_line") or "") == SCHEDULED
            if (again or (due_at(stands, start) or 0) - now >= SLEEP_AFTER) and own_work(transcript, parent) == "none":
                return ASLEEP_OR_RUNS.sub("Scheduled", stands)
    except Exception as e:  # A hook must never break the session.
        log(f"own work check error: {type(e).__name__}: {e}")
    return line


def by_timer(transcript, prompt):
    """Whether a cron job or a ScheduleWakeup of this session's typed the prompt: its text is one they were given. The row
    that says so in the transcript may not be written yet when the hook runs. Words under 20 letters are taken for his:
    he types "continue" too, and his own reply must never pass for a timer's. So must words he adds on the same line, and
    the text of a job that was deleted, failed, or came its one time already. A cron job's last run adds a note under its words."""
    text = (prompt or "").strip()
    if len(text) < 20 or not transcript:
        return False
    given, jobs, once, came = {}, {}, set(), set()  # tool_use id -> its prompt, a job's id -> its tool_use id, those that come once
    said = lambda words: words == text or text.startswith(words + "\n")
    for row in tail_rows(transcript, RUNNING_TAIL):
        if row is None or not given and '"CronCreate"' not in row and '"ScheduleWakeup"' not in row:
            continue
        try:
            entry = json.loads(row)
            parts = (entry.get("message") or {}).get("content")
        except (ValueError, AttributeError, RecursionError):
            continue
        if entry.get("type") == "assistant":  # It answered what came before, so that one came and won't again.
            for tool in came:
                given.pop(tool, None)
            came = set()
        if isinstance(parts, str):
            parts = [{"type": "text", "text": parts}]
        for part in parts if isinstance(parts, list) else []:
            if not isinstance(part, dict):
                continue
            name, inp, tool = part.get("name"), part.get("input") or {}, part.get("tool_use_id")
            if name in ("CronCreate", "ScheduleWakeup") and not inp.get("stop"):
                words = str(inp.get("prompt") or "").strip()
                if len(words) >= 20 and said(words):
                    given[part.get("id")] = words
                    if name == "ScheduleWakeup" or inp.get("recurring") is False:
                        once.add(part.get("id"))
            elif name == "CronDelete":
                given.pop(jobs.get(str(inp.get("id") or "")), None)
            elif part.get("type") == "tool_result" and tool in given:
                m = CRON_BG.search(json.dumps(part.get("content")))
                if m:
                    jobs[m.group(2)] = tool
                if part.get("is_error"):
                    del given[tool]
            elif part.get("type") == "text" and entry.get("type") == "user":
                came |= {t for t in once & given.keys() if str(part.get("text") or "").strip().startswith(given[t])}
    return bool(given)




def verify_page(command, cwd):
    """Whether a `pages publish` published a Verify page: its title, description or stage tag says so."""
    if VERIFY.search(command):
        return True
    target = publish_target(command, cwd)
    if not target:
        return False
    if os.path.isdir(target):
        target = os.path.join(target, "index.html")
    try:
        return bool(re.search(r"Verify\s*·", open(target, errors="ignore").read(200_000)))
    except OSError:
        return False


def publish_target(command, cwd):
    """The folder or file a `pages publish` command published, or None. What follows a bare `--publish` is a flag, a pipe or
    a redirect, never a folder: "2>&1" read as one matches no receipt."""
    m = re.search(r"\bpublish[ \t]+(?!-|\d*[<>|&;])(?:(['\"])([^'\"\n]+)\1|([^\s'\";|&<>]+))", command)
    named = m and re.sub(r"^\$(?:PWD\b|\{PWD\})", lambda _: cwd or ".", m.group(2) or m.group(3))
    return os.path.normpath(os.path.join(cwd, os.path.expanduser(named))) if m else None




def stage_now(ws, icon):
    """The stage a workspace shows now: its folder, or the icon before its name."""
    if in_folders(ws):
        tag = (ws.get("tags") or "").lower()
        return "" if tag == AUTOMATION else RENAMED.get(tag, tag).lower()
    head = split_name(split_mark(ws["name"])[1], icon)[0]
    return next((f.lower() for f in STAGES if f.startswith(head + " ")), "") if head else ""


def target_of(kind, line, blocked, page):
    """Where the workspace goes. An open dialog outranks everything; an unseen page
    outranks the agent's own Done or Parked, not its Running."""
    if blocked:
        return QUICK
    if kind == "failed":
        return QUICK
    stage = stage_of(line) if kind == "stop" else RUN
    # A page published mid-run is often work in progress ("built, but I'm holding it back"):
    # it holds Review only once the agent stops as Done or Parked.
    parked = kind == "stop" and re.match(r"^(later|parked)", line.lower())
    return REVIEW if page and (stage == DONE or parked) else stage


def agent_in(tid, by):
    """Whether a Claude or Codex process that started by then runs in that terminal. A later one is a new session, not
    the one whose turn is asked about. False when ps can't say."""
    try:
        # Not `comm`, which ps cuts at 16 characters beside another column: ~/.local/bin/claude would never match.
        out = subprocess.run(["ps", "-axwwE", "-o", "lstart=,command="], capture_output=True, text=True, errors="replace",
                             timeout=10, env={**os.environ, "LC_ALL": "C"}).stdout
    except (OSError, subprocess.SubprocessError):
        return False
    for l in out.splitlines():
        m = re.match(r"\s*(\w{3} \w{3} [ \d]\d \d\d:\d\d:\d\d \d{4})\s+(?:\S*/)?(?:claude|codex)\s", l)
        if m and re.search(rf"\sSUPERSET_TERMINAL_ID={re.escape(tid)}(\s|$)", l) \
                and time.mktime(time.strptime(m.group(1), "%a %b %d %H:%M:%S %Y")) <= by:
            return True
    return False


def others_at_work(ws_id, now):
    """The terminal of a session in this workspace that's mid-turn, or that ended its turn on a Running or Peek time
    still ahead, else None. The session that just stopped on a Done is neither. Only one whose agent still runs counts,
    so a session that died mid-turn holds nothing."""
    for path in sorted(glob.glob(os.path.join(STATE, glob.escape(ws_id) + ".*.stop.lock"))):
        base = path[:-len(".stop.lock")]
        try:
            with open(path) as f:
                got = json.load(f)
            prompt, stop = float(got.get("prompt") or 0), float(got.get("stop") or 0)
            line = ""
            if prompt <= stop:
                with open(f"{base}.{got.get('session')}.line") as f:
                    line = f.read()
        except (OSError, ValueError, TypeError, AttributeError):
            continue
        due = 0
        if prompt <= stop and stage_of(line) in RUNS:
            # On the clock that session wrote it on, which may not be this one's (ZONES).
            # A line from before the records was said on the Mac's own clock ("").
            tz, own = zone_at(got.get("session"), stop), os.environ.get("TZ")
            set_clock(tz or "")
            try:
                due = due_at(line, stop) or 0
            finally:
                set_clock(own)
        if (prompt > stop or stage_of(line) in RUNS and due > now) \
                and agent_in(base[len(os.path.join(STATE, ws_id)) + 1:], max(prompt, stop)):
            return base[len(os.path.join(STATE, ws_id)) + 1:]
    return None


def stopped_since(ws_id, at):
    """Whether any session in this workspace ended a turn after that time, filed or not."""
    for path in glob.glob(os.path.join(STATE, glob.escape(ws_id) + ".*.stop.lock")):
        try:
            with open(path) as f:
                if float(json.load(f).get("stop") or 0) > at:
                    return True
        except (OSError, ValueError, TypeError, AttributeError):
            continue
    return False


def held_done(ws_id, last):
    """Takes the Done that others_at_work held, {"line", "at", "look"}, once it should file: nothing was filed and no
    session stopped after it, and none works here any more, so the other one died or was closed. Else None. Renamed
    before it's read, so one a stop writes meanwhile is never the one dropped, and each is used once."""
    path = os.path.join(STATE, ws_id + ".held")
    taken = f"{path}.sweep.{os.getpid()}"
    try:
        os.rename(path, taken)
    except FileNotFoundError:
        return None
    try:
        with open(taken) as f:
            got = json.load(f)
        if got["at"] < last:
            return None
        if others_at_work(ws_id, time.time()):  # Before the next check: one dropped while they work is held all over again.
            try:
                os.link(taken, path)   # back for the next sweep, unless a newer one is there
            except FileExistsError:
                pass
            return None
        return None if stopped_since(ws_id, got["at"]) else got
    except (OSError, ValueError, KeyError, TypeError):
        return None
    finally:
        os.remove(taken)


def held_since(ws_id):
    """When the Done still held here was said, else 0: no turn up to then was missed."""
    try:
        with open(os.path.join(STATE, ws_id + ".held")) as f:
            return float(json.load(f)["at"])
    except (OSError, ValueError, KeyError, TypeError):
        return 0


ASK_MAX = 140  # characters of a stop's own last line
FAILED_ASK = "Stopped on an API error"
SAFE_ID = re.compile(r"[\w-]{1,80}")
RECHECK_AFTER = 1  # seconds: an apply slower than this reads the name again before it writes.
STALL_AFTER = 10 * 60  # seconds on one dialog or API-error stop before the sweep's own ⭐.
STORM = 3  # More sessions than this stopped on API errors together is an outage: no ⭐ each, since each is a banner.
STORM_WINDOW = 40 * 60  # seconds: stops this close count as together, and a login failure this recent rules a ⭐ out.
REPAIR_BUDGET = 100  # seconds into a sweep after which its main loop repairs no more marks.
# The workspaces redraw_all takes at once, and the seconds into a sweep after which it starts no more: session-watch
# kills it at 150.
REDRAW_AT_ONCE = 6
REDRAW_BUDGET = 120
SWEEP_LIMIT = 140


def mark_facts(st):
    """What `facts` says about the mark besides its level: `due`, {"by": epoch seconds, "cost": words} or None, and
    `auto`, the kind of a mark that isn't his, such as "dialog" or "failed", or None."""
    due, auto = st.get("due"), st.get("auto")
    return {"due": {"by": due["by"], "cost": due.get("cost")} if isinstance(due, dict) and due.get("by") else None,
            "auto": auto.get("kind") if isinstance(auto, dict) else None}


def facts_row(ws_id, st):
    """One workspace's facts for `facts`: what the launcher derives a wait from."""
    said = st.get("said_at")
    said = said if isinstance(said, (int, float)) and not isinstance(said, bool) else None
    kind = "failed" if st.get("failed") is True else st.get("last_kind") if st.get("last_kind") in ("stop", "submit") \
        else None
    kind = kind if said is not None else None
    icon = st.get("icon") if isinstance(st.get("icon"), str) else ""
    word = next((f.split(" ", 1)[1].lower() for f in STAGES if icon and f.startswith(icon)), None)
    line = st.get("line") if isinstance(st.get("line"), str) else ""
    try:
        os.lstat(os.path.join(STATE, ws_id + ".blocked"))
        blocked = True
    except FileNotFoundError:
        blocked = False
    except OSError:
        blocked = None  # Unknown, never read as closed.
    level, name = st.get("priority"), st.get("last_set")
    row = {"ws": ws_id, "priority": level if level in MARKS else None, "name": name if isinstance(name, str) else None,
           "said_at": said, "kind": kind, "stage": word, "line": FAILED_ASK if kind == "failed" else line[:ASK_MAX],
           "mine": mark_time(os.path.join(STATE, ws_id + ".mine")), "blocked": blocked}
    return {**row, **mark_facts(st)}


def facts_command(args):
    """`session-stage.py facts [<ws id>…]`: one JSON line, {"v": 1, "at", "rows": […]}, a row per workspace whose
    cached `priority` is set, plus each id given that has a state file. The launcher runs it beside each `ws list` of
    this Mac, for its cards. `at` is taken before any file is read, so a marker or `.mine` written before it is in the
    read. Read-only: no CLI, no lock (save_names writes whole). A state folder that can't be listed fails the command
    (exit 1, nothing on stdout), so the launcher counts the read as failed rather than as a Mac with nothing marked; a
    missing one is a Mac with no state yet."""
    at = time.time()
    try:
        names = os.listdir(STATE)
    except FileNotFoundError:
        names = []
    except OSError as e:
        sys.exit(f"facts: can't list {STATE}: {e}")
    wanted = set(args)
    ids = [n[:-len(".name.json")] for n in sorted(names) if n.endswith(".name.json")]
    found = {"v": 1, "at": at}
    rows = []
    for ws_id in dict.fromkeys(ids):
        if not SAFE_ID.fullmatch(ws_id):
            continue
        st = load_names(ws_id)
        st = st if isinstance(st, dict) else {}
        if st.get("priority") in MARKS or ws_id in wanted:
            rows.append(facts_row(ws_id, st))
    print(json.dumps({**found, "rows": rows}), flush=True)


PROMPT_MAX = 600
PROMPTS_CACHE = "prompts.cache.json"
SEARCH_REACH = 1_000_000  # prompts_command reads every thread while he types.


WORDS_SHAPE = 3  # Raise it when what prompts_command keeps of a transcript changes, and each one is read again.
# Markdown's bold and inline code, both ends on one line. A path's ** (src/**/*.ts) and **kwargs stay.
BOLD = re.compile(r"(?<![\w/*(])\*\*(?=[^\s*/])([^\n]*?[^\s*/])\*\*(?![\w/*])")
CODE = re.compile(r"(?<!`)`(?=[^\s`])([^\n`]*)`(?!`)")
BULLET = re.compile(r"^[ \t]*[-*] +(?=\S)", re.M)


def plain_reply(text):
    """An agent's reply as search shows it: without the bold, code and list marks."""
    return CODE.sub(r"\1", BOLD.sub(r"\1", BULLET.sub("", text)))


def agent_replies(path):
    """What the agent told him lately: the text of each reply in the transcript's last 1 MB, oldest first."""
    with open(path, "rb") as f:
        f.seek(0, 2)
        f.seek(max(0, f.tell() - 1_000_000))
        tail = f.read()
    out = []
    for l in tail.splitlines():
        if b'"assistant"' not in l or b'"text"' not in l:  # Most records are tool calls: skip parsing them.
            continue
        try:
            o = json.loads(l)
        except ValueError:
            continue
        if not isinstance(o, dict) or o.get("type") != "assistant" or o.get("isSidechain"):
            continue
        message = o.get("message")
        c = message.get("content") if isinstance(message, dict) else None
        if isinstance(c, list):
            text = "\n".join(p["text"] for p in c
                             if isinstance(p, dict) and p.get("type") == "text" and isinstance(p.get("text"), str))
            if text.strip():
                out.append(plain_reply(text))
    return out


def folded(texts):
    """Each text on one line, cut to PROMPT_MAX characters at a word's end with "…", without blanks or repeats."""
    seen = []
    for t in texts:
        t = " ".join((t or "").split())
        if len(t) > PROMPT_MAX:
            t = t[:PROMPT_MAX]
            end = t.rfind(" ", PROMPT_MAX - 40)  # A longer word, such as a link, is cut inside.
            t = t[:end if end > 0 else PROMPT_MAX - 1] + "…"
        if t and t not in seen:
            seen.append(t)
    return "\n".join(seen)


def claude_words(path, hit):
    """prompts_command's cache entry for a Claude transcript, {"key", "text", "said"}, or None when it can't be read. `hit`
    is the last one, which stands while the file is unchanged."""
    if not isinstance(path, str):
        return None
    try:
        info = os.stat(path)
        key = [path, info.st_size, info.st_mtime, WORDS_SHAPE]
        if hit and hit.get("key") == key:
            return hit
        replies = folded(agent_replies(path))
        try:
            first, last = owner_prompts(path, says_the_work, SEARCH_REACH)
            text = folded([first] + last)
        except (AttributeError, TypeError):  # An odd record costs only this thread's prompts.
            text = ""
    except OSError:
        return None
    return {"key": key, "text": text, "said": replies}


def prompts_command(args):
    """`session-stage.py prompts`: one JSON line, {"v": 1, "rows": {<ws id>: <text>}, "said": {<ws id>: <text>},
    "names": {<ws id>: <text>}}. `names` is what the workspace was called before, one a line, oldest first.
    `rows` is his own first prompt and last three in each workspace's newest transcript, `said` the agent's recent
    replies (agent_replies), each cut to PROMPT_MAX characters. The launcher's Jump to mode searches both beside the
    workspace names, archived workspaces' too. A transcript read once is kept in prompts.cache.json under its size and
    mtime, so a later run reads only what changed. Read-only apart from that cache; a transcript that can't be read
    leaves its workspace out. Exits 1 when the state folder can't be listed, so a caller never takes that for no
    prompts."""
    try:
        names = os.listdir(STATE)
    except OSError as e:
        sys.exit(f"session-stage: can't list {STATE}: {e.strerror}")
    cache_path = os.path.join(STATE, PROMPTS_CACHE)
    try:
        with open(cache_path) as f:
            os.fchmod(f.fileno(), 0o600)  # One made before 2026-12-31 could be read by others.
            cache = json.load(f)
        cache = cache if isinstance(cache, dict) else {}
    except (OSError, ValueError):
        cache = {}
    rows, said, former, kept = {}, {}, {}, {}

    def entry(slot):
        hit = cache.get(slot)
        key = hit.get("key") if isinstance(hit, dict) else None
        return hit if isinstance(key, list) and len(key) > 2 and isinstance(key[0], str) and isinstance(key[2], (int, float)) \
            and all(isinstance(hit.get(k), str) for k in ("text", "said")) else None
    for n in sorted(names):
        if not n.endswith(".name.json"):
            continue
        ws_id = n[:-len(".name.json")]
        st = load_names(ws_id) if SAFE_ID.fullmatch(ws_id) else None
        if not isinstance(st, dict):
            continue
        if former_names(st):
            former[ws_id] = "\n".join(former_names(st))
        found = {ws_id: claude_words(st.get("transcript"), entry(ws_id))}
        found = {slot: got for slot, got in found.items() if got}
        kept.update(found)
        newest_last = sorted(found.values(), key=lambda got: got["key"][2])
        for out, part in ((rows, "text"), (said, "said")):
            words = "\n".join(got[part] for got in newest_last if got[part])
            if words:
                out[ws_id] = words
    if kept != cache:
        try:
            tmp = f"{cache_path}.{os.getpid()}.tmp"  # Two launchers may run this at once.
            # His alone, as the transcripts it copies from are.
            with os.fdopen(os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "w") as f:
                os.fchmod(f.fileno(), 0o600)  # A file an older run left keeps its mode.
                json.dump(kept, f)
            os.replace(tmp, cache_path)
        except OSError:
            pass
    print(json.dumps({"v": 1, "rows": rows, "said": said, "names": former}), flush=True)


SAID_DAYS, SAID_MAX = 30, 900


def said_text(text, most):
    """Text on one line, cut to `most` characters at a word."""
    t = " ".join((text or "").split())
    return t if len(t) <= most else t[:most].rsplit(" ", 1)[0] + "…"




def said_tail(path):
    """The agent's newest words and his newest own prompt in a transcript's last 1 MB, each (epoch, text) or None."""
    with open(path, "rb") as f:
        f.seek(0, 2)
        f.seek(max(0, f.tell() - 1_000_000))
        tail = f.read()
    agent = his = None
    for l in reversed(tail.splitlines()):
        if agent and his:
            break
        if b'"tool_result"' in l or b'"text"' not in l and b'"user"' not in l:  # Most records: skip parsing them.
            continue
        try:
            o = json.loads(l)
            if o.get("isSidechain") or o.get("isMeta") or o.get("isCompactSummary"):
                continue
            c, at = o["message"]["content"], stamp_of(o.get("timestamp"))
            if isinstance(c, list):
                c = "\n".join(p["text"] for p in c if p.get("type") == "text")
            if at is None or not c.strip():
                continue
        except (AttributeError, KeyError, TypeError, ValueError):
            continue
        if o.get("type") == "assistant":
            agent = agent or (at, c)
        elif o.get("type") == "user" and owner_wrote(c):
            his = his or (at, c)
    return agent, his




def said_command(args):
    """`session-stage.py said`: one JSON line, {"v": 1, "rows": {<ws id>: {"kind", "at", "line", "asked", "asked_at"}}},
    for each workspace with an event in the last SAID_DAYS. ParaDev's sidebar shows it under a session's name. `line` is the
    reply's closing line, or while a turn runs (`kind` "submit") the agent's newest words in it, and `at` is when that
    was said. This copy keeps no prompts, so `asked` is always "". Read-only. Exits 1 when the state folder can't be
    listed."""
    try:
        names = sorted(os.listdir(STATE))
    except FileNotFoundError:  # No session has run here since the install.
        names = []
    except OSError as e:
        sys.exit(f"session-stage: can't list {STATE}: {e.strerror}")
    since, rows = time.time() - SAID_DAYS * 86400, {}
    for n in names:
        ws_id = n[:-len(".name.json")]
        if not n.endswith(".name.json") or not SAFE_ID.fullmatch(ws_id):
            continue
        st = load_names(ws_id)
        st = st if isinstance(st, dict) else {}
        kind, at = "failed" if st.get("failed") is True else st.get("last_kind"), st.get("said_at")
        if kind not in ("stop", "submit", "failed") or not isinstance(at, (int, float)) or at < since:
            continue
        line = "" if kind == "submit" else st.get("line")
        if kind == "submit":
            try:
                agent, _ = said_tail(st.get("transcript") or "")
            except OSError:
                agent = None
            if agent and agent[0] >= at:
                at, line = agent
        rows[ws_id] = {"kind": kind, "at": at, "line": said_text(line if isinstance(line, str) else "", SAID_MAX),
                       "asked": "", "asked_at": None}
    print(json.dumps({"v": 1, "rows": rows}), flush=True)


KEEP = object()


def stage_icon(ws, st):
    """The stage icon a workspace leaving a folder for Pinned shows: its stage folder's, else its last event's."""
    now = stage_now(ws, st.get("icon"))
    if now:
        return now.split()[0]
    if st.get("last_kind") == "stop":
        return stage_of(st.get("line", "")).split()[0]
    return (RUN if st.get("last_kind") == "submit" else QUICK).split()[0]


class Busy(Exception):
    """An event holds the workspace's lock: the sweep leaves this row to the next sweep."""


class Renamed(Exception):
    """The name changed between the read and the write, so nothing was written."""


def remark(ws_id, level=KEEP, block=True, auto=None, stuck=None, change=None, moved=False):
    """Puts the mark `level` on the workspace, or with KEEP the one its name holds, under the workspace lock: the
    mark goes in front, a foldered workspace pins with its stage icon, and `priority` is saved. Sends nothing.
    Returns (name, level, pinned, tags). Raises when the workspace isn't on this Mac or the CLI fails, and Busy when
    `block` is False and an event holds the lock. With `auto`, a stall from stalls(), it's the hook's own ⭐: only if the
    name still has no mark and that stall still stands, and it never pins. `stuck` stands in for stalls(): [] takes the
    hook's ⭐ off whatever still stands. `change` is a function that gets the state, the mark as it stands and the one the
    name shows, edits the state and returns the mark to write; what it raises stops the write, and so does a rename since
    the name was read (Renamed). With `moved` (carry_command's), `change` gets the state before anything settles it, and
    what it decides is saved before the name is written, so a try after a timeout knows the mark in the name."""
    os.makedirs(STATE, exist_ok=True)
    with open(os.path.join(STATE, ws_id + ".lock"), "a+") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | (0 if block else fcntl.LOCK_NB))
        except BlockingIOError:
            raise Busy(ws_id)
        ws = next((w for w in cli("ws", "list", "--local") or [] if w.get("id") == ws_id), None)
        if not ws:
            raise LookupError(f"workspace {ws_id} isn't in this Mac's workspace list")
        st = load_names(ws_id)
        before, was_auto = dict(st), st.get("auto")
        mark, bare = split_mark(ws["name"])
        if level is not KEEP:
            his_mark(st, stalls(ws_id, st, ws), ws, level, seen=True)
            mark = level
        elif not moved:
            mark = settle_auto(ws_id, st, ws, mark, stuck)
        if change:
            mark = change(st, mark, split_mark(ws["name"])[0])
        if auto:
            if mark or auto not in undone(st, stalls(ws_id, st, ws)):
                log(f"{ws_id[:8]} auto ⭐ skipped: an event or a mark came first")
                return ws["name"], mark, False, ws.get("tags") or ""
            mark = "high"
            st["auto"] = {"kind": auto[1], "since": auto[0], "at": time.time()}
        head, base, suffix = split_name(bare, st.get("icon"))
        # The hook's ⭐ stays where the stage files it, and only he takes a workspace out of Parked.
        pinned = bool(mark) and in_folders(ws) and not st.get("auto") \
            and not (level is KEEP and stage_now(ws, st.get("icon")) == LATER.lower())
        args, tags = [], ws.get("tags") or ""
        if pinned:
            head = st["icon"] = stage_icon(ws, st)
            args += ["--tag", PINNED]
            tags = PINNED
        tag = suffix.strip()
        name = compose(mark, head, base, tag)
        if mark and split_mark(name)[0] != mark:
            # No stage icon and no emoji of its own after the mark: "🚨 Build fix" would read as a plain title, so
            # the sweep would drop it and `priority normal` couldn't clear it (land review, 2026-12-13).
            raise ValueError(f"{ws['name']!r} has no emoji for the mark to stand before; let the hook file it "
                             "first (its next event adds the stage icon), then mark it")
        if name != ws["name"]:
            if change and (cli("ws", "get", ws_id, "--local") or {}).get("name") != ws["name"]:
                raise Renamed(ws_id)
            args += ["--name", name]
        if moved:
            st.update(seen_at=st.get("seen_at", time.time()), last_set=st.get("last_set", base), priority=mark)
            if not mark:
                st.pop("priority")
            save_names(ws_id, st)
        elif st.get("auto"):  # Before the name: a ⭐ with no `auto` would read as his, and pin. A clear drops `priority`.
            if not mark:
                st.pop("priority", None)
            save_names(ws_id, st)
        elif was_auto and mark and (mark == split_mark(ws["name"])[0] or was_auto.get("kind") not in ("step", "renewed")):
            # He took the hook's ⭐ over: saved first, so a timeout can't leave it the hook's. A step's 🚨 that he lowers says so
            # itself once the name shows it, and until then a save here would make that 🚨 his for good.
            save_names(ws_id, st)
        if args:
            try:
                cli("ws", "update", ws_id, "--local", *args, **({"once": True} if change else {}))
            except RuntimeError:  # Refused. After a timeout the name may have landed, so `auto` stays.
                if change:
                    save_names(ws_id, before)
                elif auto:
                    st.pop("auto")
                    save_names(ws_id, st)
                elif was_auto and mark and not st.get("auto"):
                    save_names(ws_id, dict(st, auto=was_auto))
                raise
        if mark:
            st["priority"] = mark
        else:
            st.pop("priority", None)
            st.pop("auto", None)
        if "last_set" not in st:  # A workspace no event has filed yet: seen now, as apply would mark it.
            st.update(seen_at=st.get("seen_at", time.time()), last_set=base)
        save_names(ws_id, st)
        log(f"{ws_id[:8]} priority: {mark or 'normal'}{', pinned' if pinned else ''}"
            f"{', auto: ' + st['auto']['kind'] if st.get('auto') else ''} | {name}")
    return name, mark, pinned, tags


def priority_command(args):
    """`session-stage.py priority <urgent|important|normal> [--workspace <id>] [--json]`: sets the mark, pins, and
    says what it did. The workspace defaults to $SUPERSET_WORKSPACE_ID. With --json (the launcher's) it prints one
    line, {"ws", "priority", "name", "tags"}, the name and folder tag it wrote or found. A failure exits 1 with the
    reason on stderr and nothing on stdout. Important is stored as "high", which --json prints and the launcher sends."""
    usage = "usage: session-stage.py priority <urgent|important|normal> [--workspace <id>] [--json]"
    level, rest, as_json = (args[0] if args else ""), list(args[1:]), False
    ws_id = os.environ.get("SUPERSET_WORKSPACE_ID")
    while rest:
        flag = rest.pop(0)
        if flag == "--json":
            as_json = True
        elif flag == "--workspace" and rest:
            ws_id = rest.pop(0)
        else:
            sys.exit(usage)
    level = "high" if level == "important" else level
    if level not in ("urgent", "high", "normal") or not ws_id or not SAFE_ID.fullmatch(ws_id):
        sys.exit(usage)
    said = "important" if level == "high" else level
    try:
        name, mark, pinned, tags = remark(ws_id, None if level == "normal" else level)
    except Exception as e:
        sys.exit(f"priority {said} failed: {e}")
    if as_json:
        print(json.dumps({"ws": ws_id, "priority": mark, "name": name, "tags": tags}, ensure_ascii=False))
    else:
        print(f"{said.capitalize()}: {name}" + (f", moved to {PINNED}" if pinned else ""))


def name_command(args):
    """`session-stage.py name "<emoji and title>" [--workspace <id>]`: the session's own rename. The name it had goes to
    `history`, where search still finds it. Refused or failed, it exits 1 with the reason on stderr."""
    usage = 'usage: session-stage.py name "<emoji and title>" [--workspace <id>]'
    ws_id = os.environ.get("SUPERSET_WORKSPACE_ID")
    if len(args) == 3 and args[1] == "--workspace":
        ws_id = args[2]
    elif len(args) != 1:
        sys.exit(usage)
    new = " ".join(args[0].split())
    if not new or new.startswith("-") or not ws_id or not SAFE_ID.fullmatch(ws_id):
        sys.exit(usage)
    if not own_emoji(new) or placeholder(new):
        sys.exit("name refused: start it with one emoji of its own and a space, like \"⚡ Scroll perf\"")
    if len(new) > NAME_MAX:
        sys.exit(f"name refused: {NAME_MAX} characters at most with the emoji, and this is {len(new)}")
    try:
        os.makedirs(STATE, exist_ok=True)
        with open(os.path.join(STATE, ws_id + ".lock"), "a+") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            ws, st = cli("ws", "get", ws_id, "--local"), load_names(ws_id)
            if ws.get("type") == "main" or in_workstreams(ws):
                raise Refused("this workspace keeps its name")
            if split_mark(new)[0] or split_name(new, st.get("icon")) != ("", new, ""):
                raise Refused("leave out the stage, the mark and the clock, which the hook writes")
            mark, bare = split_mark(ws["name"])
            head, base, suffix = split_name(bare, st.get("icon"))
            name = compose(mark, head, new, suffix.strip())
            if new != base:  # The name it has already may be his, so it changes nothing.
                cli("ws", "update", ws_id, "--local", "--name", name)
                for old in (st.get("last_set"), base):
                    if old != new:
                        note_former(st, old)
                for k in ("clipped", "asked"):
                    st.pop(k, None)
                now = time.time()
                st.update(seen_at=st.get("seen_at", now), last_set=new, renamed_at=now, manual=False, replies=0, shift=False)
                save_names(ws_id, st)
                log(f"{ws_id[:8]} renamed by its session: {base} -> {new}")
    except Refused as e:
        sys.exit(f"name refused: {e}")
    except Exception as e:
        sys.exit(f"name failed: {e}")
    print(name)




def replied(ws_id, st):
    """Whether his own prompt came after the saved stop, submit or failed turn was said (`said_at`). main() touches
    <ws>.mine before it forks, so this holds while that prompt's own apply still waits behind an older event's. A
    state from before `said_at` says no, and files as it did."""
    said = st.get("said_at")
    mine = mark_time(os.path.join(STATE, ws_id + ".mine"))
    return isinstance(said, (int, float)) and mine is not None and mine > said


def pair_times(waiting, times, unknown):
    """[(dialog, when it opened)] for the marker's entries in order, from saved `times`, else `unknown`. The same
    command can wait twice; when one of the two closes, the later time stays, so a stall never reads older than it is."""
    times, out = list(times), []
    for w in reversed(waiting):
        t = max((t for k, t in times if k == w), default=None)
        if t is not None:
            times.remove((w, t))
        out.append((w, unknown if t is None else t))
    return out[::-1]


def dialog_times(ws_id, waiting):
    """When each open dialog opened. One <ws>.blocked_at doesn't know counts from the marker's last write, which is
    never before it opened."""
    if not waiting:
        return []
    try:
        with open(os.path.join(STATE, ws_id + ".blocked_at")) as f:
            times = [(k, t) for k, t in json.load(f) if isinstance(t, (int, float))]
    except (OSError, ValueError, TypeError):
        times = []
    return pair_times(waiting, times, mark_time(os.path.join(STATE, ws_id + ".blocked")) or time.time())


def close_dialogs(marker):
    """The last dialog closed: its marker goes, and so do the times, which hold each tool's whole input."""
    for path in (marker, marker + "_at"):
        try:
            os.remove(path)
        except FileNotFoundError:
            pass


def stalls(ws_id, st, ws, done=None):
    """What the workspace is stuck on now, oldest first: (since, "dialog") for each open dialog and (since, "failed")
    for an API-error stop he hasn't answered. Nothing in Parked or Scheduled, out of usage, or with a dead session. `done`
    is resolved()'s answer when the caller has it: each call reads the session's whole transcript."""
    if st.get("limit") or st.get("dead") or stage_now(ws, st.get("icon")) in (LATER.lower(), SCHEDULED.lower()):
        return []
    try:
        with open(os.path.join(STATE, ws_id + ".blocked")) as f:
            waiting = [w for w in json.load(f) if isinstance(w, str)]
    except (OSError, ValueError, TypeError):
        waiting = []
    done = resolved(waiting, st.get("transcript")) if done is None else done
    out = [(t, "dialog") for w, t in dialog_times(ws_id, waiting) if w not in done]
    if st.get("failed") is True and isinstance(st.get("said_at"), (int, float)) and not replied(ws_id, st):
        out.append((st["said_at"], "failed"))
    return sorted(out)


def undone(st, stuck):
    """The stalls the sweep may still mark: those that began after the last one he ruled on."""
    return [s for s in stuck if s[0] > (st.get("auto_done") or 0)]


def hooks_own(st, mark):
    """Whether `mark`, read from the name, is the one `auto` says the hook wrote and not him. A stall's is ⭐. `level` is
    another mark's level, and `from` the level it replaces until the name shows the new one."""
    auto = st.get("auto")
    return bool(auto and mark) and mark in (auto.get("level", "high"), auto.get("from"))


def his_mark(st, stuck, ws, mark, seen=None):
    """He set, changed or cleared the mark, which is now `mark`: it's his, and nothing the workspace is stuck on gets the
    hook's ⭐."""
    auto = st.pop("auto", None)
    ruled = [s[0] for s in stuck] + ([auto["since"]] if auto and auto.get("kind") in ("dialog", "failed", "self") else [])
    if stage_now(ws, st.get("icon")) == LATER.lower():  # stalls() lists nothing in Parked, and what's there can still stand.
        ruled.append(time.time())
    if ruled:
        st["auto_done"] = max(ruled + [st.get("auto_done") or 0])


def settle_auto(ws_id, st, ws, mark, stuck=None, seen=None):
    """The mark to write for a workspace whose name holds `mark`."""
    level = settle_mark(ws_id, st, ws, mark, stuck, seen)
    return level


def settle_mark(ws_id, st, ws, mark, stuck=None, seen=None):
    """The mark to write for a workspace whose name holds `mark`, under its lock and before `priority` is cached again:
    the same one, or None when it's the hook's own ⭐ and the stall is over. `auto` stays in `st` then, and the caller
    drops it once the name is written: a ⭐ left by a failed write is still the hook's, never taken for his. `stuck` is
    stalls()'s answer when the caller has it, and `seen` whether an event had filed the workspace, when `st` can't say."""
    auto, was = st.get("auto"), st.get("priority")
    if was in MARKS and mark != was and (auto or not mark):
        his_mark(st, stalls(ws_id, st, ws) if stuck is None else stuck, ws, mark, seen)
        return mark
    if not auto:
        return mark
    if not hooks_own(st, mark):  # The hook's write never landed, or its ⭐ is off already.
        st.pop("auto")
        return mark
    # The second of two dialogs, when it's as old, keeps the ⭐ after he answers the first. An API-error stop doesn't:
    # the sweep decides whether it earns one (login failures, outages).
    left = undone(st, stalls(ws_id, st, ws) if stuck is None else stuck)
    stands = next((s for s in left
                   if s[0] == auto["since"] or (s[1] == "dialog" and time.time() - s[0] >= STALL_AFTER)), None)
    if stands:
        st["auto"] = dict(auto, since=stands[0], kind=stands[1])
        return mark
    if not any(s[0] <= auto["since"] for s in left):  # Else an older API-error stop still waits for the sweep's look.
        st["auto_done"] = max(st.get("auto_done") or 0, auto["since"])
    return None


def write_off(ws_id, since):
    """An outage's stop never gets a ⭐ of its own; the workspace's next stall can."""
    with open(os.path.join(STATE, ws_id + ".lock"), "a+") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return  # An event runs: the next sweep looks again.
        st = load_names(ws_id)
        st["auto_done"] = max(st.get("auto_done") or 0, since)
        save_names(ws_id, st)


def apply(ws_id, kind, line, stamp, prompt="", transcript=None, swept=False, look=False, put_up=True, rollout=None):
    """Files the event (file_event), and always frees the workspace's lock. An error keeps the frames it passed through,
    and any lock left open in them, until the garbage collector runs: on 2026-12-24 the CLI failed after the lock was
    taken, main()'s retry waited on its own process's lock for good, and 111 later hooks of one workspace behind it."""
    locks = []
    try:
        return file_event(locks, ws_id, kind, line, stamp, prompt, transcript, swept, look, put_up, rollout)
    finally:
        for lock in locks:
            lock.close()


def file_event(locks, ws_id, kind, line, stamp, prompt, transcript, swept, look, put_up, rollout):
    """apply()'s work. locks: the lock it takes goes here, for apply() to free. put_up: whether a `page` event's publish
    put a page up, which the state file keeps as `page`."""
    given = ws_id, kind, line, stamp, prompt, transcript, swept, look, put_up, rollout
    blocked = os.path.exists(os.path.join(STATE, ws_id + ".blocked"))
    mine = kind == "submit" and owners(prompt)
    chap = sent = False
    known = load_names(ws_id)
    answered_stop = replied(ws_id, known)
    # A check-in's Peek or Review holds until his next own prompt, whatever later turns end on. Both
    # times are marks main() writes before the turn goes on, so the order the children run in
    # doesn't matter; `checkin_review` in the state file mirrors it for readers.
    since = checkin_mark(ws_id).get("review") if "checkin" in RULES else None
    sticky = bool(since) and not mine and (owner_time(ws_id) or 0) < since
    replay = swept
    if swept and kind == "stop" and answered_stop:
        # He answered that stop and his prompt's apply hasn't run: a new turn runs, so the stop never comes back.
        kind, line = "resume", ""
    if kind == "resume" and (known.get("failed") or known.get("dead")) and not answered_stop:
        kind, replay = "failed", True  # The turn failed, so the approval was a background subagent's: still Quick.
    elif kind == "resume" and known.get("last_kind") == "stop" and not answered_stop:
        # The turn already ended, so the approval was a background subagent's: go back to
        # what the turn ended on, not Running.
        # Not once he answered it: then the approval is the new turn's (round-2 review, 2026-12-13).
        kind, line, replay = "stop", known.get("line", ""), True
    if kind == "stop":
        line = as_peek(held(known, line), stamp)
    ws = next((w for w in cli("ws", "list", "--local") if w["id"] == ws_id), None)
    # An automation run's first prompt arrives while its workspace still has only the tag
    # ParaDev gave it. Until he answers the run, its page is a report, not a request: it ends
    # in the stage its last line says, and Review only when that line asks for it.
    first_run = (kind == "submit" and ws is not None and "automation" not in known
                 and (ws.get("tags") or "").lower() == AUTOMATION)
    cron = bool(known.get("automation")) or first_run
    answered = bool(known.get("answered")) or (cron and (mine or sent) and not first_run)
    new_page = kind == "page" and put_up
    page = not (cron and not answered) and (new_page or (not mine and known.get("page")))
    seen = False
    if page and not new_page:
        shown = page_open(ws_id)
        seen = bool(shown)
        if shown is False and known.get("page_seen"):
            page = False  # He had the page open and closed it: he's seen it.
    if kind == "failed" and swept and known.get("limit") and not known.get("dead"):
        line = USAGE_LIMIT  # The sweep replays the failure with the turn's line: it was a usage limit.
    target = target_of(kind, line, blocked, page)
    # A Done whose reply has an `Unverified:` line still needs his look, so it files as Review. A replay (a sweep, a cleared approval) reads the stop's saved verdict.
    if kind == "stop":
        look = look if not replay else bool(known.get("look"))
        if look and target == DONE:
            target = REVIEW
    # A task notification or a teammate's message that wakes an agent waiting on the user leaves
    # the workspace where it waits. Moving it to Running and back filed it again each time, and a
    # lead ending 12 turns on one Quick filed it 12 times. A stop that changes the
    # ending moves it as usual.
    asks = None
    if kind in ("submit", "resume") and not mine and not chap and not answered_stop:
        if known.get("last_kind") == "stop":
            waits = stage_of(known.get("line", ""))
        else:  # The turn is already a woken one, and a second notification or a closed dialog came in it.
            waits = known.get("asks")
        # A Scheduled or Standby stop is no question to him, so it never holds a woken session.
        if waits in (GRILL, QUICK, REVIEW, PEEK):
            asks = waits
            if not blocked:
                target = waits
    # A held check-in sits in Peek while its work goes on (a Running or Peek stop, or a turn woken after one), and in
    # Review once a stop says it finished: he closes a workspace from Review.
    if sticky and not blocked and kind != "failed" and target not in (GRILL, QUICK):
        working = stage_of(line) in RUNS if kind == "stop" else bool(known.get("run_line"))
        target = PEEK if working else REVIEW
    # One session's Done never files a workspace another session still works in: on 2026-12-19 a test session's Done
    # put it in Done over a build that was mid-turn, and he asked why. The other one's own stop files it.
    if kind == "stop" and target == DONE:
        other = others_at_work(ws_id, time.time())
        if other:
            log(f"{ws_id[:8]} {kind} -> Done held: terminal {other[:8]} still works here | {line[:80]}")
            tmp = os.path.join(STATE, f"{ws_id}.held.tmp.{os.getpid()}")
            with open(tmp, "w") as f:   # for the sweep, in case the other one never stops
                json.dump({"line": line, "at": stamp, "look": bool(look)}, f)
            os.replace(tmp, os.path.join(STATE, ws_id + ".held"))
            return RUN
    # A workspace he parked stays there until he writes to it himself.
    if ws and not mine and not sent and stage_now(ws, known.get("icon")) == LATER.lower():
        log(f"{ws_id[:8]} {kind} -> kept in {LATER} | {ws['name']} | {line[:80]}")
        return
    if ws and stage_now(ws, load_names(ws_id).get("icon")) != target.lower():
        time.sleep(MOVE_WAITS.get(given[1], 0))  # A newer event that lands meanwhile wins below.
    lock = open(os.path.join(STATE, ws_id + ".lock"), "a+")
    locks.append(lock)
    fcntl.flock(lock, fcntl.LOCK_EX)
    if not new_page and load_names(ws_id).get("page_at") != known.get("page_at"):
        lock.close()  # A page was filed since this read the state: judge the event again with that page.
        return apply(*given)
    latest = os.path.join(STATE, ws_id + ".latest")
    if os.path.exists(latest) and float(open(latest).read() or 0) > stamp:
        log(f"{ws_id[:8]} {kind} skipped: a newer event already ran")
        return
    with open(latest, "w") as f:
        f.write(repr(stamp))

    # `ws get` leaves out tags, so read this workspace's row from the list.
    ws = next((w for w in cli("ws", "list", "--local") if w["id"] == ws_id), None)
    if not ws:
        log(f"{ws_id[:8]} {kind} skipped: not in this Mac's workspace list")
        return
    foldered = in_folders(ws)
    st = load_names(ws_id)
    # The name is the setting: the mark read here, under the lock, is the workspace's priority. A slow apply reads
    # the name again before it writes (below).
    mark, bare = split_mark(ws["name"])
    _, base, suffix = split_name(bare, st.get("icon"))
    listed, read_base, read_at = ws["name"], base, time.time()
    release = foldered_project(ws) and bool(RELEASE.search(base)) and not st.get("autopinned")
    if release:
        st["autopinned"] = True
        log(f"{ws_id[:8]} pinned: a release workspace | {base}")
    now, filed = time.time(), "last_set" in st
    st.setdefault("seen_at", 0 if filed else now)
    st.setdefault("last_set", base)
    if base != st["last_set"]:
        # The title policy names a workspace just after its first prompt, and a real name
        # replacing its failure label isn't one to hold either.
        if now - st["seen_at"] < SETTLE or placeholder(st["last_set"]):
            log(f"{ws_id[:8]} named: {st['last_set']} -> {base}")
            if transcript and os.path.exists(transcript) and typed(ws, st["last_set"], base, owner_prompts(transcript)[0]):
                st.update(manual=True, renamed_at=now)
        else:  # He renamed it by hand.
            note_former(st, st["last_set"])
            st.update(manual=True, replies=0, shift=False, renamed_at=now)
            log(f"{ws_id[:8]} renamed by hand: {st['last_set']} -> {base}")
        if not has_emoji(base) and transcript:
            first = owner_prompts(transcript)[0]
            # An emoji makes a name look chosen, so ParaDev's own long title gets none and the repair below replaces it.
            if cron or st.get("manual") or not long_own(ws, base):
                base = add_emoji(base, first)
    # The title policy's failure label, or a name nobody chose: try for a real name, at most every 10 minutes.
    if transcript and now - st.get("repair_at", 0) > 600 and os.path.exists(transcript) and (
            placeholder(base) or not (cron or st.get("manual") or has_emoji(base) and not long_own(ws, base))):
        first, last = owner_prompts(transcript)
        if first and (placeholder(base) or unchosen(ws, base, first)):
            st["repair_at"] = time.time()
            new = (None if placeholder(base) else titled(first)) or repaired(first, last)
            log(f"{ws_id[:8]} repair: {base} -> {new or 'none'}")
            if new:
                # Its own guess, from the prompt alone, gets refit's look below. The branch can't show it: a session
                # started with a branch of its own ends in other digits than the workspace's id.
                base, st["manual"], st["guessed"] = new, False, True
    # Any other plain name keeps its words and gets an emoji, an automation run's included, once a turn has ended: by
    # then the title policy has had its try.
    if (kind == "stop" and transcript and os.path.exists(transcript) and not has_emoji(base)
            and ws.get("type") != "main" and not in_workstreams(ws) and now - st.get("emoji_at", 0) > 600):
        first = owner_prompts(transcript)[0]
        if first and not prompt_title(ws, base, first):
            st["emoji_at"] = time.time()
            base = add_emoji(base, first)
    # No name runs past the limit, whoever gave it: ParaDev, a script, an automation or an agent. Only one he typed himself stays.
    # A name it could only cut, since Haiku didn't answer, is shortened again from the long one 10 minutes later.
    was = st.get("clipped") or {}
    again = bool(was) and topic(was["to"]) == topic(base) and now - was.get("at", 0) > 600
    if RENAME and (len(base) > NAME_MAX or again) and not st.get("manual") and ws.get("type") != "main":
        first = owner_prompts(transcript)[0] if transcript and os.path.exists(transcript) else ""
        long = base
        if again:  # With the emoji it may have been given since.
            long = was["from"] if own_emoji(was["from"]) else f"{own_emoji(base)} {was['from']}".strip()
        base, cut = shortened(long, first)
        if cut:
            st["clipped"] = {"from": long, "to": base, "at": time.time()}
        else:
            st.pop("clipped", None)
        log(f"{ws_id[:8]} shortened: {long} -> {base}{' (cut)' if cut else ''}")
    st["automation"], st["answered"] = cron, answered
    st["page"] = page or False
    if kind == "page":
        st["page_at"] = stamp
    st["page_seen"] = bool(page) and not new_page and (seen or bool(st.get("page_seen")))
    if kind == "resume" and not replay and answered_stop and (st.get("failed") or st.get("dead")):
        # He answered the failure and the new turn's dialog closed before his submit's apply ran: the turn runs.
        st.pop("failed", None)
        st.pop("dead", None)
    if kind == "failed":
        st["failed"] = True  # A replay files it as failed again, not as the submit before it.
        if not replay:
            st["said_at"] = stamp
            st["tz"] = session_tz()  # The clock the line was said on, which the sweep reads it on.
    if kind in ("stop", "submit"):
        st["last_kind"] = kind
        st["line"] = line
        st["look"] = bool(look) and kind == "stop"
        if not replay:
            st.pop("dead", None)  # A new turn: the session runs again.
            st.pop("failed", None)
            st["said_at"] = stamp
            st["tz"] = session_tz()
    if sticky:
        st["checkin_review"] = since
    else:
        st.pop("checkin_review", None)
    if not swept:  # The sweep only redraws: it isn't a check-in.
        waited = st.get("waiting_since")
        track_run(st, kind, line, mine or chap, now)
        if kind == "stop" and stage_of(line) in RUNS:
            track_done(st, ws_id, line, now)
        if sticky and target == REVIEW:  # The tag counts his wait, not a run's countdown.
            st.pop("due_at", None)
            st.pop("done", None)
            st["waiting_since"] = waited or now
    if swept and target == PEEK and not st.get("due_at"):  # as_peek moved a line the sweep found in Review.
        st["due_at"] = due_at(line, st.get("said_at") or now)
    if target in RUNS:
        # A page published mid-turn files the workspace in Running; the wait an earlier Grill or
        # Quick started is over, so the name stops counting it.
        # The conductor's waits on its watcher, not on him, so it shows no wait either.
        st.pop("waiting_since", None)
    if asks:
        st["asks"] = asks
    elif kind in ("stop", "submit", "failed"):
        st.pop("asks", None)
    if kind == "submit":
        st["woke"] = not (mine or chap)
        if sent:
            st["page_sent"] = sent
    elif kind == "stop" and stage_of(line) not in RUNS:
        st.pop("run_line", None)
    elif kind == "stop":
        said = said_from(st, line, now)
        # The same words again keep when they were first said, unless they now name a later time: "tomorrow 9 AM" once it came.
        if line != st.get("run_line") or said == now < (due_at(line, now) or 0):
            st["run_line"], st["run_at"] = line, said
    if rollout:  # Codex's: `transcript` is then a copy of it, and the key of that name stays Claude's.
        st["rollout"] = rollout
    elif transcript:
        st["transcript"] = transcript
    if mine:
        st["replies"] = st.get("replies", 0) + 1
        st["shift"] = st.get("shift") or bool(SHIFT.search(prompt))
        st["asked"] = bool(ASK_RENAME.search(prompt))
    if kind == "stop" and transcript and st.pop("asked", False) and has_emoji(base):
        new = asked_name(base, owner_prompts(transcript, says_the_work)[1], agent_before(transcript))
        log(f"{ws_id[:8]} rename asked: {base} -> {new or 'keep'}")
        if new:
            note_former(st, base)
            base, st["manual"], st["renamed_at"] = new, False, now
            st.update(replies=0, shift=False)
    if (kind == "stop" and transcript and st.get("shift") and st.get("replies", 0) >= CHECK_EVERY
            and now - st.get("renamed_at", 0) > HOLD and has_emoji(base) and not in_workstreams(ws)):
        first, last = owner_prompts(transcript, says_the_work, latest=6)  # Three can all be nits on one detail.
        new = renamed(base, first, last, st.get("manual"), st.get("history", [])[-3:], agent_before(transcript))
        log(f"{ws_id[:8]} rename check: {base} -> {new or 'keep'}")
        st.update(replies=0, shift=False)
        if new:
            note_former(st, base)
            base, st["manual"], st["renamed_at"] = new, False, now
    # A name written from the first prompt alone gets one look once the agent has answered. ParaDev's own second try is
    # lost when this hook writes a countdown into the name, which it takes for a rename by hand. Only a branch ParaDev
    # named, ending in the workspace's id, or this hook's own guess shows that a model wrote the name: `ws create --name`
    # may be anyone's choice.
    if (kind == "stop" and transcript and st.get("fit", 0) < FIT_TRIES and not cron and not st.get("manual")
            and not st.get("renamed_at")
            and (st.get("guessed") or str(ws.get("branch") or "").endswith("-" + ws_id[:8]))
            and has_emoji(base) and ws.get("type") != "main" and not in_workstreams(ws)):
        first, last = owner_prompts(transcript, says_the_work) if os.path.exists(transcript) else ("", [])
        said = agent_around(transcript)[1] if first else ""
        if said:
            new = refit(base, first, last, said)
            st["fit"] = FIT_TRIES if new else st.get("fit", 0) + 1
            log(f"{ws_id[:8]} name check: {base} -> {'keep' if new == base else new or 'none'}")
            if new and new != base:
                note_former(st, base)
                base, st["renamed_at"] = new, now
    folder = target
    last_set = base
    if time.time() - read_at > RECHECK_AFTER:
        # Haiku or a slow CLI ran since the read, and ParaDev takes his edits without this lock: a mark he typed or
        # deleted meanwhile stands, and so does a topic he renamed, over the one Haiku made. A read that fails or
        # names nothing writes nothing: main()'s retry runs the event again from a fresh read (.latest is this stamp).
        try:
            got = cli("ws", "get", ws_id, "--local")
        except Exception as e:
            lock.close()
            raise RuntimeError(f"name check failed, nothing written: {e}")
        fresh = got.get("name") if isinstance(got, dict) else None
        if not isinstance(fresh, str) or not fresh:
            lock.close()
            raise RuntimeError("name check read no name, nothing written")
        if fresh != listed:
            listed = fresh
            mark, bare = split_mark(fresh)
            his = split_name(bare, st.get("icon"))[1]
            if his != read_base:
                log(f"{ws_id[:8]} renamed during the event: kept {his} over {base}")
                base, last_set = his, read_base  # The next event sees his rename as one by hand.
    marked, mark = mark, settle_auto(ws_id, st, ws, mark, seen=filed)
    if marked != mark and mark != "urgent":  # Not a session's ⭐ on its way to 🚨.
        why = "the stall is over"
        log(f"{ws_id[:8]} auto {MARKS[marked]} off: {why} | {base}")
    pin = release or (bool(mark) and foldered and not st.get("auto"))
    if pin and not release:
        log(f"{ws_id[:8]} pinned: marked {mark} | {base}")
    if pin:
        ws["tags"], foldered = PINNED.lower(), False
    if mark:
        st["priority"] = mark
    else:
        st.pop("priority", None)
    # "Running until 6:30" keeps its countdown even when a page or dialog outranks Running; his
    # reply starts a new turn, so the time the last one promised no longer stands.
    st["tag"] = name_tag(st, now)
    args, icon = [], None
    if pin:
        args += ["--tag", PINNED]
    if not foldered:
        st["icon"] = icon = folder.split()[0]
        if (ws.get("tags") or "").lower() == AUTOMATION:
            args.append("--clear-tags")  # Its own "Automation" folder in every project.
    elif (ws.get("tags") or "").lower() != folder.lower():  # ParaDev stores tags lowercased.
        args += ["--tag", folder]
    name = compose(mark, icon, base, st["tag"])
    st["last_set"] = last_set
    save_names(ws_id, st)
    if listed != name:
        args += ["--name", name]
    if args:
        cli("ws", "update", ws_id, "--local", *args)
    # The name holds no stage icon in a folder, so a kept one would read the name's own emoji as the stage's ("🔥 Hot
    # path") and refile it on every sweep. Only once the write went through: a failed one leaves the icon on screen.
    dropped = not mark and st.pop("auto", None)  # The name is written, so no ⭐ of the hook's is left on it.
    if foldered and "icon" in st:
        dropped = st.pop("icon") or dropped
    if dropped:
        save_names(ws_id, st)
    log(f"{ws_id[:8]} {kind} -> {folder} | {name} | {'changed' if args else 'same'} | {line[:80]}")
    if first_run:
        try:
            supersede(ws_id, read_base)  # The automation's own name, before the limit shortened it.
        except Exception as e:
            log(f"{ws_id[:8]} supersede error: {e}")
    return folder  # Missed-stop recovery reads it; the early returns, which file nothing, give None.


def answered_run(st):
    """Whether he wrote to an automation run. Runs from before the hook kept that flag are
    read from the transcript: any prompt of his after the automation's own counts."""
    if "answered" in st:
        return st["answered"]
    path = st.get("transcript")
    if not path or not os.path.exists(path):
        return True  # Can't tell, so leave it open.
    first, last = owner_prompts(path)
    return any(p != first for p in last)


def dirty(path):
    """Whether a worktree has uncommitted changes, which archiving would delete."""
    if not path or not os.path.isdir(path):
        return False
    out = subprocess.run(["git", "-C", path, "status", "--porcelain"], capture_output=True, text=True)
    return out.returncode != 0 or bool(out.stdout.strip())


def superseded(w, st):
    """An earlier run of the same automation closes when he never answered it, its agent
    stopped, he didn't park or pin it, and its worktree holds no uncommitted work."""
    return (not w.get("archivedAt") and st.get("last_kind") == "stop"
            and stage_of(st.get("line", "")) not in RUNS and not answered_run(st)
            and in_folders(w) and stage_now(w, st.get("icon")) != LATER.lower()
            and not dirty(w.get("worktreePath")))


def topic(name):
    """A name without its leading emoji."""
    return name.partition(" ")[2] if has_emoji(name) and " " in name else name


def supersede(ws_id, name):
    """A new automation run replaces the earlier runs' workspaces, so each automation keeps
    one open. The automation is the one whose log lists this run, since the hook may have added an emoji to the
    run's name alone. When no log lists it, only the exact name counts."""
    autos = [a for a in cli("automations", "list") or [] if topic(a.get("name") or "") == topic(name)]
    runs = [(a["name"], {r.get("v2WorkspaceId") for r in cli("automations", "logs", a["id"]) or []}) for a in autos]
    own = [ids for _, ids in runs if ws_id in ids] or [ids for named, ids in runs if named == name]
    olds = set().union(*own)
    olds.discard(ws_id)
    olds.discard(None)
    spaces = {w["id"]: w for w in cli("ws", "list", "--local")}
    for old in sorted(olds & set(spaces)):
        if superseded(spaces[old], load_names(old)):
            cli("ws", "archive", old, "--local")
            log(f"{old[:8]} archived: superseded by {ws_id[:8]} | {spaces[old]['name']}")




def his_next(ws_id, path, now):
    """Whether a message he sent still waited in Claude Code's queue when this stop's hook started, at `now`. His `submit`
    can run as he sends it, before the stop, and nothing fires when the message leaves the queue and its turn starts. So
    the stop, though later, isn't the newest word: on 2027-01-01 it filed a working session in Done for two minutes, until he wrote again.
    The queue's rows say what waits. Claude Code writes a message's row only once its hooks ran, so while his own mark
    (<ws>.mine) has no row yet, this looks again until PROMPT_HOOKS after the mark. When the message's turn never starts,
    the sweep files the stop (missed_stop)."""
    mine = mark_time(os.path.join(STATE, ws_id + ".mine"))
    if mine is not None and mine > now:  # That submit is newer than this stop and wins by itself.
        mine = None
    while True:
        waiting, landed = his_queue(path, now, mine)
        if waiting or landed or mine is None or time.time() >= mine + PROMPT_HOOKS:
            return waiting
        time.sleep(0.25)


def his_queue(path, now, mine):
    """(whether a message of his waits in the queue at `now`, whether the prompt he marked at `mine` has its row), from
    the transcript's rows in order. A `remove` names the message it took. A `dequeue` doesn't, so the `user` row it
    starts says which. A turn he typed also drops what was queued before it: the session restarted and lost its queue.
    A slash command never counts, since /compact starts no turn."""
    try:
        with open(path, "rb") as f:
            f.seek(max(0, f.seek(0, 2) - WROTE_TAIL))
            rows = f.read().splitlines()
    except (OSError, TypeError):
        return False, True
    queue, landed = [], False
    for raw in rows:
        if b'"tool_result"' in raw or not any(k in raw for k in (b'"queue-operation"', b'"user"', b'"queued_command"',
                                                                 b'"SessionStart:resume"')):
            continue
        try:
            o = json.loads(raw)
        except ValueError:
            continue
        at = stamp_of(o.get("timestamp")) if isinstance(o, dict) else None
        if not at or o.get("isMeta") or o.get("isSidechain") or o.get("isCompactSummary"):
            continue
        kind, operation = o.get("type"), o.get("operation")
        sub = {k: o[k] if isinstance(o.get(k), dict) else {} for k in ("message", "attachment")}
        said = words_in(o.get("content") or sub["message"].get("content") or sub["attachment"].get("prompt"))
        late = at > now
        if mine and at >= mine - PROMPT_LAG and owners(said):
            first, landed = not landed, True
            # The marked message's own row can come after the stop's hook started.
            late = late and not (first and operation == "enqueue" and at <= mine + PROMPT_HOOKS)
        if late:
            continue
        if sub["attachment"].get("hookName") == "SessionStart:resume" or operation == "popAll":
            queue = []
        elif operation == "enqueue":
            if owners(said) and not said.lstrip().startswith("/") and not says_open(said):
                queue.append((at, said))
        elif operation == "remove" or kind == "user":
            took = next((q for q in queue if q[1] == said), None)
            if took:
                queue.remove(took)
            sent = o["sentAtMs"] / 1000 if type(o.get("sentAtMs")) in (int, float) else (
                at if o.get("promptSource") in ("typed", "suggestion_accepted") else 0)
            queue = [q for q in queue if q[0] >= sent]
    return bool(queue), landed


def says_open(said):
    """Whether it's only "open", which Fleet answers itself, so it starts no turn."""
    return False


def between_turns(path, now):
    """Whether the transcript's last turn finished and nothing has started since: its newest turn row is the end's own
    (turn_duration, or a stop_hook_summary that sent nothing back). A queue-operation row says nothing: a queued prompt
    that runs writes a user row, and one he takes back never does. A row stamped after `now`, when the failure came, is a
    later turn's, unless it's an error: a failure's own row can follow it."""
    try:
        with open(path, "rb") as f:
            f.seek(max(0, f.seek(0, 2) - 1_000_000))
            rows = f.read().splitlines()[::-1]
    except (OSError, TypeError):
        return False
    for raw in rows:
        try:
            o = json.loads(raw)
        except ValueError:
            continue
        if not isinstance(o, dict) or o.get("isSidechain"):
            continue
        kind, sub = o.get("type"), o.get("subtype")
        if kind == "system" and sub == "turn_duration":
            return True
        if kind == "system" and sub == "stop_hook_summary":
            failed = o.get("failedHookErrorIndexes") or []  # A hook that only failed is in hookErrors as well.
            return all(i in failed for i in range(len(o.get("hookErrors") or [])))
        if kind in ("user", "assistant", "attachment") or kind == "system" and sub == "api_error":
            if (stamp_of(o.get("timestamp")) or 0) > now and not (o.get("isApiErrorMessage") or sub == "api_error"):
                continue
            return False
    return False


def idle_failure(event, now):
    """Whether this failure belongs to no turn: the session had finished and sat idle. A failed turn writes a row of its
    own, sometimes after the hook starts, so the rows get USAGE_ROW_WAIT seconds to appear. On 2026-12-25 a session
    whose Review was 54 minutes old got a StopFailure with no row, moved to Quick, and got the hook's ⭐ 15 minutes
    later with nothing waiting. Of 236 failures logged since 12-15, 9 were this kind."""
    started = time.monotonic()
    while between_turns(event.get("transcript_path"), now):
        if time.monotonic() - started >= USAGE_ROW_WAIT:
            return True
        time.sleep(0.25)
    return False


def usage_failure(event, now):
    """A generic 429 alone does not establish that the subscription ran out. Claude Code can run this hook before it
    writes the limit row (2026-12-20: the row came after the hook read, and a weekly limit filed as
    a Quick), so a tail that hasn't settled is read again for up to USAGE_ROW_WAIT seconds. The forked child runs
    this, so the wait holds no session."""
    if event.get("error") == "usage_limit_reached":
        return True
    if event.get("error") not in (None, "", "rate_limit", "rate_limit_error", "rate_limit_exceeded"):
        return False
    started = time.monotonic()
    while True:
        verdict = usage_row(event, now)
        if verdict is not None or time.monotonic() - started >= USAGE_ROW_WAIT:
            return bool(verdict)
        time.sleep(0.25)


def usage_row(event, now):
    """True when the transcript's last turn row is a usage-limit error from this stop, False when the row can't be
    read or a prompt sent after the stop started a new turn, None otherwise (the turn's own rows, another API
    error a retry may follow, a row still being written, nothing), which a late limit row may follow. `now` is when
    the hook started: a limit row stamped up to 5 s after it counts, since the hook can run before the row is
    stamped."""
    try:
        with open(event["transcript_path"], "rb") as f:
            f.seek(max(0, f.seek(0, 2) - 65536))
            rows = f.read().splitlines(keepends=True)[::-1]
    except (KeyError, OSError, TypeError):
        return False
    turn = []
    for raw in rows:
        if not raw.endswith(b"\n"):
            continue
        try:
            row = json.loads(raw)
        except ValueError:
            if not turn:
                return None  # a row still being written: read again
            break  # the tail began mid-row
        if isinstance(row, dict) and not row.get("isSidechain") and row.get("type") in ("assistant", "user"):
            when = stamp_of(row.get("timestamp"))
            if row.get("type") == "user" and when is not None and when > now:
                return False
            turn.append((row, when))
    if not turn:
        return None
    row, when = turn[0]
    if row.get("type") != "assistant" or row.get("isApiErrorMessage") is not True \
            or row.get("apiError") != "usage_limit_reached":
        return None
    return when is not None and -5 <= now - when < 60 and row.get("sessionId") == event.get("session_id")






def main():
    kind = sys.argv[1] if len(sys.argv) > 1 else ""
    if kind == "sweep":
        return sweep_once()
    if kind == "priority":
        return priority_command(sys.argv[2:])
    if kind == "name":
        return name_command(sys.argv[2:])
    if kind == "facts":
        return facts_command(sys.argv[2:])
    if kind == "prompts":
        return prompts_command(sys.argv[2:])
    if kind == "said":
        return said_command(sys.argv[2:])
    event = json.loads(sys.stdin.read() or "{}")
    ws_id = os.environ.get("SUPERSET_WORKSPACE_ID")
    if kind not in ("submit", "stop", "blocked", "resume", "page", "failed") or not ws_id \
            or not os.environ.get("SUPERSET_TERMINAL_ID") or headless(event):
        return
    # Claude only: Codex has no cron jobs. In a tag, which every reader here takes for a machine's words.
    if kind == "submit" and AGENT == "claude" and owners(event.get("prompt")) \
            and by_timer(event.get("transcript_path"), event["prompt"]):
        event["prompt"] = f"<scheduled-prompt>\n{event['prompt']}\n</scheduled-prompt>"
    if kind == "page" and not PAGE.search((event.get("tool_input") or {}).get("command") or ""):
        return
    # A stop this hook already sent back once (below) is applied as it stands.
    retry = bool(event.get("stop_hook_active"))
    os.makedirs(STATE, exist_ok=True)
    stamp, parent = time.time(), os.getppid()
    try:
        note_zone(event.get("session_id"), stamp)
    except Exception as e:  # A hook must never break the session.
        log(f"{ws_id[:8]} zone record error: {e}")
    if kind in ("blocked", "resume") and nested(parent):
        return  # A `claude -p` a Bash tool started asks no one; its refusals never resume.
    # Claude only: the removal check is Claude Code's, and a Codex approval always waits on a person.
    if kind == "blocked" and AGENT == "claude" and refused_for_him(event):
        return
    marker = os.path.join(STATE, ws_id + ".blocked")
    tool_name = event.get("tool_name") or ("Elicitation:" + str(event.get("mcp_server_name")))
    tool, by_name = mark_of(tool_name, event.get("tool_input"))
    try:
        waiting = json.load(open(marker))
        if waiting and not all(isinstance(t, str) for t in waiting):
            waiting = [json.dumps(waiting, sort_keys=True)]  # The one-tool marker from before.
    except (FileNotFoundError, ValueError):
        waiting = []
    times = dialog_times(ws_id, waiting)
    if kind == "blocked":
        if by_name:  # Asked again, perhaps after one he refused: it counts from now.
            times = [(k, t) for k, t in times if k != tool]
        # AskUserQuestion fires both PreToolUse and PermissionRequest; one answer clears both.
        if not (by_name and tool in waiting):
            waiting.append(tool)
    elif kind == "resume":
        done = [tool] if tool in waiting else []
        # Only a tool that waited clears it: a background subagent's tools keep running.
        if not done:
            return
        for w in done:
            waiting.remove(w)
    elif kind == "submit" and owners(event.get("prompt")):
        waiting = []  # He's at the terminal; whatever was open, he's dealt with it.
        try:  # Now, not in the child: an older event's apply that runs first must see he answered (apply, replied).
            touch(os.path.join(STATE, ws_id + ".mine"), stamp)
        except OSError as e:
            log(f"{ws_id[:8]} mine mark error: {e}")
    # A test chat an agent types into isn't him at his desk, whatever it says. nested() last: it walks the tree.
    asked = kind == "submit" and owner_wrote(event.get("prompt")) and not nested(parent)
    if asked:
        try:  # Now, not in the child: a quick stop must see it (the check-in, the sticky Review).
            note_owner(ws_id, stamp)
        except OSError as e:
            log(f"{ws_id[:8]} owner mark error: {e}")
    if kind in ("stop", "submit") and waiting:
        done = resolved(waiting, event.get("transcript_path"))
        waiting = [w for w in waiting if w not in done]
    if waiting:
        try:  # Before the marker, so an entry there never reads an earlier dialog's time.
            tmp = f"{marker}_at.tmp.{os.getpid()}"
            with open(tmp, "w") as f:
                json.dump(pair_times(waiting, times, stamp), f)
            os.replace(tmp, marker + "_at")
        except OSError as e:
            log(f"{ws_id[:8]} dialog time error: {e}")
        with open(marker, "w") as f:
            json.dump(waiting, f)
    elif os.path.exists(marker):
        close_dialogs(marker)
    # Read the reply now: by the time the child runs, the next turn may have started.
    text = reply_text(event) if kind == "stop" else ""
    wrote = last_line(event, text) if kind == "stop" else ""
    line = as_peek(wrote)  # Before every check below, so a Review that files as Peek answers to Peek's rules.
    if kind == "stop" and stage_of(line) in (RUN, SCHEDULED):
        try:
            line = as_peek(line, held=held_for_look(ws_id))  # A Running stop under a check-in's hold files as Peek.
        except Exception as e:  # A hook must never break the session.
            log(f"{ws_id[:8]} review hold error: {e}")
    if kind == "stop":  # Before every check below too, and before anything saves the line.
        line = asleep_or_not(load_names(ws_id), line, event.get("transcript_path"), stamp, parent)
    # Agents end Running turns on a time already past, a UTC clock, or none, and then the sidebar
    # shows a wrong time and session-watch can't tell when they're late. Send
    # the turn back once to fix its last line; Claude Code sets stop_hook_active on the retry.
    # At most once per SEND_BACK_GAP per workspace: on 2026-11-23 one session ended 37
    # turns in an hour on "STATE: running", and each was sent back.
    owed = standby = None
    also = f" Also: {owed}" if owed else ""
    sent = os.path.join(STATE, ws_id + ".sentback")
    recent = os.path.exists(sent) and time.time() - os.path.getmtime(sent) < SEND_BACK_GAP
    if kind == "stop" and not retry and (not recent or standby not in (None, "unregistered")) and not waiting \
            and not nested(parent):
        stands = held(load_names(ws_id), line)
        now = time.strftime("%-I:%M %p")
        form = "format" in RULES
        shape = shape_problem(line, text) if form and line == stands else None
        misfiled = ending_problem(line, text) if form and line == stands and opened(line) else None
        if not misfiled and form and line == stands and stage_of(stands) == DONE:
            try:
                misfiled = unfiled_problem(ws_id, text, event.get("transcript_path"))
            except Exception as e:  # A hook must never break the session.
                log(f"{ws_id[:8]} unfiled check error: {e}")
        problem = None
        if stands and not opened(stands):
            if form:
                problem = "no opening"
                reason = ("Your reply's last line starts with none of the openings in ~/.claude/CLAUDE.md "
                          "(Grill:, Quick:, Review:, Peek until H:MM:, Running until H:MM:, Scheduled until H:MM:, Done:, Parked:), so the "
                          "sidebar can't file this workspace. Add one last line that starts with the opening "
                          f"that fits. It is {now} now. Don't redo any work. (session-stage hook)")
        elif shape:
            problem = "shape"
            reason = (f"Your reply's ending is hard to scan: {shape} Rewrite only the ending, don't "
                      "redo any work. (session-stage hook)")
        elif misfiled:
            problem, why = misfiled
            lead = "Your Done can't stand yet" if problem == "unfiled" else "Your last line files this turn in the wrong section"
            reason = f"{lead}: {why} It is {now} now. (session-stage hook)"
        elif "waker" in RULES:
            says = stage_of(stands).split()[-1] if stage_of(stands) in RUNS else "Running"
            problem = eta_problem(stands) if stage_of(stands) in RUNS else None
            meant = says if line == wrote else (
                "Running, and nothing of yours is running, so it files as Scheduled" if says == "Scheduled"
                else "Scheduled, and work of yours still runs, so it files as Running" if says == "Running"
                else "Running under a check-in that waits on his look, so it files as Peek" if stage_of(wrote) in (RUN, SCHEDULED)
                else "Review and names your next check, so it files as Peek")
            reason = (f"Your last line says {meant}, but {problem}. It is {now} now. End the turn "
                      + ("again with the last line `Scheduled until tomorrow 9:00 AM:` naming when you wake and what you'll "
                         "check: AM or PM always, and the day when it isn't today. Keep a timer, cron job or background "
                         "command that wakes you then. " if says == "Scheduled" else
                         f"again with the last line `{says} until H:MM:` naming when the work should "
                         f"be done, within the next few hours, with {waker_words()}. For a later time, name the day too. ") +
                      "Don't redo any work. (session-stage hook)")
            waits = False
            if not problem and not waits and line == stands and stage_of(stands) in RUNS and event.get("transcript_path"):
                try:
                    alarm = waker_running(event["transcript_path"], parent)
                except Exception as e:  # A hook must never break the session.
                    log(f"{ws_id[:8]} waker check error: {e}")
                    alarm = True
                if not alarm:
                    problem = "no timer"
                    reason = (f"Your last line says {meant}, but no timer is running that wakes you by "
                              "then. The work itself (a land, deploy, test run or `heavy` call) is never "
                              "the only waker, since a hung run never ends. Start one with the Bash tool's "
                              "run_in_background that ends by your stated time, and give it the event's "
                              "test so it also ends when the thing you wait on happens: `end=$(( $(date +%s) "
                              "+ <seconds> )); until [ $(date +%s) -ge $end ]; do <test> && break; sleep 30; "
                              "done`. Work you started in the background wakes you itself, so then the plain "
                              "clock loop is enough. A cron job made before this session last restarted counts once CronList "
                              "shows it. Then end the turn again. It is "
                              f"{now} now. Don't redo any work. (session-stage hook)")
        if problem:
            print(json.dumps({"decision": "block", "reason": reason + also}))
            open(sent, "w").close()
            log(f"{ws_id[:8]} stop sent back: {problem} | {stands[:80]}")
            return
    # A long run checks in with him once he's around (see the docstring; user, 2026-12-11).
    if kind == "stop" and not retry and not waiting and "checkin" in RULES:
        stands = held(load_names(ws_id), line)
        try:
            why = checkin_reason(ws_id, load_names(ws_id), stands, event.get("transcript_path"), time.time())
        except Exception as e:  # A hook must never break the session.
            log(f"{ws_id[:8]} check-in error: {e}")
            why = None
        if why and not nested(parent):  # Last: nested() walks the process tree.
            save_checkin(ws_id, {"at": time.time(), "pending": True})
            print(json.dumps({"decision": "block", "reason": checkin_ask(why, time.strftime("%-I:%M %p"))}))
            log(f"{ws_id[:8]} stop sent back: check-in, {why} | {stands[:80]}")
            return
    # A Grill or Quick that asks how something looks, with no page since his last prompt, goes back once per
    # prompt, with its own marker (visual_question above; user, 2026-12-14).
    if kind == "stop" and not retry and not waiting and event.get("transcript_path") and "mock" in RULES:
        stands = held(load_names(ws_id), line)
        if line == stands and stage_of(stands) in (GRILL, QUICK):
            try:
                due = mock_due(text, event["transcript_path"])
            except Exception as e:  # A hook must never break the session.
                log(f"{ws_id[:8]} mock check error: {e}")
                due = None
            mark = os.path.join(STATE, ws_id + ".mockback")
            try:
                with open(mark) as f:
                    asked = f.read()
            except OSError:
                asked = ""
            if due and asked != str(due[0]) and not nested(parent):
                with open(mark, "w") as f:
                    f.write(str(due[0]))
                publish = "`paradev pages publish`"
                print(json.dumps({"decision": "block", "reason": (
                    f"Your {stage_of(stands).split()[-1]} asks how something looks (\"{due[1]}\") and this turn "
                    "shows no mock. Before asking, put a quick, scrappy mock on a page: an HTML or SVG sketch, "
                    "a hacked render, or a marked-up screenshot, one labeled frame per option, low fidelity is "
                    f"fine. Publish it with {publish}, name it in the question, and end the turn again. If no "
                    "picture could help this decision, add a line `No mock: <why>` above the last line instead. "
                    "(session-stage hook)" + also)}))
                log(f"{ws_id[:8]} stop sent back: no mock | {due[1][:60]} | {stands[:80]}")
                return
    # A Done or Review after UI edits with no Verify page since goes back once per edit, with its
    # own marker, so the line checks above don't use it up.
    if kind == "stop" and not retry and not waiting and not nested(parent) and event.get("transcript_path") \
            and "verify" in RULES:
        stands = held(load_names(ws_id), line)
        if stage_of(stands) in (DONE, REVIEW) and not LEFT_UNVERIFIED.search(text):
            due = review = None
            try:
                edit, page_ts, where = verify_scan(event["transcript_path"])
                due = edit if edit and edit[0] > page_ts else None
            except Exception as e:  # A hook must never break the session.
                log(f"{ws_id[:8]} verify check error: {e}")
            mark = os.path.join(STATE, ws_id + ".verifyback")
            if due and (open(mark).read() if os.path.exists(mark) else "") != due[0]:
                with open(mark, "w") as f:
                    f.write(due[0])
                how = ("that shows the change working (screenshots or a short video of the built app) with "
                       "`paradev pages publish`.")
                print(json.dumps({"decision": "block", "reason": (
                    f"This session edited UI ({os.path.basename(due[1])}) after its last Verify page, "
                    f"and the turn ends Done or Review. Publish a Verify page {how} Put \"verify\" in its --title, "
                    "open it in the sidebar, and end with `Review:` naming it. If nothing can show the "
                    "change, add a line `Unverified: <what>, needs <fixture>` above the last line "
                    "instead, and end with `Review:`. (session-stage hook)" + also)}))
                log(f"{ws_id[:8]} stop sent back: no verify page | {due[1]} | {stands[:80]}")
                return
    # A Done that files as Review, or as Quick (done_nudge), goes back once per stop, a retry of another check's send-back included, so the chat and the
    # sidebar say the same word (unseen_look above). After the Verify check, whose `Unverified:` line or page brings this on.
    if kind == "stop" and not waiting and "format" in RULES:
        stands = held(load_names(ws_id), line)
        mark = f"{os.path.join(STATE, ws_id)}.{event.get('session_id')}.unseenback"  # Another session here gets its own.
        if not retry:
            with contextlib.suppress(OSError):
                os.unlink(mark)
        asks = done_nudge(stands) if re.match(r"\W*done\b", stands.lower()) else None
        if line == stands and (asks or stage_of(stands) == DONE) and not os.path.exists(mark):
            try:
                why = asks or unseen_look(ws_id, stands, text, event.get("transcript_path"))
                if why and not nested(parent):
                    open(mark, "w").close()  # No marker, no send-back: without one every retry would go back again.
                else:
                    why = None
            except Exception as e:  # A hook must never break the session.
                log(f"{ws_id[:8]} unseen page check error: {e}")
                why = None
            if why:
                reason = nudge_ask(asks) if asks else unseen_ask(why)
                print(json.dumps({"decision": "block", "reason": reason + also}))
                log(f"{ws_id[:8]} stop sent back: Done files as {'Quick' if asks else 'Review'} | {stands[:80]}")
                return
    # While a check-in waits on him, the last line says what to look at (see the docstring).
    if kind == "stop" and not retry and not waiting and "checkin" in RULES:
        stands = held(load_names(ws_id), line)
        try:
            ends = stage_of(stands)
            holding = ends in (DONE, LATER) and held_for_look(ws_id)
        except Exception as e:  # A hook must never break the session.
            log(f"{ws_id[:8]} review hold error: {e}")
            holding = False
        if holding and not nested(parent):
            where = "Review"
            print(json.dumps({"decision": "block", "reason": held_ask(where, time.strftime('%-I:%M %p')) + also}))
            log(f"{ws_id[:8]} stop sent back: held in {where} | {stands[:80]}")
            return
    # A turn that waits on him with a clock timer still running, and nothing else the session started still
    # running, goes back once per set of timers: the timer would only wake the session to re-read its whole
    # context and end on the same line. After the other send-backs, since a retry gets none: it never takes a stop
    # from another check.
    if kind == "stop" and not retry and not waiting and event.get("transcript_path") and "timers" in RULES:
        stands = held(load_names(ws_id), line)
        if line == stands and stage_of(stands) in (GRILL, QUICK, REVIEW, DONE, LATER):
            try:
                timers = idle_timers(event["transcript_path"])
            except Exception as e:  # A hook must never break the session.
                log(f"{ws_id[:8]} idle timer check error: {e}")
                timers = []
            mark = os.path.join(STATE, ws_id + ".timerback")
            key = "\n".join(sorted(timers))
            try:
                with open(mark) as f:
                    asked = f.read()
            except OSError:
                asked = ""
            if timers and asked != key and not nested(parent):
                with open(mark, "w") as f:
                    f.write(key)
                stop = "Stop it with TaskStop"
                loop = ("replace it with one loop that ends "
                        "when that happens or at the deadline: `end=$(( $(date +%s) + <seconds> )); until [ $(date +%s) "
                        "-ge $end ]; do <test> && break; sleep 30; done`")
                print(json.dumps({"decision": "block", "reason": (
                    f"Your last line says {stage_of(stands).split()[-1]}, but {len(timers)} clock "
                    f"timer{'s' if len(timers) > 1 else ''} still run{'' if len(timers) > 1 else 's'} and nothing "
                    "else you started is running, so it would only wake you to re-read this session and end on the "
                    f"same line. {stop}: his reply wakes you. If you're waiting on something outside "
                    f"this session (a PR, a cloud lane, another session's land), {loop}, and end on "
                    "`Running until H:MM:`. It is "
                    f"{time.strftime('%-I:%M %p')} now. Don't redo any work. (session-stage hook)" + also)}))
                log(f"{ws_id[:8]} stop sent back: idle timer under {stage_of(stands)} | {stands[:80]}")
                return
    if kind == "stop":
        try:
            answer_checkin(ws_id, held(load_names(ws_id), line), stamp)
        except Exception as e:  # A hook must never break the session.
            log(f"{ws_id[:8]} check-in answer error: {e}")
    if os.fork():
        return  # The turn continues; the child does the CLI work.
    os.setsid()
    null = os.open(os.devnull, os.O_RDWR)
    for fd in (0, 1, 2):  # Claude Code waits for the hook's output to close.
        os.dup2(null, fd)
    child(ws_id, kind, line, stamp, event, parent, bool(waiting), kind == "submit" and owners(event.get("prompt")),
          look=kind == "stop" and bool(LEFT_UNVERIFIED.search(text)))
    os._exit(0)




def child(ws_id, kind, line, stamp, event, parent, marker_open, mine, look=False):
    """The forked child's work: files the event (apply), and opens a page just published."""
    if nested(parent):
        log(f"{ws_id[:8]} {kind} skipped: a nested claude")
        return
    rollout = None
    if kind == "failed" and AGENT != "codex" and idle_failure(event, stamp):  # Claude only: reads Claude's transcript rows.
        log(f"{ws_id[:8]} failed skipped: its turn had already finished ({event.get('error')})")
        return
    if kind == "stop" and AGENT != "codex" and his_next(ws_id, event.get("transcript_path"), stamp):  # Claude only: its queue.
        log(f"{ws_id[:8]} stop skipped: his next message was already queued | {line[:80]}")
        return
    if kind == "failed" and usage_failure(event, stamp):
        line = USAGE_LIMIT  # Before the notice: a usage limit isn't an ask, so it must not alert High.
    # A loaded Mac can stall the ParaDev CLI for minutes, and a lost update leaves the wrong
    # stage until the next event, so try again; a newer event that lands meanwhile wins.
    opened_page, put_up = kind != "page", True
    for wait in RETRY_WAITS:
        time.sleep(wait)
        try:
            if not opened_page:
                open_page(ws_id, event.get("tool_response"))
                opened_page = True
            folder = apply(ws_id, kind, line, stamp, event.get("prompt") or "", event.get("transcript_path"), look=look,
                           put_up=put_up, rollout=rollout)
            break
        except Exception as e:  # A hook must never break the session.
            log(f"{ws_id[:8]} {kind} error: {e}")


DEAD_AFTER = 15 * 60  # A transcript this quiet, with no Claude process, is a dead session.


def claude_cwds():
    """Working directories of every Claude Code process on this Mac. ps's comm is the name a process was started with:
    a full path from a resume or a wrapper, plain "claude" from a shell (2026-12-19), so match its last part. Not ucomm:
    Claude retitles that to its version ("2.1.333")."""
    out = subprocess.run(["/bin/ps", "-axo", "pid=,comm="], capture_output=True, text=True, timeout=30).stdout
    rows = [(p, c.strip()) for p, _, c in (l.strip().partition(" ") for l in out.splitlines())]
    pids = [p for p, c in rows if os.path.basename(c) == "claude"]  # Claude only: Codex's are added apart.
    if not pids:
        return []
    out = subprocess.run(["/usr/sbin/lsof", "-a", "-d", "cwd", "-p", ",".join(pids), "-Fn"],
                         capture_output=True, text=True, timeout=30).stdout
    return [l[1:] for l in out.splitlines() if l.startswith("n/")]


def claude_in(ws, cwds):
    """Whether a Claude Code process runs in the workspace's worktree."""
    root = (ws.get("worktreePath") or "").rstrip("/")
    return bool(root) and any(c == root or c.startswith(root + "/") for c in cwds)


# A scheduled run whose dispatch timed out on its host still gets a workspace, tagged "automation", with no agent in it,
# and ParaDev's run row doesn't name it. No hook event ever reaches it, so it sat in its own Automation folder.
ORPHAN_AFTER = 30 * 60


def orphaned(ws, cwds, now):
    """True for an automation's workspace whose agent never started: only the automation tag, no hook event has ever
    written its state, no Claude runs in it, and ParaDev made it over ORPHAN_AFTER ago."""
    if (ws.get("tags") or "").lower() != AUTOMATION or claude_in(ws, cwds):
        return False
    if glob.glob(os.path.join(STATE, glob.escape(ws["id"]) + ".*")):
        return False
    try:
        made = datetime.datetime.fromisoformat(ws["createdAt"].replace("Z", "+00:00")).timestamp()
    except (KeyError, AttributeError, ValueError):
        return False
    return now - made > ORPHAN_AFTER


def archive_orphans(spaces, cwds, now):
    """Archives each orphaned workspace that also has no live terminal in ParaDev, where an automation starts its agent.
    An empty `cwds` is a real reading here, an idle Mac. Each is looked at again just before: an agent that started
    since the first look keeps its workspace."""
    for ws_id, ws in spaces.items():
        if not orphaned(ws, cwds, now):
            continue
        try:
            if not orphaned(ws, claude_cwds(), time.time()):
                continue
            terms = cli("terminals", "list", "--local", "--workspace", ws_id)
            if not isinstance(terms, dict) or not isinstance(terms.get("sessions"), list) or any(
                    not t.get("exited") for t in terms["sessions"]):
                continue  # A reading that isn't a list of sessions proves nothing.
            cli("ws", "archive", ws_id, "--local")
            log(f"{ws_id[:8]} archived: an automation's workspace whose agent never started | {ws.get('name')}")
        except Exception as e:
            log(f"{ws_id[:8]} orphan archive error: {e}")


def dead(st, ws, cwds, now):
    """True when the workspace shows Running but no Claude runs in it and its transcript has
    gone quiet: the process died mid-turn (2026-11-27: one sat in Running 3 days)."""
    running = st.get("last_kind") == "submit" or \
        (st.get("last_kind") == "stop" and stage_of(st.get("line", "")) in RUNS)
    # A failed turn already waits in Quick.
    if not running or not (ws.get("worktreePath") or "").rstrip("/") or st.get("dead") or st.get("failed"):
        return False
    if claude_in(ws, cwds):
        return False
    return not any(t and os.path.exists(t) and now - os.path.getmtime(t) < DEAD_AFTER
                   for t in (st.get("transcript"), st.get("rollout")))


MISSED_AFTER = 10 * 60  # Past the stop child's last retry (RETRY_WAITS and MOVE_WAITS).


def stamp_of(ts):
    """A transcript timestamp ("2026-01-01T00:00:00.000Z") as epoch seconds, or None."""
    try:
        return datetime.datetime.fromisoformat(ts.replace("Z", "+00:00")).timestamp()
    except (AttributeError, ValueError):
        return None


def missed_stop(path, since, now):
    """(when, reply) for a turn whose reply was written after `since`, when this workspace last filed a turn, or None.
    A reply is written before its Stop hook starts, and a filed stop is stamped inside the hook, so its reply is never
    the newer one, however long the hook ran. A page filed meanwhile says nothing about the turn.
    On 2026-12-09 a Stop and your reply before it both ran this hook and left no trace,
    and a page published 15 seconds before the stop filed the workspace in Running, where it
    sat a day on a Review line. The turn's end is the transcript's turn_duration record, or its
    stop_hook_summary when nothing came after: about a third of turns get no turn_duration, and on
    2026-12-24 such a Grill, whose hook was killed at its time limit, sat in Running for almost six
    hours. A prompt after the end means a new turn is running."""
    if not path or not os.path.exists(path):
        return None
    with open(path, "rb") as f:
        f.seek(0, 2)
        f.seek(max(0, f.tell() - 1_000_000))
        lines = f.read().decode(errors="ignore").splitlines()[::-1]
    end, went_on = None, False
    for raw in lines:
        try:
            o = json.loads(raw)
        except ValueError:
            continue
        kind = o.get("type")
        ran = kind == "system" and o.get("subtype") == "stop_hook_summary"
        if end is None:
            # A stop this hook sends back writes a stop_hook_summary too, with the reason in hookErrors and the turn's
            # next rows after it. A hook that only failed is in hookErrors as well, listed in failedHookErrorIndexes.
            failed = o.get("failedHookErrorIndexes") or []
            if ran and not went_on and all(i in failed for i in range(len(o.get("hookErrors") or []))) or \
                    kind == "system" and o.get("subtype") == "turn_duration":
                end = stamp_of(o.get("timestamp"))
                if end is None or now - end < MISSED_AFTER:
                    return None
            elif kind == "user" and not o.get("isMeta") and not o.get("isCompactSummary") \
                    and isinstance((o.get("message") or {}).get("content"), str):
                return None  # A prompt after the last turn's end: a turn is running.
            elif kind == "assistant" or kind == "user" and not o.get("isCompactSummary"):
                went_on = True
        if end is None:
            continue
        if kind == "assistant":
            content = (o.get("message") or {}).get("content") or []
            text = "\n".join(c.get("text", "") for c in content if isinstance(c, dict) and c.get("type") == "text")
            if text.strip():
                return (end, text) if (stamp_of(o.get("timestamp")) or end) > since else None
    return None


def words_of(st):
    """How apply takes the transcript of the session that wrote last here, for an event the sweep files."""
    return {"transcript": st.get("transcript")}


def missed_in(st, since, now):
    """(when, reply, how apply takes its transcript) of the newest turn missed_stop finds in the workspace's sessions, or
    None."""
    sources = [{"transcript": st.get("transcript")}]
    found = [(missed_stop(source["transcript"], since, now), source) for source in sources]
    return max(((*got, source) for got, source in found if got), key=lambda f: f[0], default=None)


def redraw(ws_id, ws):
    """Rewrites only the tag on the name, under the workspace's lock. It skips when an event
    renamed or refiled the workspace since `ws list` read it, or he renamed it during the sweep
    (a mark typed by hand): `ws get` reads the name again first. The next sweep tries again."""
    with open(os.path.join(STATE, ws_id + ".lock"), "a+") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return  # An event has it, and writes the tag itself.
        st = load_names(ws_id)
        mark, bare = split_mark(ws["name"])
        head, base, _ = split_name(bare, st.get("icon"))
        if base != st.get("last_set") or (head and head != st.get("icon")):
            return
        st["tag"] = name_tag(st, time.time())
        name = compose(mark, head, base, st["tag"])
        if name != ws["name"]:
            os.utime(os.path.join(STATE, ws_id + ".name.json"))  # A try, for redraw_all's order: one that fails goes last.
            fresh = (cli("ws", "get", ws_id, "--local", once=True) or {}).get("name")
            if not fresh:
                return log(f"{ws_id[:8]} redraw skipped: its name can't be read")
            if fresh != ws["name"]:
                return log(f"{ws_id[:8]} redraw skipped: renamed during the sweep | {fresh}")
            cli("ws", "update", ws_id, "--local", "--name", name, once=True)
        save_names(ws_id, st)
        log(f"{ws_id[:8]} redrawn | {name}")


def redraw_all(stale, spaces, until, repairs=None):
    """Redraws each workspace in `stale`, a few at once and none started after `until`: those written or tried longest
    ago first, so the ones a sweep has no time for lead the next. On 2026-12-30 a sweep that wrote them one by one in
    folder order was killed each time, and half the sidebar had no wait or one hours old. `repairs` holds each workspace's
    mark repairs: those workspaces go first, each repaired before its own name is redrawn, so a slow one holds up no other."""
    repairs = repairs or {}

    def turn(ws_id):
        try:
            return os.path.getmtime(os.path.join(STATE, ws_id + ".name.json"))
        except OSError:
            return 0

    def one(ws_id):
        if time.time() > until:
            return 1
        try:
            for run in repairs.get(ws_id, ()):
                run()
            if ws_id in stale:
                redraw(ws_id, spaces[ws_id])
        except Exception as e:
            log(f"{ws_id[:8]} redraw error: {e}")
        return 0
    queue = [*repairs, *sorted(set(stale) - set(repairs), key=turn)]
    with concurrent.futures.ThreadPoolExecutor(REDRAW_AT_ONCE) as pool:
        unwritten = sum(pool.map(one, queue))
    if unwritten:
        log(f"{unwritten} of {len(queue)} workspaces left to the next sweep: the sweep ran out of time")


def replay_state(ws_id):
    """(name state, a stamp just after the last event's) read together under the workspace's lock, for a sweep that
    files a workspace again; None while an event holds the lock, since that event files it itself. Read apart, an old
    stop could go back with a stamp newer than the prompt that answered it."""
    with open(os.path.join(STATE, ws_id + ".lock"), "a+") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return None
        latest = os.path.join(STATE, ws_id + ".latest")
        with open(latest) if os.path.exists(latest) else open(os.devnull) as f:
            last = float(f.read() or 0)
        return load_names(ws_id), last + 0.001


def same_turn(a, b):
    """Whether two reads of a name state hold the same last event: a failed turn or a new stop with the same line
    is another one."""
    keys = ("last_kind", "line", "said_at", "failed", "dead")
    return all(a.get(k) == b.get(k) for k in keys)


def unfiled_turn(ws_id):
    """(kind, line, at, stamp) of the last turn note_stop and note_line kept for a workspace no event has filed, else None:
    every event that reached it failed, such as those sent while the host didn't answer (2026-12-18: six workspaces sat
    in no folder all day). `at` is when it ended, `stamp` just after the last event's, as in replay_state. `.latest` is
    read first: an event writes its turn before its stamp, so a stamp read here has its turn in the files below."""
    try:
        with open(os.path.join(STATE, ws_id + ".latest")) as f:
            last = float(f.read() or 0)
    except (OSError, ValueError):
        last = 0
    turns = []
    for path in glob.glob(os.path.join(STATE, glob.escape(ws_id) + ".*.stop.lock")):
        try:
            with open(path) as f:
                got = json.load(f)
            prompt, stop = float(got.get("prompt") or 0), float(got.get("stop") or 0)
        except (OSError, ValueError, TypeError, AttributeError):  # Empty: the terminal's turns wrote nothing.
            continue
        if prompt > stop:
            turns.append((prompt, "submit", ""))
        elif stop:
            turns.append((stop, "stop", f"{path[:-len('.stop.lock')]}.{got.get('session')}.line"))
    if not turns:
        return None
    at, kind, line = max(turns)
    if kind == "stop":  # Only the newest turn's line counts: with it unreadable, the next sweep tries again.
        try:
            with open(line) as f:
                line = f.read()
        except OSError:
            return None
    return kind, line, at, max(at, last + 0.001)


def rename_folders(spaces):
    """Gives a stage folder with an older name (RENAMED) its new one, and changes nothing else. A Mac that was away does it at
    its next sweep, and once is enough: nothing writes the older names."""
    for ws_id, ws in spaces.items():
        old = (ws.get("tags") or "").lower()
        head = split_name(split_mark(ws.get("name") or "")[1], None)[0]
        if (old not in RENAMED and head != STANDBY.split()[0]) or not foldered_project(ws):
            continue
        try:
            with open(os.path.join(STATE, ws_id + ".lock"), "a+") as lock:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                now = next((w for w in cli("ws", "list", "--local") or [] if w["id"] == ws_id), {})  # `ws get` gives no tags.
                if now.get("name") != ws.get("name") or (now.get("tags") or "").lower() != old:
                    continue  # He moved or renamed it since the list was read.
                args = ["--tag", RENAMED[old]] if old in RENAMED else []
                if head == STANDBY.split()[0]:  # Pinned, where the stage is an icon.
                    mark, bare = split_mark(ws["name"])
                    _, base, suffix = split_name(bare, None)
                    ws["name"] = compose(mark, SCHEDULED.split()[0], base, suffix.strip())
                    args += ["--name", ws["name"]]
                    st = load_names(ws_id)
                    if st.get("icon"):
                        st["icon"] = SCHEDULED.split()[0]
                        save_names(ws_id, st)
                cli("ws", "update", ws_id, "--local", *args)
                ws["tags"] = RENAMED[old].lower() if old in RENAMED else ws.get("tags")
                log(f"{ws_id[:8]} its folder has its new name | {old} | {ws['name']}")
        except BlockingIOError:
            continue  # An event files it now; the next sweep looks again.
        except Exception as e:
            log(f"{ws_id[:8]} folder name error: {e}")


def sweep_once():
    """The sweep as a command, one at a time on this Mac. At SWEEP_LIMIT it ends with every command it started, so none
    still writes a name once the lock is free. session-watch starts it from the daily Mac. While that Mac is asleep, this
    Mac's revive tick does, once sweep.lock's time is old (revive/sessions.py)."""
    os.makedirs(STATE, exist_ok=True)
    with open(os.path.join(STATE, "sweep.lock"), "a") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return
        os.utime(lock.name)
        if os.getpgrp() != os.getpid():
            os.setpgid(0, 0)  # A group of its own, so killpg ends what it started and nothing else.
        signal.signal(signal.SIGALRM, lambda *_: os.killpg(0, signal.SIGKILL))
        signal.alarm(SWEEP_LIMIT)
        try:
            sweep()
        finally:
            signal.alarm(0)


def sweep():
    """Run every few minutes: catches what happens with no hook event, a page he closes while
    the agent sits idle, a refused dialog after the last stop, and a session whose Claude process
    died while it showed Running."""
    started = time.time()
    try:
        spaces = {w["id"]: w for w in cli("ws", "list", "--local")}
    except Exception as e:
        return log(f"sweep error: {e}")
    live = set(spaces)
    rename_folders(spaces)

    def repair(ws_id, by=REPAIR_BUDGET, **how):
        """A mark's repair, never waiting on an event that holds the lock, and none after `by` seconds. True when it
        ran or failed, so the row is done for this sweep."""
        if time.time() - started > by:
            log(f"{ws_id[:8]} mark repair left to the next sweep: the sweep is past {by} s")
            return False
        if not how.get("auto"):  # A name he edits between the read and the write isn't written over.
            how["change"] = lambda _st, mark, _shown: mark
        try:
            # The new name, for the redraw after it.
            spaces[ws_id] = dict(spaces[ws_id], name=remark(ws_id, block=False, **how)[0])
        except Busy:
            log(f"{ws_id[:8]} mark repair left to the next sweep: an event holds the workspace")
        except Exception as e:
            log(f"{ws_id[:8]} mark sweep error: {e}")
        return True
    saved = {os.path.basename(p)[:-len(".name.json")] for p in glob.glob(os.path.join(STATE, "*.name.json"))}
    for ws_id in sorted(live - saved):  # A mark on a workspace no event has filed yet (he marked it first).
        if split_mark(spaces[ws_id].get("name"))[0]:
            repair(ws_id)
        elif in_folders(spaces[ws_id]) and (spaces[ws_id].get("tags") or "").lower() in ("", AUTOMATION):
            try:
                turn = unfiled_turn(ws_id)
                if turn:
                    kind, line, at, stamp = turn
                    log(f"{ws_id[:8]} never filed: applying its last {kind} | {line[:80]}")
                    apply(ws_id, kind, line, stamp)
                    with open(os.path.join(STATE, ws_id + ".lock"), "a+") as lock:
                        fcntl.flock(lock, fcntl.LOCK_EX)
                        fresh = load_names(ws_id)
                        # The wait began when the turn ended, not now; a newer event's wait is its own.
                        if fresh.get("waiting_since") and fresh.get("said_at") == stamp:
                            fresh["waiting_since"] = at
                            save_names(ws_id, fresh)
            except Exception as e:
                log(f"{ws_id[:8]} never filed error: {e}")
    try:
        cwds = seen = claude_cwds()
    except Exception as e:
        cwds = seen = None
        log(f"sweep: can't list Claude processes: {e}")
    if cwds == []:
        # This sweep itself runs inside session-watch, beside live sessions, so no Claude
        # process at all means the read failed, not that every session died.
        cwds = None
        log("sweep: found no Claude processes; skipping the dead-session check")
    if seen is not None:
        archive_orphans(spaces, seen, started)
    stepped = set()  # Those of `over` for an expiring step.
    over, due, stopped = {}, [], {}  # The hook's ⭐s whose stall is over, those to add, and when each API-error stop began.
    stale = []
    pages, paged = None, sorted(w for w in live & saved if load_names(w).get("page"))
    own = os.environ.get("TZ")  # Each workspace's times read on the clock its session said them on (st["tz"]).
    for path in glob.glob(os.path.join(STATE, "*.name.json")):
        ws_id = os.path.basename(path)[:-len(".name.json")]
        if ws_id not in live:
            continue
        st = load_names(ws_id)
        set_clock(st["tz"] if isinstance(st.get("tz"), str) else own)
        # Before the two-day skip: a session that died stays in Running however long ago.
        if cwds is not None and dead(st, spaces[ws_id], cwds, time.time()):
            try:
                got = replay_state(ws_id)
                if not got or not same_turn(got[0], st):
                    log(f"{ws_id[:8]} dead check skipped: an event ran since the sweep read it")
                    continue
                apply(ws_id, "failed", "", got[1])
                fresh = load_names(ws_id)
                fresh["dead"] = True
                save_names(ws_id, fresh)
                log(f"{ws_id[:8]} dead: no Claude process, moved to {QUICK}")
                if fresh.get("auto"):
                    over[ws_id] = None
            except Exception as e:
                log(f"{ws_id[:8]} dead sweep error: {e}")
            continue
        if stage_now(spaces[ws_id], st.get("icon")) in [s.lower() for s in RUNS]:
            try:
                latest = os.path.join(STATE, ws_id + ".latest")
                last = float(open(latest).read() or 0) if os.path.exists(latest) else 0
                # When a turn was last filed. A page moves .latest and not this, and .latest moves before the save.
                said = st.get("said_at") or last
                kept = held_done(ws_id, said)
                if kept:
                    log(f"{ws_id[:8]} held Done: nothing else works here now | {kept['line'][:80]}")
                    apply(ws_id, "stop", kept["line"], max(kept["at"], last), look=kept["look"], **words_of(st))
                    continue
                missed = missed_in(st, max(said, held_since(ws_id)), time.time())
                if missed:
                    when, text, source = missed
                    line = asleep_or_not(st, last_line({}, text), source["transcript"], when)
                    log(f"{ws_id[:8]} missed stop: applying the turn that ended at "
                        f"{time.strftime('%H:%M', time.localtime(when))} | {line[:80]}")
                    # Never older than a page filed since, which apply would take for a newer event.
                    filed = apply(ws_id, "stop", line, max(when, last), look=bool(LEFT_UNVERIFIED.search(text or "")), **source)
                    # A Standby filed asleep waits on no one, and one apply skipped belongs to a newer event; filed
                    # anywhere else (refused, held in Review, behind a dialog), it waits like any other stop.
                    # So does a Done held for another session (RUN).
                    if stage_of(line) not in RUNS and filed != RUN and not (
                            stage_of(line) == STANDBY and filed in (None, SCHEDULED)):
                        # The wait began when the turn ended, not now.
                        with open(os.path.join(STATE, ws_id + ".lock"), "a+") as lock:
                            fcntl.flock(lock, fcntl.LOCK_EX)
                            fresh = load_names(ws_id)
                            fresh["waiting_since"] = when
                            save_names(ws_id, fresh)
                    continue
            except Exception as e:
                log(f"{ws_id[:8]} missed stop error: {e}")
        marker = os.path.join(STATE, ws_id + ".blocked")
        try:
            waiting = json.load(open(marker)) if os.path.exists(marker) else []
            done = resolved(waiting, st.get("transcript"))
        except (OSError, ValueError, TypeError):  # Half written, or the one-tool marker from before.
            done = set()
        # What it's stuck on, before any repair below ends this row: each API-error stop counts toward an outage.
        now, here, stuck = time.time(), cwds is not None and claude_in(spaces[ws_id], cwds), []
        try:
            if here or cwds is None:  # With its Claude process gone, as after a reboot: no ⭐, and no part in an outage.
                stuck = stalls(ws_id, st, spaces[ws_id], done)
            if here:
                stopped.update({ws_id: s[0] for s in stuck if s[1] == "failed"})
        except Exception as e:
            log(f"{ws_id[:8]} stall check error: {e}")
        # Before the two-day skip: a mark he typed, deleted, or put after the stage icon, which no hook event saw, and
        # a marked workspace in a stage folder, whatever put it there (a drag, a pin that failed), except Parked.
        mark = split_mark(spaces[ws_id]["name"])[0]
        parked = stage_now(spaces[ws_id], st.get("icon")) == LATER.lower()
        if parked and mark != st.get("priority") and not hooks_own(st, mark):
            # Only he moves a workspace out of Parked: a mark he changed there is cached, never pinned (land review).
            with open(os.path.join(STATE, ws_id + ".lock"), "a+") as lock:
                fcntl.flock(lock, fcntl.LOCK_EX)
                fresh = load_names(ws_id)
                settle_auto(ws_id, fresh, spaces[ws_id], mark)
                if mark:
                    fresh["priority"] = mark
                else:
                    fresh.pop("priority", None)
                save_names(ws_id, fresh)
            log(f"{ws_id[:8]} priority: {mark or 'normal'}, parked")
        elif (mark != st.get("priority") or (mark and not _lead_mark(spaces[ws_id]["name"])[0])
                or (mark and in_folders(spaces[ws_id]) and not st.get("auto"))) and repair(ws_id):
            continue
        # Also before the two-day skip: a stall that outlasted STALL_AFTER, and one that ended with no event, such as a
        # refused dialog or a drag to Parked.
        try:
            if st.get("auto") and not (mark and settle_auto(ws_id, dict(st), spaces[ws_id], mark, stuck)):
                # With no mark, a write that timed out: `auto` left there would claim his next ⭐.
                over[ws_id] = None if here or cwds is None else []
            if here:
                aged = [] if mark else [s for s in undone(st, stuck) if now - s[0] >= STALL_AFTER]
                if aged:
                    due.append((ws_id, next((s for s in aged if s[1] == "dialog"), aged[0])))
        except Exception as e:
            log(f"{ws_id[:8]} stall check error: {e}")
        ws = spaces[ws_id]
        iconed = bool(split_name(split_mark(ws["name"])[1], st.get("icon"))[0])
        # A workspace that belongs in a stage folder but sits in none, with a stage icon or without, files at any age,
        # once: projects that showed icons got folders on 2026-12-18, and his quiet sessions there should file too.
        unfiled = in_folders(ws) and (iconed or (ws.get("tags") or "").lower() in ("", AUTOMATION))
        if time.time() - (mark_time(path) or 0) > 2 * 86400 and not unfiled:
            continue  # Quiet for two days.
        if st.get("last_kind") not in ("stop", "submit"):
            continue
        # A drag into or out of Pinned has no hook event: add or drop the stage icon.
        changed = foldered_project(ws) and iconed == in_folders(ws) or unfiled
        # A Review that names its own next check, filed before as_peek existed.
        if st["last_kind"] == "stop" and as_peek(st.get("line", ""), st.get("said_at")) != st.get("line", ""):
            changed = True
        if done:
            changed = True  # The marker changes only once the replay below will run, so a skipped one finds it again.
        if st.get("page"):
            if pages is None:  # Read at the first row that needs it, for every row.
                pages = pages_open(paged)
            shown = pages.get(ws_id)
            # That read settles only what changes nothing. Before an answer marks the page seen or files the row again,
            # it's asked anew: he may have opened it since, or a new page may have replaced the one that was open.
            if ws_id not in pages or shown is not None and shown != bool(st.get("page_seen")):
                shown = page_open(ws_id)
            if shown and not st.get("page_seen"):
                with open(os.path.join(STATE, ws_id + ".lock"), "a+") as lock:
                    fcntl.flock(lock, fcntl.LOCK_EX)
                    fresh = load_names(ws_id)
                    fresh["page_seen"] = True
                    save_names(ws_id, fresh)
            elif shown is False and st.get("page_seen"):
                changed = True
        # The tag moves with the clock, not with an event: a countdown, a wait. Written last, since each takes two CLI calls.
        if not changed and name_tag(st, time.time()) != st.get("tag", ""):
            stale.append(ws_id)
        if changed:
            try:
                # Just after the last event's stamp, so any event newer than that still wins, and only the turn
                # that stamp belongs to.
                got = replay_state(ws_id)
                if not got or not same_turn(got[0], st):
                    log(f"{ws_id[:8]} sweep skipped: an event ran since the sweep read it")
                    continue
                if done:  # Read again: a dialog that opened since the sweep's read stays in it.
                    try:
                        left = [w for w in json.load(open(marker)) if w not in done]
                    except (FileNotFoundError, ValueError):
                        left = []
                    if left:
                        with open(marker, "w") as f:
                            json.dump(left, f)
                    else:
                        close_dialogs(marker)
                # A failure he has answered since (his retry) is over: replay what came before it, which
                # files as he left it (land review, 2026-12-13).
                again = ("failed" if (st.get("failed") or st.get("dead")) and not replied(ws_id, st)
                         else st["last_kind"])
                apply(ws_id, again, st.get("line", ""), got[1], swept=True)
                log(f"{ws_id[:8]} swept")
            except Exception as e:
                log(f"{ws_id[:8]} sweep error: {e}")
    set_clock(own)
    for path in glob.glob(os.path.join(ZONES, "*.json")):
        try:
            if time.time() - os.path.getmtime(path) > ZONE_KEEP:
                os.remove(path)
        except OSError:
            pass
    repairs = {}
    for ws_id, stuck in sorted(over.items(), key=lambda o: o[0] not in stepped):  # A step's first: its time is up or near.
        again = load_names(ws_id)
        if again.get("auto") or again.get("due") or ws_id in stepped:  # Not when the replay above took it off.
            repairs.setdefault(ws_id, []).append(functools.partial(repair, ws_id, by=REDRAW_BUDGET, stuck=stuck))
    login = False
    for ws_id, stall in due:
        # The fullest window that holds this stop: each starts at a stop up to STORM_WINDOW before it.
        together = max((sum(0 <= t - first < STORM_WINDOW for t in stopped.values())
                        for first in stopped.values() if 0 <= stall[0] - first < STORM_WINDOW), default=0)
        if stall[1] == "failed" and together > STORM:
            log(f"{ws_id[:8]} no auto ⭐: {together} sessions stopped on API errors together")
            try:
                write_off(ws_id, stall[0])
            except Exception as e:
                log(f"{ws_id[:8]} stall write-off error: {e}")
        elif stall[1] == "failed" and login:
            log(f"{ws_id[:8]} no auto ⭐: a Claude login failed in the last {STORM_WINDOW // 60} minutes")
        else:
            repairs.setdefault(ws_id, []).append(functools.partial(repair, ws_id, by=REDRAW_BUDGET, auto=stall))
    redraw_all(stale, spaces, started + REDRAW_BUDGET, repairs)


if __name__ == "__main__":
    main()
