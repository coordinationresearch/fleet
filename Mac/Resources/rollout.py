"""Reads Codex's rollouts: the file Codex writes a thread to, one JSON row a line, at
<home>/sessions/<year>/<month>/<day>/rollout-<time>-<thread id>.jsonl. Codex packs one to .jsonl.zst some days later.
Everything here only reads.

One turn at a time:
  turn(path)      The newest turn, read from the file's end:
                  {"state", "turn", "started", "at", "text", "error", "why"}. Times are epoch seconds, or None.
      state   working      It has begun and not ended. A killed Codex leaves this too: check its process.
              finished     It ended with a last message, or was a review or in plan mode, which end with none. `text` is
                           what it said, or the plan.
              failed       It ended on an error. `error` is {"name", "status", "message", "resets"}: Codex's own name
                           ("usage_limit_exceeded", or "unknown" when it gave none), the HTTP status when the error has
                           one, its words, and when a usage limit ends. That time is to the minute, so a wait on it ends
                           a minute later.
              interrupted  He stopped it.
              compacted    A /compact typed on its own.
              unknown      Anything else, and `why` says what. Never read it as "no failure". `why` is NO_TURN when the
                           thread has no turn yet, which is no new shape. Log every other one.
      at      When it ended, or the newest row's time while it works.
  newest(rows)    The same from rows already read. They must reach back to the turn's start.
  rested(path)    The newest turn that isn't a /compact, and what came after it: {"turn", "compactions", "set", "cwd"}. `turn` is
                  as turn() gives it, but a usage limit's reset may miss the session's zone: ask turn() for that.
                  `compactions` has each /compact typed on its own since, oldest first, in turn()'s shape: compacted when
                  it worked, else working, failed, interrupted or unknown. Codex writes nothing that says who typed one.
                  `set` is when he last changed a setting since the newest turn of either kind ended, such as the model
                  or what needs approval, or None. It's all that a command other than /compact leaves here, and most leave nothing.
                  `cwd` is the folder that turn ran in, by its own row, or None when none says.
  thread(path)    Whose thread it is: {"whose", "id", "parent", "cwd", "source", "originator", "version", "started"}.
                  `whose` is "home" (one somebody types in, the TUI's or another app's), "exec" (a batch run),
                  "subagent" or "unknown". `parent` is a subagent's lead.
  queued(home, thread)  The messages waiting in a home's queue for a thread, in order: [{"id", "client", "text", "at"}].
                  `client` is the id its message keeps in the rollout, and it or `text` is None for one of a new shape.
                  None, not [], when the queue or its folder can't be read: nobody can say.
  pending(home, thread)  Why something may still reach a thread that looks finished, in a few words, or None: a live
                  `codex-wake`, a queued message, a message session-watch hasn't seen arrive, or one of those it can't read.

The process behind a thread:
  opened(pids)    What each process has open: {pid: {"cwd", "rollouts": [paths], "locks": [paths]}}. A lock is
                  <home>/thread-writer-locks/<thread id>.lock, which only the process that may write the thread holds. A
                  process that can't be read whole is missing, and None means none could be, or that lsof was cut short.
                  One whose thread runs in Codex's
                  shared server (docs/facts.md) holds no rollout: that server does.
  ending(home, thread, pid, born, seen)  How the process that ran a thread ended, from Codex's own log in its home:
                  (state, why). `pid` is the process, now gone, `born` when it started, and `seen` when it was last seen
                  running it. Another process can have its pid by now: its rows are the ones of the process that logged
                  under that pid in the three minutes before `seen`, by the id Codex gives each process.
      state   left         It closed the thread: /quit, /exit, Ctrl+C or Ctrl+D, or another conversation begun there.
              killed       It logged in those three minutes, and never closed the thread. A signal, a closed
                           terminal and a restart all look like this.
              elsewhere    Another process has run the thread since.
              unlogged     The log reads, and has nothing of the process from about then, so nobody can say. Codex
                           drops rows after some hours.
              unknown      The log can't be read now.
  settings(path)  What a thread last ran with: {"model", "effort", "approval", "sandbox", "reviewer", "cwd"}, each None
                  when Codex didn't say it in a shape known here. `sandbox` is the word its --sandbox takes, when what it ran with
                  is exactly what that option gives, with or without an --add-dir. Anything else Codex said is "custom".
                  OSError when the file can't be read.

From rows, each a generator, so a big file never sits in memory:
  rows(path, tail=None)  Each row as a dict with "type" and a dict "payload". `tail` gives the first row and then only the
                  rows in the last `tail` bytes. A half-written last line is left out, a broken one before it comes as type
                  "unreadable", and a forked subagent's copy of its lead's history is left out.
                  OSError when the file can't be read.
  since(path, start=0, kinds=None)  For a reader that comes back to a growing file: (row, the byte after it) for each row
                  from byte `start` on, 0 or a byte an earlier read gave. Rows come as rows() gives them. ValueError when no
                  row ends at `start`: the file isn't the one read before, and nobody can say what was missed. A packed file
                  counts the bytes it unpacks to. With `kinds`, row types or event types such as ("token_count",), every
                  other row comes unparsed, as type "passed" with its timestamp, so a big file reads in a fraction of the
                  time. A row type nobody knows is always parsed, and so is an event nobody knows when `kinds` has
                  "event_msg".
  messages(rows)  {"who": "user" or "codex", "text", "images", "phase", "turn", "client", "trigger", "at"}. A plan's phase
                  is "plan". A "user" one can be machine text: what marks it is the text (a <task-notification> block, a
                  "Sent by" line), not the row. `client` is a user message's own id, the one it had in the queue when it
                  waited there. `trigger` is what started its turn ("user", "queue", "exec"), None when these rows don't
                  reach back to that or Codex didn't say.
  commands(rows)  {"id", "turn", "command", "argv", "cwd", "start", "end", "exit", "status", "source", "output",
                  "process"}. `cwd` is a path, though Codex writes a file:// address. `process` is the number a later call names
                  to wait on a command left running. Codex writes a command's row when it ends, which can be
                  after its turn: a running one has none.
  edits(rows)     One for each file: {"id", "turn", "path", "kind", "moved", "ok", "text", "at"}. `kind` is add, update or
                  delete, and `text` the new file or the diff.
  tools(rows)     Every tool call that ran no command: {"id", "turn", "name", "paths", "start", "end"}. `name` is what Claude
                  Code calls such a tool ("Edit", "Read" for an image, "mcp__browser__click", "WebSearch", "Agent"), or Codex's
                  own word for one it lacks. `paths` are the files of an edit or an image.
  held(rows)      Each stretch a turn waited on a tool call: {"id", "turn", "name", "start", "end", "on", "given"}, with
                  Codex's own name: "exec" runs commands and tools, "wait" waits longer on one. `on` is the id of the call a
                  "wait" goes on with, and any other call's own id. `given` is the call's text. A command's own times can
                  run past the stretch, since Codex works on beside one that takes long. `turn` can be None.
  called(row)     The name of the tool call this row opens, or None.
  tokens(rows, carry=None)  One for each model call: {"at", "turn", "model", "input", "cached", "cache_write", "output", "reasoning",
                  "total", "window", "thread_total"}. `input` includes `cached`, and `output` includes `reasoning`.
                  `carry` is a dict to pass again with the rows since() gives later: it keeps the model, the turn and the
                  last total, and its "odd" counts the token counts of a new shape, which give nothing here.
  strange(row)    What is new about a row's shape, such as "event turn_failed", or None.

Many files:
  homes()         Every Codex home on this Mac.
  rollouts(days=None, home=None, archived=False, since=None)  The rollouts written in the last `days` days, or at `since`
                  (epoch seconds) and later, in every home or in one, oldest first, each once: while Codex packs one, the
                  plain copy. With `archived`, those of the threads he archived
                  too, which Codex moves to <home>/archived_sessions: anything that adds rollouts up needs them. OSError
                  when a folder of theirs can't be listed.
  find(thread)    The rollout of the thread with this id, in any home, or None. It looks only in the folders for the day
                  the thread was made, which its id starts with.
  survey(paths)   {"read", "states": {state: count}, "no_turn", "unknown": [[file, why]], "strange": {shape: rows}}.
  `rollout.py survey [days]` prints that for this Mac (7 days when none is given), and exits 1 when anything is unknown.

It is copied beside the scripts that import it (EXTRA in scripts/deploy-agents.py), and the phone service can send it to another Mac
as text: the whole file, or PARTS with the constants in SHARED. So a function here uses only those, and what isn't in
the phone service's own import line is imported inside the function."""
import calendar
import glob
import json
import os
import re
import sqlite3
import subprocess
import sys
import time

