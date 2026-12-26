#!/usr/bin/env python3
"""How long changes take to land, for the Pipeline popover's Flow section.

Each landed change splits into stages, in minutes:
  waiting   issue filed -> work started (only for a PR that closes an issue)
  building  work started -> the PR opened (for a "main" project, its last commit)
  reviewing the PR opened -> ready to land (its last `land-ready` label before the merge; only for a labeled PR)
  landing   ready to land -> on main (the PR merged; for a "main" project, the fast-forward in main's reflog)
  total     issue filed -> issue closed (only with an issue)
  lead      work started -> on main (building + reviewing + landing)

A PR is ready to land when it opened, so it has no reviewing stage; that stage needs a land queue that labels
PRs `land-ready` as they join it.

Work starts when the branch was created in the repo's checkout (its reflog), or for a "main" project at its previous
land when a branch lands again. Agents commit at the end, so a branch's first commit marks the end of building, not
its start: a change with no known start is left out of building and lead.

The projects are fleet.py's pipeline_projects, from projects.json's "lands". A "prs" project comes from its merged
PRs, one GraphQL search per local day. Other is every PR the gh account merged anywhere else, one search per local
day, its work starting when the branch was created in the ParaDev project that checks out that repo. A "main"
project has no PRs, so its lands come from the reflog of main in its main clone. Without gh only the "main" projects
read, and nothing is named missing. With --keep, each finished day's changes are kept for good, as raw times, in
~/Library/Application Support/Fleet/fleet-history/flow/<repo>/<day>.json, which is also the cache: a day that ended
over an hour ago is never asked for again.

Prints {"days": DAYS, "columns": ["landed", *STAGES], "repos": {name: [[landed epoch, waiting, building, landing,
total, lead, reviewing], ...]}, "missing": [repos a query failed for]}, one row per change landed in the last DAYS days,
oldest first, with null for a stage it lacks. Usage: flow.py [days] [--keep]
"""
import json
import os
import re
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timedelta, timezone
from pathlib import Path

os.environ["PATH"] = f"{Path.home()}/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:" + os.environ.get("PATH", "")
HOME = Path.home()
ARGS = [a for a in sys.argv[1:] if not a.startswith("--")]
# Only the daily Mac's installed Fleet keeps the archive (--keep); every other copy caches in its own state folder.
# Its own cache name, so a public build beside the private one never drops the other's kept days.
ARCHIVE = HOME / ("Library/Application Support/Fleet/fleet-history/flow" if "--keep" in sys.argv else ".local/state/fleet/public-flow")
# fleet.py is bundled beside this file.
import fleet  # noqa: E402
from fleet import DEFAULT_PROJECTS, pipeline_projects, source  # noqa: E402

# A deployed fleet.py from before it checked for gh has it.
GH = getattr(fleet, "GH", True)

STAGES = ("waiting", "building", "landing", "total", "lead", "reviewing")
LABEL = "land-ready"
DAYS = int(ARGS[0]) if ARGS and ARGS[0].isdigit() else 90
PARADEV = HOME / ".superset/bin/paradev"
OTHER = "Other"

QUERY = """query($q: String!, $after: String) {
  search(query: $q, type: ISSUE, first: 100, after: $after) {
    pageInfo { hasNextPage endCursor }
    nodes { ... on PullRequest { number createdAt mergedAt headRefName repository { nameWithOwner }
      commits(first: 1) { nodes { commit { authoredDate } } }
      timelineItems(itemTypes: LABELED_EVENT, last: 20) { nodes { ... on LabeledEvent { createdAt label { name } } } }
      closingIssuesReferences(first: 1) { nodes { createdAt closedAt } } } }
  }
}"""


def sh(*cmd, cwd=None, timeout=60):
    try:
        r = subprocess.run(cmd, cwd=cwd, capture_output=True, text=True, timeout=timeout)
        return r.stdout.strip() if r.returncode == 0 else None
    except (OSError, subprocess.TimeoutExpired):
        return None


def ts(s):
    return datetime.fromisoformat(s.replace("Z", "+00:00")).timestamp() if s else None


def queued(events, merged):
    """When the land last joined the queue: the last `land-ready` label added at or before the merge, or None."""
    times = [ts(e.get("createdAt")) for e in events if ((e or {}).get("label") or {}).get("name") == LABEL]
    times = [t for t in times if t is not None and merged is not None and t <= merged]
    return max(times) if times else None


