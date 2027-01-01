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
PRs, one GraphQL search per local day. One more search a day finds every PR the gh account merged anywhere else, kept
together as Other and split by repo here, its work starting when the branch was created in the ParaDev project that
checks out that repo. A "main" project has no PRs, so its lands come from the reflog of main in its main clone, or from
the log of the bare repo on another Mac that it follows. Every other ParaDev project that lands by moving main here
reads the same way. Without gh only the repos that land on main read, and nothing is named missing. With --keep, each finished day's changes are kept for good, as raw times, in
~/Library/Application Support/Fleet/fleet-history/flow/<repo>/<day>.json, which is also the cache: a day that ended
over an hour ago is never asked for again.

Prints {"days": DAYS, "columns": ["landed", *STAGES], "repos": {name: [[landed epoch, waiting, building, landing,
total, lead, reviewing], ...]}, "missing": [repos a query failed for], "slow": [{"repo", "now", "usual", "n"}, ...]}, one
row per change landed in the last DAYS days, oldest first, with null for a stage it lacks. "slow" is every repo whose
landing got much slower than its usual, worst first. Usage: flow.py [days] [--keep]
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
# ParaDev's folder moved from ~/.superset to ~/.paradev: a Mac that had the old one keeps a link there, and one set up since
# has only the new one.
PARADEV = next((p for p in (HOME / d / "bin/paradev" for d in (".superset", ".paradev")) if os.access(p, os.X_OK)),
               HOME / ".paradev/bin/paradev")
OTHER = "Other"
# What a --keep run found slow, for scripts/fleet-health/check.py: {"at", "slow", "missing"}.
SLOW = HOME / ".local/state/fleet/landing-slow.json"
# A repo is slow when the last day's median landing is SLOW_TIMES its median over the SLOW_USUAL days before, and at least
# SLOW_MINUTES longer. Replayed over December 4 to 27, 2026, that names Fleet on the 13th, 25th, 26th and 27th (2 minutes
# to 8, 12 and 11), and no repo for more than half its days.
SLOW_TIMES, SLOW_MINUTES, SLOW_USUAL = 2, 5, 14
SLOW_NOW, SLOW_BEFORE = 5, 10  # the fewest changes each median takes
# A repo that lands on a branch of a clone on another Mac: that Mac's ssh alias, the clone's path there, and the branch.
AWAY = []
SSH = ("ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=8")
SHA = re.compile(r"[0-9a-f]{40}")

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


def reflog_lands(path, ref="main"):
    """Each move of `ref` in its reflog: (time, old, new, branch it fast-forwarded to or None, what moved it), oldest first.
    None when git couldn't read it."""
    log = sh("git", "-C", str(path), "reflog", "show", "--date=unix", "--format=%H %gd %gs", f"refs/heads/{ref}", "--", timeout=30)
    if log is None:
        return None
    entries = []
    for line in log.splitlines():
        sha, sel, subject = (line.split(" ", 2) + [""])[:3]
        try:
            t = int(sel[sel.rindex("{") + 1:-1])
        except ValueError:
            continue
        branch = subject[len("merge "):].split(":")[0].removeprefix("refs/heads/") if subject.startswith("merge ") else None
        entries.append((t, sha, branch, subject))
    # The reflog lists newest first: each entry's old value is the next one down.
    return [(t, old, new, b, why) for (t, new, b, why), (_, old, _, _) in zip(entries, entries[1:])][::-1]


def line_log(path):
    """main's own log in the bare repo a clone follows on another Mac (an ssh origin that isn't a GitHub one), as
    reflog_lands gives it: [] when the clone follows none, None when that Mac didn't answer. A clone's reflog moves up to
    a minute after a land, holds two lands as one move, and stands still while its Mac sleeps."""
    url = sh("git", "-C", str(path), "remote", "get-url", "origin", timeout=10) or ""
    m = re.fullmatch(r"([\w.-]+):([\w./-]+\.git)", url)
    if not m or "." in m.group(1):
        return []
    log = sh(*SSH, m.group(1), f"cat {m.group(2)}/logs/refs/heads/main", timeout=20)
    if log is None:
        return None
    out = []
    for line in log.splitlines():
        got = re.match(r"([0-9a-f]{40}) ([0-9a-f]{40}) .*> (\d+) [+-]\d{4}(?:\t(.*))?$", line)
        if got and set(got.group(1)) != {"0"}:
            out.append((int(got.group(3)), got.group(1), got.group(2), None, got.group(4) or ""))
    return out


