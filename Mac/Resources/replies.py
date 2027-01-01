"""What your replies did, for `blockers.py --replies`.

Each message you typed into a Claude or Codex session is sorted by the closing line it answered (Quick, Grill,
Review, Running, Done, or none) and by what it did:

- rubber-stamp: "yes", "agreed on all", "go" and other short approvals, or the word the ask offered
  (Say "soak" -> "soak"). The agent could have gone on.
- nursing: "continue", "still going?", "eta?". The session needed a push.
- correction: names something wrong ("the buttons are different colors", "why is it called Fleet?").
- direction: anything else, new information or a new idea.
- new task: a session's first message.

Four rates come out of that, each one to push down: rubber stamps per Quick and Grill reply, corrections per
Review reply and per Done reply, and nursing messages. The sorting is word patterns, so it is rough. Prompts scripts
and other sessions send (AUTOMATED) don't count. It reads this Mac's transcripts only, so sessions that ran on other
Macs are left out. Codex's side needs rollout.py beside this file, and is left out without it.

word_kinds() splits one message's words into new direction, corrections, and approvals or nudges, a sentence
at a time. leverage.py runs it on every Mac.
"""
import collections
import datetime as dt
import glob
import hashlib
import json
import os
import re
import sys
import time
from concurrent.futures import ThreadPoolExecutor, as_completed

if "__file__" in globals():
    sys.path.append(os.path.dirname(os.path.abspath(__file__)))
try:
    import rollout
except ImportError:  # sent to another Mac as text for Claude's rows alone, or a copy without Codex's reader
    rollout = None

# Claude's transcripts. Codex's conversations are found by rollout.py.
TRANSCRIPTS = os.path.expanduser("~/.claude/projects/*/*.jsonl")
# Each transcript's replies, how far it was read and the scan's state there (collect).
CACHE = os.path.expanduser("~/.local/state/fleet/replies-scan.json")
CACHE_VERSION = 1  # raise it when replies() or AUTOMATED change what a line gives
# The same for each Codex conversation (codex_rows).
CODEX_CACHE = os.path.expanduser("~/.local/state/fleet/codex-replies-scan.json")
CODEX_CACHE_VERSION = 1  # raise it when codex_home(), codex_said() or AUTOMATED change what a conversation gives, and
# leverage.py's WORDS_VERSION with it
CODEX_SECONDS = 60  # a first read opens thousands of rollouts, inside Fleet's 300-second limit for the whole Pipeline read
# leverage.py's file of each finished day's messages to Codex, apart from Claude's, and the first day both count: the
# first one Claude's words are whole.
CODEX_DAYS = os.path.expanduser("~/.local/state/fleet/codex-word-days.json")
CODEX_SINCE = "2026-10-26"
OPENING = re.compile(r"^(Grill|Quick|Review|Running|Scheduled|Done|Parked|Later)\b")
# Prompts that scripts, cloud lanes, hooks, away and other sessions type into a session.
AUTOMATED = re.compile(
    r"^(Use (the )?RemoteTrigger|Call the RemoteTrigger|This session is being continued|Another Claude session"
    r"|You are (a|an|planning)\b|\[Request interrupted|Caveat:|<)|Sent by |handed off from ", re.I)
ONE_PRESS = re.compile(r"\(Your recommendation, (?:sent via (?:Fleet(?: Mobile)?|\w+ Driver)(?:, pressed by the user)?"
                       r"|said on a Fleet call(?: by the user)?)\.\)\s*\Z")
# The ending of a suggested answer he sent with one press. None of its words are his.
SUGGESTED = re.compile(r"\s*\(Suggested answer, sent via (?:Fleet Mobile|\w+ Driver)(?:, pressed by the user)?\.\)\s*\Z")
YES = re.compile(
    r"^(y|yes|yep|yeah|yup|go|go for it|go ahead|sure|ok|okay|k|agreed|agreed on all|build|build wave|build both"
    r"|both|merge|land|ship( it)?|do it|done|your rec\w*|sounds good|lgtm|approved?|perfect|great|nice|fix|fix it"
    r"|dig|yes to all|all|proceed|[1-4abc])[.! ]*$", re.I)
