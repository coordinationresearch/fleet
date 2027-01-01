"""Reads the time a closing line names: "Running until tomorrow, 5:41 PM ET: ..." or "Peek until 2:10: ...".

The stage hook counts a session's name down to it and session-watch nudges a session that slept past it, so both
read it here. Plain functions with no state, and nothing here raises on any text.
"""

import datetime
import re
import time

# Minutes. A clock with no day, AM or PM that is further ahead than this is a slip: a time already past ("until 4:35" at
# 5:10 PM), or a UTC clock ("until 06:15" at 8:41 PM). 35 of about 5,000 Running stops from 11-20 to 11-22.
AHEAD = 6 * 60
HALF_AHEAD = 12 * 60  # the same with AM or PM.
SLEEP_AHEAD = 18 * 60  # the same in a Scheduled line, which looks far ahead: "until 11:59 PM" said at 9 AM is this evening.
NIGHT_ENDS = 6  # Before this hour "tonight" is the night still going, and from it on the coming one.

DAYS = ("monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday")
_DAY = r"(?P<day>today|tonight|tomorrow|(?:mon|tues?|wed(?:nes)?|thu(?:rs?)?|fri|sat(?:ur)?|sun)(?:day)?)\b(?!['’])"
_PART = r"(?:\s+(?P<part>morning|afternoon|evening|night))?"
_ZONE = r"(?:\s*\(?(?:[a-z]{1,3}t|utc|gmt)\b\)?)?"
# "5:41 PM", "17:41" or "9 AM". A bare "9" is no time.
CLOCK = re.compile(r"(?<![\w:.])(?P<hour>2[0-3]|[01]?\d)(?::(?P<minute>[0-5]\d)(?!\d))?(?:\s*(?P<half>[ap])\.?m\b\.?)?", re.I)
BEFORE = re.compile(r"\b" + _DAY + _PART + r"\s*,?\s*(?:(?:at|by|around)\s+)?~?$", re.I)
# "tomorrow, January 1, 3:00 PM": the date repeats the day, and it hid the word from BEFORE.
DATED = re.compile(r"\b(today|tonight|tomorrow)\b\s*,?\s*\(?(?:jan|feb|mar|apr|may|june?|july?|aug|sept?|oct|nov|dec)[a-z]*\.?\s+"
                   r"\d{1,2}(?:st|nd|rd|th)?\b(?:,?\s*\d{4}\b)?\)?(?=\s*,?\s*(?:(?:at|by|around)\s+)?~?$)", re.I)
AFTER = re.compile(_ZONE + r"\s*,?\s*(?:on\s+)?" + _DAY + _PART, re.I)
SLEEPS = re.compile(r"\W*scheduled\b", re.I)
HEAD = re.compile(r"(?<!\d):|:(?!\d\d)")  # the colon that ends the opening, not the one in a clock


def _word(text):
    """A matched word in plain letters. Python's ignore-case also takes "ſunday" and "Frıday"."""
    return (text or "").casefold().replace("ı", "i").replace("\u0307", "")


def find(line):
    """The time `line` names, as {"text", "hour", "minute", "half", "day"}, or None. The first clock after "until" and
    before the opening's colon, else the first in the rest. `half` is "a", "p" or None, and `day` is "today", "tonight",
    "tomorrow", a weekday's name or None. A line that says "until" with no clock in its opening names no time: one after the colon tells
    of something else ("until the build lands: started at 1:45")."""
    line = line or ""
    until = re.search(r"\buntil\b", line, re.I)
    start = until.end() if until else 0
    colon = HEAD.search(line, start)
    end = colon.start() if colon else len(line)
    clocks = [m for m in CLOCK.finditer(line) if m.group("minute") or m.group("half")]
    m = next((m for m in clocks if start <= m.start() < end), None)
    if not m and not until:
        m = next((m for m in clocks if m.group("minute")), None)
    return _read(line, m) if m else None


def at(line, start):
    """find's answer for the clock that begins at `start` in `line`, or None when none does."""
    m = CLOCK.match(line, start)
    return _read(line, m) if m else None


def _read(line, m):
    before = BEFORE.search(DATED.sub(r"\1", line[:m.start()]))
    after = None if before else AFTER.match(line[m.end():])
    said = before or after
    hour, half, day = int(m.group("hour")), (m.group("half") or "").lower() or None, None
    if said:
        day, part = _word(said.group("day")), _word(said.group("part"))
        if day not in ("today", "tonight", "tomorrow"):
            day = next((d for d in DAYS if d.startswith(day[:3])), None)
        if part and not half and 1 <= hour <= 12:
            half = "a" if part == "morning" else "p"
        if day == "tonight" and not half and 1 <= hour <= 12:
            half = "p" if 5 <= hour <= 11 else "a"
    if not 1 <= hour <= 12 or m.group("hour").startswith("0") and not m.group("half"):
        half = None  # "17:47" and "02:50" are 24-hour times.
    return {"text": m.group(0).strip(), "hour": hour, "minute": int(m.group("minute") or 0), "half": half, "day": day,
            "fixed": half is None and (hour > 12 or m.group("hour").startswith("0"))}