def created(path, branch, base="main"):
    """When work on a local branch began: its reflog's oldest entry, if that made a new branch from main or HEAD.
    A branch "Created from origin/<itself>" is a checkout of work done elsewhere, such as a cloud branch fetched
    to land, so its creation says nothing about when the work began."""
    log = sh("git", "-C", str(path), "reflog", "show", "--date=unix", "--format=%gd %gs", branch, "--", timeout=10) or ""
    last = log.splitlines()[-1] if log else ""
    sel, _, subject = last.partition(" ")
    source = subject.removeprefix("branch: Created from ").strip().removeprefix("refs/heads/")
    if not subject.startswith("branch: Created from ") or source not in ("main", "origin/main", "HEAD", "master", "origin/master", base):
        return None
    try:
        return int(sel[sel.rindex("{") + 1:-1])
    except ValueError:
        return None


def made_on(path, ref="main"):
    """{commit: the local branch it was made on}, from every branch's reflog but `ref`'s: a land that names only its
    commit still has a branch, and with it when the work began. A fast-forward or a new branch made no commit."""
    out = {}
    for line in (sh("git", "-C", str(path), "reflog", "show", "--all", "--format=%H %gD %gs", timeout=30) or "").splitlines():
        sha, sel, subject = (line.split(" ", 2) + [""])[:3]
        branch = sel.split("@{")[0].removeprefix("refs/heads/")
        if sel.startswith("refs/heads/") and branch != ref and subject.startswith(("commit", "merge")) and not subject.endswith("Fast-forward"):
            out[sha] = branch
    return out


# Moves of main that land no branch: a commit made on it, and what a checkout pulls from where the work landed.
NOT_LANDS = ("commit", "pull", "merge origin/", "branch:", "Branch:", "reset:", "rebase", "clone:")


def fleet_changes(path, since, ref="main", line=(), own=False, gaps=None):
    """A "main" project's lands (Fleet's) since `since`, as raw times. Work on a land starts when its branch was created, or at the
    branch's previous land when it lands again. `line` is line_log's: from its first move on, it stands in for the clone's
    own reflog. With `own`, a move to a commit GitHub made (a PR merged there) is no land of this Mac's,
    and neither is a commit made on main. None when the reflog didn't read. A move git couldn't read, such as one the clone hasn't fetched yet, adds its time to `gaps`."""
    moves = reflog_lands(path, ref)
    if moves is None:
        return None
    if line:
        moves = [m for m in moves if m[0] < line[0][0]] + list(line)
    if not any(m[0] >= since for m in moves):
        return []
    out, last_land, made = [], {}, None
    for t, old, new, branch, why in moves:
        if old == new or why.startswith(NOT_LANDS) and (own or not why.startswith("commit")):
            continue
        if branch is None or SHA.fullmatch(branch):
            made = made_on(path, ref) if made is None else made
            branch = made.get(new)
        start = last_land.get(branch) or (created(path, branch, ref) if branch else None)
        if branch:
            last_land[branch] = t
        if t < since:
            continue
        log = sh("git", "-C", str(path), "log", "--no-merges", "--format=%at %ct", f"{old}..{new}", timeout=20)
        if log is None:
            if gaps is not None:
                gaps.append(t)
            continue
        times = [l.split() for l in log.splitlines()]
        if not times or own and sh("git", "-C", str(path), "log", "-1", "--format=%ce", new, timeout=10) == "noreply@github.com":
            continue
        out.append({k: v for k, v in {"branch": branch, "landed": t, "started": start,
                                      "first": min(int(a) for a, _ in times),
                                      "ready": max(int(c) for _, c in times)}.items() if v is not None})
    return out


def away_changes(p, since):
    """fleet_changes for a repo in AWAY, read on its own Mac by this script over SSH, or None when that failed."""
    try:
        script = Path(__file__).read_text()
        r = subprocess.run([*SSH, p["ssh"], f"/usr/bin/python3 - lands {p['path']} {p['branch']} {int(since)}"],
                           input=script, capture_output=True, text=True, timeout=90)
        got = json.loads(r.stdout) if r.returncode == 0 else None
    except (OSError, ValueError, subprocess.TimeoutExpired):
        return None
    return got if isinstance(got, list) else None