# A short reply that starts like a yes ("yes go for it", "sure sure", "agred on all", "good by me").
YES_START = re.compile(r"^\\?(y(es|eah|ep|up)?|sure|ok(ay)?|ag+re+d?|ageed|good|sounds|lgtm|go|do it|build|merge|land|ship)\b",
                       re.I)
NURSE = re.compile(
    r"(cut off|still go|still work|\beta\b|status\??$|progress\??$|what'?s (happening|going on|the hold)"
    r"|are you (done|stuck|still)|keep going|^hello\??$|\bstuck\b|why (did|are) you (stop|wait|hang)|^continue\b"
    r"|how long|any update|^\?+$|what happened|did (it|you) (finish|land|work))", re.I)
WRONG = re.compile(
    r"(wrong|broken|doesn'?t|does not|isn'?t|not working|still (see|show|broken|not|has)|bug|instead"
    r"|should(n'?t)?|why is|why does|why are|nothing (happen|changed)|no change|missing|ugly|too (long|big|small)"
    r"|fuck|bad\b|fail)", re.I)
KINDS = ["rubber-stamp", "nursing", "correction", "direction", "new task"]
ROWS = ["Quick", "Grill", "Review", "Running", "Scheduled", "Done", "Parked", "Later", "none"]


def _epoch(entry):
    try:
        return dt.datetime.fromisoformat(entry["timestamp"].replace("Z", "+00:00")).timestamp()
    except (KeyError, ValueError, AttributeError):
        return None


def _typed(content):
    """The text of a user entry the user could have typed, or None for a tool result."""
    if isinstance(content, str):
        return content
    if isinstance(content, list):
        if any(isinstance(b, dict) and b.get("type") == "tool_result" for b in content):
            return None
        return "\n".join(b.get("text", "") for b in content if isinstance(b, dict) and b.get("type") == "text")
    return None


def opening(ask):
    """The closing state a line opens with, or "none"."""
    m = OPENING.match(ask)
    return m[1] if m else "none"


def pressed(text):
    """The message, or for an answer he sent with one press of Take rec only his go-ahead: the words before the ending
    are the agent's recommendation, so they're none of his. A suggested answer loses its ending, whose "the user" would
    make not_his drop a long one."""
    return "Go with your recommendation." if ONE_PRESS.search(text) else SUGGESTED.sub("", text)


def _reply(t, text, first, last, last_t):
    """One reply's row: `last` is what the agent had said before it, at `last_t`."""
    ends = [x for x in (last or "").strip().splitlines() if x.strip()]
    ask = ends[-1].strip("*_ ") if ends else ""
    return {"t": t, "wait": t - last_t if last_t else None, "first": first or last is None,
            "opening": opening(ask), "ask": ask[:300], "reply": text[:600]}


def replies(lines, since=0, state=None):
    """[{t, wait, first, opening, ask, reply}] for each message the user typed in one transcript's lines. `state` (a
    dict) carries the scan from one call to the next, so the lines added to a transcript later continue it."""
    state = {} if state is None else state
    out, last, last_t, first = [], state.get("last"), state.get("last_t"), state.get("first", True)
    for line in lines:
        if '"user"' not in line and '"assistant"' not in line:  # skips most lines without parsing them
            continue
        try:
            entry = json.loads(line)
        except ValueError:
            continue
        if entry.get("isSidechain"):
            continue
        t = _epoch(entry)
        if entry.get("type") == "assistant":
            for block in entry.get("message", {}).get("content") or []:
                if isinstance(block, dict) and block.get("type") == "text" and block.get("text", "").strip():
                    last, last_t = block["text"], t
            continue
        if entry.get("isMeta"):
            continue
        text = _typed(entry.get("message", {}).get("content"))
        if text is None:
            continue
        text = re.sub(r"<system-reminder>.*?</system-reminder>", "", text, flags=re.S).strip()
        text = pressed(text)
        if not text or AUTOMATED.search(text):
            continue
        if t is not None and t >= since:
            out.append(_reply(t, text, first, last, last_t))
        first = False
    state.update(last=last, last_t=last_t, first=first)
    return out