STATES = ("working", "finished", "failed", "interrupted", "compacted", "unknown")
NO_TURN = "no turn yet"
# How much of the end turn() reads first. It reads 8 times more until the turn is settled.
TAIL = 512 * 1024
# Every shape seen in about 10,000 rollouts from Codex 0.170 to 0.179. A new row or event type makes the
# turn it's in unknown until that turn's own end, which says how it went whatever came before it. Otherwise one new kind
# of row in a Codex update would leave every session unread. A new item is only counted.
ROW_TYPES = ("session_meta", "turn_context", "event_msg", "response_item", "token_usage_record", "world_state", "compacted",
             "inter_agent_communication_metadata", "realtime_item", "retained_context")
EVENT_TYPES = ("item_completed", "token_count", "thread_settings_applied", "task_started", "task_complete", "turn_aborted",
               "error", "thread_goal_updated")
ITEM_TYPES = ("UserMessage", "AgentMessage", "Reasoning", "CommandExecution", "FileChange", "McpToolCall", "ImageView",
              "Extension", "HookPrompt", "SubAgentActivity", "CollabAgentToolCall", "WebSearch", "Plan",
              "ContextCompaction", "EnteredReviewMode", "ExitedReviewMode")


def zstd():
    """The zstd program, or None. launchd's PATH leaves Homebrew out."""
    import shutil
    return next((p for p in ("/opt/homebrew/bin/zstd", "/usr/local/bin/zstd") if os.access(p, os.X_OK)), None) \
        or shutil.which("zstd")