def _hours(got):
    """The hours of the day the clock can mean."""
    if got["fixed"]:
        return [got["hour"]]
    morning = got["hour"] % 12
    return {"a": [morning], "p": [morning + 12]}.get(got["half"], [morning, morning + 12])


def _epochs(date, hour, minute, zone):
    """(epochs, whether that wall-clock time exists) on `date`, on `zone`'s clock or this Mac's: two in the hour the clocks
    repeat."""
    if zone:
        wall = datetime.datetime(date.year, date.month, date.day, hour, minute, tzinfo=zone)
        found = [wall.replace(fold=f).timestamp() for f in (0, 1)]
        real = [r for r in found if datetime.datetime.fromtimestamp(r, zone).timetuple()[3:5] == (hour, minute)]
    else:
        found = [time.mktime((date.year, date.month, date.day, hour, minute, 0, 0, 0, dst)) for dst in (-1, 0, 1)]
        real = [r for r in found if time.localtime(r)[3:5] == (hour, minute)]
    return (sorted(set(real)), True) if real else (found[:1], False)


def due(line, now, zone=None):
    """The epoch time `line` names, said at `now`, on the clock of `zone` (a tzinfo) or of this Mac, or None with no time.
    - A day it names counts however far off: tomorrow's or today's earliest reading that fits, and a weekday is the
      next one whose time is still ahead.
    - "tonight" is a night from noon to noon: last night's time while that is ahead or the night still goes, else the
      coming night's.
    - With no day it's the next occurrence, unless that is over AHEAD off (with AM or PM HALF_AHEAD, or SLEEP_AHEAD in a
      Scheduled line): then it's the one just past, as when an agent repeats its line after the time went by."""
    got = find(line)
    return None if got is None else _due(got, now, zone, SLEEPS.match(line))


def _due(got, now, zone, sleeps=False):
    t = datetime.datetime.fromtimestamp(now, zone)
    today = t.date()
    hours = _hours(got)

    def on(days):
        """That date's readings, without one a spring-forward night skips when there's another."""
        found = [_epochs(today + datetime.timedelta(days=days), h, got["minute"], zone) for h in hours]
        return sorted(r for times, _ in [f for f in found if f[1]] or found for r in times)

    if got["day"] == "tomorrow":
        return on(1)[0]
    if got["day"] == "tonight":
        last, coming = on(-1 + (hours[0] < 12)), on(hours[0] < 12)
        night = last if last[-1] > now - 60 or t.hour < NIGHT_ENDS else coming
        return next((r for r in night if r > now - 60), night[-1])
    if got["day"]:
        ahead = 0 if got["day"] == "today" else (DAYS.index(got["day"]) - today.weekday()) % 7
        readings = on(ahead)
        still = [r for r in readings if r > now - 60]
        if still:
            return still[0]
        return readings[-1] if got["day"] == "today" else on(7)[0]
    # Every reading from yesterday to tomorrow, both of one in the hour the clocks repeat.
    near = [r for days in (-1, 0, 1) for h in hours for r in _epochs(today + datetime.timedelta(days=days), h, got["minute"], zone)[0]]
    minute = now - t.second - t.microsecond / 1e6
    ahead = min((r for r in near if r >= minute - 0.001), default=None)
    limit = AHEAD if not got["half"] and not got["fixed"] else SLEEP_AHEAD if sleeps else HALF_AHEAD if got["half"] else AHEAD
    if ahead is not None and ahead - minute <= 60 * limit:
        return ahead
    return max(r for r in near if r < minute - 0.001)


def problem(line, now, zone=None, far=False):
    """Why the time in a Running or Peek line can't stand, else None: it has passed, or it's over AHEAD off and the line
    names no day, which is more often a slip (a UTC clock, last night's time) than a long wait. With `far`, a Scheduled
    line's, only a time that has passed can't."""
    got = find(line)
    if got is None:
        return "it names no time"
    at = _due(got, now, zone, far or SLEEPS.match(line))
    if far:
        return f"its time, {got['text']}, has already passed" if at < now - 60 else None
    if at < now - 60 or not got["day"] and at - now > AHEAD * 60:
        return f"its time, {got['text']}, has already passed or is more than {AHEAD // 60} hours off"
    return None