def offered(text, ask):
    """Whether the reply is a word the ask offered in quotes or backticks: Say "soak" -> soak."""
    word = re.match(r"[\w-]+", text)
    return bool(word and len(text) <= 25 and re.search(r"[\"`\u201c]" + re.escape(word[0]) + r"\b", ask, re.I))


def kind(row):
    text = row["reply"].strip()
    if row["first"]:
        return "new task"
    short = len(text) <= 40 and "?" not in text
    if YES.match(text) or (short and YES_START.match(text)) or (short and offered(text, row["ask"])):
        return "rubber-stamp"
    if NURSE.search(text) and len(text) < 120:
        return "nursing"
    if WRONG.search(text):
        return "correction"
    return "direction"


# A sentence ends at . ! or ? before a space, or at a line break.
SENTENCE = re.compile(r"(?<=[.!?])\s+|\n+")
# A sentence that names something wrong. Wider than WRONG, since a sentence is short, except a bare "should" or
# "still": in a message of new ideas "it should still show the cost" asks for something new.
FIX = re.compile(
    r"(wrong|broken|\bbreaks?\b|\b(doesn|doens|isn|didn|wasn|aren|hasn|can)'?t\b|does not|is not|not working|\bbug(s|gy)?\b"
    r"|still (see|show|look|need|not|is|has|does|doe?s?n'?t|don'?t|isn'?t|broken|wrong|missing|too|feel|seem|fail|stuck)"
    r"|instead|should(n'?t| not)|\bwhy\b|nothing (happen|changed)|no change|missing|ugly|fake|weird|janky|laggy|worse"
    r"|terrible|horrend|embarrass|awful|annoying|frozen|crash|\btoo [a-z]+|fuck|bad\b|fail|\bfix|make sure|get rid of"
    r"|\bremove|no need|not (quite|really|what|right|clear|enough|happy)|don'?t (like|want|need|see)|\bmatch|cohesive"
    r"|consistent\b|unify|\blost\b|^\W*(um,? )?no\b|i meant\b|intentional|hard to|non-?standard|egregious|clean (it )?up"
    r"|what happened|needs? to be (more )?clear)", re.I)
# A sentence of its own that approves: "q1 agreed", "Okay, very nice.", "rest looks good", "ship it".
GOOD = re.compile(r"^\W*(q\d+\b[:.]?\s*)?(y|yes|yep|yeah|yup|ok(ay)?|nice|great|perfect|ag\w*ed|sure|go|good|lgtm"
                  r"|(the )?rest looks good|looks good|this works|let'?s (go|ship|do it|get going)|ship|accept|run the"
                  r"|go with your|your rec|show me|continue|keep going)\b|^\W*[a-d]\W*$|^q\d+\b", re.I)
# Text a script or another session typed into a session, which isn't his and counts in no kind. A restart or a usage
# limit puts the same note in every session it stopped: 82 sessions after one restart on 2026-12-18.
NOT_HIS = re.compile(r"\A(\S+ (restarted|lost power) at|Continue the interrupted task|Rule change|Routed from)")


def not_his(text):
    """Whether a script or another session typed the message."""
    return bool(NOT_HIS.search(text))


def approval(text):
    """Whether a whole message is an approval or a nudge: kind()'s rubber-stamp or nursing without the ask, or a short
    reply that starts like one ("contie", "show me again", "'yes")."""
    # "Yes. The chart is broken." and "Build a chart" are for the sentence rule.
    short = (len(text) <= 40 and "?" not in text and not FIX.search(text) and len(SENTENCE.split(text)) == 1
             and not re.match(r"\W*(go|build|merge|land|ship) (a|an|the|another|new)\b", text, re.I))
    # "Continue. The chart is broken." is too, but "why did you stop?" names nothing wrong with the work.
    nudge = NURSE.search(text) and not any(FIX.search(s) and not NURSE.search(s) for s in SENTENCE.split(text))
    return bool(YES.match(text) or (short and YES_START.match(text)) or (nudge and len(text) < 120)
                or (short and len(text.split()) <= 4 and re.match(r"^\W*(cont\w*|show me|mock|idk|ag\w*ed)\b", text, re.I)))


