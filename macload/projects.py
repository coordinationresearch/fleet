"""What `heavy` needs to know about a repository to run its commands on another Mac, from projects.json.

A repository matches a project by its origin's owner/name (origins), or by the folder name of its
main clone (folders). heavy runs a repository that matches none on this Mac.

    main_clone   your own clone, at the same path on every Mac. The other Mac's copy seeds the
                 offload cache and supplies the local files.
    local_files  files git ignores that a build needs. The other Mac's main clone copy wins; else
                 this worktree's copy goes over SSH.
    npm_ci       folders whose node_modules `npm ci` refreshes when their package-lock.json or the
                 Node version changed.
    node_setup   a Node script in the repository that readies node_modules by itself, run before
                 each command in place of npm_ci.
    kept_mirrors a pattern for the sending worktree's path whose mirror on the other Mac the newest-8
                 limit never removes, so its builds stay warm; only 3 days unused removes it.
    retries      {command: {file: its sha256}}: each command, word for word, that heavy may run a second time,
                 on another Mac, when the first one went off, with the bytes of every file it needs. heavy runs
                 it alone on either Mac: those files, a fixed environment and none of the repository. List one
                 only after reading every line it runs and finding that it reaches no network, no other process
                 and no file but its own. Without it, nothing of the project's ever runs twice.
    lands, color the Pipeline item's merge bars, which heavy ignores.
"""
import ast
import json
import os
import re
import shlex

HERE = os.path.dirname(os.path.realpath(__file__))
TEXT_KEYS = ("main_clone", "node_setup", "lands", "color")
LIST_KEYS = ("origins", "folders", "local_files", "npm_ci")


def load_projects(path=None):
    """projects.json beside this file: {name: {origins, folders, main_clone, local_files, npm_ci, node_setup}}.
    A key of the wrong type is an error, so a typo doesn't read as an unknown project. No file means no projects."""
    path = path or os.environ.get("MAC_LOAD_PROJECTS") or os.path.join(HERE, "projects.json")
    try:
        with open(path) as f:
            data = json.load(f)
    except FileNotFoundError:
        return {}
    except ValueError as error:
        raise SystemExit(f"{path} isn't valid JSON: {error}")
    found = {}
    for name, config in data.items():
        if name.startswith("_"):
            continue
        clean = {key: config.get(key, []) for key in LIST_KEYS}
        clean.update({key: config[key] for key in TEXT_KEYS if key in config})
        clean["retries"] = config.get("retries", {})
        unknown = sorted(set(config) - set(LIST_KEYS) - set(TEXT_KEYS) - {"retries"})
        bad = [key for key in LIST_KEYS if not isinstance(clean[key], list)]
        if not isinstance(clean["retries"], dict) or not all(isinstance(pins, dict) for pins in clean["retries"].values()):
            bad.append("retries")
        if unknown or bad:
            raise SystemExit(f"{path}: {name} has a wrong setting: {', '.join(unknown + bad)}")
        clean["origins"] = [o.lower() for o in clean["origins"]]
        clean["folders"] = [f.lower() for f in clean["folders"]]
        found[name] = clean
    return found


PROJECTS = load_projects()

# Never sent to the other Mac, whatever a repository's source lists.
NEVER_SENT = (".env.production.local",)


def repo_slug(url):
    """"owner/name" from a git URL, or "" when it has none."""
    match = re.search(r"[:/]([^/:]+/[^/]+?)(?:\.git)?/?$", (url or "").strip())
    return match.group(1).lower() if match else ""


def find(origin_url, folder):
    """(name, config) for a repository. Unknown ones get a name from their origin or folder and {}."""
    slug = repo_slug(origin_url)
    for name, config in PROJECTS.items():
        if slug and slug in config["origins"]:
            return name, config
    for name, config in PROJECTS.items():
        if folder and folder.lower() in config["folders"]:
            return name, config
    base = slug.split("/")[-1] if slug else (folder or "repo")
    return re.sub(r"[^A-Za-z0-9._-]+", "-", base).strip("-.") or "repo", {}




def kept_mirror(config, top):
    """Whether the worktree at top is one whose mirror the project's kept_mirrors keeps out of the newest-8 limit."""
    pattern = (config or {}).get("kept_mirrors")
    return bool(pattern and top and re.search(pattern, top))


def safe_name(name):
    """A relative path inside the repository, with no way out of it."""
    if not name or os.path.isabs(name):
        return False
    parts = name.replace("\\", "/").split("/")
    return ".." not in parts and "" not in parts


def local_files(config, top):
    """The project's local file names: its own list plus the one its source names."""
    names = list(config.get("local_files", ()))
    source = config.get("local_files_from")
    if source:
        path, variable = source
        try:
            with open(os.path.join(top, path)) as f:
                text = f.read()
            match = re.search(rf"^{re.escape(variable)}\s*=\s*(\([^)]*\)|\[[^\]]*\])", text, re.M)
            if match:
                names += [str(n) for n in ast.literal_eval(match.group(1))]
        except (OSError, ValueError, SyntaxError):
            pass
    seen = []
    for name in names:
        if name not in seen and safe_name(name) and os.path.basename(name) not in NEVER_SENT:
            seen.append(name)
    return seen


def clone_url(origin_url):
    """Where another Mac clones from: GitHub over ssh, since ssh with no one to type a password has no
    HTTPS credentials there, while that Mac's GitHub key works."""
    github = re.fullmatch(r"https://github\.com/([^/]+/[^/]+?)(?:\.git)?/?", (origin_url or "").strip())
    return f"git@github.com:{github.group(1)}.git" if github else (origin_url or "").strip()


def retries(config, command):
    """{file: sha256} of what command (a string) needs, when it is one the project approved to run a second time after its first Mac
    went off, or None. Word for word: another flag, folder or file is another command, and one badly listed is none."""
    listed = (config or {}).get("retries")
    pins = listed.get(command) if isinstance(listed, dict) else None
    if not isinstance(pins, dict) or not pins:
        return None
    if not all(safe_name(name) and isinstance(digest, str) and re.fullmatch(r"[0-9a-f]{64}", digest) for name, digest in pins.items()):
        return None
    return dict(pins)