def stages(c, labeled=False):
    """A change's stages in minutes from its raw times; a stage whose ends are missing or out of order is left out.
    Landing runs from the queued label when there is one. Without it, a labeled repo's change has none, and any other
    repo's lands from ready (the PR opened)."""
    def span(a, b):
        return round((b - a) / 60, 1) if a is not None and b is not None and b >= a else None
    got = {"waiting": span(c.get("issue"), c.get("started")), "building": span(c.get("started"), c.get("ready")),
           "reviewing": span(c.get("ready"), c.get("queued")),
           "landing": span(c.get("queued") if labeled else c.get("queued", c.get("ready")), c.get("landed")), "total": span(c.get("issue"), c.get("closed")),
           "lead": span(c.get("started"), c.get("landed"))}
    return {k: v for k, v in got.items() if v is not None}


def starts(state):
    """The cloud lane's start time for each branch it built, earliest first."""
    try:
        recs = json.loads(Path(state).read_text() or "[]")
    except (OSError, ValueError):
        return {}
    out = {}
    for r in recs:
        if r.get("branch") and r.get("started") and r.get("kind") != "check":
            t = ts(r["started"])
            out[r["branch"]] = min(t, out.get(r["branch"], t))
    return out


def github_day(repo, scope, start, end):
    """The changes the PRs a search scope names (`repo:o/r`, or `author:@me -repo:...` for Other) landed in one local
    day, as raw times, or None when gh fails."""
    z = lambda d: d.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    q, after, out = f"{scope} is:pr is:merged merged:{z(start)}..{z(end)}", None, []
    while True:
        args = ["gh", "api", "graphql", "-f", f"query={QUERY}", "-f", f"q={q}"] + (["-f", f"after={after}"] if after else [])
        try:
            res = json.loads(sh(*args, cwd=repo, timeout=90) or "")["data"]["search"]
        except (TypeError, ValueError, KeyError):
            return None
        for p in res["nodes"]:
            if not p.get("mergedAt"):
                continue
            commit = (p.get("commits") or {}).get("nodes") or []
            issue = ((p.get("closingIssuesReferences") or {}).get("nodes") or [None])[0] or {}
            landed = ts(p["mergedAt"])
            # GitHub's range includes both ends: a PR merged at `end` belongs to the next day.
            if landed >= end.timestamp():
                continue
            out.append({k: v for k, v in {
                "repo": ((p.get("repository") or {}).get("nameWithOwner") or "").lower() or None, "pr": p["number"], "branch": p.get("headRefName"), "landed": landed, "ready": ts(p["createdAt"]),
                "queued": queued((p.get("timelineItems") or {}).get("nodes") or [], landed),
                "first": ts(commit[0]["commit"]["authoredDate"]) if commit else None,
                "issue": ts(issue.get("createdAt")), "closed": ts(issue.get("closedAt"))}.items() if v is not None})
        if not res["pageInfo"]["hasNextPage"]:
            return out
        after = res["pageInfo"]["endCursor"]


def reflog_lands(path):
    """Each move of main in its reflog: (time, old, new, branch it fast-forwarded to or None), oldest first."""
    log = sh("git", "-C", str(path), "reflog", "show", "--date=unix", "--format=%H %gd %gs", "main", timeout=30) or ""
    entries = []
    for line in log.splitlines():
        sha, sel, subject = (line.split(" ", 2) + [""])[:3]
        try:
            t = int(sel[sel.rindex("{") + 1:-1])
        except ValueError:
            continue
        branch = subject[len("merge "):].split(":")[0] if subject.startswith("merge ") else None
        entries.append((t, sha, branch))
    # The reflog lists newest first: each entry's old value is the next one down.
    return [(t, old, new, b) for (t, new, b), (_, old, _) in zip(entries, entries[1:])][::-1]


def created(path, branch):
    """When work on a local branch began: its reflog's oldest entry, if that made a new branch from main or HEAD.
    A branch "Created from origin/<itself>" is a checkout of work done elsewhere, such as a cloud branch fetched
    to land, so its creation says nothing about when the work began."""
    log = sh("git", "-C", str(path), "reflog", "show", "--date=unix", "--format=%gd %gs", branch, timeout=10) or ""
    last = log.splitlines()[-1] if log else ""
    sel, _, subject = last.partition(" ")
    source = subject.removeprefix("branch: Created from ").strip()
    if not subject.startswith("branch: Created from ") or source not in ("main", "origin/main", "HEAD", "master", "origin/master"):
        return None
    try:
        return int(sel[sel.rindex("{") + 1:-1])
    except ValueError:
        return None


