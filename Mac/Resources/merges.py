#!/usr/bin/env python3
"""Merges per local hour over the last DAYS days, for the Pipeline popover's longer ranges.

Each project projects.json gives "lands": "prs" (fleet.py's pipeline_projects) counts merged
PRs, one `gh` query per local day. A day that ended over an
hour ago can't change, so its hours are kept in ~/.local/state/fleet/merge-days.json and never
asked for again. Other counts lands on the checked-out branch of each "main" project and every
other ParaDev project on this Mac, from its reflog, and every PR the gh account merged outside the
"prs" projects, one search per local day kept under PRS in the same file, as fleet.py does for its 24 hours.

Prints {"start": <epoch of the first local midnight>, "days": DAYS, "repos": {name: [hours]},
"projects": {each other project's ParaDev name: [hours]}, "missing": [names whose gh query failed
for some day, and "Other" when ParaDev didn't list its projects]}. A day gh didn't answer for shows its last reading,
kept under LAST, and its name is still in "missing". repos["Other"] is the projects added up. A Mac without
gh or ParaDev leaves out what they'd read, as fleet.py does, and names nothing missing for them. Usage: merges.py [days]
"""
import json
import os
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timedelta, timezone
from pathlib import Path

os.environ["PATH"] = f"{Path.home()}/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:" + os.environ.get("PATH", "")
HOME = Path.home()
# fleet.py is bundled beside this file.
import fleet  # noqa: E402
from fleet import DEFAULT_PROJECTS, checkouts, github_lands, pr_projects, project_lands, source  # noqa: E402

# Without gh no PR day is asked for or kept, so one is asked for once gh is there. A deployed fleet.py from before it
# checked for gh has it.
GH = getattr(fleet, "GH", True)
# So does one that reads a repo on a limit of its own.
GH_IN = getattr(fleet, "gh_in", None) or (lambda repo, *args: sh("gh", *args, cwd=repo))

# Its own name, so a public build beside the private one never drops the other's kept days.
CACHE = HOME / ".local/state/fleet/public-merge-days.json"
# ParaDev's folder moved from ~/.superset to ~/.paradev: a Mac that had the old one keeps a link there, and one set up since
# has only the new one.
PARADEV = next((p for p in (HOME / d / "bin/paradev" for d in (".superset", ".paradev")) if os.access(p, os.X_OK)),
               HOME / ".paradev/bin/paradev")
DAYS = int(sys.argv[1]) if len(sys.argv) > 1 and sys.argv[1].isdigit() else 90
# The cache's key for each day's PRs in other repos, [[owner/name, merged epoch, merge commit], ...]; the repos those
# searches left out; and what each "prs" project's kept days counted (fleet.source). A project can't take these names:
# "Other PRs" is RESERVED, and a name can't start with "_".
PRS = "Other PRs"
SKIP = "_other_skip"
SOURCES = "_sources"
# The last reading of each day that isn't final yet, {name: {day: what the cache would keep}}. A failed query falls back
# to it: on 2026-12-23 a used-up GraphQL limit read today as 0 and took about 900 off the 30-day total.
LAST = "_last"


def sh(*cmd, cwd=None, timeout=60):
    try:
        r = subprocess.run(cmd, cwd=cwd, capture_output=True, text=True, timeout=timeout)
        return r.stdout.strip() if r.returncode == 0 else None
    except (OSError, subprocess.TimeoutExpired):
        return None


def midnights(now):
    """Each local day from DAYS - 1 days ago through today, as (midnight, next midnight)."""
    local = lambda d: datetime(d.year, d.month, d.day).astimezone()
    dates = [now.date() - timedelta(days=i) for i in range(DAYS - 1, -1, -1)]
    return [(local(d), local(d + timedelta(days=1))) for d in dates]


def day_hours(repo, start, end):
    """Merged PRs in each local hour of one day, or None when gh fails."""
    z = lambda d: d.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    raw = GH_IN(repo, "pr", "list", "--state", "merged", "--search", f"merged:{z(start)}..{z(end)}",
                "--json", "mergedAt", "--limit", "1000")
    try:
        prs = json.loads(raw)
    except (TypeError, json.JSONDecodeError):
        return None
    hours = [0] * 24
    for p in prs:
        t = datetime.fromisoformat(p["mergedAt"].replace("Z", "+00:00")).astimezone()
        if start <= t < end:
            hours[min(t.hour, 23)] += 1
    return hours


def other(first, prs, unread=()):
    """(Lands per local hour in each other project with any, by name, from the first midnight on; False when
    ParaDev didn't list its projects, so the lands aren't known to be none). `prs` is github_lands' PRs, or None. On the
    local dates in `unread`, whose PRs aren't in `prs`, the checkouts' pulls count, as they all do when it's None. The
    "main" projects count either way; a Mac without ParaDev lists no others and misses nothing."""
    listed, ok = [], True
    if os.access(PARADEV, os.X_OK):
        try:
            listed = json.loads(sh(str(PARADEV), "projects", "list", "--json", timeout=20) or "")
        except json.JSONDecodeError:
            ok = False
        if not isinstance(listed, list):
            listed, ok = [], False
    out, projects = {}, checkouts(listed)
    found = project_lands(projects, first.timestamp(), prs)
    if prs is not None and unread:
        on = lambda t: datetime.fromtimestamp(int(t)).astimezone().date() in unread
        pulled = project_lands(projects, first.timestamp(), None)
        found = {name: [t for t in found.get(name, []) if not on(t)] + [t for t in pulled.get(name, []) if on(t)]
                 for name in {*found, *pulled}}
    for name, stamps in found.items():
        hours = [0] * (DAYS * 24)
        for t in stamps:
            d = datetime.fromtimestamp(int(t)).astimezone()
            i = (d.date() - first.date()).days * 24 + d.hour
            if 0 <= i < len(hours):
                hours[i] += 1
        if any(hours):
            out[name] = hours
    return out, ok