def listed(used=()):
    """Every ParaDev project on this Mac, as {"name", "path", "slug"}; "slug" is its GitHub origin's owner/name, if any.
    No two share a name, which is a row and a folder of kept days: a second one, or one named as a project in `used`
    ({name: path}) at another path, has its folder's name after it, or its whole path."""
    try:
        projects = json.loads(sh(str(PARADEV), "projects", "list", "--json", timeout=20) or "")
    except ValueError:
        return []
    out = []
    for p in projects:
        url = sh("git", "-C", p.get("path") or "/nonexistent", "remote", "get-url", "origin", timeout=10)
        m = re.search(r"github\.com[:/]([^/\s]+/[^/\s]+?)(?:\.git)?/?$", url or "")
        if p.get("path"):
            out.append({"name": p.get("name") or Path(p["path"]).name, "path": Path(p["path"]), "slug": m.group(1).lower() if m else None})
    names = {name: os.path.realpath(path) for name, path in dict(used).items()}
    for p in sorted(out, key=lambda p: str(p["path"])):
        real = os.path.realpath(p["path"])
        tries = (p["name"], f"{p['name']} ({p['path'].name})", f"{p['name']} ({str(p['path']).strip('/').replace('/', ' ')})")
        p["name"] = next((n for n in tries if names.get(n, real) == real), tries[-1])
        names[p["name"]] = real
    return out


def slug_now(slug):
    """The owner/name a repo has now, lowercased: GitHub answers an old one after a move. None when it didn't say."""
    return (sh("gh", "api", f"repos/{slug}", "-q", ".full_name", timeout=20) or "").lower() or None


def named(slugs, projects, used=()):
    """{slug: what it shows as} for Other's repos: the ParaDev project that checks it out, under this owner or the one it
    moved to or from, else its own name, or owner/name when another repo here has that name."""
    last = lambda s: s.split("/")[-1]
    out = {}
    for slug in slugs:
        name = next((p["name"] for p in projects if p["slug"] == slug), None)
        alike = [] if name else [p for p in projects if p["slug"] and last(p["slug"]) == last(slug)]
        now = slug_now(slug) if alike else None
        out[slug] = name or next((p["name"] for p in alike if now and now in (p["slug"], slug_now(p["slug"]))), None)
    plain = [last(s) for s, name in out.items() if not name]
    taken = {n.lower() for n in [*used, *(p["name"] for p in projects), *filter(None, out.values())]}
    return {s: name or (last(s) if plain.count(last(s)) == 1 and last(s).lower() not in taken else s) for s, name in out.items()}


def own_lands(projects, taken, since, gaps):
    """{name: changes since since(name)}, with fleet_changes's gaps by name in `gaps`, for each ParaDev project outside `taken` (real paths): the branches it landed by
    moving main here, mostly none."""
    found = [p for p in projects if os.path.realpath(p["path"]) not in taken and not p["name"].startswith((".", "_"))
             and "/" not in p["name"] and p["name"] != OTHER]
    with ThreadPoolExecutor(6) as pool:
        got = pool.map(lambda p: fleet_changes(p["path"], since(p["name"]), own=True, gaps=gaps.setdefault(p["name"], [])), found)
        return {p["name"]: changes for p, changes in zip(found, got)}


def median(values):
    v = sorted(values)
    return v[min(len(v) - 1, int(0.5 * (len(v) - 1) + 0.5))]


def slowdowns(repos, now):
    """The repos landing much slower than their usual (SLOW_TIMES and the rest), the most minutes lost first."""
    day, out, at = 86400, [], 1 + STAGES.index("landing")
    for name, rows in repos.items():
        got = [(r[0], r[at]) for r in rows if r[at] is not None]
        recent = [m for t, m in got if now - day <= t <= now]
        before = [m for t, m in got if now - (1 + SLOW_USUAL) * day <= t < now - day]
        if len(recent) < SLOW_NOW or len(before) < SLOW_BEFORE:
            continue
        m, usual = median(recent), median(before)
        if m >= usual * SLOW_TIMES and m - usual >= SLOW_MINUTES:
            out.append({"repo": name, "now": m, "usual": usual, "n": len(recent)})
    return sorted(out, key=lambda s: (s["usual"] - s["now"]) * s["n"])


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