def word_kinds(text, first=False):
    """[direction, corrections, approvals]: the words of one typed message by what they did, summing to its word count,
    or all zero when he didn't type it (not_his).
    An approval or nudge is a whole short message. Anything else is sorted a sentence at a time, so one "wrong" in a
    long message of new ideas marks only its own sentence, and a first message that reports a bug is a correction.
    One that quotes code or a command is new direction, whatever it says is broken."""
    out = [0, 0, 0]
    text = text.strip()
    if not_his(text):
        return out
    if not first and approval(text):
        out[2] = len(text.split())
        return out
    code = "`" in text
    for s in SENTENCE.split(text):
        words = s.split()
        if code:
            out[0] += len(words)
        elif FIX.search(s):
            out[1] += len(words)
        elif len(words) <= 6 and not first and GOOD.match(s):
            out[2] += len(words)
        else:
            out[0] += len(words)
    return out


def rates(rows):
    """The four numbers to push down, from rows that carry a kind."""
    def share(openings, k):
        pool = [r for r in rows if r["opening"] in openings]
        return round(sum(r["kind"] == k for r in pool) / len(pool), 2) if pool else None
    return {"rubber_stamp": share({"Quick", "Grill"}, "rubber-stamp"),
            "review_corrected": share({"Review"}, "correction"),
            "done_corrected": share({"Done"}, "correction"),
            "nursing": sum(r["kind"] == "nursing" for r in rows)}


SAVE_EVERY = 20  # seconds
TAIL = 64  # the bytes before where a transcript was last read, which must still be there to read on from it


def _tail(f, at):
    f.seek(max(0, at - TAIL))
    return hashlib.md5(f.read(min(at, TAIL))).hexdigest()


ROW = {"t": (int, float), "wait": (int, float, type(None)), "first": bool, "opening": str, "ask": str, "reply": str}


def _usable(kept):
    return isinstance(kept, dict) and isinstance(kept.get("state"), dict) and isinstance(kept.get("rows"), list) \
        and all(isinstance(r, dict) and all(isinstance(r.get(k), types) for k, types in ROW.items())
                for r in kept["rows"])


def scan(path, kept=None):
    """(path's cache entry, whether it changed): every reply in the transcript, read on from `kept` when the file still
    holds what that entry read. Claude Code only appends to a transcript, so the 64 bytes before that point stand for
    all of it. A last line that isn't yet whole JSON waits for the next scan."""
    kept = kept if _usable(kept) else None
    st = os.stat(path)
    if kept and kept.get("ino") == st.st_ino and kept.get("size") == st.st_size and kept.get("mtime") == st.st_mtime_ns:
        return kept, False
    with open(path, "rb") as f:
        at = kept.get("at", 0) if kept and kept.get("ino") == st.st_ino else 0
        if at and (st.st_size < at or _tail(f, at) != kept.get("tail")):
            at = 0
        state, rows = (dict(kept["state"]), list(kept["rows"])) if at else ({}, [])
        f.seek(at)
        more = f.read()
        whole = more[:more.rfind(b"\n") + 1]
        if more[len(whole):].strip():
            try:
                json.loads(more[len(whole):])
                whole = more  # a finished transcript whose last line has no newline
            except ValueError:
                pass
        at += len(whole)
        tail = _tail(f, at)
    rows += replies(whole.decode(errors="ignore").split("\n"), 0, state)  # not splitlines: U+2028 stays raw in JSON
    return {"ino": st.st_ino, "size": st.st_size, "mtime": st.st_mtime_ns, "at": at, "tail": tail,
            "state": state, "rows": rows}, True


def _load(cache, version=CACHE_VERSION):
    try:
        with open(cache) as f:
            c = json.load(f)
        return c["files"] if c.get("v") == version and isinstance(c["files"], dict) else {}
    except (OSError, ValueError, KeyError, TypeError, AttributeError):
        return {}


