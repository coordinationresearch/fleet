#!/usr/bin/env python3
"""One JSON reading for Fleet's Pipeline item: merges per hour in each project projects.json lists with
"lands", agents by place, and each Mac's load. `absent` names the tools this Mac lacks (gh, ParaDev), whose
readings are left out rather than shown unknown. `--text` prints a summary.

Usage: fleet.py [--text]
"""
import json
import os
import re
import shutil
import socket
import subprocess
import sys
import time
from datetime import datetime, timedelta, timezone
from pathlib import Path

os.environ["PATH"] = f"{Path.home()}/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:" + os.environ.get("PATH", "")
def app_env(repo):
    return None


def collect():
    return []

HOME = Path.home()
# Its own name, so a public build beside the private one never shows the other's reading at launch.
CACHE = HOME / ".local/state/fleet/public-last.json"
# ParaDev's folder moved from ~/.superset to ~/.paradev: a Mac that had the old one keeps a link there, and one set up since
# has only the new one.
PARADEV = next((p for p in (HOME / d / "bin/paradev" for d in (".superset", ".paradev")) if os.access(p, os.X_OK)),
               HOME / ".paradev/bin/paradev")
# The projects heavy knows (macload/projects.py), where an entry with "lands" also gets the Pipeline's merge bars.
# MAC_LOAD_PROJECTS names another file, as it does for heavy. All three sit where macload/install.sh copies them.
HOSTLOAD = HOME / ".local/share/fleet/mac-load/hostload.py"
HOSTS = HOME / ".local/share/fleet/mac-load/hosts.json"
PROJECTS = HOME / ".local/share/fleet/mac-load/projects.json"
# The projects with "lands" that get bars of their own, in file order; the rest add into Other.
BARS = 3
HOURS = 24

DEFAULT_PROJECTS = []
LANDS = ("prs", "main")
# Without gh no merged PR reads, so the "prs" projects are left out and the bars count main's lands alone; without
# ParaDev no workspace lists. Either one is named in the reading's `absent`, so nothing shows as unknown for it.
GH = shutil.which("gh") is not None
# The names merges.py and flow.py keep their own readings under: Other's lands and merges.py's cache of Other's PRs.
RESERVED = {"Other", "Other PRs"}


def configured_projects(path=None):
    """Every project projects.json gives "lands", in file order, as {name, lands, color, path}: "prs" counts its merged
    pull requests on GitHub, "main" each move of main in its main clone's reflog. "color" is a hosts.json color name
    or None. An entry without a main clone, or with another "lands", is left out, as is one named with a slash or a
    leading dot (the name is a folder in Flow's archive) or a RESERVED name; an unreadable file or one with no such
    entry gives DEFAULT_PROJECTS. An entry named as a default keeps
    that default's "cloud" and "labels", which projects.json doesn't carry, so Flow reads it the same."""
    path = path or os.environ.get("MAC_LOAD_PROJECTS") or PROJECTS
    try:
        data = json.loads(Path(path).read_text())
    except (OSError, ValueError):
        data = {}
    out = []
    for name, c in (data.items() if isinstance(data, dict) else []):
        if (name.startswith(("_", ".")) or "/" in name or "\\" in name or name in RESERVED or not isinstance(c, dict)
                or c.get("lands") not in LANDS):
            continue
        clone = c.get("main_clone")
        if not isinstance(clone, str) or not clone:
            continue
        color = c.get("color")
        extra = {k: v for d in DEFAULT_PROJECTS if d["name"] == name for k, v in d.items() if k in ("cloud", "labels")}
        out.append({"name": name, "lands": c["lands"], "color": color if isinstance(color, str) else None,
                    "path": os.path.expanduser(clone), **extra})
    return out or [dict(p) for p in DEFAULT_PROJECTS]


def pipeline_projects(path=None):
    """The configured projects (configured_projects) the bars count: without gh (GH), the "main" ones alone. What a
    "prs" project checks out still stays out of Other (checkouts, project_lands), so its branches never read as lands."""
    return [p for p in configured_projects(path) if GH or p["lands"] != "prs"]


def source(p):
    """What a project's kept days counted: how it lands and its repo (the GitHub origin, else the clone's real path), so
    merges.py and flow.py ask again for the days of a project that now reads another. None when git didn't say what the
    origin is, which is no sign that it changed."""
    url = origin(p["path"])
    return None if url is None else f'{p["lands"]}:{github(url) or os.path.realpath(p["path"])}'