def lines(path, tail=None, start=0):
    """The file's lines as bytes: all, or the first and then those in the last `tail` bytes or from byte `start` on.
    ValueError when no line ends at `start`."""
    lost = "no row ends at byte %d" % start
    if not os.path.exists(path) and os.path.exists(path + ".zst"):
        path += ".zst"  # Packed since its path was noted.
    elif path.endswith(".zst") and not os.path.exists(path) and os.path.exists(path[:-4]):
        path = path[:-4]  # Unpacked since, by a Codex that resumed it.
    if not path.endswith(".zst"):
        with open(path, "rb") as f:
            first = f.readline()
            if start:
                f.seek(start - 1)
                if f.read(1) != b"\n":
                    raise ValueError(lost)
            yield first
            if tail is not None and os.fstat(f.fileno()).st_size - tail > len(first):
                f.seek(-tail - 1, 2)
                f.readline()  # The rest of the line it landed in.
            yield from f
        return
    tool = zstd()
    if not tool:
        raise OSError("no zstd to unpack it")
    run = subprocess.Popen([tool, "-dcq", "--", path], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    try:
        if tail is None:
            at = 0
            for line in run.stdout:
                if not at or at >= start:
                    yield line
                at += len(line)
                if at - len(line) < start < at:
                    raise ValueError(lost)
            if at < start:
                raise ValueError(lost)
        else:
            import collections
            first, kept, size = run.stdout.readline(), collections.deque(), 0
            for line in run.stdout:
                kept.append(line)
                size += len(line)
                while size > tail and len(kept) > 1:
                    size -= len(kept.popleft())
        if run.wait():
            raise OSError("zstd can't unpack it")
        if tail is not None:
            yield first
            yield from kept
    finally:
        run.stdout.close()
        if run.poll() is None:
            run.kill()
            run.wait()


def rows(path, tail=None):
    """Each row as a dict with "type" and a dict "payload" (the module's docstring says what is left out)."""
    own = None
    for n, line in enumerate(lines(path, tail)):
        try:
            row = json.loads(line)
        except (ValueError, RecursionError):
            if not line.endswith(b"\n"):
                return  # Still being written.
            row = None
        if not isinstance(row, dict) or not isinstance(row.get("type"), str) or not isinstance(row.get("payload"), dict):
            row = {"type": "unreadable", "payload": {}}
        ordinal = row.get("ordinal")
        if n == 0:
            own = row["payload"].get("subagent_history_start_ordinal")
        elif isinstance(own, int) and isinstance(ordinal, int) and ordinal < own:
            continue
        yield row


def since(path, start=0, kinds=None):
    """(row, end) for each row from byte `start` on (the module's docstring has the rest)."""
    # Codex writes a row's time, its number when it has one, and its type first. Any other order is parsed whole.
    head = re.compile(rb'\{"timestamp":"([^"]+)",(?:"ordinal":(\d+),)?"type":"(\w+)"(?:,"payload":\{"type":"(\w+)")?')
    known, wanted = {k.encode() for k in ROW_TYPES}, {k.encode() for k in kinds or ()}
    own, end = None, 0
    for line in lines(path, start=start):
        first, end = not end, max(end, start if end else 0) + len(line)
        if not line.endswith(b"\n"):
            return  # Still being written.
        m = None if first or kinds is None else head.match(line)
        kind = m and m.group(3)
        if kind in known and kind not in wanted and (kind != b"event_msg" or m.group(4) and m.group(4) not in wanted):
            row = {"timestamp": m.group(1).decode(), "type": "passed", "payload": {}}
            ordinal = int(m.group(2)) if m.group(2) else None
        else:
            try:
                row = json.loads(line)
            except (ValueError, RecursionError):
                row = None
            if not isinstance(row, dict) or not isinstance(row.get("type"), str) or not isinstance(row.get("payload"), dict):
                row = {"type": "unreadable", "payload": {}}
            ordinal = row.get("ordinal")
        if first:
            own = row["payload"].get("subagent_history_start_ordinal")
            if start:
                continue  # Given last time.
        elif isinstance(own, int) and isinstance(ordinal, int) and ordinal < own:
            continue
        yield row, end


def seconds(stamp):
    """A row's ISO time as epoch seconds, or None."""
    m = re.match(r"(\d{4})-(\d\d)-(\d\d)T(\d\d):(\d\d):(\d\d)(\.\d+)?Z$", stamp) if isinstance(stamp, str) else None
    return calendar.timegm(tuple(int(g) for g in m.groups()[:6])) + float(m.group(7) or 0) if m else None


def event_of(row):
    """An event_msg row's type, or None for any other row."""
    kind = row["payload"].get("type") if row["type"] == "event_msg" else None
    return kind if isinstance(kind, str) else None


def item_of(row):
    """The finished item a row carries, or {}."""
    item = row["payload"].get("item") if event_of(row) == "item_completed" else None
    return item if isinstance(item, dict) else {}


def said(item):
    """The text of a message or a plan."""
    if item.get("type") == "Plan":
        return item["text"].strip() if isinstance(item.get("text"), str) else ""
    content = item.get("content") if isinstance(item.get("content"), list) else []
    return "\n".join(b["text"] for b in content if isinstance(b, dict) and isinstance(b.get("text"), str)).strip()


def strange(row):
    """What is new about this row's shape, in a few words, or None."""
    kind, payload = row["type"], row["payload"]
    if kind not in ROW_TYPES:
        return "row " + kind
    if kind != "event_msg":
        return None
    if payload.get("type") not in EVENT_TYPES:
        return "event %s" % payload.get("type")
    if payload["type"] == "item_completed" and item_of(row).get("type") not in ITEM_TYPES:
        return "item %s" % item_of(row).get("type")
    return None


def zone_in(row):
    """The time zone a row says the session runs in, or None."""
    state = row["payload"].get("state") if row["type"] == "world_state" else None
    here = state.get("environments") if isinstance(state, dict) else None
    zone = here.get("timezone") if isinstance(here, dict) else None
    return zone if isinstance(zone, str) else None


def reset_time(message, at, zone):
    """When a usage limit ends, from Codex's words: "try again at Dec 10th, 2026 12:33 AM", or the time alone when that is
    within a day of `at`. The words give a local time, so they're read in the session's zone, or this Mac's without one."""
    import datetime
    import zoneinfo
    m = re.search(r"try again at (?:([A-Z][a-z]{2})[a-z]* (\d{1,2})(?:st|nd|rd|th)?,? (\d{4}),? )?(\d{1,2}):(\d\d) ?([AP]M)",
                  message, re.I)
    if not m or at is None:
        return None
    try:
        there = zoneinfo.ZoneInfo(zone) if zone else None
    except (ValueError, OSError, zoneinfo.ZoneInfoNotFoundError):
        there = None
    try:
        day = datetime.datetime.fromtimestamp(at, there)
        if m.group(1):
            month = "janfebmaraprmayjunjulaugsepoctnovdec".index(m.group(1).lower()) // 3 + 1
            day = datetime.datetime(int(m.group(3)), month, int(m.group(2)), tzinfo=there)
        when = day.replace(hour=int(m.group(4)) % 12 + (12 if m.group(6).upper() == "PM" else 0), minute=int(m.group(5)),
                           second=0, microsecond=0)
        if not m.group(1) and when.timestamp() < at - 60:
            when += datetime.timedelta(days=1)
        return when.timestamp()
    except (ValueError, OverflowError):
        return None


def full_until(limits, at):
    """When the last full window of a token_count's rate limits resets, or None."""
    full = [w["resets_at"] for w in (limits if isinstance(limits, dict) else {}).values() if isinstance(w, dict)
            and isinstance(w.get("used_percent"), (int, float)) and w["used_percent"] >= 100
            and isinstance(w.get("resets_at"), (int, float))]
    return max((r for r in full if r > (at or 0)), default=None)


def failure(error, at, zone, limits):
    """A task_complete's error as {"name", "status", "message", "resets"}, or None when it isn't one."""
    if not isinstance(error, dict) or not isinstance(error.get("message"), str):
        return None
    message, name, status = error["message"], error.get("codex_error_info"), None
    if isinstance(name, dict) and len(name) == 1:
        name, more = next(iter(name.items()))
        status = more.get("http_status_code") if isinstance(more, dict) else None
    if status is None and message.startswith("{"):
        try:  # Some errors named "other" carry the API's whole answer.
            status = json.loads(message).get("status")
        except (ValueError, RecursionError):
            pass
    name = name if isinstance(name, str) and name else "unknown"
    resets = reset_time(message, at, zone)
    if resets is None and name == "usage_limit_exceeded":
        resets = full_until(limits, at)
    return {"name": name, "status": status if isinstance(status, int) else None, "message": message, "resets": resets}


def walk(found, zone=None):
    """(the newest turn as turn() gives it, whether these rows settle it, whether they gave the zone)."""
    turn = limits = stray = at = None
    helper = zoned = open_ = whole = False  # `whole`: the turn's start was among the rows.
    ids, seen, told, plan = [], set(), "", ""  # Its IDs, the kinds of its items, Codex's last message in it, its plan.

    def fresh(name, started):
        return {"state": "working", "turn": name, "started": started, "at": None, "text": None, "error": None, "why": None}

    for n, row in enumerate(found):
        p, event, item = row["payload"], event_of(row), item_of(row)
        at = seconds(row.get("timestamp")) or at
        if n == 0 and row["type"] == "session_meta":
            helper = isinstance(p.get("source"), dict)
        if zone_in(row):
            zone, zoned = zone_in(row), True
        new = strange(row)
        if event == "task_started":
            origin = p.get("turn_attribution") if isinstance(p.get("turn_attribution"), dict) else {}
            # A review runs as a turn inside the one that asked for it, and only the outer one gets an end. Every
            # subagent's turn names its lead's as its parent too, but that one is in another file.
            outer = None if helper else origin.get("parent_turn_id")
            if open_ and outer and outer in ids:
                ids.append(p.get("turn_id"))
                continue
            ids = [i for i in (outer, p.get("turn_id")) if i]
            turn = fresh(outer or p.get("turn_id"), p.get("started_at") or at)
            whole, open_, seen, told, plan, stray = True, True, set(), "", "", None
        elif event in ("task_complete", "turn_aborted"):
            if not open_:
                ids, seen, told, plan, whole = [], set(), "", "", False
                turn = fresh(p.get("turn_id"), p.get("started_at"))
            mismatch = open_ and p.get("turn_id") and p["turn_id"] not in ids
            open_, stray = False, None
            turn.update(state="unknown", at=at or p.get("completed_at"))
            last = p.get("last_agent_message")
            if mismatch:
                turn["why"] = "the end of another turn"
            elif event == "turn_aborted":
                turn.update({"state": "interrupted"} if p.get("reason") == "interrupted" else
                            {"why": "aborted: %s" % p.get("reason")})
            elif p.get("error") is not None:
                turn["error"] = failure(p["error"], turn["at"], zone, limits)
                turn.update({"state": "failed"} if turn["error"] else {"why": "an error of a new shape"})
            elif isinstance(last, str) and last:
                turn.update(state="finished", text=last)
            elif last not in (None, ""):
                turn["why"] = "a last message of a new shape"
            elif "ExitedReviewMode" in seen:
                turn.update(state="finished", text=told or None)
            elif plan:
                turn.update(state="finished", text=plan)
            elif "ContextCompaction" in seen and not seen & {"UserMessage", "AgentMessage"}:
                turn["state"] = "compacted"
            else:
                turn["why"] = "it ended with no last message and no error"
        elif new and not new.startswith("item "):
            stray = new
        elif event == "token_count":
            limits = p.get("rate_limits") or limits
        elif item:
            seen.add(item.get("type"))
            if item.get("type") == "AgentMessage":
                told = said(item) or told
            elif item.get("type") == "Plan":
                plan = said(item) or plan
    if turn is None:
        turn = fresh(None, None)
        turn.update(state="unknown", at=at, why=stray or ("messages but no turn" if seen else NO_TURN))
        return turn, False, zoned
    if stray:
        turn.update(state="unknown", why=stray)
    if open_:
        turn["at"] = at
    # Only a null last message needs the rest of its turn to say what it means.
    return turn, whole or turn["state"] != "unknown" or bool(stray), zoned


def newest(found):
    """The newest turn in rows that reach back to its start."""
    return walk(found)[0]


def turn(path):
    """The newest turn of a rollout, read from its end (the module's docstring has the keys)."""
    tail = TAIL
    try:
        # A packed file is unpacked whole for each try, so it starts at a size that nearly always settles it.
        if path.endswith(".zst") or not os.path.exists(path):
            tail *= 64
            size = float("inf")
        else:
            size = os.path.getsize(path)
        while True:
            whole = tail >= min(size, 2 ** 30)
            got, settled, zoned = walk(rows(path, None if whole else tail))
            if settled or whole:
                break
            tail *= 8
        if got["error"] and not zoned and not whole:
            zone = next(filter(None, map(zone_in, rows(path))), None)  # It's written early in the thread.
            got["error"]["resets"] = reset_time(got["error"]["message"], got["at"], zone) or got["error"]["resets"]
        return got
    except OSError as e:
        return {"state": "unknown", "turn": None, "started": None, "at": None, "text": None, "error": None,
                "why": "unreadable: %s" % (e.strerror or e)}


def after(found):
    """(what rested() gives, whether these rows settle it), from a rollout's rows."""
    kept, starts, open_, changed = [], [], False, None
    for n, row in enumerate(found):
        event = event_of(row)
        if event == "task_started":
            starts.append(len(kept))
        if event in ("task_started", "task_complete", "turn_aborted"):
            open_, changed = event == "task_started", None if event == "task_started" else changed
        elif event == "thread_settings_applied" and not open_:
            changed = seconds(row.get("timestamp")) or changed
        if n == 0 or event or zone_in(row) or strange(row) or row["type"] == "turn_context":  # The rest can be megabytes, and says nothing here.
            kept.append(row)
    compactions = []
    while starts:
        rows_, first = kept[starts[-1]:], kept[starts[-1]]["payload"]
        items = {item_of(r).get("type") for r in rows_ if item_of(r) and r["payload"].get("turn_id") in (None, first.get("turn_id"))}
        # Codex says what started every turn but a /compact's (0.179 and 0.180). Any item but its own is a real turn's.
        if "turn_attribution" in first or items - {"ContextCompaction"}:
            break
        compactions.insert(0, walk(rows_)[0])
        kept = kept[:starts.pop()]
    turn, _, _ = walk(kept)
    cwd = next((r["payload"].get("cwd") for r in reversed(kept) if r["type"] == "turn_context" and turn["turn"] and
                r["payload"].get("turn_id") == turn["turn"]), None)
    cwd = cwd if isinstance(cwd, str) and cwd else None
    # That row is near the turn's start, so a long turn's needs more rows than its end does.
    return {"turn": turn, "compactions": compactions, "set": changed, "cwd": cwd}, \
        bool(starts) or (turn["state"] == "finished" and cwd is not None)


def rested(path):
    """The newest turn that isn't a /compact, and what came after it (the module's docstring has the keys)."""
    tail = TAIL
    try:
        size = float("inf") if path.endswith(".zst") or not os.path.exists(path) else os.path.getsize(path)
        while True:
            whole = tail >= min(size, 2 ** 30)
            got, settled = after(rows(path, None if whole else tail))
            if settled or whole:
                return got
            tail *= 8
    except OSError as e:
        return {"turn": {"state": "unknown", "turn": None, "started": None, "at": None, "text": None, "error": None,
                         "why": "unreadable: %s" % (e.strerror or e)}, "compactions": [], "set": None, "cwd": None}


def thread(path):
    """Whose thread a rollout is, from its first row (the module's docstring has the keys)."""
    try:
        found = rows(path)
        row = next(found, {"type": "", "payload": {}})
        found.close()
    except OSError:
        row = {"type": "", "payload": {}}
    p = row["payload"] if row["type"] == "session_meta" else {}
    source = p.get("source")
    helper = source.get("subagent") if isinstance(source, dict) else None
    spawn = helper.get("thread_spawn") if isinstance(helper, dict) else None
    whose = "subagent" if helper else "unknown" if not isinstance(source, str) else \
        {"cli": "home", "vscode": "home", "exec": "exec", "mcp": "exec"}.get(source, "unknown")
    return {"whose": whose, "id": p.get("id"), "source": source, "originator": p.get("originator"), "cwd": p.get("cwd"),
            "parent": p.get("parent_thread_id") or (spawn.get("parent_thread_id") if isinstance(spawn, dict) else None),
            "version": p.get("cli_version"), "started": seconds(p.get("timestamp"))}


def messages(found):
    """Every message of the user's side and of Codex's."""
    triggers = {}
    for row in found:
        item, turn = item_of(row), row["payload"].get("turn_id")
        if event_of(row) == "task_started" and isinstance(turn, str):
            origin = row["payload"].get("turn_attribution")
            triggers[turn] = origin.get("turn_trigger") if isinstance(origin, dict) else None
        if item.get("type") in ("UserMessage", "AgentMessage", "Plan"):
            content = item.get("content") if isinstance(item.get("content"), list) else []
            yield {"who": "user" if item["type"] == "UserMessage" else "codex", "text": said(item),
                   "images": sum(isinstance(b, dict) and "image" in str(b.get("type")) for b in content),
                   "phase": "plan" if item["type"] == "Plan" else item.get("phase"),
                   "turn": turn, "client": item["client_id"] if isinstance(item.get("client_id"), str) else None,
                   "trigger": triggers.get(turn) if isinstance(turn, str) else None, "at": seconds(row.get("timestamp"))}


def millis(value):
    return value / 1000 if isinstance(value, (int, float)) else None


def folder(cwd):
    """A command's folder as a path."""
    import urllib.parse
    return urllib.parse.unquote(cwd[len("file://"):]) if isinstance(cwd, str) and cwd.startswith("file://") else cwd


def commands(found):
    """Every shell command that has ended."""
    import shlex
    for row in found:
        p, item = row["payload"], item_of(row)
        if item.get("type") != "CommandExecution":
            continue
        argv = [a for a in item["command"] if isinstance(a, str)] if isinstance(item.get("command"), list) else []
        shell = len(argv) == 3 and argv[1] in ("-lc", "-c")
        yield {"id": item.get("id"), "turn": p.get("turn_id"),
               "command": argv[2] if shell else " ".join(map(shlex.quote, argv)), "argv": argv,
               "cwd": folder(item.get("cwd")),
               "start": millis(p.get("started_at_ms")), "end": millis(p.get("completed_at_ms")),
               "exit": item.get("exit_code"), "status": item.get("status"),
               "source": item.get("source"), "output": item.get("aggregated_output"), "process": item.get("process_id")}


def tools(found):
    """Every tool call that ran no command and has ended."""
    names = {"FileChange": "Edit", "ImageView": "Read", "WebSearch": "WebSearch", "CollabAgentToolCall": "Agent"}
    for row in found:
        p, item = row["payload"], item_of(row)
        kind = item.get("type")
        if kind == "McpToolCall":
            name = "mcp__%s__%s" % (item.get("server"), item.get("tool"))
        elif kind == "Extension":
            name = "WebSearch" if str(item.get("kind")).startswith("web.") else str(item.get("kind"))
        elif isinstance(kind, str) and kind in names:
            name = names[kind]
        else:
            continue
        paths = list(item["changes"]) if isinstance(item.get("changes"), dict) else [item.get("path")]
        yield {"id": item.get("id"), "turn": p.get("turn_id"), "name": name, "paths": [f for f in paths if isinstance(f, str)],
               "start": millis(p.get("started_at_ms")), "end": millis(p.get("completed_at_ms"))}


def called(row):
    """The name of the tool call this row opens, or None."""
    kind = row["payload"].get("type") if row["type"] == "response_item" else None
    return str(row["payload"].get("name") or kind) if isinstance(kind, str) and kind.endswith("_call") else None


def held(found):
    """Each stretch from a tool call to its answer."""
    opened, cells, turn = {}, {}, None
    for row in found:
        p = row["payload"]
        if event_of(row) == "task_started":
            turn = p.get("turn_id")
        key = p.get("call_id") if row["type"] == "response_item" else None
        if not isinstance(key, str):
            continue
        if called(row):
            given = p.get("input") if isinstance(p.get("input"), str) else p.get("arguments")
            given = given if isinstance(given, str) else json.dumps(given)
            cell = re.search(r'"cell_id"\s*:\s*"?([^",}\s]+)', given) if called(row) == "wait" else None
            opened[key] = {"id": key, "turn": turn, "name": called(row), "start": seconds(row.get("timestamp")),
                           "on": cells.get(cell.group(1), key) if cell else key, "given": given}
        elif str(p.get("type")).endswith("_call_output") and key in opened:
            # A call that takes long is answered with the number of its cell, which a "wait" then names.
            said = p.get("output")[:1] if isinstance(p.get("output"), list) else [p.get("output")]
            for text in (t.get("text") if isinstance(t, dict) else t for t in said):
                cell = re.match(r"Script running with cell ID (\S+)", text) if isinstance(text, str) else None
                if cell:
                    cells[cell.group(1)] = opened[key]["on"]
            yield dict(opened.pop(key), end=seconds(row.get("timestamp")))


def edits(found):
    """Every file an edit changed."""
    for row in found:
        item = item_of(row)
        changes = item.get("changes") if item.get("type") == "FileChange" else None
        for path, change in (changes if isinstance(changes, dict) else {}).items():
            change = change if isinstance(change, dict) else {}
            yield {"id": item.get("id"), "turn": row["payload"].get("turn_id"), "path": path, "kind": change.get("type"),
                   "moved": change.get("move_path"), "ok": item.get("status") == "completed",
                   "text": change.get("content") or change.get("unified_diff"), "at": seconds(row.get("timestamp"))}


def tokens(found, carry=None):
    """Every model call's tokens. Codex repeats a count when nothing was used, so one whose total stands still is skipped."""
    carry = {} if carry is None else carry
    for row in found:
        p = row["payload"]
        if row["type"] == "turn_context":
            carry.update(model=p.get("model") or carry.get("model"), turn=p.get("turn_id") or carry.get("turn"))
        elif event_of(row) == "task_started":
            carry["turn"] = p.get("turn_id")
        info = p.get("info") if event_of(row) == "token_count" else None
        if info is None:
            continue  # Another row, or a count that only gives the rate limits.
        last, all_ = (info.get("last_token_usage"), info.get("total_token_usage")) if isinstance(info, dict) else (0, 0)
        if not isinstance(last, dict) or not isinstance(all_, dict):
            carry["odd"] = carry.get("odd", 0) + 1
            continue
        if all_ == carry.get("total"):
            continue
        carry["total"] = all_
        yield {"at": seconds(row.get("timestamp")), "turn": carry.get("turn"), "model": carry.get("model"), "input": last.get("input_tokens") or 0,
               "cached": last.get("cached_input_tokens") or 0, "cache_write": last.get("cache_write_input_tokens") or 0,
               "output": last.get("output_tokens") or 0, "reasoning": last.get("reasoning_output_tokens") or 0,
               "total": last.get("total_tokens") or 0, "window": info.get("model_context_window"),
               "thread_total": all_.get("total_tokens")}


def listed(folder):
    """What is in a folder, sorted, and nothing when it isn't there. OSError when it can't be listed, which glob hides."""
    try:
        return sorted(os.listdir(folder))
    except (FileNotFoundError, NotADirectoryError):
        return []


def database(path, sql, values):
    """The rows a query gives from one of Codex's databases, as dicts. Raises sqlite3.Error when it can't be read. One
    that no process has open has no -wal file beside it, and SQLite reads such a one only as `immutable`."""
    def rows_in(more):
        name = path.replace("%", "%25").replace("?", "%3f").replace("#", "%23")
        con = sqlite3.connect("file:%s?mode=ro%s" % (name, more), uri=True, timeout=5)
        try:
            con.row_factory = sqlite3.Row
            return [dict(r) for r in con.execute(sql, values)]
        finally:
            con.close()
    try:
        return rows_in("")
    except sqlite3.OperationalError:
        if os.path.exists(path + "-wal"):
            raise
        got = rows_in("&immutable=1")
        if os.path.exists(path + "-wal"):
            raise  # Codex opened it meanwhile, so what was read may be torn.
        return got


def queued(home, thread):
    """The messages waiting in a home's queue for a thread, oldest first, or None when the queue can't be read."""
    waiting = []
    try:
        stores = [os.path.join(home, n) for n in listed(home) if n.startswith("queue_") and n.endswith(".sqlite")]
    except OSError:
        return None
    for db in stores:
        try:
            got = database(db, "select * from queued_items where thread_id = ?", (thread,))
        except sqlite3.Error:
            return None
        for r in sorted(got, key=lambda r: r.get("queue_order") or 0):
            try:
                given = json.loads(r["payload_json"])["UserInput"]
                text = said(given) if isinstance(given["content"], list) else None
                client = given["client_id"] if isinstance(given.get("client_id"), str) else None
            except (AttributeError, KeyError, TypeError, ValueError):
                text = client = None
            waiting.append({"id": r.get("id"), "client": client, "text": text, "at": millis(r.get("created_at_ms"))})
    return waiting


def pending(home, thread, wakes=None, sends=None):
    """Why something may still reach this thread, or None (the module's docstring says what counts)."""
    wakes = wakes or os.path.expanduser(os.environ.get("CODEX_WAKE_STATE") or "~/.local/state/codex-wake")
    try:
        records = [n for n in listed(wakes) if n.endswith(".json") and not n.startswith(".")]
    except OSError:
        return "the codex-wakes can't be read"
    for name in records:
        try:
            with open(os.path.join(wakes, name)) as f:
                wake = json.load(f)
            if wake["thread"] != thread:
                continue
        except FileNotFoundError:
            continue
        except (OSError, ValueError, KeyError, TypeError):
            return "a codex-wake can't be read"
        if wake.get("pid") is None:  # not started yet, or its launcher died first
            try:
                if time.time() - os.path.getmtime(os.path.join(wakes, name)) < 60:
                    return "a codex-wake is set"
            except OSError:
                pass  # it just ended
            continue
        # The process may be another one that got its number since: then this only keeps the session longer.
        for pid in [wake.get("pid"), wake["child"]] if wake.get("child") else [wake.get("pid")]:
            try:
                os.kill(pid, 0)
            except ProcessLookupError:
                continue
            except (OSError, TypeError, OverflowError):
                pass
            return "a codex-wake is set"
    waiting = queued(home, thread)
    if waiting or waiting is None:
        return "a message waits in its queue" if waiting else "its queue can't be read"
    store = sends or os.path.expanduser("~/.local/state/session-watch/codex-sends.sqlite")
    try:
        os.stat(store)
    except FileNotFoundError:
        pass
    except OSError:
        return "session-watch's messages can't be read"
    else:
        try:
            if database(store, "select 1 from sends where thread = ? and state not in ('arrived', 'lost', 'unclear')", (thread,)):
                return "session-watch's message hasn't arrived"
        except sqlite3.Error:
            return "session-watch's messages can't be read"
    return None


def opened(pids):
    """What each process has open, from one lsof (the module's docstring has the keys)."""
    if not pids:
        return {}
    try:
        ran = subprocess.run(["/usr/sbin/lsof", "-nP", "-a", "-p", ",".join(map(str, pids)), "-Ffn"], capture_output=True,
                             text=True, errors="replace", timeout=30)
    except (OSError, subprocess.SubprocessError):
        return None
    out = ran.stdout
    # It exits 1 when one of them is gone and still lists the rest. Killed, it leaves a listing that looks whole.
    if ran.returncode not in (0, 1) or not out.endswith("\n"):
        return None
    found, pid, what = {}, None, None
    for line in out.splitlines():
        kind, value = line[:1], line[1:]
        if kind == "p":
            pid = int(value)
        elif kind == "f":
            what = value
        elif kind == "n" and pid:
            if " info error: " in value and not value.startswith("/"):  # A file of its that lsof couldn't read.
                found.pop(pid, None)
                pid = None
            elif what == "cwd":
                found[pid] = {"cwd": value, "rollouts": [], "locks": []}
            elif pid in found and re.search(r"/sessions/\d+/\d+/\d+/rollout-[^/]*\.jsonl$", value):
                if value not in found[pid]["rollouts"]:
                    found[pid]["rollouts"].append(value)
            elif pid in found and re.search(r"/thread-writer-locks/[^/]+\.lock$", value):
                found[pid]["locks"].append(value)
    return found or None


def ending(home, thread, pid, born, seen):
    """How the process that ran a thread ended (the module's docstring has the answers)."""
    logs = glob.glob(os.path.join(glob.escape(home), "logs_*.sqlite"))
    if not logs:
        return "unlogged", "Codex keeps no log in its home"
    mine, own, near = "pid:%d:" % pid, [], set()
    try:
        for db in logs:
            own += database(db, "select ts, process_uuid, feedback_log_body from logs where thread_id = ? "
                                "order by ts desc, ts_nanos desc, id desc limit 200", (thread,))
            # An idle Codex logs something about once a minute, on no thread. A busy one may log on its thread alone.
            for on, value in (("is null", ()), ("= ?", (thread,))):
                near |= {r["process_uuid"] for r in database(
                    db, "select distinct process_uuid from logs where thread_id %s and process_uuid >= ? and process_uuid < ? "
                        "and ts between ? and ?" % on, value + (mine, mine[:-1] + ";", max(int(born), seen - 180), seen))}
        if len(near) != 1:
            return "unlogged", "Codex's log has %s of its process from when it was last seen" % ("two readings" if near else "nothing")
        after = [r for r in own if r["ts"] > seen and r["process_uuid"] not in near]
        own = sorted((r for r in own if r["process_uuid"] in near), key=lambda r: r["ts"], reverse=True)
        closed = [r for r in own if own[0]["ts"] - r["ts"] <= 5 and re.search(
            r"op\.dispatch\.shutdown|Agent loop exited", r["feedback_log_body"] or "")]
    except (sqlite3.Error, AttributeError, TypeError) as e:
        return "unknown", "can't read Codex's log: %s" % e
    if closed:
        return "left", "Codex logged its end"
    if after:
        return "elsewhere", "another process has run it since"
    return "killed", None


def sandbox_of(given):
    """settings()'s `sandbox`, from the row that says what a thread ran with. The profile says it when there is one: the
    `sandbox_policy` Codex still writes beside it calls one that writes to a single folder "workspace-write" (0.180, 2026-12-24)."""
    profile, policy, cwd = given.get("permission_profile"), given.get("sandbox_policy"), given.get("cwd")
    if profile is None and policy is None:
        return None
    if profile is None:
        if not isinstance(policy, dict) or policy.get("type") not in ("read-only", "workspace-write", "danger-full-access") or \
                any(policy.get(k) for k in ("network_access", "exclude_tmpdir_env_var", "exclude_slash_tmp")):
            return "custom"
        return policy["type"]
    if profile == {"type": "disabled"}:
        return "danger-full-access"

    def entry(kind, name, access, **more):
        return dict({"path": {"type": "path", "path": name} if kind == "path" else {"type": "special", "value": {"kind": name}}, "access": access}, **more)

    def same(entries):  # in any order
        key = lambda e: json.dumps(e, sort_keys=True)
        return profile == {"type": "managed", "network": "restricted", "file_system": {"type": "restricted", "entries": found}} and \
            sorted(map(key, found)) == sorted(map(key, entries))
    files = profile.get("file_system") if isinstance(profile, dict) else None
    found = files.get("entries") if isinstance(files, dict) else None
    if not isinstance(found, list):
        return "custom"
    every = [entry("special", "root", "read")]
    if same(every):
        return "read-only"
    paths = [e["path"] for e in found if isinstance(e, dict) and e.get("access") == "write" and isinstance(e.get("path"), dict)]
    folders = [p["path"] for p in paths if p.get("type") == "path" and isinstance(p.get("path"), str)]  # cwd's and each --add-dir's
    writes = every + [entry("path", f, "write") for f in folders] + [entry("special", kind, "write") for kind in ("slash_tmp", "tmpdir")] + \
        [entry("path", f.rstrip("/") + name, "read", missing_path_behavior="skip") for f in folders for name in ("/.git", "/.agents", "/.codex", "/.aws")]
    return "workspace-write" if cwd in folders and same(writes) else "custom"


def settings(path):
    """What a thread last ran with, from the newest row that says so (the module's docstring has the keys)."""
    def newest_in(found):
        last = None
        for row in found:
            p = row["payload"]
            given = p.get("thread_settings") if event_of(row) == "thread_settings_applied" else p if row["type"] == "turn_context" else None
            last = given if isinstance(given, dict) else last
        return last
    tail, size = TAIL, float("inf") if path.endswith(".zst") or not os.path.exists(path) else os.path.getsize(path)
    given = newest_in(rows(path, tail if tail < size < float("inf") else None))
    while given is None and tail < size < float("inf"):
        tail *= 8
        given = newest_in(rows(path, tail if tail < size else None))
    given = given or {}

    def word(*names):
        return next((given[n] for n in names if isinstance(given.get(n), str)), None)
    return {"model": word("model"), "effort": word("effort", "reasoning_effort"), "approval": word("approval_policy"),
            "sandbox": sandbox_of(given), "reviewer": word("approvals_reviewer"), "cwd": word("cwd")}


def homes():
    """Every Codex home on this Mac: ~/.codex and any beside it, such as a second account's."""
    return sorted(os.path.dirname(p) for p in glob.glob(os.path.expanduser("~/.codex*/sessions")))


def rollouts(days=None, home=None, archived=False, since=None):
    """The rollouts written in the last `days` days or since `since`, oldest first (the module's docstring has the rest)."""
    if since is None:
        since = time.time() - days * 86400  # before the listing, which takes a while
    found = {}
    for each in [home] if home else homes():
        folders = [os.path.join(each, "sessions")]
        for _ in ("year", "month", "day"):
            folders = [os.path.join(f, n) for f in folders for n in listed(f)]
        if archived:
            folders.append(os.path.join(each, "archived_sessions"))  # Last, so one archived meanwhile is found there.
        for folder in folders:
            for path in [os.path.join(folder, n) for n in listed(folder) if n.startswith("rollout-") and ".jsonl" in n]:
                key = each, os.path.basename(path).split(".jsonl")[0]
                if key in found and os.path.dirname(found[key][1]) == folder:
                    continue  # The packed copy beside a plain one.
                for name in (path, path + ".zst"):  # Codex may pack it after the listing.
                    try:
                        at = os.path.getmtime(name)
                        if key not in found or at >= found[key][0]:  # An archived copy left behind never hides a live one.
                            found[key] = at, name
                        break
                    except FileNotFoundError:
                        pass
    return [path for at, path in sorted(found.values()) if at >= since]


def find(thread, home=None):
    """The rollout of a thread, in any home or only in `home`, or None. All 11,539 on one Mac were in the folder for the day in their id or
    the day before it (2026-12-24): a session can run on another zone's clock."""
    if not isinstance(thread, str) or not re.match(r"[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[0-9a-f]{4}-[0-9a-f]{12}$", thread):
        return None  # Only an id of this kind starts with a time.
    made, found = int(thread[:8] + thread[9:13], 16) / 1000, []
    for each in [home] if home else homes():
        for day in (-1, 0, 1):
            folder = os.path.join(each, "sessions", time.strftime("%Y/%m/%d", time.localtime(made + day * 86400)))
            for path in glob.glob(os.path.join(glob.escape(folder), "rollout-*-%s.jsonl*" % thread)):
                if not path.endswith((".jsonl", ".jsonl.zst")):
                    continue  # Somebody's own copy beside it.
                try:
                    found.append((os.path.getmtime(path), path))
                except OSError:
                    pass  # Packed since the listing.
    return max(found)[1] if found else None


def survey(paths):
    """How many of these rollouts read as each state, and every shape that is new."""
    got = {"read": 0, "states": dict.fromkeys(STATES, 0), "no_turn": 0, "unknown": [], "strange": {}}
    for path in paths:
        last = turn(path)
        got["read"] += 1
        if last["why"] == NO_TURN:
            got["no_turn"] += 1
            continue
        got["states"][last["state"]] += 1
        if last["state"] == "unknown":
            got["unknown"].append([os.path.basename(path), last["why"]])
        try:
            for new in filter(None, map(strange, rows(path))):
                got["strange"][new] = got["strange"].get(new, 0) + 1
        except OSError:
            pass  # turn() has said so.
    return got


SHARED = ("STATES", "NO_TURN", "TAIL", "ROW_TYPES", "EVENT_TYPES", "ITEM_TYPES")
PARTS = (zstd, lines, rows, since, seconds, event_of, item_of, said, strange, zone_in, reset_time, full_until, failure, walk,
         newest, turn, after, rested, thread, messages, millis, folder, commands, tools, called, held, edits, tokens, listed, database,
         queued, pending, opened, ending, sandbox_of, settings, homes, rollouts, find, survey)

# Not when it is sent as text, which runs as __main__ with no file behind it.
if __name__ == "__main__" and os.path.isfile(globals().get("__file__", "")):
    if sys.argv[1:2] != ["survey"]:
        sys.exit("usage: rollout.py survey [days]")
    result = survey(rollouts(float(sys.argv[2]) if len(sys.argv) > 2 else 7))
    print(json.dumps(result, indent=1))
    sys.exit(1 if result["unknown"] or result["strange"] else 0)