def _save(cache, files, version=CACHE_VERSION):
    try:
        os.makedirs(os.path.dirname(cache), exist_ok=True)
        tmp = f"{cache}.{os.getpid()}.tmp"
        # It holds his replies and the agents' closing lines, so only he may read it, as with the transcripts.
        with os.fdopen(os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "w") as f:
            json.dump({"v": version, "files": files}, f)
        os.replace(tmp, cache)
    except OSError:
        pass  # the next read scans those transcripts again


class Unread(Exception):
    """Why a Codex conversation, or the ledger of what was sent to one, can't be counted: a failed read or a new shape."""


# Folders agents run their own test conversations in.
SCRATCH = re.compile(r"^(/private)?(/tmp|/var/tmp|/var/folders)(/|$)|/(\.?scratch|scratchpad)(/|$)")
SLASH = re.compile(r"/[\w:.-]+(\s+\S+)?\Z")  # a message that is only a slash command, such as `/review main`
# What starts a turn. A message he sends from his phone, or while Codex works, waits in the queue, so `queue` never
# marks a machine's.
HIS_TURNS, OTHERS_TURNS = (None, "user", "queue", "goal"), ("agent", "exec")


def codex_home(path):
    """The id of the conversation at `path` when he may type in it, None when he can't: a batch run, a subagent, or one that
    ran in a temporary or scratch folder. "" when nothing is written yet. Unread or OSError when nobody can say."""
    t = rollout.thread(path)
    if t["whose"] in ("exec", "subagent"):
        return None
    if t["whose"] != "home" or not isinstance(t["cwd"], str) or not isinstance(t["id"], str):
        if next(rollout.rows(path), None) is None:
            return ""
        raise Unread("it doesn't say whose it is, or where it ran")
    return None if SCRATCH.search(t["cwd"]) else t["id"]


def _codex_rows_checked(path):
    """The conversation's rows for rollout.messages(). Raises Unread on a shape that could hide a message of his."""
    begun, quiet = {}, set()  # what started each turn, and the turns that hold a message or never do
    for row, _ in rollout.since(path, 0, ("item_completed", "task_started", "task_complete")):
        event, payload, item = rollout.event_of(row), row["payload"], rollout.item_of(row)
        turn = payload.get("turn_id")
        if row["type"] == "unreadable":
            raise Unread("a row doesn't read")
        if event == "task_started":
            origin = payload.get("turn_attribution")
            begun[turn] = origin.get("turn_trigger") if isinstance(origin, dict) else None
        elif item.get("type") in ("UserMessage", "ContextCompaction", "EnteredReviewMode", "ExitedReviewMode"):
            quiet.add(turn)
        elif event == "task_complete" and begun.get(turn) in ("user", "queue") and turn not in quiet \
                and payload.get("error") is None:
            raise Unread("a turn he began holds no message")
        yield row


def codex_said(path):
    """[{t, text, his, client, last, last_t}] for each message sent to Codex in one conversation, from its start: `client` is
    the message's own id, or None, and `last` what Codex had said before it, at `last_t`.

    `his` is false for a turn another agent or a batch run started, AUTOMATED's prompts, and a message that is only a
    slash command. codex_typed() leaves those out, and what another program sent. Codex marks no pasted text, so a long
    paste counts. Raises Unread or OSError rather than give part of a conversation."""
    out, last, last_t = [], None, None
    for m in rollout.messages(_codex_rows_checked(path)):
        if m["who"] == "codex":
            if m["text"]:
                last, last_t = m["text"], m["at"]
            continue
        if m["at"] is None or not (m["text"] or m["images"]):
            raise Unread("a message has no time, or its words are in a new shape")
        if m["trigger"] not in HIS_TURNS + OTHERS_TURNS:
            raise Unread("something new started a turn: %.40r" % (m["trigger"],))
        if m["text"]:
            text = pressed(m["text"])
            his = m["trigger"] in HIS_TURNS and not AUTOMATED.search(text) and not SLASH.match(text)
            out.append({"t": m["at"], "text": text, "his": his, "client": m["client"], "last": last, "last_t": last_t})
    return out


def words_id(text):
    """A message's words as a short mark, whatever its spaces and line breaks."""
    return hashlib.md5(" ".join(text.split()).encode("utf-8", "ignore")).hexdigest()