def pr_projects(projects=None):
    """The projects whose merged PRs `merges` counts."""
    return [p for p in (pipeline_projects() if projects is None else projects) if p["lands"] == "prs"]


def sh(*cmd, cwd=None, timeout=40, env=None):
    try:
        r = subprocess.run(cmd, cwd=cwd, capture_output=True, text=True, timeout=timeout, env=env)
        return r.stdout.strip() if r.returncode == 0 else ""
    except (OSError, subprocess.TimeoutExpired):
        return ""


def gh_in(repo, *args, timeout=60):
    """What a `gh` read of the checkout `repo`'s own GitHub repo prints: on a limit of its own where there's one
    (app_env), else, or when that fails, on the gh account's. "" when it fails. Never for a search across repos: a
    token that sees one repo finds nothing in the others."""
    env = app_env(repo)
    return (sh("gh", *args, cwd=repo, timeout=timeout, env=env) if env else "") or sh("gh", *args, cwd=repo, timeout=timeout)


def alive(pid):
    try:
        os.kill(int(pid), 0)
        return True
    except (OSError, ValueError, TypeError):
        return False


def kept(last, now):
    """A project's last merges, marked stale, with its hours counted again from their times against `now`: copied as they
    were, a merge from before GitHub stopped answering stayed in the last hour until it came back."""
    last = last or {"hours": [0] * HOURS, "last_hour": [], "merged_at": []}
    if last.get("merged_at") is None:
        return {**last, "last_hour": [], "stale": True}
    hours, stamps = [0] * HOURS, []
    for t in last["merged_at"]:
        ago = (now.timestamp() - t) / 3600
        if 0 <= ago < HOURS:
            hours[HOURS - 1 - int(ago)] += 1
            stamps.append(t)
    return {**last, "hours": hours, "last_hour": [], "merged_at": stamps, "stale": True}


def merges(old, projects=None):
    """Merges per hour for the last 24 hours in each "prs" project, oldest first; the last slot is the last 60
    minutes. `merged_at` has each merge's Unix time, for Fleet's ranges under an hour."""
    now = datetime.now(timezone.utc)
    since = (now - timedelta(hours=HOURS)).strftime("%Y-%m-%dT%H:%M:%SZ")
    out = {}
    for p in pr_projects(projects):
        name, repo = p["name"], p["path"]
        raw = gh_in(repo, "pr", "list", "--state", "merged", "--search", f"merged:>={since}", "--json",
                    "number,mergedAt", "--limit", "500")
        try:
            prs = json.loads(raw)
        except json.JSONDecodeError:
            out[name] = kept((old.get("merges") or {}).get(name), now)
            continue
        hours = [0] * HOURS
        last = []
        stamps = []
        for p in prs:
            ago = (now - datetime.fromisoformat(p["mergedAt"].replace("Z", "+00:00"))).total_seconds() / 3600
            if 0 <= ago < HOURS:
                hours[HOURS - 1 - int(ago)] += 1
                stamps.append(int(now.timestamp() - ago * 3600))
                if ago < 1:
                    last.append(p["number"])
        out[name] = {"hours": hours, "last_hour": sorted(last), "merged_at": sorted(stamps), "stale": False}
    return out


# Reflog entries that move a branch without landing anything.
NOT_LANDS = ("branch:", "Branch:", "reset:", "rebase", "commit (amend)", "clone:")
# Reflog entries that bring in what GitHub already merged, in a checkout whose PRs count from GitHub.
PULLS = ("pull", "merge origin/")

# Every PR the gh account opened that merged in a window, in any repo: the small repos land on GitHub through PRs, and
# their checkouts' reflogs only move when someone pulls, so a repo can merge PRs for weeks while its checkout's main
# stands still.
MINE = """query($q: String!, $after: String) {
  search(query: $q, type: ISSUE, first: 100, after: $after) {
    pageInfo { hasNextPage endCursor }
    nodes { ... on PullRequest { mergedAt mergeCommit { oid } repository { nameWithOwner } } }
  }
}"""


