#!/usr/bin/env python3
"""When you work with your sessions: your batches of messages, the breaks between them, and the hours they fall in.

    python3 Mac/Resources/rhythm.py [--weeks N] [--json]

It says how bursty you are, so you can batch session work and leave room for everything else. It reads the message
times kept for every finished day in ~/.local/state/fleet/leverage-days.json and codex-word-days.json (every Mac's typed
messages, times only, no text), so it reads no transcript. A day those files don't hold is unknown and left out; `days`
says how many a row counts.

- batch: messages with no silence over BATCH_GAP between them. Its length runs from the first message to the last.
- break: the silence between two batches, under LONG_BREAK, so nights stay out.
- hours: messages a day in each clock hour, on this Mac's clock.
"""
import argparse
import datetime as dt
import json
import os
import statistics
import sys

sys.path.append(os.path.dirname(os.path.abspath(__file__)))
import replies  # noqa: E402

CACHE = os.path.join(os.path.expanduser("~"), ".local/state/fleet/leverage-days.json")
BATCH_GAP = 20 * 60
LONG_BREAK = 4 * 3600


def batches(times):
    """[(first, last, messages)] for sorted epochs."""
    out = []
    for t in times:
        if out and t - out[-1][1] <= BATCH_GAP:
            out[-1] = (out[-1][0], t, out[-1][2] + 1)
        else:
            out.append((t, t, 1))
    return out


def times_of(day):
    """A kept day's message epochs, or None when the day isn't kept or its entry doesn't read."""
    times = day.get("times") if isinstance(day, dict) else None
    ok = isinstance(times, list) and all(type(t) in (int, float) and 0 < t < 2 ** 32 for t in times)
    return times if ok else None


def span(days, end, n=7):
    """The `n` days before the date `end` as one row, or None when none of them has a kept reading."""
    names = [(end - dt.timedelta(days=i)).isoformat() for i in range(1, n + 1)]
    known = [times for times in (times_of(days.get(d)) for d in names) if times is not None]
    if not known:
        return None
    got = batches(sorted(t for times in known for t in times))
    breaks = [b[0] - a[1] for a, b in zip(got, got[1:]) if b[0] - a[1] < LONG_BREAK]
    hours = [0] * 24
    for times in known:
        for t in times:
            hours[dt.datetime.fromtimestamp(t).hour] += 1
    minutes = lambda secs: round(statistics.median(secs) / 60, 1) if secs else None  # noqa: E731
    return {"from": names[-1], "days": len(known), "messages": sum(b[2] for b in got),
            "batches": round(len(got) / len(known), 1), "length": minutes([b[1] - b[0] for b in got]),
            "rest": minutes(breaks), "hours": [round(h / len(known), 1) for h in hours]}


def kept(path):
    try:
        with open(path) as f:
            days = json.load(f).get("days")
        return days if isinstance(days, dict) else {}
    except (OSError, ValueError, AttributeError):
        return {}


def read_days(path=CACHE, codex=replies.CODEX_DAYS):
    """The kept days with his messages to Claude and to Codex, a day only one of them holds left out (replies.joined)."""
    return replies.joined(kept(path), kept(codex))


def reading(today=None, days=None):
    """Fleet's rows: the last 7 finished days and the 7 before, or None without a kept day in the last 7."""
    today, days = today or dt.date.today(), read_days() if days is None else days
    week = span(days, today)
    return week and {"week": week, "prior": span(days, today - dt.timedelta(days=7))}


def report(rows):
    out = [f"{'week from':<12}{'days':>5}{'messages':>10}{'batches/day':>13}{'batch min':>11}{'break min':>11}  busiest hours"]
    for r in rows:
        top = sorted(sorted((h for h in range(24) if r["hours"][h]), key=lambda h: -r["hours"][h])[:4])
        cell = lambda v: "–" if v is None else f"{v:.0f}"  # noqa: E731
        out.append(f"{r['from']:<12}{r['days']:>5}{r['messages']:>10}{r['batches']:>13}{cell(r['length']):>11}{cell(r['rest']):>11}  "
                   + ", ".join(f"{h}:00" for h in top))
    return out


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--weeks", type=int, default=6)
    ap.add_argument("--json", action="store_true")
    args = ap.parse_args(argv)
    days, today = read_days(), dt.date.today()
    rows = [r for r in (span(days, today - dt.timedelta(days=7 * i)) for i in reversed(range(args.weeks))) if r]
    if not rows:
        raise SystemExit(f"no kept days in {CACHE}")
    print(json.dumps(rows) if args.json else "\n".join(report(rows)))


if __name__ == "__main__":
    main()