def codex_sends():
    """What another program sent into Codex conversations on this Mac: nothing keeps a list here."""
    return []


def codex_sent(threads, sends):
    """The (t, words) marks of the messages the ledger's `sends` put in `threads`, {thread: {mark: message}}. A send is the
    message with its id. Without one, or while no message has it, it's one with the same words from about then: the last before
    it was seen to arrive, or the first since it was sent when nobody saw that, else the nearest. It's never one that has
    another send's id, and each send takes out one message at most."""
    named = {(thread, m["client"]): mark for thread, said in threads.items() for mark, m in said.items() if m["client"]}
    taken, machine, loose = set(), set(), []
    for s in sends:
        mark = named.get((s["thread"], s["client"])) if s["client"] else None
        if mark:
            taken.add((s["thread"], mark))
            if not s["own"]:
                machine.add(mark)
        elif not s["own"]:
            loose.append(s)
    for s in sorted(loose, key=lambda s: s["at"]):
        near = [mark for mark, m in threads.get(s["thread"], {}).items()
                if mark[1] == s["words"] and s["from"] <= mark[0] <= s["until"] and (s["thread"], mark) not in taken
                and not (s["client"] and m["client"])]
        if near:
            seen = s.get("seen") or s["at"]
            mark = min(near, key=lambda mark: (mark[0] < s["at"] or seen > s["at"] and mark[0] > seen, abs(mark[0] - seen)))
            taken.add((s["thread"], mark))
            machine.add(mark)
    return machine


def codex_typed(said, sends):
    """[(message, whether it's the first he typed in its conversation)] for the ones he typed among `said`, in order: dicts
    with `thread`, `t`, `words` (words_id), `client` and `his`, whole conversations from as many copies as there are. A
    message in two copies counts once. The machine's sends go before the first is decided."""
    threads = {}
    for m in said:
        threads.setdefault(m["thread"], {}).setdefault((m["t"], m["words"]), m)
    machine, out = codex_sent(threads, sends), {}
    for messages in threads.values():
        first = True
        for mark in sorted(messages):
            if messages[mark]["his"] and mark not in machine:
                out.setdefault(mark, (messages[mark], first))
                first = False
    return [out[mark] for mark in sorted(out)]


# What codex_scan() keeps of each message, beside what its caller adds: each key's types, or a check of its value.
CODEX_ROW = {"t": lambda t: isinstance(t, (int, float)) and 0 <= t < 1e11, "words": str, "client": (str, type(None)), "his": bool}


def _codex_usable(entry, shape):
    """Whether a kept conversation is in the shape codex_scan() writes. One that isn't is read again."""
    if not isinstance(entry, dict) or not all(isinstance(entry.get(k), int) for k in ("size", "mtime")):
        return False
    fits = lambda v, want: isinstance(v, want) if isinstance(want, (type, tuple)) else want(v)  # noqa: E731
    thread, rows = entry.get("thread", ""), entry.get("rows")
    if not isinstance(rows, list) or (rows if thread is None else not isinstance(thread, str) or not thread):
        return False
    return all(isinstance(r, dict) and all(k in r and fits(r[k], want) for k, want in shape.items()) for r in rows)