def origin(path):
    """A checkout's origin URL, "" when it has none (git exits 2), or None when git failed or didn't answer."""
    try:
        r = subprocess.run(["git", "-C", str(path), "remote", "get-url", "origin"], capture_output=True, text=True, timeout=10)
    except (OSError, subprocess.TimeoutExpired):
        return None
    return {0: r.stdout.strip(), 2: ""}.get(r.returncode)


def github(url):
    """A GitHub URL's lowercase owner/name, or None."""
    m = re.search(r"github\.com[:/]([^/\s]+/[^/\s]+?)(?:\.git)?/?$", url)
    return m.group(1).lower() if m else None


def slug(path):
    """A checkout's GitHub origin as lowercase owner/name, or None when it has none or git didn't say."""
    return github(origin(path) or "")


def github_lands(start, end=None):
    """[(owner/name, merged epoch, merge commit), ...] for each PR the gh account opened that merged at or after `start`
    (and before `end`), outside the repos `merges` counts, or None when gh fails; none without gh at all (GH)."""
    if not GH:
        return []
    z = lambda d: d.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    repos = pr_projects()
    skip = sorted({s for s in (slug(p["path"]) for p in repos) if s})
    if len(skip) < len(repos):
        return None  # without every slug the search would count their PRs too
    q = f"is:pr is:merged author:@me merged:{z(start)}..{z(end)}" if end else f"is:pr is:merged author:@me merged:>={z(start)}"
    q += "".join(f" -repo:{s}" for s in skip)
    after, out = None, []
    while True:
        args = ["gh", "api", "graphql", "-f", f"query={MINE}", "-f", f"q={q}"] + (["-f", f"after={after}"] if after else [])
        try:
            res = json.loads(sh(*args, timeout=60))["data"]["search"]
        except (TypeError, ValueError, KeyError):
            return None
        for p in res["nodes"]:
            t = datetime.fromisoformat(p["mergedAt"].replace("Z", "+00:00")) if p.get("mergedAt") else None
            # GitHub's range includes both ends: a PR merged at `end` belongs to the next window.
            if t and p.get("repository") and (end is None or t < end):
                t = t.timestamp()
                out.append((p["repository"]["nameWithOwner"].lower(), int(t), (p.get("mergeCommit") or {}).get("oid")))
        if not res["pageInfo"]["hasNextPage"]:
            return out
        after = res["pageInfo"]["endCursor"]


def lands(path, since, merged=None, ref=None):
    """Unix times since `since` that the checked-out branch of `path` (or `ref`) moved: each land (a fast-forward or a
    merge) or direct commit counts once, from the branch's reflog. Counting commits instead put a landed branch's
    own commits and its merges of main in again, about twice the lands. A branch
    with no reflog counts its commits. `merged`, the merge commits of the PRs GitHub counts for this checkout, leaves
    out a move to one of them and every pull, so a PR merged on GitHub and pulled here counts once."""
    ref = ref or sh("git", "-C", path, "symbolic-ref", "-q", "HEAD", timeout=10)
    log = sh("git", "-C", path, "reflog", "show", "--date=unix", "--format=%H %gd %gs", ref, timeout=20) if ref else ""
    if not log:
        return sorted(int(t) for t in sh("git", "-C", path, "log", f"--since={int(since)}", "--format=%ct", ref or "HEAD",
                                         timeout=20).split())
    out = []
    for line in log.splitlines():
        sha, sel, subject = (line.split(" ", 2) + [""])[:3]
        try:
            t = int(sel[sel.rindex("{") + 1:-1])
        except ValueError:
            continue
        if merged is not None and (sha in merged or subject.startswith(PULLS)):
            continue
        if t >= since and not subject.startswith(NOT_LANDS):
            out.append(t)
    return sorted(out)