def relined(name, line, days):
    """Drops, once, the days `name` kept since its line's log began: before 2026-12-28 they were counted from the clone,
    whose one move can hold several lands."""
    mark = ARCHIVE / name / "line"
    if not line or mark.exists():
        return
    try:
        mark.parent.mkdir(parents=True, exist_ok=True)
        for day, end in days:
            if end > line[0][0]:
                (ARCHIVE / name / f"{day}.json").unlink(missing_ok=True)
        mark.touch()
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
    projects = listed({name: path for name, path, *_ in [*GITHUB, *MAINS]})
    homes = {p["slug"]: p["path"] for p in reversed(projects) if p["slug"]}
    if not GH:
        pass
    elif len(slugs) == len(GITHUB):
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

    def since(name):
        """When the first day `name` has no kept copy of began: git is asked about nothing older."""
        return next((s for s, e in days if load(name, key(s)) is None), days[-1][0]).timestamp()

    def days_of(name, lands, gaps=()):
        """A repo's days from its kept ones and `lands`; None, a Mac that didn't answer, keeps nothing new. A day with a
        gap isn't kept, so the next run asks for it again; a gap in the last day that has stood 10 minutes is a repo
        that didn't read, since a clone follows its line within one."""
        if any(now.timestamp() - 86400 <= t < now.timestamp() - 600 for t in gaps) and name not in missing:
            missing.append(name)
        per_day = {}
        for s, e in days:
            kept = load(name, key(s))
            if kept is None:
                kept = [c for c in lands or [] if s.timestamp() <= c["landed"] < e.timestamp()]
                if final(e) and lands is not None and not any(s.timestamp() <= t < e.timestamp() for t in gaps):
                    keep(name, key(s), kept)
            per_day[key(s)] = kept
        return per_day

    for name, path in MAINS:
        if not (path / ".git").exists():
            continue
        counts(name, source({"name": name, "lands": "main", "path": str(path)}))
        line = line_log(path)
        relined(name, line, [(key(s), e.timestamp()) for s, e in days])
        gaps = []
        lands = fleet_changes(path, since(name), line=line or (), gaps=gaps)
        by_repo[name] = days_of(name, lands if line is not None else None, gaps)
        if line is None or lands is None:
            missing.extend([name] if name not in missing else [])
            # Today's as the clone has them, unkept.
            by_repo[name][key(days[-1][0])] = [c for c in lands or [] if c["landed"] >= days[-1][0].timestamp()]
    for p in AWAY:
        counts(p["name"], f"away:{p['ssh']}:{p['path']}:{p['branch']}")
        lands = away_changes(p, since(p["name"]))
        if lands is None:
            missing.append(p["name"])
        by_repo[p["name"]] = days_of(p["name"], lands)
    taken = {os.path.realpath(p) for _, p, *_ in [*GITHUB, *MAINS]}
    # Most projects never land this way, and those keep no folder of empty days.
    sources = {p["name"]: source({"name": p["name"], "lands": "main", "path": str(p["path"])}) for p in projects
               if p["name"] not in by_repo}
    for name, what in sources.items():
        if (ARCHIVE / name).exists():
            counts(name, what)
    own_gaps = {}
    for name, lands in own_lands(projects, taken, since, own_gaps).items():
        if name in sources and (lands or (ARCHIVE / name).exists()):
            counts(name, sources[name])
            by_repo[name] = days_of(name, lands, own_gaps.get(name, ()))
            if lands is None and name not in missing:
                missing.append(name)

    # The cloud lane's start times attach at read time, so a kept day gains them if sessions.json had them.
    for name, per_day in by_repo.items():
        for cs in per_day.values():
            for c in cs:
                if "started" not in c and c.get("branch") in started.get(name, {}):
                    c["started"] = started[name][c["branch"]]
    # Other splits into its repos, each under its own name, added to what the same project landed on main.
    other = by_repo.pop(OTHER, {})
    names = named(sorted({c["repo"] for cs in other.values() for c in cs if c.get("repo")}), projects, by_repo)
    for day, cs in other.items():
        for c in cs:
            by_repo.setdefault(names.get(c.get("repo"), OTHER), {}).setdefault(day, []).append(c)
    # One row per change, its stages in the order of COLUMNS: the popover takes medians over whatever range is picked.
    repos = {name: sorted(([int(c["landed"])] + [stages(c, name in LABELED).get(k) for k in STAGES] for cs in per_day.values() for c in cs), key=lambda r: r[0])
             for name, per_day in by_repo.items()}
    # A repo that didn't read in full has no speed to compare.
    unread = {*missing, *(names.values() if OTHER in missing else ())}
    slow = slowdowns({name: rows for name, rows in repos.items() if name not in unread}, now.timestamp())
    print(json.dumps({"days": DAYS, "columns": ["landed", *STAGES], "repos": repos, "missing": missing, "slow": slow}))
    if "--keep" in sys.argv:
        try:
            SLOW.parent.mkdir(parents=True, exist_ok=True)
            tmp = SLOW.with_suffix(".tmp")
            tmp.write_text(json.dumps({"at": int(now.timestamp()), "slow": slow, "missing": missing}))
            tmp.replace(SLOW)
        except OSError:
            pass


if __name__ == "__main__":
    if ARGS[:1] == ["lands"]:  # away_changes, on the Mac that holds the repo
        unread = []
        lands = fleet_changes(HOME / ARGS[1], float(ARGS[3]), ref=ARGS[2], gaps=unread)
        print(json.dumps(None if unread else lands))  # None too when the reflog didn't read
    else:
        main()