def _codex_keep(cache, version, shape, new, found, reach):
    """Adds the conversations in `new` to `cache`, under a lock, since two reads can run at once. One that isn't in `found`
    goes once its last change is over `reach` seconds old."""
    import fcntl
    try:
        os.makedirs(os.path.dirname(cache), exist_ok=True)
        with open(cache + ".lock", "a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            oldest = (time.time() - reach) * 1e9
            files = {n: e for n, e in _load(cache, version).items()
                     if _codex_usable(e, shape) and (n in found or e["mtime"] > oldest)}
            files.update(new)
            _save(cache, files, version)
    except OSError as e:
        print("replies: Codex's conversations weren't kept: %s" % e, file=sys.stderr)


def codex_scan(since, until, row, shape, cache, version, reach=0, newest=False, save=True):
    """({name: entry}, {path: why it doesn't read}, [paths left for the next read]) for this Mac's Codex conversations
    changed since `since`. An entry is {"thread", "size", "mtime", "rows"}: `thread` is None for one he can't type in, and
    a row is what `row(message)` gives for each of codex_said()'s, with CODEX_ROW's keys, in the `shape` given.

    None is begun past `until` (epoch seconds, or None). Each is kept in `cache` as it's read, by its home and file name, so
    one that is packed or archived stays the same one, and a read that runs out of time or is killed goes on from there next
    time. Without `save` nothing is written. OSError when the conversations can't be listed."""
    found = {}
    for path in rollout.rollouts(since=since, archived=True):
        home = re.split(r"/(?:archived_)?sessions/", path)[0]
        found[os.path.join(home, os.path.basename(path).split(".jsonl")[0])] = path
    had = _load(cache, version)
    kept = {n: e for n, e in had.items() if _codex_usable(e, shape)}

    def one(name):
        """(the entry or None, whether it's new, why there is none)"""
        was = kept.get(name)
        if was and was["thread"] is None:
            return was, False, None
        try:
            st = os.stat(found[name])
            if was and (was["size"], was["mtime"]) == (st.st_size, st.st_mtime_ns):
                return was, False, None
            if until is not None and time.time() >= until:
                return None, False, "late"
            thread = codex_home(found[name])
            if thread == "":
                return None, False, None
            rows = [row(m) for m in codex_said(found[name])] if thread else []
            return {"thread": thread, "size": st.st_size, "mtime": st.st_mtime_ns, "rows": rows}, True, None
        except Exception as e:  # OSError, Unread, or a shape nobody foresaw: one conversation never costs the others
            return None, False, "%s: %s" % (type(e).__name__, e)

    names = list(reversed(list(found))) if newest else list(found)
    entries, new, unread, left, saved = {}, {}, {}, [], time.monotonic()
    with ThreadPoolExecutor(8) as pool:
        jobs = {pool.submit(one, name): name for name in names}
        for job in as_completed(jobs):
            name, (entry, fresh, why) = jobs[job], job.result()
            if why == "late":
                left.append(found[name])
            elif why:
                unread[found[name]] = why
            elif entry:
                entries[name] = entry
            if fresh:
                new[name] = entry
            if save and new and time.monotonic() - saved > SAVE_EVERY:
                _codex_keep(cache, version, shape, new, found, reach)
                new, saved = {}, time.monotonic()
    if save and (new or any(n not in found for n in had) and not reach):
        _codex_keep(cache, version, shape, new, found, reach)
    return entries, unread, left


def codex_rows(since, seconds=CODEX_SECONDS):
    """replies()'s rows for this Mac's Codex conversations since `since`, newest conversation first for at most `seconds`.
    What can't be read is named on stderr and left out, and the next call tries it again."""
    if rollout is None:
        return []

    def row(m):
        return dict(_reply(m["t"], m["text"], False, m["last"], m["last_t"]), words=words_id(m["text"]), client=m["client"],
                    his=m["his"])
    try:
        sends = codex_sends()
        entries, unread, left = codex_scan(since, time.time() + seconds, row, dict(ROW, **CODEX_ROW), CODEX_CACHE,
                                           CODEX_CACHE_VERSION, newest=True)
    except (OSError, Unread) as e:
        print("replies: Codex's conversations are left out: %s" % e, file=sys.stderr)
        return []
    for path, why in unread.items():
        print("replies: Codex: %s: %s" % (os.path.basename(path).split(".jsonl")[0], why), file=sys.stderr)
    if left:
        print("replies: Codex: %d of %d conversations wait for the next read" % (
            len(left), len(left) + len(entries) + len(unread)), file=sys.stderr)
    typed = codex_typed([dict(r, thread=e["thread"]) for e in entries.values() for r in e["rows"]], sends)
    # The first is his first message, or any sent before Codex had said a word, as replies() has it.
    return [dict({k: v for k, v in m.items() if k in ROW}, first=first or m["first"]) for m, first in typed if m["t"] >= since]


def joined(claude, codex):
    """{day: entry} with Codex's part of each day added to Claude's, for leverage.py's days, its words by kind and
    rhythm.py's times. From CODEX_SINCE on, a day only one side holds is left out: its words aren't known. An earlier day
    is Claude's alone."""
    out = {}
    for day, a in claude.items():
        if day < CODEX_SINCE:
            out[day] = a
            continue
        try:
            b, both = codex[day], {}
            for k, v in a.items():
                if k == "hour_words":
                    hours = collections.Counter()
                    for h, w in v + b[k]:
                        hours[h] += w
                    both[k] = sorted([h, w] for h, w in hours.items())
                elif k == "active":
                    both[k] = sorted(set(v) | set(b[k]))
                else:
                    both[k] = sorted(v + b[k]) if isinstance(v, list) else v + b[k]
            out[day] = both
        except (AttributeError, KeyError, TypeError, ValueError):
            continue
    return out


def collect(days, pattern=TRANSCRIPTS, cache=None):
    """Every reply of the last `days` days in the transcripts `pattern` names, and for the real transcripts in this Mac's
    Codex conversations too. `cache` defaults to CACHE for the real transcripts and to none for any other pattern."""
    cache = (CACHE if pattern == TRANSCRIPTS else None) if cache is None else cache
    since = (dt.datetime.combine(dt.date.today(), dt.time()) - dt.timedelta(days=days - 1)).timestamp()
    kept = _load(cache) if cache else {}
    files, changed, saved = {}, False, time.monotonic()
    for path in glob.glob(pattern):
        try:
            if os.path.getmtime(path) < since:
                continue
            files[path], new = scan(path, kept.get(path))
            changed |= new
        except OSError:
            pass
        # A first scan can outlast Fleet's 300-second limit, so it keeps what it has as it goes.
        if cache and changed and time.monotonic() - saved > SAVE_EVERY:
            _save(cache, {**kept, **files})
            saved = time.monotonic()
    if cache and (changed or kept.keys() != files.keys()):
        _save(cache, files)
    rows = [dict(r) for entry in files.values() for r in entry["rows"] if r["t"] >= since]
    if pattern == TRANSCRIPTS:
        rows += codex_rows(since)
    for r in rows:
        # Read again from its line, since a row can be in the cache from before OPENING knew a word.
        r.update(kind=kind(r), opening=opening(r["ask"]))
    return rows


def report(rows):
    """Lines: a table of replies by closing line and kind, then the four rates for each day."""
    table = collections.defaultdict(collections.Counter)
    for r in rows:
        table[r["opening"]][r["kind"]] += 1
    out = [f"{len(rows)} messages typed into sessions on this Mac", "",
           f"{'after':<9}" + "".join(f"{k:>14}" for k in KINDS) + "     total"]
    for o in ROWS:
        c = table[o]
        if sum(c.values()):
            out.append(f"{o:<9}" + "".join(f"{c[k]:>14}" for k in KINDS) + f"{sum(c.values()):>10}")
    stamps = [r for r in rows if r["kind"] == "rubber-stamp" and r["wait"]]
    if stamps:
        waits = sorted(r["wait"] for r in stamps)
        out += ["", f"rubber stamps waited a median {waits[len(waits) // 2] / 60:.0f} min for the user"]
    out += ["", f"{'day':<11}{'rubber-stamp':>14}{'review fixed':>14}{'done fixed':>12}{'nursing':>9}"]
    by_day = collections.defaultdict(list)
    for r in rows:
        by_day[dt.date.fromtimestamp(r["t"]).isoformat()].append(r)
    pct = lambda v: "-" if v is None else f"{v:.0%}"  # noqa: E731
    for day in sorted(by_day):
        x = rates(by_day[day])
        out.append(f"{day:<11}{pct(x['rubber_stamp']):>14}{pct(x['review_corrected']):>14}"
                   f"{pct(x['done_corrected']):>12}{x['nursing']:>9}")
    x = rates(rows)
    out.append(f"{'all':<11}{pct(x['rubber_stamp']):>14}{pct(x['review_corrected']):>14}"
               f"{pct(x['done_corrected']):>12}{x['nursing']:>9}")
    return out