def project_lands(projects, since, prs):
    """{name: [land epochs]} since `since` for every project outside the repos `merges` counts: its reflog's lands,
    and for a checkout of a GitHub repo, that repo's PRs from `prs` (github_lands), with a project's ParaDev name. A
    repo no project checks out, such as a small tools repo, counts under its own name, or its owner's and its own when a
    configured project has that name. `prs` None (gh failed) counts
    reflogs alone, as before 2026-12-12. Two projects with one name add up. A "main" project (checkouts' `main`) counts
    its main branch's reflog alone, whatever its clone has checked out, and its GitHub PRs only through it."""
    skip = {os.path.realpath(p["path"]) for p in configured_projects() if p["lands"] == "prs"}
    by_slug = {}
    for s, t, oid in prs or []:
        if t >= since:
            by_slug.setdefault(s, []).append((t, oid))
    out = {}
    for p in projects:
        path = p.get("path", "")
        if not path or os.path.realpath(path) in skip:
            continue
        s = slug(path) if prs is not None else None
        mine = by_slug.pop(s, []) if s else []
        if p.get("main"):
            stamps = lands(path, since, ref="refs/heads/main")
        else:
            stamps = lands(path, since, {oid for _, oid in mine if oid} if s else None) + [t for t, _ in mine]
        if stamps:
            name = p.get("name") or Path(path).name
            out[name] = sorted(out.get(name, []) + stamps)
    taken = {p["name"] for p in configured_projects()}
    for s, mine in by_slug.items():
        name = s.split("/")[-1]
        if name in taken:
            name = s
        out[name] = sorted(out.get(name, []) + [t for t, _ in mine])
    return out


def checkouts(listed, projects=None):
    """The checkouts whose reflogs count, as [{name, path}]: each "main" project's main clone under its own name, with
    `main` set so project_lands reads its main branch, then each project ParaDev `listed` on this Mac, less one whose
    name or real path a project with "lands" already has: ParaDev may reach a main clone through a link, and a "prs"
    project's lands are its merged PRs, so a checkout of its name adds nothing."""
    projects = configured_projects() if projects is None else projects
    mains = [{"name": p["name"], "path": p["path"], "main": True} for p in projects if p["lands"] == "main"]
    names = {p["name"] for p in projects}
    paths = {os.path.realpath(p["path"]) for p in projects}
    return mains + [p for p in listed if p.get("name") not in names and os.path.realpath(p.get("path") or "/nonexistent") not in paths]


def other():
    """Lands per hour in every other project for the last 24 hours (`lands`): each "main" project's and each ParaDev
    project's on this Mac from its checkout's reflog (checkouts), and each PR the gh account merged outside the "prs"
    projects (project_lands). `repos` names each project with its 24-hour count, and `by_repo` with its land times, so
    Fleet's chart can name the busiest ones. `stale` when gh failed, so the PRs are missing."""
    now = datetime.now(timezone.utc)
    try:
        listed = json.loads(sh(str(PARADEV), "projects", "list", "--json", timeout=20))
    except json.JSONDecodeError:
        listed = []
    projects = checkouts(listed)
    # Without gh, checkouts' pulls count as lands, as when gh fails, but the count isn't stale.
    prs = github_lands(now - timedelta(hours=HOURS)) if GH else None
    by_repo = {name: [t for t in stamps if 0 <= (now.timestamp() - t) / 3600 < HOURS]
               for name, stamps in project_lands(projects, now.timestamp() - HOURS * 3600, prs).items()}
    by_repo = {name: stamps for name, stamps in by_repo.items() if stamps}
    hours = [0] * HOURS
    times = sorted(t for stamps in by_repo.values() for t in stamps)
    for t in times:
        hours[HOURS - 1 - int((now.timestamp() - t) / 3600)] += 1
    return {"hours": hours, "last_hour": [], "merged_at": times, "stale": GH and prs is None,
            "repos": {name: len(stamps) for name, stamps in by_repo.items()}, "by_repo": by_repo}


def land_mac():
    return None


def queue(there=None):
    return {"stopped": False, "batch": None, "waiting": []}


def absent():
    """The tools this Mac lacks, by name, whose readings the reading leaves out."""
    return [name for name, ok in (("gh", GH), ("ParaDev", os.access(PARADEV, os.X_OK))) if not ok]


def agents(host=None):
    """Agents in ParaDev workspaces on one Mac: working, waiting (any other non-idle state), idle."""
    args = [str(PARADEV), "snapshot", "--json"] + (["--host", host] if host else [])
    try:
        snap = json.loads(sh(*args, cwd="/tmp", timeout=20))
    except json.JSONDecodeError:
        return None
    out = {"working": [], "waiting": [], "idle": 0}
    for ws in snap.get("workspaces", []):
        name = ws.get("name") or ws.get("branch") or "?"
        project = ws.get("project") or ""
        seen = []

        def walk(o):
            if isinstance(o, dict):
                if isinstance(o.get("agent"), dict):
                    seen.append(o["agent"].get("state", ""))
                for v in o.values():
                    walk(v)
            elif isinstance(o, list):
                for v in o:
                    walk(v)
        walk(ws)
        for state in seen:
            if state == "working":
                out["working"].append({"name": name, "project": project})
            elif state == "idle":
                out["idle"] += 1
            else:
                out["waiting"].append({"name": name, "project": project, "state": state})
    return out


