"""What your replies did, for `blockers.py --replies`.

Each message you typed into a Claude session is sorted by the closing line it answered (Quick, Grill, Review,
Running, Done, or none) and by what it did:

- rubber-stamp: "yes", "agreed on all", "go" and other short approvals, or the word the ask offered
  (Say "soak" -> "soak"). The agent could have gone on.
- nursing: "continue", "still going?", "eta?". The session needed a push.
- correction: names something wrong ("the buttons are different colors", "why is it called Fleet?").
- direction: anything else, new information or a new idea.
- new task: a session's first message.

Four rates come out of that, each one to push down: rubber stamps per Quick and Grill reply, corrections per
Review reply and per Done reply, and nursing messages. The sorting is word patterns, so it is rough. Prompts scripts
and other sessions send (AUTOMATED) don't count. It reads this Mac's transcripts only, so sessions that ran on other
Macs are left out.
"""
import collections
import datetime as dt
import glob
import json
import os
import re

TRANSCRIPTS = os.path.expanduser("~/.claude/projects/*/*.jsonl")
OPENING = re.compile(r"^(Grill|Quick|Review|Running|Done|Later)\b")
# Prompts that scripts, cloud lanes, hooks, away and other sessions type into a session.
AUTOMATED = re.compile(
    r"^(Use (the )?RemoteTrigger|Call the RemoteTrigger|This session is being continued|Another Claude session"
    r"|You are (a|an|planning)\b|\[Request interrupted|Caveat:|<)|Sent by |handed off from ", re.I)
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
ROWS = ["Quick", "Grill", "Review", "Running", "Done", "Later", "none"]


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


def replies(lines, since=0):
    """[{t, wait, first, opening, ask, reply}] for each message the user typed in one transcript's lines."""
    out, last, last_t, first = [], None, None, True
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
        if not text or AUTOMATED.search(text):
            continue
        if t is not None and t >= since:
            ends = [x for x in (last or "").strip().splitlines() if x.strip()]
            ask = ends[-1].strip("*_ ") if ends else ""
            m = OPENING.match(ask)
            out.append({"t": t, "wait": t - last_t if last_t else None, "first": first or last is None,
                        "opening": m[1] if m else "none", "ask": ask[:300], "reply": text[:600]})
        first = False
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


def rates(rows):
    """The four numbers to push down, from rows that carry a kind."""
    def share(openings, k):
        pool = [r for r in rows if r["opening"] in openings]
        return round(sum(r["kind"] == k for r in pool) / len(pool), 2) if pool else None
    return {"rubber_stamp": share({"Quick", "Grill"}, "rubber-stamp"),
            "review_corrected": share({"Review"}, "correction"),
            "done_corrected": share({"Done"}, "correction"),
            "nursing": sum(r["kind"] == "nursing" for r in rows)}


def collect(days, pattern=TRANSCRIPTS):
    since = (dt.datetime.combine(dt.date.today(), dt.time()) - dt.timedelta(days=days - 1)).timestamp()
    rows = []
    for path in glob.glob(pattern):
        if os.path.getmtime(path) < since:
            continue
        try:
            with open(path, errors="ignore") as f:
                rows += replies(f, since)
        except OSError:
            pass
    for r in rows:
        r["kind"] = kind(r)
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