def fleet_changes(path, since):
    """A "main" project's lands (Fleet's) since `since`, as raw times. Work on a land starts when its branch was created, or at the
    branch's previous land when it lands again."""
    out, last_land = [], {}
    for t, old, new, branch in reflog_lands(path):
        if old == new:
            continue
        times = [l.split() for l in (sh("git", "-C", str(path), "log", "--no-merges", "--format=%at %ct",
                                         f"{old}..{new}", timeout=20) or "").splitlines()]
        start = last_land.get(branch) or (created(path, branch) if branch else None)
        if branch:
            last_land[branch] = t
        if t < since or not times:
            continue
        out.append({k: v for k, v in {"branch": branch, "landed": t, "started": start,
                                      "first": min(int(a) for a, _ in times),
                                      "ready": max(int(c) for _, c in times)}.items() if v is not None})
    return out


def checkouts():
    """{owner/name: path} for each ParaDev project whose origin is on GitHub, for where Other's branches were made."""
    try:
        projects = json.loads(sh(str(PARADEV), "projects", "list", "--json", timeout=20) or "")
    except ValueError:
        return {}
    out = {}
    for p in projects:
        url = sh("git", "-C", p.get("path") or "/nonexistent", "remote", "get-url", "origin", timeout=10) or ""
        m = re.search(r"github\.com[:/]([^/\s]+/[^/\s]+?)(?:\.git)?/?$", url)
        if m:
            out.setdefault(m.group(1).lower(), Path(p["path"]))
    return out


def load(name, day):
    try:
        return json.loads((ARCHIVE / name / f"{day}.json").read_text())
    except (OSError, ValueError):
        return None


def counts(name, what):
    """Keep `name`'s days only while they counted `what`: Other's the repos its search left out, a project's its
    fleet.source. When that changed, its kept days go before the new value is saved, so a run that stops partway asks
    again for the days it missed. A folder from before the value was kept counted the defaults' value (DEFAULTS), the
    only projects there were. None on either side means git didn't say, so the days stay and the next run compares:
    a deleted branch's start time can't be read again."""
    folder = ARCHIVE / name
    path = folder / "counts.json"
    try:
        was = json.loads(path.read_text())
    except (OSError, ValueError):
        was = DEFAULTS.get(name, "")
    if what is None or was == what and path.exists():
        return
    try:
        if was == what:  # saved now, while the default's own clone can still say it
            folder.mkdir(parents=True, exist_ok=True)
            path.write_text(json.dumps(what))
            return
        kept = [f for f in folder.glob("*.json") if f.name != path.name]
        if was is None and kept:
            return
        for f in kept:
            f.unlink()
        folder.mkdir(parents=True, exist_ok=True)
        path.write_text(json.dumps(what))
    except OSError:
        pass


def keep(name, day, changes):
    folder = ARCHIVE / name
    folder.mkdir(parents=True, exist_ok=True)
    tmp = folder / f".{day}.tmp"
    tmp.write_text(json.dumps(changes))
    tmp.replace(folder / f"{day}.json")


def repos(projects=None):
    """(GITHUB, MAINS, LABELED) from the pipeline's projects: (name, checkout, the cloud lane's record or None) for each
    "prs" project, (name, main clone) for each "main" one, and the names of the repos whose land adds LABEL as it joins
    the queue, so Landing counts only their labeled PRs."""
    projects = pipeline_projects() if projects is None else projects
    github = [(p["name"], Path(p["path"]), p.get("cloud")) for p in projects if p["lands"] == "prs"]
    mains = [(p["name"], Path(p["path"])) for p in projects if p["lands"] == "main"]
    return github, mains, {p["name"] for p in projects if p.get("labels")}


GITHUB, MAINS, LABELED = repos()