def hosts():
    try:
        rows = json.loads(sh(str(PARADEV), "hosts", "list", "--json", cwd="/tmp", timeout=15))
    except json.JSONDecodeError:
        return {}
    return {r["name"]: r["id"] for r in rows if r.get("online") == "yes"}


def loads():
    try:
        d = json.loads(sh(sys.executable, str(HOSTLOAD), timeout=15))
    except json.JSONDecodeError:
        return {}
    pick = lambda m: {"per_core": m.get("per_core"), "cores": m.get("cores"), "free_gb": m.get("free_gb"),
                      "swap_gb": m.get("swap_gb"), "busy": m.get("cpu_busy")}
    return {"This Mac": pick(d.get("mine") or {}), "Other Mac": pick(d.get("theirs") or {})}



def local_host():
    """ParaDev's id for this Mac, from `paradev status`, or None when it doesn't say."""
    try:
        return json.loads(sh(str(PARADEV), "status", "--json", cwd="/tmp", timeout=10)).get("hostId") or None
    except (json.JSONDecodeError, AttributeError):
        return None


def worker_id(rows, me, host):
    """The first online host that isn't this Mac: by ParaDev's id for it when known, else by its host name."""
    return next((i for n, i in rows.items() if (i != me if me else n.lower() != host)), None)

def main():
    try:
        old = json.loads(CACHE.read_text())
    except (OSError, json.JSONDecodeError):
        old = {}
    from concurrent.futures import ThreadPoolExecutor
    mac = land_mac()

    def worker_agents():
        # Any Mac but this one: ParaDev may name this Mac other than its host name, and picking it read this Mac twice.
        other = worker_id(hosts(), local_host(), socket.gethostname().split(".")[0].lower())
        return agents(other) if other else None

    # Every read waits on gh, git, ssh or paradev, none on another: one after another they took about 10 s beside
    # collect's.
    # `at` is when the reads start, the moment merges() and other() count their hours back from.
    at = datetime.now(timezone.utc).isoformat(timespec="seconds")
    pool = ThreadPoolExecutor(8)
    there = pool.submit(both, mac) if mac else None
    jobs = {k: pool.submit(f) for k, f in (("rows", collect), ("merges", lambda: merges(old)), ("other", other),
                                           ("here", agents), ("worker", worker_agents), ("load", loads))}
    got = {k: j.result() for k, j in jobs.items()}
    rows = got["rows"]
    CLOUD_KEYS = ("repo", "slug", "state", "flag", "building", "age", "account", "url", "pr_url",
                  "branch", "started", "pushed", "title", "summary")
    cloud = [{k: r[k] for k in CLOUD_KEYS}
             for r in rows if r["flag"] != "done"] + \
            [{k: r[k] for k in CLOUD_KEYS}
             for r in rows if r["flag"] == "done"][:3]
    data = {
        "at": at,
        "merges": {**got["merges"], "Other": got["other"]},
        "queue": queue(there),
        "agents": {"This Mac": got["here"], "Other Mac": got["worker"]},
        "load": got["load"],
        "cloud": cloud,
        "absent": absent(),
    }
    CACHE.parent.mkdir(parents=True, exist_ok=True)
    CACHE.write_text(json.dumps(data))
    if "--text" in sys.argv:
        m = "unknown" if any(v.get("stale") for v in data["merges"].values()) else sum(v["hours"][-1] for v in data["merges"].values())
        q = data["queue"]
        a = {k: (len(v["working"]), len(v["waiting"]), v["idle"]) if v else None for k, v in data["agents"].items()}
        stuck = [c["slug"] for c in cloud if c["flag"] == "look"]
        print(f"merged last hour {m}; queue {'STOPPED' if q['stopped'] else len(q['waiting'])} waiting"
              f"{', batch of ' + str(len(q['batch']['prs'])) if q['batch'] else ''}; agents working/waiting/idle {a};"
              f" cloud {len(cloud)} rows, stuck {stuck or 'none'}")
    else:
        print(json.dumps(data))


if __name__ == "__main__":
    main()