def left_out(projects, sources):
    """The repos Other's searches leave out: each "prs" project's, from its fleet.source. None when git didn't say one."""
    if None in sources.values():
        return None
    repos = [(p["path"], sources[p["name"]].split(":", 1)[1]) for p in projects]
    return sorted(path if repo == os.path.realpath(path) else repo for path, repo in repos)


def main():
    now = datetime.now().astimezone()
    days = midnights(now)
    try:
        cache = json.loads(CACHE.read_text())
    except (OSError, json.JSONDecodeError):
        cache = {}
    projects = pr_projects()
    repos_prs = [(p["name"], p["path"]) for p in projects]
    # Kept days stand only while what they counted does: Other's while its searches leave out the same repos (a
    # project moved into or out of a bar of its own changes them), and each project's while it reads the same repo.
    # A cache from before these were kept was the defaults', the only projects there were. The cache is written whole
    # at the end, so a run that stops partway keeps the old days and the old lists together. A repo git didn't say
    # (a None source) hasn't changed: its days and what they counted stay for the next run to compare.
    sources = {p["name"]: source(p) for p in projects}
    # A default git couldn't say in such a cache stays unsaid in it, so each run asks again until one can compare.
    rows = lambda name: name in cache or name in cache.get(LAST, {})
    defaults = pr_projects([dict(p) for p in DEFAULT_PROJECTS]) if cache else []
    if SKIP in cache:
        defaults = [p for p in defaults if rows(p["name"]) and p["name"] not in cache.get(SOURCES, {})]
    before = {p["name"]: source(p) for p in defaults}
    # Without gh no "prs" project is read, which says nothing about what the kept days counted: they stay.
    if GH:
        last = cache.get(LAST, {})
        was, was_skip = {**before, **cache.get(SOURCES, {})}, cache.get(SKIP, left_out(defaults, before))
        skip = left_out(projects, sources)
        skip = was_skip if skip is None else skip
        if was_skip is not None and was_skip != skip:
            cache.pop(PRS, None)
            last.pop(PRS, None)
        sources = {name: was.get(name) if s is None else s for name, s in sources.items() if s is not None or name in was}
        unsaid = {name for name, s in was.items() if s is None and rows(name)}
        for name in {*cache, *last}:
            if not name.startswith("_") and name != PRS and name not in unsaid and was.get(name) != sources.get(name):
                cache.pop(name, None)
                last.pop(name, None)
        sources = {name: s for name, s in sources.items() if s is not None and name not in unsaid}
        if sources:
            cache[SOURCES] = sources
        if skip is not None and (was_skip is not None or not rows(PRS)):
            cache[SKIP] = skip
    jobs = [(name, repo, s, e) for name, repo in repos_prs for s, e in days
            if s.strftime("%Y-%m-%d") not in cache.get(name, {})]
    pr_days = [(s, e) for s, e in days if s.strftime("%Y-%m-%d") not in cache.get(PRS, {})] if GH else []
    with ThreadPoolExecutor(6) as pool:
        got = list(pool.map(lambda j: day_hours(j[1], j[2], j[3]), jobs))
        got_prs = list(pool.map(lambda d: github_lands(*d), pr_days))
    out, missing = {}, set()
    last = cache.setdefault(LAST, {}) if GH else {}
    asked = [(PRS, s, e, day) for (s, e), day in zip(pr_days, got_prs)]
    asked += [(name, s, e, hours) for (name, _, s, e), hours in zip(jobs, got)]
    for name, s, e, reading in asked:
        day = s.strftime("%Y-%m-%d")
        if reading is None:
            missing.add("Other" if name == PRS else name)
            reading = last.get(name, {}).get(day)
            if reading is None:
                continue
        # A day that ended over an hour ago is final.
        elif e < now - timedelta(hours=1):
            cache.setdefault(name, {})[day] = reading
            last.get(name, {}).pop(day, None)
        else:
            last.setdefault(name, {})[day] = reading
        out.setdefault(name, {})[day] = reading
    CACHE.parent.mkdir(parents=True, exist_ok=True)
    tmp = CACHE.with_suffix(".tmp")
    tmp.write_text(json.dumps(cache, sort_keys=True))
    tmp.replace(CACHE)
    repos = {}
    for name, _ in repos_prs:
        known = {**cache.get(name, {}), **out.get(name, {})}
        repos[name] = [h for s, _ in days for h in known.get(s.strftime("%Y-%m-%d"), [0] * 24)]
    known = {**cache.get(PRS, {}), **out.get(PRS, {})}
    unread = {d.date() for d, _ in days if d.strftime("%Y-%m-%d") not in known}
    # A PR two days both kept, since their midnights were in different time zones, counts once.
    all_prs = list(dict.fromkeys(tuple(p) for d, _ in days for p in known.get(d.strftime("%Y-%m-%d"), []))) if GH else None
    projects, listed = other(days[0][0], all_prs, unread)
    if not listed:
        missing.add("Other")
    repos["Other"] = [sum(h) for h in zip(*projects.values())] or [0] * (DAYS * 24)
    print(json.dumps({"start": int(days[0][0].timestamp()), "days": DAYS, "repos": repos, "projects": projects,
                      "missing": sorted(missing)}))


if __name__ == "__main__":
    main()