def defaults():
    """What the defaults' kept days counted, by name, as counts() saves it: each project's fleet.source and Other's
    left-out repos, None for one git didn't say. Read only for a folder without its counts.json."""
    projects = [dict(p) for p in DEFAULT_PROJECTS]
    out = {p["name"]: source(p) for p in projects}
    prs = [out[p["name"]] for p in projects if p["lands"] == "prs"]
    out[OTHER] = None if None in prs else sorted(s.split(":", 1)[1] for s in prs)
    return out


class Lazy(dict):
    """defaults(), read the first time a folder has no counts.json."""
    def get(self, key, default=None):
        if not self:
            self.update(defaults())
        return super().get(key, default)


DEFAULTS = Lazy()


def main():
    now = datetime.now().astimezone()
    local = lambda d: datetime(d.year, d.month, d.day).astimezone()
    days = [(local(d), local(d + timedelta(days=1))) for d in
            (now.date() - timedelta(days=i) for i in range(DAYS - 1, -1, -1))]
    key = lambda d: d.strftime("%Y-%m-%d")
    final = lambda end: end < now - timedelta(hours=1)
    by_repo, missing = {}, []

    jobs = []
    started = {}
    slugs = []
    for name, repo, state in GITHUB:
        started[name] = starts(state) if state else {}
        if not repo.exists():
            continue
        slug = sh("gh", "repo", "view", "--json", "nameWithOwner", "-q", ".nameWithOwner", cwd=repo, timeout=30)
        if not slug:
            missing.append(name)
            continue
        slugs.append(slug.lower())
        by_repo[name] = {}
        counts(name, source({"name": name, "lands": "prs", "path": str(repo)}))
        for s, e in days:
            kept = load(name, key(s))
            if kept is not None:
                by_repo[name][key(s)] = kept
            else:
                jobs.append((name, repo, f"repo:{slug}", s, e))
    # Other needs every "prs" project's slug to leave their PRs out; without them its search would count theirs too.
    # Without gh there's no Other to read.
    homes = {}
    if not GH:
        pass
    elif len(slugs) == len(GITHUB):
        homes = checkouts()
        by_repo[OTHER] = {}
        counts(OTHER, sorted(slugs))
        for s, e in days:
            kept = load(OTHER, key(s))
            if kept is not None:
                by_repo[OTHER][key(s)] = kept
            else:
                jobs.append((OTHER, HOME, "author:@me" + "".join(f" -repo:{x}" for x in slugs), s, e))
    else:
        missing.append(OTHER)
    with ThreadPoolExecutor(6) as pool:
        got = list(pool.map(lambda j: github_day(j[1], j[2], j[3], j[4]), jobs))
    for (name, repo, _, s, e), changes in zip(jobs, got):
        if changes is None:
            if name not in missing:
                missing.append(name)
            continue
        # A branch a local session built: when it was created here, kept now since a landed branch may be deleted.
        for c in changes:
            home = homes.get(c.get("repo")) if name == OTHER else repo
            if home and c.get("branch") and c["branch"] not in started.get(name, {}):
                t = created(home, c["branch"])
                if t is not None and t <= c["landed"]:
                    c["started"] = t
        by_repo[name][key(s)] = changes
        if final(e):
            keep(name, key(s), changes)

    for name, path in MAINS:
        if not (path / ".git").exists():
            continue
        lands = fleet_changes(path, days[0][0].timestamp())
        by_repo[name] = {}
        counts(name, source({"name": name, "lands": "main", "path": str(path)}))
        for s, e in days:
            kept = load(name, key(s))
            if kept is None:
                kept = [c for c in lands if s.timestamp() <= c["landed"] < e.timestamp()]
                if final(e):
                    keep(name, key(s), kept)
            by_repo[name][key(s)] = kept

    # The cloud lane's start times attach at read time, so a kept day gains them if sessions.json had them.
    for name, per_day in by_repo.items():
        for cs in per_day.values():
            for c in cs:
                if "started" not in c and c.get("branch") in started.get(name, {}):
                    c["started"] = started[name][c["branch"]]
    # One row per change, its stages in the order of COLUMNS: the popover takes medians over whatever range is picked.
    repos = {name: sorted(([int(c["landed"])] + [stages(c, name in LABELED).get(k) for k in STAGES] for cs in per_day.values() for c in cs), key=lambda r: r[0])
             for name, per_day in by_repo.items()}
    print(json.dumps({"days": DAYS, "columns": ["landed", *STAGES], "repos": repos, "missing": missing}))

if __name__ == "__main__":
    main()
