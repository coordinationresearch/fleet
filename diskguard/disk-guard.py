#!/usr/bin/python3
"""Keep this Mac's disk from filling up.

Preview what it would remove, changing nothing:  disk-guard.py
Remove it:                                       disk-guard.py --delete

diskguard/install.sh --enable has launchd run `--delete` every 30 minutes. Each run:
  0. Moves tsx's transform cache ($TMPDIR/tsx-<uid>) aside once it passes TSX_CAP entries and deletes the moved
     copy, at any free space: past about 65,000 entries every tsx run on the Mac stalls.
     First, at any free space, removes the copies of an app macOS makes for each launch (<temp>/../X/*.code_sign_clone)
     that are CODE_SIGN_CLONE_HOURS old and that no process has open: a killed launch leaves its copy behind.
     Then, at any free space, removes the scratchpads and task output folders in Claude Code's temp folder
     (/private/tmp/claude-<uid>) of sessions no running process has, once untouched CLAUDE_TMP_DAYS (CLAUDE_TMP_LOW_DAYS
     under FLOOR_GIB), keeping any that holds a repo or that a process has open.
  1. Removes stale Claude Code subagent worktrees (<repo>/.claude/worktrees/*), at any free space. Each is a
     full checkout plus build output (1-3 GB). Before removing one it commits any uncommitted work to
     refs/disk-guard/<name> in that repo (git log refs/disk-guard/<name>). A worktree is stale when nothing has
     touched it for STALE_HOURS (LOW_STALE_HOURS under FLOOR_GIB) and no process has anything in it open.
     One not named agent-* goes only when its HEAD is on main or master, or on a pushed branch; any whose
     HEAD is on main or master loses what git ignores in it too.
     A linked worktree of one of those repos inside ~/Library/Caches (CACHE_WORKTREE_ROOTS) goes the same way
     after CACHE_WORKTREE_HOURS untouched, and only once its HEAD is on main or master or a pushed branch.
     So does one in ParaDev's worktrees folder that no workspace names, after OWN_WORKTREE_HOURS.
  2. Under FLOOR_GIB free: empties CACHE_PATHS, removes old temp folders and DerivedData, and deletes simulators whose
     runtime is gone.
  3. Still under FLOOR_GIB: removes old iOS device support, and build output in idle Claude Code worktrees.
  4. Writes ~/.local/state/disk-guard/status.json. It notifies no one: Fleet's collector reads the status on every
     Mac, and Fleet shows it and posts one notification while a problem lasts.

A watchdog ends any run after MAX_RUN_HOURS and writes a status that names the step it was stuck on.
~/.config/fleet/disk-guard.json can set "floor_gib" (a number) and "repos" (a list of globs for your repos).

Usage: disk-guard.py [--delete | --dry-run] [--stale-hours N]
Log: ~/.local/state/disk-guard/disk-guard.jsonl (moves to disk-guard.jsonl.1 past LOG_CAP)
"""
import contextlib, fnmatch, glob, hashlib, json, os, plistlib, re, shutil, sqlite3, stat, subprocess, sys, tempfile, threading, time
import unicodedata, urllib.parse
import argparse

HOME = os.path.expanduser("~")
STATE = os.path.join(HOME, ".local", "state", "disk-guard")
LOG = os.path.join(STATE, "disk-guard.jsonl")
STATUS = os.path.join(STATE, "status.json")
AGENT_LOG = os.path.join(STATE, "agent.log")  # launchd's copy of this script's output
LOG_CAP = 20 << 20          # a log over this keeps its last LOG_CAP bytes in <name>.1 and starts again
CONFIG = os.path.join(HOME, ".config", "fleet", "disk-guard.json")  # optional: settings()
DATA = "/System/Volumes/Data"

STALE_HOURS = 24           # agent worktree untouched this long is removed
LOW_STALE_HOURS = 2         # ...when the disk is under FLOOR_GIB
URGENT_BELOW_GIB = 20
FLOOR_GIB = 50              # cleanup beyond stale worktrees starts under this; floor_gib in CONFIG changes it
CACHE_BELOW_GIB = FLOOR_GIB
ALERT_BELOW_GIB = FLOOR_GIB
# tsx never prunes its transform cache ($TMPDIR/tsx-<uid>), and past about 65,000 entries every tsx run on the Mac
# sits at 0% CPU.
TSX_CAP = 50000
TSX_ASIDE = ".aside-"       # a cache moved aside is named tsx-<uid>.aside-<epoch> until it's deleted
MAX_RUN_HOURS = 3           # the watchdog ends a run this long

# Where your repos are: each one's .claude/worktrees is swept. "repos" in CONFIG replaces the list. Desktop and
# Documents aren't in it, since macOS asks before a background job may read them.
REPO_GLOBS = [
    "~/.paradev/worktrees/*/*",
    "~/Developer/*", "~/Developer/*/*", "~/Projects/*", "~/Projects/*/*", "~/Repos/*", "~/Repos/*/*",
    "~/Code/*", "~/Code/*/*", "~/src/*", "~/src/*/*", "~/dev/*", "~/dev/*/*",
    "~",
]

# Every entry is emptied, so list only folders of plain regenerable files. Never ~/Library/Developer/CoreDevice/DeviceFS:
# it is a live read-write mount of the connected iPhone's app data.
CACHE_PATHS = [
    "~/Library/Caches/Homebrew", "~/Library/Caches/pip", "~/Library/Caches/Yarn",
    "~/Library/Caches/bun", "~/Library/Caches/SwiftLint", "~/Library/Caches/claude-cli-nodejs",
    "~/.npm/_cacache", "~/.cache/uv", "~/.cache/pip", "~/.bun/install/cache", "~/Library/pnpm/store",
    "~/Library/Developer/CoreSimulator/Caches", "~/Library/Developer/Xcode/DocumentationCache",
    "~/Library/Application Support/Claude/Cache",
]

# Without --delete it only says what it would remove.
DRY = "--delete" not in sys.argv or "--dry-run" in sys.argv
TEMP_KEEP_DAYS = 3


def gib_free():
    return shutil.disk_usage(DATA).free / (1 << 30)


def cap_log(path, cap=LOG_CAP):
    """Once path passes cap, its last cap bytes, from a line's start, replace path.1 and path starts again empty. Only
    this run writes either log (the lock), and agent.log is its own stdout, so those handles move to the new end."""
    if DRY:
        return
    try:
        size = os.path.getsize(path)
        if size <= cap:
            return
        with open(path, "rb") as f:
            f.seek(size - cap)
            tail = f.read(cap)
        tmp = path + ".1.tmp"
        try:
            with open(tmp, "wb") as f:
                f.write(tail[tail.find(b"\n") + 1:])
            os.replace(tmp, path + ".1")
        except OSError:  # a full disk: the old lines go, so the log still shrinks (every delete is remove_entry's)
            for gone in (tmp, path + ".1"):
                try:
                    os.truncate(gone, 0)
                except OSError:
                    pass
        sys.stdout.flush()
        sys.stderr.flush()
        os.truncate(path, 0)
        st = os.stat(path)
        for fd in (1, 2):
            try:
                mine = os.fstat(fd)
                if (mine.st_dev, mine.st_ino) == (st.st_dev, st.st_ino):
                    os.lseek(fd, 0, os.SEEK_END)
            except OSError:
                pass
    except OSError:
        pass


def log(event, **kw):
    rec = {"t": time.strftime("%Y-%m-%dT%H:%M:%S"), "event": event, "dry": DRY, **kw}
    if DRY:
        print(json.dumps(rec), flush=True)
        return
    os.makedirs(os.path.dirname(LOG), exist_ok=True)
    with open(LOG, "a") as f:
        f.write(json.dumps(rec) + "\n")
    print(json.dumps(rec), flush=True)


# Every deletion below goes through remove_tree or remove_file. Both stay on the filesystem they were given and refuse
# mounts, symlinked roots, and anything they can't stat.
class Refused(Exception):
    """The path is, holds, or reaches another filesystem, or can't be checked."""


def canonical(path):
    """path with the data volume's firmlink prefix dropped. Refused when it isn't absolute and plain, or when any
    parent is a symlink: the resolved path must equal the written one. The last component is kept as it is."""
    if path.startswith(DATA + "/"):
        path = path[len(DATA):]
    if not os.path.isabs(path) or path != os.path.normpath(path):
        raise Refused("not a plain absolute path")
    parent = os.path.dirname(path)
    real = os.path.realpath(parent)
    if real.startswith(DATA + "/"):
        real = real[len(DATA):]
    if real != parent:
        raise Refused(f"its parent is a link to {real}")
    return path


def parse_mounts(text):
    """Mount points in mount(8)'s output. A name containing " on " is ambiguous, so every reading of it counts."""
    points = set()
    for line in text.splitlines():
        body = line.rsplit(" (", 1)[0]
        found = [body[m.end() - 1:] for m in re.finditer(r" on /", body)]
        if not found:
            raise Refused(f"can't read the mount table line {line!r}")
        points.update(p[len(DATA):] if p.startswith(DATA + "/") else p for p in found)
    if "/" not in points:
        raise Refused("the mount table has no root")
    return points


def mount_points():
    try:
        r = subprocess.run(["/sbin/mount"], capture_output=True, text=True, timeout=30)
    except (OSError, subprocess.SubprocessError, ValueError) as e:
        raise Refused(f"mount failed: {e}")
    if r.returncode != 0:
        raise Refused("mount failed")
    return parse_mounts(r.stdout)


def lstat(name, dir_fd=None):
    return os.stat(name, dir_fd=dir_fd, follow_symlinks=False)


def check_root(path, home):
    """(path, device) when path is a plain file or folder on home's filesystem with no mount at or under it."""
    path = canonical(path)
    for m in mount_points():
        if m == path or m.startswith(path + "/"):
            raise Refused(f"{m} is a mount")
        if m != "/" and path.startswith(m + "/") and not canonical(home).startswith(m + "/") and m != canonical(home):
            raise Refused(f"it is inside the mount {m}")
    dev = os.stat(home).st_dev
    st, parent = lstat(path), lstat(os.path.dirname(path))
    if st.st_dev != dev or parent.st_dev != dev:
        raise Refused("on another filesystem")
    return path, dev


def empty_dir(fd, path, dev, check=None):
    """Delete what is under the open folder fd. False when something had to stay."""
    if os.fstat(fd).st_dev != dev or os.path.ismount(path):
        raise Refused(f"{path} is on another filesystem")
    clean = True
    for name in os.listdir(fd):
        child = os.path.join(path, name)
        try:
            clean &= remove_entry(name, fd, child, dev, check)
        except FileNotFoundError:
            pass
        except OSError:
            clean = False
    return clean


def remove_entry(name, parent_fd, path, dev, check=None):
    """check(path, stat) runs on each entry just before it goes, and raises Refused to keep it."""
    st = lstat(name, parent_fd)
    if st.st_dev != dev:
        raise Refused(f"{path} is on another filesystem")
    if check:
        check(path, st)
    if not stat.S_ISDIR(st.st_mode):  # a symlink is unlinked, never followed
        os.unlink(name, dir_fd=parent_fd)
        _deleted[0] += getattr(st, "st_blocks", 0) * 512
        return True
    fd = os.open(name, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=parent_fd)
    try:
        now = os.fstat(fd)
        if (now.st_dev, now.st_ino) != (st.st_dev, st.st_ino):
            raise Refused(f"{path} changed under the scan")
        clean = empty_dir(fd, path, dev, check)
    finally:
        os.close(fd)
    if not clean:
        return False
    last = lstat(name, parent_fd)
    if (last.st_dev, last.st_ino) != (st.st_dev, st.st_ino):
        raise Refused(f"{path} changed under the scan")
    os.rmdir(name, dir_fd=parent_fd)
    return True


_deleted = [0]  # bytes of files remove() unlinked in its current call


def remove(path, home=None, want_dir=None, check=None, link_ok=False):
    """Delete path if it is on home's filesystem (the home folder's by default). True when it is gone. With link_ok, a
    path that is a symlink is unlinked, never followed (Homebrew's cache and the temp folder hold them).
    Logs each path it deleted anything from, with the bytes freed, so a run's losses can be read back."""
    if DRY:
        log("would_delete", path=path)
        return False
    _deleted[0] = 0
    gone = False
    try:
        gone = _remove(path, home, want_dir, check, link_ok)
    finally:
        if gone or _deleted[0]:
            log("deleted", path=path, bytes=_deleted[0], complete=gone)
    return gone


def _remove(path, home, want_dir, check, link_ok=False):
    try:
        path, dev = check_root(path, home or HOME)
        parent_fd = os.open(os.path.dirname(path), os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
        try:
            if os.fstat(parent_fd).st_dev != dev:
                raise Refused("on another filesystem")
            name = os.path.basename(path)
            mode = lstat(name, parent_fd).st_mode
            if (stat.S_ISLNK(mode) and not link_ok) or (want_dir is not None and stat.S_ISDIR(mode) != want_dir):
                raise Refused("a symlink, or not the kind of file expected")
            return remove_entry(name, parent_fd, path, dev, check)
        finally:
            os.close(parent_fd)
    except Refused as e:
        log("refused_delete", path=path, reason=str(e))
    except (OSError, RecursionError, ValueError):
        pass
    return False


def remove_tree(path, home=None, check=None):
    return remove(path, home, want_dir=True, check=check)


def remove_file(path, home=None):
    return remove(path, home, want_dir=False)


def scan_safe(path):
    """Entries of a folder disk guard may empty; none when it is a symlink, a mount, or holds one."""
    try:
        path, _ = check_root(path, HOME)
        if not stat.S_ISDIR(lstat(path).st_mode) or os.path.ismount(path):
            raise Refused("a symlink, a mount, or not a folder")
        return list(os.scandir(path))
    except FileNotFoundError:
        return []
    except (Refused, OSError, ValueError) as e:
        log("refused_delete", path=path, reason=str(e))
        return []


def git(cwd, *args, check=False, env=None, input=None, timeout=600):
    """git with the repo's hooks and fsmonitor off: a hook can do anything."""
    return subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "-c", "core.fsmonitor=false", "-C", cwd, *args],
                          capture_output=True, text=True, errors="surrogateescape", check=check, timeout=timeout,
                          env=dict(env or os.environ, GIT_OPTIONAL_LOCKS="0"), input=input)


def open_paths():
    """Every path a running process has open, or works in. None when lsof can't say, which counts as all busy."""
    try:
        r = subprocess.run(["/usr/sbin/lsof", "-n", "-P", "-w", "-Fn"], capture_output=True, text=True,
                           errors="surrogateescape", timeout=120)
    except (OSError, subprocess.SubprocessError, ValueError):
        return None
    found = [l[1:] for l in r.stdout.splitlines() if l.startswith("n/")]
    return found if r.returncode == 0 and found else None


OPEN_REUSE_SECONDS = 5  # how old an lsof listing may be for a temp entry: a busy Mac's temp folder can hold 95,000
TEMP_SECONDS = 600      # and the temp pass stops after this long; the next run goes on with the rest
CACHE_SECONDS = 600     # the package cache pass stops after this long too
# Folders in the temp folder that many runs share, each making one of its own inside. Every run touches the shared one, so
# its entries are aged one by one.
TEMP_SHARED = ()
_listing = [0.0, None, None]


def held_index(found):
    """Each open path and every folder above it. Matching a path against the whole listing took about 6 ms
    with Atlas's 29,000 open paths (2026-12-11), and the temp sweep asks for each of its thousands of entries.
    The set answers the same question in one lookup per name.
    lsof gives a file's real path but a unix socket's as its program bound it, and /var, /tmp and /etc are links into
    /private. An app's socket in $TMPDIR is listed under /var/folders while the sweep asks about /private/var/folders,
    so each such path is indexed by both names. Without that the sweep removed a running app's single-instance
    socket, and a second copy opened on the same database (2026-12-31)."""
    index = set()
    for listed in found:
        real = ["/private" + listed] if listed.startswith(("/var/", "/tmp/", "/etc/")) else []
        for f in [listed, *real]:
            while f and f not in index:
                index.add(f)
                f = f.rpartition("/")[0]
    return index


def busy(path, reuse=0):
    """True when anything at or under path is open, or when that can't be told. Asked fresh each time, unless a
    listing at most `reuse` seconds old will do."""
    now = time.monotonic()
    if not reuse or _listing[1] is None or now - _listing[0] > reuse:
        found = open_paths()
        _listing[:] = [now, found, None if found is None else held_index(found)]
    return _listing[1] is None or held_in(_listing[2], path)


SIRI_AI = "/System/Applications/Siri AI.app/Contents/MacOS/Siri AI"  # on the sealed system volume


def app_opens():
    """Every path a process has open or works in, for app_in_use, or None when lsof can't say. It leaves out the folders
    Apple's Siri AI app holds: it watches every app's top folder for changes, set-aside copies too, and uses nothing in
    them (Ember, 2026-12-28)."""
    try:
        r = subprocess.run(["/usr/sbin/lsof", "-n", "-P", "-w", "-Fftn"], capture_output=True, text=True,
                           errors="surrogateescape", timeout=120)
    except (OSError, subprocess.SubprocessError, ValueError):
        return None
    found, siri, fd, kind = set(), False, "", ""
    for line in r.stdout.splitlines():
        field, value = line[:1], line[1:]
        if field == "p":
            siri = False
        elif field == "f":
            fd, kind = value, ""
        elif field == "t":
            kind = value
        elif line.startswith("n/"):
            siri |= fd == "txt" and value == SIRI_AI  # lsof lists a process's program before its numbered files
            if not (siri and kind == "DIR" and fd.isdigit()):
                found.add(value)
    return found if r.returncode == 0 and found else None


def app_in_use(path, opens):
    """True when app_opens' listing has path or anything under it, or couldn't say."""
    if opens is None:
        return True
    names = {path, os.path.realpath(path)}
    names |= {DATA + n for n in names}
    return any(o in names or o.startswith(tuple(n + "/" for n in names)) for o in opens)


def held_in(index, path):
    """True when held_index's index has path, by its written or real name, or with the data volume's prefix."""
    names = {path, os.path.realpath(path)}
    names |= {DATA + n for n in names}
    return any(n in index for n in names)


def newest(path, stop=None, enough=None):
    """The newest change (mtime or ctime) of path or anything in it. None when some of it can't be read, or when the
    walk is still going at stop (time.monotonic()). With enough, it returns as soon as it finds a change at or after
    it: the caller only needs to know the folder is too new, not how new."""
    try:
        st = lstat(path)
        latest, dev, todo = max(st.st_mtime, st.st_ctime), st.st_dev, []
        if stat.S_ISDIR(st.st_mode):
            todo.append(path)
        while todo:
            if stop is not None and time.monotonic() > stop:
                return None
            with os.scandir(todo.pop()) as entries:
                for e in entries:
                    st = e.stat(follow_symlinks=False)
                    if st.st_dev != dev:
                        return None
                    latest = max(latest, st.st_mtime, st.st_ctime)
                    if enough is not None and latest >= enough:
                        return latest
                    if stat.S_ISDIR(st.st_mode):
                        todo.append(e.path)
        return latest
    except (OSError, ValueError):
        return None


def remove_old(path, cutoff, reuse=0):
    """Remove path when nothing in it changed since cutoff and nothing has it open; each entry is checked again
    as it goes."""
    latest = newest(path)
    if latest is None or latest >= cutoff or busy(path, reuse) or holds_repo(path):
        return False  # a repo or worktree in temp can hold uncommitted work

    def check(entry, st):
        # A folder's own times move as its entries go, so only what isn't a folder is aged here.
        if not stat.S_ISDIR(st.st_mode) and max(st.st_mtime, st.st_ctime) >= cutoff:
            raise Refused(f"{entry} changed")
    return remove(path, check=check, link_ok=True)


def reflog_time(path):
    """When HEAD last moved, from its reflog; None with no reflog or an empty one. `git reflog expire` and `git gc` write every
    worktree's reflog again without anyone using one, which makes checkouts idle for days look hours old, so they never
    reach CACHE_WORKTREE_HOURS and the disk stays full. They write a new file, so its birth and its mtime match, and only then does the last entry's own time
    count, capped by the mtime. A move of HEAD adds to the file there is, and its mtime counts: the entry takes
    GIT_COMMITTER_DATE, which can say any day."""
    try:
        with open(path, "rb") as f:
            st = os.fstat(f.fileno())
            if abs(st.st_mtime - getattr(st, "st_birthtime", 0)) >= 1:
                return st.st_mtime
            if not st.st_size:
                return None  # expired to nothing: it says nothing of when HEAD moved
            f.seek(max(0, st.st_size - 8192))
            tail = f.read()
    except FileNotFoundError:
        return None
    last = re.search(rb"> (\d{9,11}) [+-]\d{4}(?:\t[^\n]*)?\n?\Z", tail)
    return min(int(last.group(1)), st.st_mtime) if last else st.st_mtime


def last_touched(path, deep=True):
    """Newest of the mtimes of the worktree's top level, index and HEAD and its reflog's last entry, and with `deep`,
    the newest change of anything in it. None when it can't be read, which callers treat as just touched. The deep
    walk reads every file, node_modules too, about 2.5 seconds for one of Notes's worktrees, so callers ask for it
    only once the quick read says the worktree may go."""
    try:
        times = [os.stat(path).st_mtime]
        with os.scandir(path) as entries:
            times += [e.stat(follow_symlinks=False).st_mtime for e in entries]
        r = git(path, "rev-parse", "--absolute-git-dir")
        gd = r.stdout.rstrip("\n")
        if r.returncode != 0 or not gd:
            return None
        for f in ("index", "HEAD"):
            try:
                times.append(os.stat(os.path.join(gd, f)).st_mtime)
            except FileNotFoundError:
                pass
        moved = reflog_time(os.path.join(gd, "logs", "HEAD"))
        if moved is not None:
            times.append(moved)
    except (OSError, subprocess.SubprocessError, ValueError):
        return None
    if not deep:
        return max(times)
    # A deep edit changes none of the above, and a subagent working in the folder has nothing open there.
    latest = newest(path)
    return None if latest is None else max(times + [latest])


MAX_UNTRACKED_BYTES = 500 << 20  # bigger untracked payloads are left alone, not committed


# Git-ignored folders whose contents a build or install makes again. A worktree with any other ignored file is kept.
REGENERABLE = {".build", "DerivedData", "DerivedData.noindex", "node_modules", ".next", "Index.noindex",
               "ModuleCache.noindex", "SourcePackages", "Pods", ".gradle", ".turbo", ".parcel-cache",
               "__pycache__"}
BUILT_FOLDERS = re.compile(r"(?!)")  # full paths one repo's own scripts write into a checkout, if any
BUILT_FILES = re.compile(r"(?!)")
BUILT_REPO = re.compile(r"(?!)")  # that repo's address, as a remote has it
SWIFTPM_CLONES = re.compile(r"/(?:\.build|SourcePackages)/(?:checkouts|repositories)/[^/]+(?:/|$)")


class Keep(Exception):
    """The worktree has something the snapshot wouldn't hold, so it stays."""


def ask(path, *args):
    """git's output, or Keep when it fails."""
    r = git(path, *args)
    if r.returncode != 0:
        raise Keep(f"git {args[0]} failed")
    return r.stdout


def regenerable(wt, path, tracked):
    """True for a folder named as build output that git ignores, with nothing tracked and no repo of its own inside,
    other than SwiftPM's clones."""
    rel = os.path.relpath(path, wt)
    if os.path.basename(path) not in REGENERABLE or any(t == rel or t.startswith(rel + "/") for t in tracked):
        return False
    if git(wt, "check-ignore", "-q", "--", rel + "/").returncode != 0:
        return False
    return not holds_repo(path)


def holds_repo(path, stop=None):
    """True when a repo of someone's sits under path, or when that can't be told, a walk still going at stop
    (time.monotonic()) included."""
    def fail(e):
        raise e
    try:
        for dirpath, dirs, files in os.walk(path, onerror=fail):
            if stop is not None and time.monotonic() > stop:
                return True
            names = set(dirs) | set(files)
            if ".git" in names or {"HEAD", "objects", "refs"} <= names:
                if not SWIFTPM_CLONES.search(dirpath + "/"):
                    return True
    except OSError:
        return True
    return False


def blob_id(path, st):
    data = os.fsencode(os.readlink(path)) if stat.S_ISLNK(st.st_mode) else None
    h = hashlib.sha1()
    if data is not None:
        h.update(b"blob %d\0" % len(data) + data)
        return h.hexdigest()
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW)
    with os.fdopen(fd, "rb") as f:
        h.update(b"blob %d\0" % st.st_size)
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def identity(st):
    return (st.st_dev, st.st_ino, st.st_mode, st.st_size, st.st_mtime_ns, st.st_ctime_ns)


def tree_of(path, sha):
    """{path: (mode, blob)} of a commit."""
    out = {}
    for rec in filter(None, ask(path, "ls-tree", "-r", "-z", "--full-tree", sha).split("\0")):
        meta, name = rec.split("\t", 1)
        mode, _, blob = meta.split()
        out[name] = (mode, blob)
    return out


def ignored(wt, path, tracked, is_dir):
    """True when git ignores path and tracks nothing at or under it."""
    rel = os.path.relpath(path, wt)
    if any(t == rel or t.startswith(rel + "/") for t in tracked):
        return False
    return git(wt, "check-ignore", "-q", "--", rel + ("/" if is_dir else "")).returncode == 0


def built_here(wt):
    """True in a worktree of the one repo whose scripts write BUILT_FOLDERS and BUILT_FILES: in any other, the same path
    can hold someone's only copy."""
    urls = git(wt, "config", "--get-regexp", r"^remote\..*\.url$").stdout.splitlines()
    return any(BUILT_REPO.search(u) for u in urls)


def held(wt, sha, drop_ignored=False):
    """Every file in the worktree checked byte for byte against the snapshot. Returns ({file: identity}, folders and
    files that may go unchecked); Keep when the snapshot lacks one, or holds other bytes. With drop_ignored, what git
    ignores goes too: a landed worktree's .scratch captures and logs."""
    tree, files, regen, built = tree_of(wt, sha), {}, set(), built_here(wt)

    def walk(folder):
        with os.scandir(folder) as entries:
            found = list(entries)
        for e in found:
            rel, st = os.path.relpath(e.path, wt), e.stat(follow_symlinks=False)
            if rel == ".git":
                if not stat.S_ISREG(st.st_mode):
                    raise Keep(".git isn't a file")
                files[e.path] = identity(st)
            elif stat.S_ISDIR(st.st_mode):
                if regenerable(wt, e.path, tree) or (built and BUILT_FOLDERS.fullmatch(rel) and ignored(wt, e.path, tree, True)
                                                     and not holds_repo(e.path)):
                    regen.add(e.path)
                elif drop_ignored and ignored(wt, e.path, tree, True):
                    if holds_repo(e.path):
                        raise Keep(f"a repo sits in {rel}")
                    regen.add(e.path)
                else:
                    walk(e.path)
            elif stat.S_ISREG(st.st_mode) or stat.S_ISLNK(st.st_mode):
                # An ignored node_modules that links to another checkout's: only the link goes, never what it names.
                if stat.S_ISLNK(st.st_mode) and e.name in REGENERABLE and ignored(wt, e.path, tree, False):
                    regen.add(e.path)
                    continue
                if (drop_ignored or built and stat.S_ISREG(st.st_mode) and BUILT_FILES.fullmatch(rel)) and rel not in tree \
                        and ignored(wt, e.path, tree, False):
                    regen.add(e.path)
                    continue
                mode, blob = tree.get(rel, ("", ""))
                if stat.S_ISLNK(st.st_mode) != (mode == "120000") or blob != blob_id(e.path, st):
                    raise Keep(f"the snapshot doesn't hold {rel}")
                if identity(lstat(e.path)) != identity(st):
                    raise Keep(f"{rel} is changing")
                files[e.path] = identity(st)
            else:
                raise Keep(f"{rel} isn't a plain file")
    walk(wt)
    return files, regen


def first_unsaved(wt, rel, goes):
    """The first file at or under rel that held would look for in the snapshot, or None. goes says which paths it lets go."""
    todo = [rel]
    while todo:
        rel = todo.pop()
        if goes(rel):
            continue
        full = os.path.join(wt, rel)
        if not stat.S_ISDIR(lstat(full).st_mode):
            return rel
        with os.scandir(full) as entries:
            todo += [os.path.join(rel, e.name) for e in entries]
    return None


def early_refusal(wt, drop_ignored=False):
    """Why snapshot or remove_worktree would keep wt, when git can say so without a snapshot, else None, which allows
    nothing: every check still runs before a removal. A file git ignores is never in the snapshot, and one git call lists
    those. Without it, a big worktree is walked, hashed and compared in full only to be kept for one such file. Anything
    held might let go is left to it."""
    try:
        check_worktree(wt)
        if drop_ignored:
            return None
        built = built_here(wt)

        def goes(rel):
            parts = rel.split("/")
            return any(p in REGENERABLE for p in parts) or built and (BUILT_FILES.fullmatch(rel) is not None or any(
                BUILT_FOLDERS.fullmatch("/".join(parts[:n])) for n in range(1, len(parts) + 1)))
        listed = ask(wt, "ls-files", "-o", "-i", "--exclude-standard", "--directory", "-z").split("\0")
        for rel in filter(None, listed):
            lost = first_unsaved(wt, rel.rstrip("/"), goes)
            # A file HEAD has is in the snapshot even when git ignores it and the index dropped it.
            # The ./ keeps git from reading a name that starts with : as one of its patterns.
            if lost and git(wt, "check-ignore", "-q", "--", "./" + lost).returncode == 0 \
                    and not ask(wt, "ls-tree", "-z", "--name-only", "HEAD", "--", "./" + lost):
                return f"the snapshot doesn't hold {lost}"
    except Keep as e:
        return str(e)
    except (OSError, subprocess.SubprocessError, ValueError, IndexError) as e:
        return f"couldn't be checked ({type(e).__name__})"
    return None


def keep_ref(path, name, sha):
    """Point a new ref at sha, never moving one that exists. Returns the ref's name."""
    failed = 0
    for i in range(1000):
        ref = f"refs/disk-guard/{name}" + (f"-{time.strftime('%Y%m%d%H%M%S')}-{i}" if i else "")
        have = git(path, "rev-parse", "-q", "--verify", ref)
        if have.returncode == 0:
            if have.stdout.strip() == sha:
                return ref
            continue
        if git(path, "update-ref", "--no-deref", ref, sha, "0" * 40).returncode == 0:
            return ref
        failed += 1  # another name can help once or twice (a race, a folder of that name), never a full disk
        if failed == 3:
            break
    raise Keep("couldn't make a ref for the snapshot")


def check_worktree(path):
    """Keep for a worktree in a state no snapshot commit can hold. Returns its git folder."""
    if not os.path.isfile(os.path.join(path, ".git")) or os.path.islink(os.path.join(path, ".git")):
        raise Keep("not a linked git worktree")
    gd = ask(path, "rev-parse", "--absolute-git-dir").rstrip("\n")
    if not os.path.isabs(gd) or not os.path.isdir(gd) or os.path.basename(os.path.dirname(gd)) != "worktrees":
        raise Keep("no git folder of its own")
    for marker in ("locked", "MERGE_HEAD", "rebase-merge", "rebase-apply", "CHERRY_PICK_HEAD", "REVERT_HEAD", "BISECT_LOG",
                   "modules", "index.lock"):
        if os.path.lexists(os.path.join(gd, marker)):
            raise Keep("locked" if marker == "locked" else f"operation in progress or not its own ({marker})")
    if any(l.split()[0] == "160000" for l in ask(path, "ls-files", "-s").splitlines()):
        raise Keep("it has a submodule or a nested repo")
    if any(l[:1] == "S" or l[:1].islower() for l in ask(path, "ls-files", "-v").splitlines()):
        raise Keep("files marked skip-worktree or assume-unchanged")
    if ask(path, "for-each-ref", "--format=%(refname)", "refs/worktree", "refs/bisect", "refs/rewritten").strip():
        raise Keep("refs only this worktree has")
    for rec in filter(None, ask(path, "status", "--porcelain", "-z", "--untracked-files=no", "--no-renames").split("\0")):
        if rec[0] not in " ?" and rec[1] not in " ?":
            raise Keep("a staged version that differs from the file")
    return gd


def snapshot(path, name):
    """Commit what's in the worktree, without touching it or its index, under a new refs/disk-guard/ ref.

    Returns (sha, ref, None), or (None, None, reason) when the worktree must be kept.
    """
    try:
        gd = check_worktree(path)
        head = ask(path, "rev-parse", "--verify", "HEAD^{commit}").strip()
        size = 0
        for f in filter(None, ask(path, "ls-files", "-o", "--exclude-standard", "-z").split("\0")):
            size += lstat(os.path.join(path, f)).st_size
        if size > MAX_UNTRACKED_BYTES:
            raise Keep(f"{size >> 20} MB of untracked files")
        if DRY:
            return head, "", None
        sha = head
        with tempfile.TemporaryDirectory(prefix="disk-guard-") as d:
            env = dict(os.environ, GIT_INDEX_FILE=os.path.join(d, "index"), GIT_AUTHOR_NAME="disk-guard",
                       GIT_AUTHOR_EMAIL="disk-guard@localhost", GIT_COMMITTER_NAME="disk-guard",
                       GIT_COMMITTER_EMAIL="disk-guard@localhost")

            def step(*args):
                r = git(path, *args, env=env)
                if r.returncode != 0:
                    raise Keep(f"git {args[0]} failed")
                return r.stdout.strip()
            step("read-tree", head)
            step("add", "-A")
            tree = step("write-tree")
            if tree != ask(path, "rev-parse", head + "^{tree}").strip():
                sha = step("commit-tree", "--no-gpg-sign", tree, "-p", head, "-m",
                           f"disk-guard: snapshot of {name} before removal")
        ref = keep_ref(path, name, sha)
        # Commits only this worktree's reflog reaches go with its record, so they get refs too.
        log_file = os.path.join(gd, "logs", "HEAD")
        seen = set()
        if os.path.exists(log_file):
            with open(log_file, errors="surrogateescape") as f:
                for line in f:
                    seen.update(x for x in line.split(" ", 2)[:2] if set(x) != {"0"})
        for x in sorted(seen):
            if git(path, "cat-file", "-e", x + "^{commit}").returncode != 0:
                continue  # already gone
            if ask(path, "rev-list", "-n", "1", x, "--not", "--glob=refs/*").strip():
                keep_ref(path, f"{name}-reflog-{x[:12]}", x)
        return sha, ref, None
    except Keep as e:
        return None, None, str(e)
    except (OSError, subprocess.SubprocessError, ValueError, IndexError, RecursionError) as e:
        return None, None, f"couldn't be checked ({type(e).__name__})"


def remove_worktree(path, sha, ref, drop_ignored=False, last=None):
    """Delete a worktree whose every file the snapshot holds. Returns why it stayed, or None. last is asked after every
    other check, some of which take a minute, and what it returns keeps the worktree."""
    try:
        files, regen = held(path, sha, drop_ignored)
        check_worktree(path)
        link = lent(path)  # after the snapshot, which takes long enough for a new link
        if link:
            raise Keep(LENT + link)
        if busy(path):
            raise Keep("in use")
        if ask(path, "rev-parse", "--verify", ref).strip() != sha:
            raise Keep("its ref moved")
        why = last and last()
        if why:
            raise Keep(why)
    except Keep as e:
        return str(e)
    except (OSError, subprocess.SubprocessError, ValueError, RecursionError) as e:
        return f"couldn't be checked ({type(e).__name__})"

    def check(entry, st):
        if any(entry == r or entry.startswith(r + "/") for r in regen) or stat.S_ISDIR(st.st_mode):
            return
        if files.get(entry) != identity(st):
            raise Refused(f"{entry} isn't in the snapshot as it is now")
    if not remove_tree(path, check=check) or os.path.lexists(path):
        return "not everything could be removed"
    return None


MAIN_LINES = ("main", "master")


def main_lines(wt):
    """The patterns a main line's full ref name matches: main and master, here or on any remote, and the branch origin/HEAD
    names, here or on origin. A repo can land on another branch than main: until 2026-12-31 such a repo's landed worktrees
    counted as unlanded, and 12 stayed, up to 13 days old, at 14 GiB free."""
    lines = [f"refs/{where}/{b}" for b in MAIN_LINES for where in ("heads", "remotes/*")]
    r = git(wt, "symbolic-ref", "-q", "refs/remotes/origin/HEAD")
    named = re.fullmatch(r"refs/(?:heads|remotes/origin)/(.+)", r.stdout.rstrip("\n")) if r.returncode == 0 else None
    # Only origin's: another remote's branch of that name can be anyone's topic.
    return lines + ([f"refs/heads/{named[1]}", f"refs/remotes/origin/{named[1]}"] if named else [])


def landed(wt):
    """True when the worktree's HEAD is on a main line (main_lines): this repo's own branch, or a remote's. False when
    that can't be told."""
    try:
        head = ask(wt, "rev-parse", "--verify", "HEAD^{commit}").strip()
        lines = main_lines(wt)
        # Each pattern also names what sits under it: fleet/topic, or origin/main/topic, isn't a main line.
        exact = re.compile("|".join(re.escape(p).replace(r"\*", "[^/]+") for p in lines))
        refs = [r for r in ask(wt, "for-each-ref", "--format=%(refname)", *lines).splitlines() if exact.fullmatch(r)]
        return any(git(wt, "merge-base", "--is-ancestor", head, r).returncode == 0 for r in refs)
    except (Keep, OSError, subprocess.SubprocessError, ValueError):
        return False


def pushed(wt):
    """True when the worktree's HEAD is on any remote branch, so its commits are safe off this Mac. False when that can't
    be told."""
    try:
        head = ask(wt, "rev-parse", "--verify", "HEAD^{commit}").strip()
        return bool(ask(wt, "for-each-ref", "--count=1", "--format=%(refname)", f"--contains={head}",
                        "refs/remotes").strip())
    except (Keep, OSError, subprocess.SubprocessError, ValueError):
        return False


def worktree_folders(repo):
    """[(folder, its entries)] that may hold a repo's stale worktrees: .claude/worktrees, and .scratch/worktrees, where
    Notes's cloud lane puts its cloud-<slug> ones since 2026-12-14 and sessions put their own (own_worktree). A
    hidden name never counts, as the `*` glob these replaced skipped it."""
    out = []
    for place in (".claude", ".scratch"):
        root = os.path.join(repo, place, "worktrees")
        # A folder that links elsewhere is swept under its own path, or sits on a drive, which stays as it is.
        # scan_safe refused it each run: 468 lines on Atlas for quotas' .claude, which links to Fleet's.
        try:
            canonical(root)
        except Refused:
            continue
        if os.path.isdir(root):
            out.append((root, [e for e in scan_safe(root) if not e.name.startswith(".")]))
    return out


OWN_WORKTREE_HOURS = 24  # a session's own worktree in .scratch/worktrees, untouched this long, however low the disk


def own_worktree(root, name):
    """True for a worktree in .scratch/worktrees the cloud lane didn't make: a session's or a spend-down run's."""
    return os.path.basename(os.path.dirname(root)) == ".scratch" and not name.startswith("cloud-")


# Linked worktrees of these repos that sit in one of these folders go like the named ones in .claude/worktrees: a
# session or tool makes them there to keep a build off the repo's tree (Atlas on 2026-12-22: 42 GiB untouched 3 days,
# 40 of it on a main line or pushed), and nothing removed them.
CACHE_WORKTREE_ROOTS = ["~/Library/Caches"]
CACHE_WORKTREE_HOURS = 72  # untouched this long, at any free space
# The land queue checks a PR out under the temp folder for its cause and notes gates, <gate>-tree/<PR>/<16 hex>, and never
# removes it; a later land of that PR makes it again. Forge on 2026-12-25 held 45, up to 72 GB.
LAND_WORKTREE = re.compile(r"/notes-land-(?:cause|notes)-tree/\d+/[0-9a-f]{16}")
LAND_WORKTREE_HOURS = 24


# s/<12 digits>/scratchpad/<worktree> or <project>/<session id>/scratchpad/<worktree>, under the Claude temp root.
SCRATCH_WORKTREE = re.compile(r"/(?:s/\d{12}|-[^/]+/[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12})/scratchpad/.+")


def scratch_worktree(real):
    """True for a path inside a Claude session's own scratchpad, by the names Claude Code gives those folders. A folder of that name anywhere else, such as in a task's output, isn't one."""
    root = os.path.realpath(claude_tmp_root())
    return real.startswith(root + "/") and bool(SCRATCH_WORKTREE.fullmatch(real[len(root):]))


SESSION_ROOT = "~/.paradev/worktrees"  # where ParaDev puts its sessions' folders


def folded(path):
    """path as the disk compares names: a Mac's usual volume takes a name in any case and either Unicode form, while git and
    ParaDev may each keep their own spelling."""
    return unicodedata.normalize("NFD", os.path.realpath(path)).casefold()


def under_sessions(path):
    return folded(path).startswith(folded(os.path.expanduser(SESSION_ROOT)) + os.sep)


def sessions_own(path):
    """True where a worktree's ignored files may be a session's captures, so they keep it."""
    return scratch_worktree(os.path.realpath(path)) or under_sessions(path)


def paradev_folders(home=None):
    """The folded paths of every workspace ParaDev's hosts on this Mac hold, archived ones too. None when there is no host,
    or when any host's folder or database can't be read, so nothing goes on a partial list."""
    out, databases, home = set(), set(), home or os.path.expanduser("~")
    try:
        for hosts in (os.path.join(home, d, "host") for d in (".paradev", ".paradev-fleet")):
            try:
                names = os.listdir(hosts)  # glob would skip a folder it can't read
            except FileNotFoundError:
                continue
            for name in names:
                path = os.path.join(hosts, name, "host.db")
                try:
                    os.stat(path)
                except (FileNotFoundError, NotADirectoryError):
                    continue
                databases.add(os.path.realpath(path))
        for path in databases:
            with contextlib.closing(sqlite3.connect("file:%s?mode=ro" % urllib.parse.quote(path), uri=True, timeout=10)) as db:
                out |= {folded(row[0]) for row in db.execute("SELECT worktree_path FROM workspaces")}
    except (sqlite3.Error, OSError, TypeError, ValueError):
        return None
    return out if databases else None


def loose_worktree(path, folders):
    """True for a worktree under SESSION_ROOT that none of folders (paradev_folders) is, holds or sits in: a session made
    it there with git, so ParaDev never deletes it."""
    at = folded(path)
    return (folders is not None and under_sessions(path)
            and not any(at == f or at.startswith(f + os.sep) or f.startswith(at + os.sep) for f in folders))


def is_entry(path, named):
    """True when the worktree at path is the one git lists as named: its git folder records that very name. Another
    checkout can have the same last part in another folder. A name git keeps as a relative path doesn't match, so it stays."""
    try:
        with open(os.path.join(path, ".git"), errors="surrogateescape") as f:
            said = f.read().rstrip("\n")
        if not said.startswith("gitdir: /"):
            return False
        with open(os.path.join(said[len("gitdir: "):], "gitdir"), errors="surrogateescape") as f:
            return f.read().rstrip("\n") == os.path.join(named, ".git")
    except (OSError, ValueError):
        return False


def cache_worktrees(repos, stop=None):
    """[(repo, path, hours)] of the linked worktrees git lists for each of repos (main checkouts) that sit under one of
    CACHE_WORKTREE_ROOTS or a session's scratchpad, are the land queue's checkouts in the temp folder, or are a
    loose_worktree, each once, with the hours untouched after which it may go. Those found by stop (time.monotonic()),
    when given."""
    roots = [os.path.realpath(os.path.expanduser(r)) for r in CACHE_WORKTREE_ROOTS]
    tmp = user_temp()
    folders = paradev_folders()
    out, seen = [], set()
    for repo in repos:
        left = 600 if stop is None else min(600, stop - time.monotonic())
        if left <= 0:
            break
        try:
            r = git(repo, "worktree", "list", "--porcelain", "-z", timeout=left)
        except (OSError, subprocess.SubprocessError, ValueError):
            continue
        if r.returncode != 0:
            continue
        for i, rec in enumerate(r.stdout.split("\0\0")):
            fields = rec.strip("\0").split("\0")
            # git lists the main checkout first: only the linked worktrees after it count.
            if i == 0 or not fields[0].startswith("worktree ") or "bare" in fields:
                continue
            path = fields[0][len("worktree "):]
            # Git keeps the name a worktree was made under. One made in ~/.superset before that became a link to ~/.paradev
            # is named through the link, which remove_tree refuses, so its folder is resolved here. The last part stays.
            # The checks below read this path, the one that may go, so a link changed since can't pass one for another.
            named, path = path, os.path.join(os.path.realpath(os.path.dirname(path)), os.path.basename(path))
            if path != named and not is_entry(path, named):
                continue
            real = os.path.realpath(path)
            if real in seen:
                continue
            if tmp and real.startswith(tmp + "/") and LAND_WORKTREE.fullmatch(real[len(tmp):]):
                seen.add(real)
                out.append((repo, path, LAND_WORKTREE_HOURS))
            elif scratch_worktree(real) or loose_worktree(real, folders):
                seen.add(real)
                out.append((repo, path, OWN_WORKTREE_HOURS))
            elif any(real.startswith(root + "/") for root in roots):
                seen.add(real)
                out.append((repo, path, CACHE_WORKTREE_HOURS))
    return out


WORKTREE_SECONDS = 3600  # the worktree pass stops after this long, leaving two of the watchdog's 3 hours for the rest
UNSAFE_RETRY_HOURS = 12  # a worktree refused as unsafe and untouched since is tried again after this long
BUSY_EARLY_REUSE = 60    # how old an lsof listing may be for the early busy check; the fresh one still decides
# Refusals that come from what the worktree holds, which only a change to it can end. "in use", "touched since", "its
# ref moved", "is changing", a failed git call or a removal cut short can end on their own, so they're never remembered.
LASTING_REFUSAL = re.compile(r"a repo sits in |the snapshot doesn't hold |.* isn't a plain file$|\.git isn't a file$"
                             r"|not a linked git worktree$|no git folder of its own$|locked$|operation in progress"
                             r"|it has a submodule|files marked skip-worktree|refs only this worktree has"
                             r"|a staged version|\d+ MB of untracked files$")


def unsafe_file():
    """The worktrees the last run refused as unsafe, read at call time so a test's HOME applies."""
    return os.path.join(HOME, ".local", "state", "disk-guard", "unsafe.json")


def load_unsafe():
    try:
        with open(unsafe_file()) as f:
            data = json.load(f)
        return data if isinstance(data, dict) else {}
    except (OSError, ValueError):
        return {}


def rules():
    """This script's own fingerprint: a refusal by another version may not be one any more. On 2026-12-31 a fix for 12
    landed worktrees was installed at 14 GiB free, and their refusals from that morning held them 8 more hours. None when
    the script can't be read, which matches no remembered refusal."""
    try:
        with open(os.path.abspath(__file__), "rb") as f:
            return hashlib.sha256(f.read()).hexdigest()[:16]
    except OSError:
        return None


RULES = rules()  # read as the run starts: an install can replace the script while the old rules still run


def save_unsafe(data):
    path = unsafe_file()
    try:
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path + ".tmp", "w") as f:
            json.dump(data, f)
        os.replace(path + ".tmp", path)
    except OSError:
        pass


def passes_through(path, root):
    """True when opening path goes through the folder root at any step, links inside links included. realpath gives only
    where it ends, which skips a worktree whose own node_modules is a link too. Folders are told apart by inode, since a
    link may spell a name in another case."""
    here = os.stat(root)
    todo, at, hops = path.split("/")[::-1], "/", 0
    while todo:
        part = todo.pop()
        if part in ("", "."):
            continue
        if part == "..":
            at = os.path.dirname(at)
            continue
        step = os.path.join(at, part)
        try:
            st = os.lstat(step)
        except FileNotFoundError:  # a link to nothing
            return False
        if os.path.samestat(st, here):
            return True
        if not stat.S_ISLNK(st.st_mode):
            at = step
            continue
        hops += 1
        if hops > 40:
            return False
        to = os.readlink(step)
        if to.startswith("/"):
            at = "/"
        todo += to.split("/")[::-1]
    return False


def inside(folder):
    """The folders in one checkout's folder that could hold a package. One that can't be read has none."""
    try:
        with os.scandir(folder) as found:
            return [e.path for e in found if e.name != "node_modules" and not e.name.startswith(".")
                    and e.is_dir(follow_symlinks=False)]
    except OSError:
        return []


def repo_folders():
    """Each folder REPO_GLOBS names, in its order, but for one a link leads to on a network share: nothing there is this Mac's
    to free, and only looking makes macOS ask. On 2026-12-30 Atlas had 92 links to another Mac's share, and "python3.11 would
    like to access files on a network volume" sat on its screen for 36 minutes. The Mac whose own drive holds those folders
    still looks at them. A pattern is matched a level at a time, so no wildcard lists a folder on a share either. A share a
    pattern names outright counts for that pattern."""
    shares = network_shares()
    for pat in REPO_GLOBS:
        pat = os.path.expanduser(pat)
        skip = {s for s in shares if not (pat.lower() + "/").startswith(s + "/")}
        found = ["/"]
        for part in filter(None, pat.split("/")):
            if glob.has_magic(part):
                found = [os.path.join(f, name) for f in found if not on_a_share(f, skip) for name in names_in(f, part)]
            else:
                found = [os.path.join(f, part) for f in found]
        for repo in found:
            if not on_a_share(repo, skip) and os.path.lexists(repo):
                yield repo


def network_shares(text=None):
    """Where each volume that isn't on a drive in this Mac is mounted, in lower case. mount calls every other one "local". When
    mount can't say, none is known and every folder counts: missing one could cost a worktree it borrows packages from."""
    if text is None:
        try:
            text = subprocess.run(["/sbin/mount"], capture_output=True, text=True, timeout=30).stdout
        except (OSError, subprocess.SubprocessError, ValueError):
            return set()
    found = set()
    for line in text.splitlines():
        m = re.fullmatch(r".*? on (/.*) \(([^()]*)\)", line)
        if m and "local" not in [k.strip() for k in m.group(2).split(",")]:
            found.add(m.group(1).removeprefix(DATA).lower())
    return found


def names_in(folder, pattern):
    """The names in folder that pattern matches, as glob.glob picks them, by name alone. glob.glob itself looks at what each
    entry beside a folder leads to when that folder's own name holds a bracket, and one of those can be a link onto a share."""
    try:
        names = os.listdir(folder)
    except OSError:
        return []
    return [n for n in fnmatch.filter(names, pattern) if pattern.startswith(".") or not n.startswith(".")]


def on_a_share(path, shares):
    """True when path leads onto one of shares, through a link at any step of it, or its links never end. Each step is compared
    before it's read, so the share itself is never touched."""
    at, todo, links = "/", path.split("/")[::-1], 0
    while todo:
        part = todo.pop()
        if part in ("", "."):
            continue
        if part == "..":
            at = os.path.dirname(at)
            continue
        step = os.path.join(at, part)
        if step.removeprefix(DATA).lower() in shares:  # /System/Volumes/Data/Volumes is /Volumes too
            return True
        try:
            target = os.readlink(step)
        except OSError:  # not a link
            at = step
            continue
        links += 1
        if links > 40:
            return True
        if target.startswith("/"):
            at = "/"
        todo += target.split("/")[::-1]
    return False


LENT = "another worktree's node_modules links into it: "  # and the link


def still_lent(last, path, now):
    """True when the link that kept path under UNSAFE_RETRY_HOURS ago still leads into it. lent takes 6 to 8 seconds to find
    one, after a snapshot, and a busy Mac would do that on every run. The link is read again each time, so a worktree
    nobody borrows from any more is free at the next run."""
    link, at = (last.get("link"), last.get("at")) if isinstance(last, dict) else (None, None)
    if not isinstance(link, str) or not isinstance(at, (int, float)) or not 0 <= now - at < UNSAFE_RETRY_HOURS * 3600:
        return False
    try:
        return os.path.islink(link) and passes_through(link, path)
    except OSError:
        return False


def lent(path):
    """The node_modules in another checkout that links into path, or None: removing path would break that one's packages.
    Forge on 2026-12-27: 30 worktrees linked to one's. Looks in every checkout of path's repo and every one
    REPO_GLOBS names, at its top, two folders down, and beside each package.json git tracks in path's repo. An untracked
    package deeper than that isn't seen: asking git for those took about 90 s a removal. Raises when git can't say."""
    listed = ask(path, "worktree", "list", "--porcelain", "-z")
    own = {f[len("worktree "):] for f in listed.split("\0") if f.startswith("worktree ")}
    home = os.path.expanduser("~")
    others = {p for p in repo_folders() if p != home}
    for wt in sorted(own | others):
        if not os.path.lexists(os.path.join(wt, ".git")) or os.path.samefile(wt, path):
            continue
        folders = {wt}
        for d in [wt] + inside(wt):
            folders.update([d] + inside(d))
        if wt in own:
            tracked = ask(wt, "ls-files", "-z", "--", "package.json", "**/package.json")
            folders |= {os.path.join(wt, os.path.dirname(f)) for f in tracked.split("\0") if f}
        for folder in folders:
            link = os.path.join(folder, "node_modules")
            if os.path.islink(link) and passes_through(link, path):
                return link
    return None


def prune_agent_worktrees(stale_hours):
    now = time.time()
    seen = set()
    removed = 0
    # Atlas on 2026-12-20: 275 refusals of the same 21 worktrees, each after a snapshot, about 27 s apiece, 512 minutes
    # in all, so a daytime run took one to two hours while free space fell to 3 GiB. A worktree refused before whose
    # quick read hasn't moved is refused again without the snapshot, until UNSAFE_RETRY_HOURS pass or
    # the rules change.
    unsafe, still_unsafe, by = load_unsafe(), {}, RULES
    # The pass stops after WORKTREE_SECONDS, finding the worktrees included (a git call per repo), so the steps after it
    # still run: Atlas's runs that started at 10:47, 14:13 and 19:17 on 2026-12-22 each ended on the 3-hour watchdog in
    # this pass, and nothing after it ran (simulators, mirrors, thinning, idle builds, the status). Each half hour starts
    # at another place in the list, so the same worktrees can't take every run's time. A removal under way finishes: it
    # has its snapshot, and takes minutes.
    stop = time.monotonic() + WORKTREE_SECONDS
    candidates, repos = [], {}
    for repo in repo_folders():
        if os.path.isdir(os.path.join(repo, ".git")) and not os.path.islink(os.path.join(repo, ".git")):
            repos.setdefault(os.path.realpath(repo), repo)
        for wt_root, found in worktree_folders(repo):
            if os.path.realpath(wt_root) not in seen:
                seen.add(os.path.realpath(wt_root))
                for e in found:
                    own = own_worktree(wt_root, e.name)
                    candidates.append((repo, e.path, e.name, max(stale_hours, OWN_WORKTREE_HOURS) if own else stale_hours,
                                       own, own))
    found_by_name = len(candidates)
    candidates += [(repo, path, os.path.basename(path), hours, True, sessions_own(path))
                   for repo, path, hours in cache_worktrees(repos.values())]
    loose = {path for _, path, *_ in candidates[found_by_name:] if under_sessions(path)}
    k = int(time.time() // 1800) % len(candidates) if candidates else 0
    visited = set()
    for repo, path, name, hours, saved_only, own in candidates[k:] + candidates[:k]:
        if time.monotonic() > stop:
            log("worktree_pass_out_of_time", left=len(candidates) - len(visited), seconds=WORKTREE_SECONDS)
            break
        visited.add(path)
        if not os.path.isdir(path) or os.path.islink(path):
            continue
        # A folder with no .git of its own is no worktree, and git would answer for the repo around it. Nothing
        # can snapshot it, so it stays, without a skip line each run (Ember logged 10,800 for four of them).
        if not os.path.lexists(os.path.join(path, ".git")):
            continue
        # Cheapest first: the quick read, then the git checks, and the deep walk only for a worktree that
        # may go. Walking every worktree first, about 1,170 of them on the daily Mac, kept every run going
        # about 40 minutes at most of a core, so a run started as soon as the last ended.
        # The deep walk can only find a newer change, so a quick read that's fresh settles it.
        quick = last_touched(path, deep=False)
        if quick is None or (now - quick) / 3600 < hours:
            continue
        last = unsafe.get(path)
        at = last.get("at") if isinstance(last, dict) else None
        if isinstance(at, (int, float)) and last.get("quick") == quick and by and last.get("rules") == by \
                and 0 <= now - at < UNSAFE_RETRY_HOURS * 3600:
            still_unsafe[path] = last
            continue
        if still_lent(last, path, now):
            still_unsafe[path] = last
            continue
        # Open now, by a listing up to a minute old: skip the git checks and the deep walk (the same day, 484
        # busy skips took 209 minutes). Only a skip comes of it; the fresh check below still decides a removal.
        if busy(path, reuse=BUSY_EARLY_REUSE):
            log("skip_busy", path=path)
            continue
        # A named one (landing, a build wave's builder) goes only once its commits are on a main line, and
        # then its ignored files go with it,
        # or on a pushed branch, keeping any ignored file the snapshot can't hold.
        # One in a cache folder or a session's own goes only that way too, whatever its name, and a session's own keeps
        # its ignored files on a main line as well: they may be its captures.
        on_main = landed(path)
        if (saved_only or not name.startswith("agent-")) and not on_main and not pushed(path):
            continue
        drop_ignored = on_main and not own
        sha, ref, why = None, None, early_refusal(path, drop_ignored)
        if not why:
            touched = last_touched(path)
            if touched is None or (now - touched) / 3600 < hours:
                continue
            if busy(path):
                log("skip_busy", path=path)
                continue
            before = gib_free()
            sha, ref, why = snapshot(path, name)
        # Taking the snapshot reads the index, so the age is read again, not assumed.
        if not why and not DRY:
            again = last_touched(path)
            why = ("touched since" if again is None or again != touched else None)
            # ParaDev can take in an existing worktree without touching its files, so its list is read again, last.
            why = why or remove_worktree(path, sha, ref, drop_ignored, last=lambda: (
                "a ParaDev workspace names it now" if path in loose and not loose_worktree(path, paradev_folders()) else None))
        if why:
            log("skip_unsafe", path=path, reason=why, ref=ref, sha=sha)
            # Only a state the checks saw: a quick read that moved since may have ended the refusal.
            if LASTING_REFUSAL.match(why) and last_touched(path, deep=False) == quick:
                still_unsafe[path] = {"quick": quick, "at": now, "reason": why, "rules": by}
            elif why.startswith(LENT):
                still_unsafe[path] = {"at": now, "reason": why, "link": why[len(LENT):]}
            continue
        if not DRY:
            # The folder is gone, so git drops only its record; a lock, or a folder that came back, makes it refuse. Never `worktree prune`.
            git(repo, "worktree", "remove", path)
        after = gib_free()
        log("removed_worktree", path=path, age_h=round((now - touched) / 3600, 1), ref=ref,
            sha=sha, freed_gib=round(after - before, 2))
        removed += 1
    # A refusal of a worktree this pass didn't reach, and that is still there, is kept for the next.
    still_unsafe.update({p: v for p, v in unsafe.items()
                         if p not in visited and p not in still_unsafe and os.path.lexists(p)})
    if not DRY:
        save_unsafe(still_unsafe)
    return removed


def user_temp():
    """This user's temp folder as the system names it, whatever $TMPDIR says."""
    try:
        r = subprocess.run(["/usr/bin/getconf", "DARWIN_USER_TEMP_DIR"], capture_output=True, text=True, timeout=30)
    except (OSError, subprocess.SubprocessError, ValueError):
        return None
    if r.returncode != 0 or not re.fullmatch(r"/var/folders/[^/]+/[^/]+/T/?", r.stdout.strip()):
        return None
    return "/private" + r.stdout.strip().rstrip("/")  # /var is a system link to /private/var


def cap_tsx_cache(tmp=None):
    """Moves tsx's transform cache aside once it holds over TSX_CAP entries, so the next tsx run starts an empty
    one, then deletes every copy moved aside. A tsx run mid-write loses nothing: it recreates the folder and
    ignores a failed cache write. Runs every tick, whatever the free space. Returns the entries counted, up to
    TSX_CAP + 1, or None when there is no cache."""
    tmp = tmp or user_temp()
    if not tmp:
        return None
    name = f"tsx-{os.getuid()}"
    path, count = os.path.join(tmp, name), None
    try:
        with os.scandir(path) as entries:
            count = 0
            for _ in entries:
                count += 1
                if count > TSX_CAP:
                    break
    except OSError:
        pass
    if count is not None and count > TSX_CAP and not DRY:
        aside = f"{path}{TSX_ASIDE}{int(time.time())}"
        try:
            os.rename(path, aside)
            log("tsx_cache_aside", path=aside, over=TSX_CAP)
        except OSError as e:
            log("tsx_cache_aside_failed", path=path, error=str(e))
    for e in scan_safe(tmp):
        if e.name.startswith(name + TSX_ASIDE) and e.is_dir(follow_symlinks=False):
            remove_tree(e.path)
    return count


# macOS copies an app bundle into <temp>/../X/<bundle id>.code_sign_clone/code_sign_clone.XXXXXX for each launch of
# some apps and removes it when the app quits cleanly, so every killed launch leaves one. They are APFS clones,
# so du counts each one in full, far more than deleting them can free.
# Each launch gets a new one, so an hour-old one no process has open is a leftover.
CODE_SIGN_CLONE_HOURS = 1
CODE_SIGN_CLONE_SECONDS = 600  # the pass stops after this long; the next run goes on with the rest


def code_sign_clone_root(tmp=None):
    """The X folder beside this user's temp folder, where macOS keeps its per-launch app copies, or None."""
    tmp = (tmp or user_temp() or "").rstrip("/")
    return os.path.join(os.path.dirname(tmp), "X") if tmp else None  # getconf's form ends in /T/


def launch_time(st):
    """When an entry of a launch copy last changed. The executable in each is a hard link to the installed app's (on
    Atlas, 94 links to Chrome's), and every launch adds one, which moves the ctime of them all: for a file with other
    links only its mtime counts."""
    if not stat.S_ISDIR(st.st_mode) and st.st_nlink > 1:
        return st.st_mtime
    return max(st.st_mtime, st.st_ctime)


def launch_copy_newest(path, stop=None):
    """launch_time's newest of path and everything in it. None when some of it can't be read or is on another disk, or
    when the clock passes stop (time.monotonic()) first."""
    try:
        st = lstat(path)
        latest, dev, todo = launch_time(st), st.st_dev, [path] if stat.S_ISDIR(st.st_mode) else []
        while todo:
            if stop is not None and time.monotonic() > stop:
                return None
            with os.scandir(todo.pop()) as entries:
                for e in entries:
                    st = e.stat(follow_symlinks=False)
                    if st.st_dev != dev:
                        return None
                    latest = max(latest, launch_time(st))
                    if stat.S_ISDIR(st.st_mode):
                        todo.append(e.path)
        return latest
    except (OSError, ValueError):
        return None


def launch_copies(root, cutoff, index):
    """[(folder's own time, path)] of the launch copies under root, oldest first, leaving out any whose folder changed
    since cutoff or that index (held_index of one lsof listing) has open. Both are cheap, so a copy in use or just made
    never costs a walk, and the oldest go first when the pass runs out of time."""
    found = []
    for app in scan_safe(root):
        if not app.name.endswith(".code_sign_clone") or not app.is_dir(follow_symlinks=False):
            continue
        for e in scan_safe(app.path):
            if not e.name.startswith("code_sign_clone.") or not e.is_dir(follow_symlinks=False):
                continue
            try:
                own = launch_time(e.stat(follow_symlinks=False))
            except OSError:
                continue
            if own < cutoff and not held_in(index, e.path):
                found.append((own, e.path))
    return sorted(found)


def prune_code_sign_clones(root=None, now=None):
    """Removes the per-launch app copies under root (code_sign_clone_root()) that nothing changed for
    CODE_SIGN_CLONE_HOURS and no process has open, its executable included, at any free space. The pass stops at
    CODE_SIGN_CLONE_SECONDS, mid-walk or mid-removal: a copy left half removed goes in the next run. The number removed.

    One lsof listing serves the whole pass. Each launch makes a new copy, so a process started after the listing runs
    from one under an hour old, which the age rule keeps. Asking lsof again for each copy took about 2 minutes a copy
    on Atlas at a load of 90 (2026-12-22): 816 copies would have taken over a day."""
    root = root or code_sign_clone_root()
    if not root:
        return 0
    return prune_untouched(lambda cutoff, index: launch_copies(root, cutoff, index), CODE_SIGN_CLONE_HOURS, now)


def prune_untouched(listed, hours, now=None, ask_again=False):
    """Removes the folders listed(cutoff, index) names that nothing changed for hours and no process has open, for up to
    CODE_SIGN_CLONE_SECONDS. With ask_again, lsof is asked anew just before each goes, for a folder a process could open
    without making it anew. The number removed."""
    found = open_paths()
    if found is None:  # lsof can't say, so every copy counts as open
        return 0
    index = held_index(found)
    cutoff = (now or time.time()) - hours * 3600
    stop, removed = time.monotonic() + CODE_SIGN_CLONE_SECONDS, 0

    def check(entry, st):
        if time.monotonic() > stop:
            raise Refused("the pass ran out of time")
        if not stat.S_ISDIR(st.st_mode) and launch_time(st) >= cutoff:
            raise Refused(f"{entry} changed")
    for _, path in listed(cutoff, index):
        if time.monotonic() > stop:
            break
        if ask_again and busy(path):
            continue
        # The age is read last, after lsof's seconds (the walk, then each file as it goes): a process that changed a folder
        # and closed it before lsof looked leaves only that folder's time. The listing stays the pass's own.
        latest = launch_copy_newest(path, stop)
        if latest is None or latest >= cutoff:
            continue
        if DRY:
            log("would_delete", path=path)
            removed += 1
        elif remove_tree(path, check=check):
            removed += 1
    return removed


# Folders a tool makes in the temp folder and removes when it ends, so a killed run leaves one: `xcodebuild
# -exportArchive` keeps the whole app in its own, made anew each run.
TEMP_LEFTOVERS = re.compile(r"XcodeDistPipeline\.~~~[A-Za-z0-9]{6}")
# macOS's Shortcuts service writes a new copy of one language model here each time it loads it, and never removes one: 310 on
# Atlas on 2026-12-31, none open. du says 57 MB each, but they are APFS clones of one file, so 274 going freed about nothing.
SIRI_MODELS = "com.apple.siriactionsd"
SIRI_MODEL = re.compile(r"SbertQuantizedEmbeddingModel_[0-9A-F]{8}(-[0-9A-F]{4}){3}-[0-9A-F]{12}\.mlmodelc")
TEMP_LEFTOVER_HOURS = 3  # far past either's longest run, and a live one has its files open


def own_folder(path):
    """True when path is a folder itself. A link could name any folder, and most Macs have none of these."""
    try:
        return stat.S_ISDIR(lstat(path).st_mode)
    except OSError:
        return False


def temp_leftovers(root, cutoff, index):
    """[(folder's own time, path)] of the TEMP_LEFTOVERS folders in root, oldest first, leaving out any that changed
    since cutoff or that index has open."""
    found, listed = [], [e for e in scan_safe(root) if TEMP_LEFTOVERS.fullmatch(e.name)]
    models = os.path.join(root, SIRI_MODELS)
    if own_folder(models):
        listed += [e for e in scan_safe(models) if SIRI_MODEL.fullmatch(e.name)]
    for e in listed:
        if not e.is_dir(follow_symlinks=False):
            continue
        try:
            own = launch_time(e.stat(follow_symlinks=False))
        except OSError:
            continue
        if own < cutoff and not held_in(index, e.path):
            found.append((own, e.path))
    return sorted(found)


def prune_temp_leftovers(root=None, now=None):
    """Removes the TEMP_LEFTOVERS folders in the user's temp folder that nothing changed for TEMP_LEFTOVER_HOURS and no
    process has open, at any free space. The number removed."""
    root = root or user_temp()
    if not root:
        return 0
    return prune_untouched(lambda cutoff, index: temp_leftovers(root, cutoff, index), TEMP_LEFTOVER_HOURS, now,
                           ask_again=True)


CLAUDE_TMP_DAYS = 2           # a dead session's scratchpad or task output untouched this long goes, at any free space
CLAUDE_TMP_LOW_DAYS = 1       # ...under FLOOR_GIB
CLAUDE_TMP_SECONDS = 600      # the pass stops after this long; the next run goes on with the rest
CLAUDE_TMP_SKIP = os.path.join(STATE, "tmp-skip.json")  # folders a walk ruled out, and until when
CHANGED = "changed:"  # before a path in that record: CLAUDE_TMP_DAYS after its last change, whichever wait is in force
CLAUDE_TMP_REPO_RECHECK = 6 * 3600  # a folder holding a repo is walked again after this long
CLAUDE_LIVE_REUSE = 15        # how old the live sessions may be when a folder goes
SESSION_ID = re.compile(r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}")
SESSION_RECORDS = ["~/.claude/sessions/*.json"]  # with <dir>/sessions/*.json for each CLAUDE_CONFIG_DIR a process names


def claude_tmp_root():
    """Claude Code's own temp folder, which holds each session's scratchpad (s/<12 digits>/) and task output
    (<cwd with / as ->/<session id>/)."""
    return f"/private/tmp/claude-{os.getuid()}"


def scratchpad_key(session):
    """The s/<12 digits> folder Claude Code names a session's scratchpad by: the first 8 bytes of the id's sha256 as a
    big-endian number, mod 10^12. Checked against two live sessions on Atlas (2026-12-22)."""
    return str(int.from_bytes(hashlib.sha256(session.encode()).digest()[:8], "big") % 10**12).zfill(12)


def config_dirs(rest):
    """The folders a CLAUDE_CONFIG_DIR value in ps's output may be. ps joins a process's arguments and environment
    with spaces, so a value with a space in it (a folder in ~/Library/Application Support) reads as
    several words: each run of the words that follow it that names a folder counts."""
    words = rest.split(" ")
    runs = (" ".join(words[:n]) for n in range(1, min(len(words), 64) + 1))
    return [d for d in runs if d.startswith("/") and os.path.isdir(d)]


def args_listing():
    """Each process's arguments by pid, from `ps ww` (no environment), or {} when unread."""
    try:
        r = subprocess.run(["/bin/ps", "ww", "-axo", "pid=,command="], capture_output=True, text=True,
                           errors="surrogateescape", timeout=120)
    except (OSError, subprocess.SubprocessError, ValueError):
        return {}
    if r.returncode != 0:
        return {}
    return {pid: rest for pid, _, rest in (line.strip().partition(" ") for line in r.stdout.splitlines())}


def environments(with_env, before, after):
    """Each process's line from `ps eww` with its arguments cut off, so only its environment is left. A command that
    only mentions the variable (`export CLAUDE_CONFIG_DIR=/x;`, a grep pattern) holds it in its arguments, and read as
    a value naming no folder: one such command stops every temp pass while the Claude temp folder grows. The arguments are cut only when the readings taken before and after the `ps eww` one agree
    and start its line, so a process that started, ended or exec'd between them keeps its whole line, as before."""
    for line in with_env.splitlines():
        pid, _, rest = line.strip().partition(" ")
        a = before.get(pid)
        yield rest[len(a):] if a and a == after.get(pid) and rest.startswith(a) else line


def live_claude_sessions():
    """The ids of every Claude Code session a running process has: any session id in a process's arguments or
    environment, and each session record (<config dir>/sessions/<pid>.json) whose pid runs. None when that can't be
    told, a record that can't be read included, which keeps every session's folders."""
    before = args_listing()
    try:
        r = subprocess.run(["/bin/ps", "eww", "-axo", "pid=,command="], capture_output=True, text=True,
                           errors="surrogateescape", timeout=120)
    except (OSError, subprocess.SubprocessError, ValueError):
        return None
    if r.returncode != 0 or not r.stdout.strip():
        return None
    live = set(SESSION_ID.findall(r.stdout))
    pids = {line.split(None, 1)[0] for line in r.stdout.splitlines() if line.strip()}
    patterns = set(SESSION_RECORDS)
    for line in environments(r.stdout, before, args_listing()):
        for m in re.finditer(r"(?:^| )CLAUDE_CONFIG_DIR=", line):
            dirs = config_dirs(line[m.end():])
            if not dirs:  # its sessions can't be read, so any could be live
                log("claude_tmp_skipped", reason="a process's CLAUDE_CONFIG_DIR names no folder")
                return None
            patterns |= {os.path.join(glob.escape(d), "sessions", "*.json") for d in dirs}
    for pattern in patterns:
        folder = os.path.dirname(os.path.expanduser(pattern))
        # glob hides a folder it can't list, which would read as no live sessions: a sessions
        # folder that exists but can't be listed means any of its sessions could be live, so nothing goes.
        # A wildcard folder (cswap's accounts) is checked at its fixed parent and at each folder it expands to.
        fixed = folder.split("*", 1)[0].rstrip("/") if "*" in folder else folder
        for f in [fixed] + (glob.glob(folder) if "*" in folder else []):
            if not os.path.lexists(f):
                continue
            try:
                os.listdir(f)
            except OSError as e:
                log("claude_tmp_skipped", reason=f"can't list {f} ({type(e).__name__})")
                return None
        for record in glob.glob(os.path.expanduser(pattern)):
            try:
                with open(record, errors="surrogateescape") as f:
                    data, _ = json.JSONDecoder().raw_decode(f.read())
                pid, session = str(int(data["pid"])), data["sessionId"]
            except FileNotFoundError:
                continue  # its session ended while this read
            except (OSError, ValueError, KeyError, TypeError) as e:
                log("claude_tmp_skipped", reason=f"can't read {record} ({type(e).__name__})")
                return None
            if pid in pids and isinstance(session, str):
                live.add(session)
    return live


def claude_tmp_folders_of(live):
    """The folder names the sessions in live use: their ids and their scratchpads' keys."""
    return set(live) | {scratchpad_key(s) for s in live}


def claude_tmp_folders(root, live):
    """[(folder's own time, path)] of the scratchpads and task output folders under root whose session isn't in live,
    oldest first."""
    names = claude_tmp_folders_of(live)
    found = [e for e in scan_safe(os.path.join(root, "s")) if re.fullmatch(r"\d{12}", e.name) and e.name not in names]
    for slug in scan_safe(root):
        if slug.name.startswith("-") and slug.is_dir(follow_symlinks=False):
            found += [e for e in scan_safe(slug.path) if SESSION_ID.fullmatch(e.name) and e.name not in names]
    out = []
    for e in found:
        try:
            st = e.stat(follow_symlinks=False)
        except OSError:
            continue
        if stat.S_ISDIR(st.st_mode):
            out.append((max(st.st_mtime, st.st_ctime), e.path))
    return sorted(out)


def prune_claude_tmp(root=None, now=None, days=CLAUDE_TMP_DAYS):
    """Removes the scratchpads and task output folders of Claude Code sessions no running process has, once nothing in
    one changed for days, at any free space. Never one that holds a repo (a worktree there can hold work
    nothing else has) or that a process has open. Stops at CLAUDE_TMP_SECONDS. The number removed.

    Atlas on 2026-12-22: the folder held 63 GiB, 21.6 of them live sessions' and 19.8 of dead sessions' untouched
    2 days, 4.2 of those in folders holding a repo. On 2026-12-31, at 20 GiB free, ended sessions' folders untouched
    1 to 2 days held 31 GiB, so the wait is CLAUDE_TMP_LOW_DAYS under FLOOR_GIB."""
    root = root or claude_tmp_root()
    if not os.path.isdir(root):
        return 0
    live = live_claude_sessions()
    found = open_paths() if live is not None else None
    if found is None:  # a session or an open file can't be told apart from none
        return 0
    index = held_index(found)
    cutoff = (now or time.time()) - days * 86400
    stop, removed, asked = time.monotonic() + CLAUDE_TMP_SECONDS, 0, [time.monotonic(), live]

    def check(entry, st):
        if time.monotonic() > stop:
            raise Refused("the Claude temp pass ran out of time")
        if not stat.S_ISDIR(st.st_mode) and max(st.st_mtime, st.st_ctime) >= cutoff:
            raise Refused(f"{entry} changed")
    # Many folders are old by their own time and still hold a change under 2 days old. When every run walked those
    # again first, the 10-minute budget ran out after a few removals. A
    # walk that rules a folder out records until when it stays out: a change at T keeps it until T + days,
    # and a newer change only moves that later, so skipping until then can only keep a folder, never remove one.
    clock = now or time.time()
    skip = load_tmp_skip(clock)
    sooner = (CLAUDE_TMP_DAYS - days) * 86400
    for own, path in claude_tmp_folders(root, live):
        if time.monotonic() > stop:
            log("claude_tmp_out_of_time", seconds=CLAUDE_TMP_SECONDS)
            break
        # A folder's own time moves only for an entry made or removed right in it, so it can rule one out but not in.
        if (own >= cutoff or held_in(index, path) or skip.get(path, 0) > clock
                or skip.get(CHANGED + path, 0) - sooner > clock):
            continue
        latest = newest(path, stop, enough=cutoff)
        if latest is None:
            continue
        if latest >= cutoff:
            # Never past now: a future mtime from a clock error would otherwise hold it for years. Kept as the end of the
            # longest wait, apart from the repo entries, so a run with the shorter one can tell when its own ends.
            skip[CHANGED + path] = min(latest, clock) + CLAUDE_TMP_DAYS * 86400
            continue
        if holds_repo(path, stop):
            if time.monotonic() <= stop:  # a scan the deadline cut short says nothing about a repo
                skip[path] = clock + CLAUDE_TMP_REPO_RECHECK
            continue
        # Asked again after the walk, which can take minutes, so a session resumed since keeps its folders. An answer up
        # to CLAUDE_LIVE_REUSE old will do: asking takes 0.4 s on Atlas, which for 1,595 folders was the whole budget.
        if time.monotonic() - asked[0] > CLAUDE_LIVE_REUSE:
            asked[:] = [time.monotonic(), live_claude_sessions()]
        if asked[1] is None or os.path.basename(path) in claude_tmp_folders_of(asked[1]):
            continue
        if DRY:
            log("would_delete", path=path)
            removed += 1
        elif remove(path, want_dir=True, check=check, link_ok=False):
            removed += 1
    if not DRY:  # a preview leaves the live runs' record as it was
        save_tmp_skip(skip, clock)
    return removed




def load_tmp_skip(now):
    """The skip record's entries still in force; an unreadable record is an empty one, which only costs walks."""
    try:
        with open(CLAUDE_TMP_SKIP) as f:
            record = json.load(f)
        return {p: float(t) for p, t in record.items() if isinstance(p, str) and float(t) > now}
    except (OSError, ValueError, TypeError, AttributeError, OverflowError):
        return {}


def save_tmp_skip(skip, now):
    try:
        os.makedirs(os.path.dirname(CLAUDE_TMP_SKIP), exist_ok=True)
        tmp = CLAUDE_TMP_SKIP + ".tmp"
        with open(tmp, "w") as f:
            json.dump({p: t for p, t in skip.items() if t > now}, f)
        os.replace(tmp, CLAUDE_TMP_SKIP)
    except OSError:
        pass


def runtimes_ready():
    """True when simctl knows every simulator runtime as available and mounted: only then is an "unavailable"
    simulator one whose runtime is really gone."""
    def ask_json(*args):
        r = subprocess.run(["/usr/bin/xcrun", "simctl", *args, "-j"], capture_output=True, text=True, timeout=60)
        if r.returncode != 0:
            raise ValueError("simctl failed")
        return json.loads(r.stdout)
    try:
        images = list(ask_json("runtime", "list").values())
        runtimes = ask_json("list", "runtimes")["runtimes"]
        known = {r["identifier"] for r in runtimes}
        return (bool(images) and bool(runtimes) and all(r["isAvailable"] is True for r in runtimes)
                and all(i["state"] == "Ready" and os.path.isdir(i["runtimeBundlePath"])
                        and i["runtimeIdentifier"] in known for i in images))
    except (OSError, subprocess.SubprocessError, ValueError, KeyError, TypeError, AttributeError):
        return False


# An install copies packages out of its cache by cloning them, which holds no file open, so lsof shows nothing: on
# 2026-12-25 the cache pass took 57 packages from under a `bun install`, and the build failed.
# Each command line is read as its package manager, through an interpreter when there is one, and its first real command
# word: a shell's, an agent's or a dev script's own arguments can name any command.
MANAGER = re.compile(r"(npm|npx|pnpm|pnpx|yarn|yarnpkg|bun|bunx|uv|uvx|pip|pipx|brew|corepack)(?:-cli|-berry)?"
                     r"(?:[-@]?\d[\w.-]*?)?(?:\.(?:[cm]?js|py|rb|sh))?")
INTERPRETER = re.compile(r"node|bun|[Pp]ython[\d.]*|ruby|bash|sh")
INSTALL_WORDS = frozenset(
    "install i in ci clean-install install-test it cit add a update up upgrade reinstall sync dedupe remove rm uninstall "
    "link fetch create init import bundle download wheel lock focus".split())
RUNNERS = frozenset(("npx", "bunx", "pnpx", "uvx", "pipx"))  # They install what they run first.
RUNNER_WORDS = {"npm": ("exec", "x"), "bun": ("x",), "pnpm": ("dlx",), "yarn": ("dlx",), "uv": ("run",)}
GROUP_WORDS = frozenset(("pip", "tool", "global", "workspaces", "python"))  # `uv pip install`, `yarn global add`
VALUE_FLAGS = frozenset(
    "--prefix -C --dir --cwd --registry --cache --cache-dir --cache-folder --modules-folder --global-folder --mutex "
    "--network-timeout --network-concurrency --use-yarnrc --userconfig --loglevel --workspace --filter -F --store-dir "
    "--reporter --config --config-file --directory --project --color --python --log --proxy --timeout --retries "
    "--cert".split())


def manager(word):
    m = MANAGER.fullmatch(os.path.basename(word))
    return m and ("yarn" if m[1] == "yarnpkg" else m[1])


def manager_run(words):
    """(package manager, its arguments) of a command line's words, or (None, [])."""
    if not words:
        return None, []
    name = manager(words[0])
    if name == "corepack":
        return manager_run(words[1:])
    if name and not (name == "bun" and len(words) > 1 and "/" in words[1] and manager(words[1])):
        return name, words[1:]
    if not INTERPRETER.fullmatch(os.path.basename(words[0])):
        return None, []
    after_flag = False  # A word after a flag may be its value, so the script is still to come.
    for i, w in enumerate(words[1:], 1):
        if w == "-m":
            return manager_run(words[i + 1:])
        if re.fullmatch(r"-[a-z]*c|-e|--eval", w):
            break
        if w.startswith("-"):
            after_flag = "=" not in w
        elif manager(w):
            return manager_run(words[i:])
        elif after_flag:
            after_flag = False
        else:
            break
    return None, []


def command_word(name, args):
    """The first word of a package manager's arguments that is its command, past flags, their values and group words."""
    rest = list(args)
    while rest:
        w = rest.pop(0)
        if w in VALUE_FLAGS or (name == "npm" and w == "-w") or w == "workspace":
            del rest[:1]
        elif w == "--":
            break
        elif w.startswith("-"):
            # A flag not in the list takes the next word when an install word comes right after that one.
            if "=" not in w and len(rest) > 1 and rest[0][:1] != "-" and rest[0] != "run" \
                    and rest[0] not in INSTALL_WORDS and rest[1] in INSTALL_WORDS:
                del rest[:1]
        elif w not in GROUP_WORDS:
            return w
    return None


def install_kind(line):
    """"install", "runner" (installs what it then runs) or None for one command line."""
    name, args = manager_run(line.split())
    if not name:
        return None
    word = command_word(name, args)
    if name in RUNNERS or word in RUNNER_WORDS.get(name, ()):
        return "runner"
    if word in INSTALL_WORDS or (name == "yarn" and word is None and not {"-v", "--version", "-h", "--help"} & set(args)):
        return "install"
    return None


def process_rows():
    """Every running process as "pid ppid elapsed command", or None when ps can't say."""
    try:
        r = subprocess.run(["/bin/ps", "-axww", "-o", "pid=", "-o", "ppid=", "-o", "etime=", "-o", "command="],
                           capture_output=True, text=True, errors="surrogateescape", timeout=60)
    except (OSError, subprocess.SubprocessError):
        return None
    return r.stdout if r.returncode == 0 and r.stdout else None


def installing():
    """True while any package manager installs, or when ps can't say. Read fresh for each entry: an install that began
    after an earlier listing holds no file open either. A runner such as npx counts until it has started what it runs,
    since that can stay up for days, and nothing counts after a day."""
    out = process_rows()
    if out is None:
        return True
    rows = [r for r in (line.split(None, 3) for line in out.splitlines()) if len(r) == 4]
    parents = {r[1] for r in rows}
    for pid, _ppid, elapsed, command in rows:
        if "-" not in elapsed:  # days-hours:minutes:seconds
            kind = install_kind(command)
            if kind == "install" or (kind == "runner" and pid not in parents):
                return True
    return False


def clear_caches():
    # The cache pass stops after CACHE_SECONDS, as the temp pass does, so the mirror and snapshot steps after it still run.
    # Each entry waits on a fresh lsof listing: on 2026-12-19 Atlas spent two hours on 2,364 of bun's, and the watchdog
    # ended the run before it thinned the local snapshot that held what earlier steps had freed.
    # Each half hour starts at the next root, so one that refills between runs can't take every run's budget.
    stop = time.monotonic() + CACHE_SECONDS
    k = int(time.time() // 1800) % len(CACHE_PATHS) if CACHE_PATHS else 0
    for p in CACHE_PATHS[k:] + CACHE_PATHS[:k]:
        if time.monotonic() > stop:
            break
        for e in scan_safe(os.path.expanduser(p)):
            if time.monotonic() > stop:
                break
            # busy() can wait on a fresh lsof listing and installing() on ps, so the clock is read again before a
            # removal starts. An install ends the pass: the next run goes on.
            if not busy(e.path, OPEN_REUSE_SECONDS) and time.monotonic() <= stop:
                if installing():
                    stop = 0
                    break
                if time.monotonic() <= stop:
                    remove(e.path, link_ok=True)
    # Temp entries with nothing newer than TEMP_KEEP_DAYS inside (test runs leave thousands of fixtures)
    tmp = user_temp()
    if tmp:
        # A mount inside it is refused entry by entry, so one doesn't stop the rest.
        try:
            entries = list(os.scandir(tmp))
        except OSError:
            entries = []
        shared = [e.path for e in entries if e.name in TEMP_SHARED and e.is_dir(follow_symlinks=False)]
        entries = [e for p in shared for e in scan_safe(p)] + [e for e in entries if e.path not in shared]
        stop = time.monotonic() + TEMP_SECONDS
        for e in entries:
            if time.monotonic() > stop:
                break
            remove_old(e.path, time.time() - TEMP_KEEP_DAYS * 86400, OPEN_REUSE_SECONDS)
    # DerivedData untouched for 3 days
    for e in scan_safe(os.path.expanduser("~/Library/Developer/Xcode/DerivedData")):
        if e.is_dir(follow_symlinks=False):
            remove_old(e.path, time.time() - 3 * 86400)
    # simctl deletes simulators itself, so it runs only when nothing is mounted in their folder and every runtime is.
    try:
        sims = check_root(os.path.expanduser("~/Library/Developer/CoreSimulator/Devices"), HOME)
    except (Refused, OSError, ValueError):
        sims = None
    if sims and not DRY and runtimes_ready():
        try:
            subprocess.run(["/usr/bin/xcrun", "simctl", "delete", "unavailable"], capture_output=True, timeout=300)
        except (OSError, subprocess.SubprocessError):
            pass




BUILD_DIRS = {".build", "DerivedData", "node_modules", ".next", "Index.noindex", "ModuleCache.noindex",
              "SourcePackages", "Pods", ".gradle", ".turbo", ".parcel-cache"}


def derived_data(path):
    """True when path is a folder `xcodebuild -derivedDataPath` made, whatever it's named."""
    return (os.path.isfile(os.path.join(path, "info.plist")) and os.path.isdir(os.path.join(path, "Build"))
            and os.path.isdir(os.path.join(path, "Logs")))


def repo_of(path):
    """The checkout path is in, "" when no folder above it is one. Raises OSError when that can't be told."""
    while True:
        try:
            os.lstat(os.path.join(path, ".git"))
            return path
        except FileNotFoundError:
            pass
        if path == os.path.dirname(path):
            return ""
        path = os.path.dirname(path)


def rebuildable(path):
    """True when path can go as build output: in a checkout git must ignore it and track nothing in it, and no repo of
    anyone's sits inside. A repo that is the home folder itself needn't ignore it."""
    try:
        repo = repo_of(os.path.dirname(path))
        if not repo:
            return not holds_repo(path)
        r = git(repo, "ls-files", "-z", "--", os.path.relpath(path, repo))
        if r.returncode != 0 or r.stdout:
            return False
        if repo == HOME:  # a home folder that is itself a repo ignores almost nothing
            return not holds_repo(path)
        ignored = git(repo, "check-ignore", "-q", "--", os.path.relpath(path, repo) + "/")
        return ignored.returncode == 0 and not holds_repo(path)
    except (OSError, subprocess.SubprocessError, ValueError):
        return False


def drop_build_output(path):
    """Delete rebuildable build output inside an idle folder. The next build or install makes it again."""
    for full in build_output(path):
        if not busy(full):  # a preview's remove only says so
            remove_tree(full)


def build_output(path):
    """The build folders inside path that drop_build_output may delete. The walk skips each one it finds, so it
    reads the source and never a node_modules."""
    found = []
    for dirpath, dirnames, _ in os.walk(path):
        for d in [d for d in dirnames if d in BUILD_DIRS or derived_data(os.path.join(dirpath, d))]:
            full = os.path.join(dirpath, d)
            if not os.path.islink(full) and rebuildable(full):
                found.append(full)
            dirnames.remove(d)
    return found




AGENT_BUILD_IDLE_HOURS = 2  # under the floor, for worktrees too young to remove
NAMED_BUILD_IDLE_DAYS = 3   # named worktrees (landing, build waves) can sit idle between steps
URGENT_BUILD_IDLE_HOURS = 1  # any worktree's, under URGENT_BELOW_GIB: a build costs minutes, a full disk every session


def build_idle_hours(wt):
    """How long a worktree must sit untouched before its build output goes. A named one whose work has landed waits
    no longer than a subagent's, and under URGENT_BELOW_GIB none waits over an hour."""
    if gib_free() < URGENT_BELOW_GIB:
        return URGENT_BUILD_IDLE_HOURS
    if os.path.basename(wt).startswith("agent-") or landed(wt):
        return AGENT_BUILD_IDLE_HOURS
    return NAMED_BUILD_IDLE_DAYS * 24


def recently_changed(wt, minutes):
    """True when anything in the worktree's top three levels changed within `minutes`.

    Build output is pruned from the search: it is what goes, and node_modules is too big to walk.
    """
    try:
        r = subprocess.run(["find", wt, "-maxdepth", "3",
                            "(", "-name", "node_modules", "-o", "-name", ".build", "-o", "-name", "DerivedData", ")",
                            "-prune", "-o", "-mmin", f"-{minutes}", "-print", "-quit"],
                           capture_output=True, text=True, timeout=120)
    except (OSError, subprocess.SubprocessError):
        return True
    return r.returncode != 0 or bool(r.stdout.strip())


def drop_idle_worktree_builds():
    """Worktrees stay until prune_agent_worktrees removes them, but their build output is rebuildable
    once they sit idle: a session that comes back reinstalls."""
    now = time.time()
    seen = set()
    dropped = 0
    for repo in repo_folders():
        for wt in [e.path for _, found in worktree_folders(repo) for e in found]:
            real = os.path.realpath(wt)
            if real in seen or not os.path.isdir(wt) or os.path.islink(wt):
                continue
            seen.add(real)
            hours = build_idle_hours(wt)
            # Cheapest first, as in prune_agent_worktrees: the quick read, then whether anything is left to drop,
            # and the deep walk, node_modules too, only then. Walking every worktree deep each run kept a fifth of
            # a core busy on both workers, and on Ember 22 worktrees git no longer knew, with nothing it may drop,
            # were walked and logged as dropped every half hour.
            quick = last_touched(wt, deep=False)
            if quick is None or (now - quick) / 3600 < hours or not build_output(wt):
                continue
            touched = last_touched(wt)
            if touched is None or (now - touched) / 3600 < hours or busy(wt):
                continue
            if recently_changed(wt, int(hours * 60)):
                continue
            before = gib_free()
            drop_build_output(wt)
            log("dropped_worktree_build", path=wt, freed_gib=round(gib_free() - before, 2))
            dropped += 1
    return dropped




def prune_device_support():
    """Keep only the newest iOS version's debug symbols per device; Xcode refetches on connect."""
    root = os.path.expanduser("~/Library/Developer/Xcode/iOS DeviceSupport")
    by_device = {}
    for e in scan_safe(root):
        if e.is_dir(follow_symlinks=False):
            by_device.setdefault(e.name.split(" ")[0], []).append(e)
    for entries in by_device.values():
        try:
            entries.sort(key=lambda e: e.stat(follow_symlinks=False).st_mtime)
        except OSError:
            continue
        for e in entries[:-1]:
            if DRY or remove_tree(e.path):
                log("pruned_device_support", path=e.path)




PHASE = ["starting"]


def last_finished(path=STATUS):
    """When a run last got to its end, from the status the last one left, or None. A status with no "finished_ts" is
    from before 2026-12-23, when a run the watchdog cut read as finished."""
    try:
        with open(path) as f:
            old = json.load(f)
        if "finished_ts" in old:
            return old["finished_ts"]
        cut = any("stopped itself" in str(p) for p in old.get("problems") or [])
        return None if cut else old.get("ts")
    except (OSError, ValueError, AttributeError, TypeError):
        return None


def watchdog(start, hours=MAX_RUN_HOURS):
    """Ends the run after `hours`, with a status that says where it stopped, so the next run can start."""
    def fire():
        problem = f"disk guard stopped itself after {hours:g} h, stuck {PHASE[0]}"
        status = {"t": time.strftime("%Y-%m-%dT%H:%M:%S"), "ts": round(time.time()), "free_gib": round(gib_free(), 1),
                  "finished_ts": last_finished(),  # kept from the last run that ended by itself: this one didn't
                  "start_gib": round(start, 1), "floor_gib": FLOOR_GIB, "low": gib_free() < ALERT_BELOW_GIB,
                  "problems": [problem], "dry": DRY}
        try:
            log("watchdog", phase=PHASE[0], hours=hours)
            if not DRY:
                write_status(status)
        finally:
            os._exit(3)

    t = threading.Timer(hours * 3600, fire)
    t.daemon = True
    t.start()
    return t




def problem_list(free_gib):
    """What Fleet's notification says, one phrase per problem; empty when the disk is fine."""
    return [f"only {free_gib:.0f} GiB free after cleanup"] if free_gib < ALERT_BELOW_GIB else []


def write_status(status, path=STATUS):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    tmp = path + ".tmp"
    with open(tmp, "w") as f:
        json.dump(status, f)
    os.replace(tmp, path)


def settings(path=None):
    """(floor_gib, repos) from CONFIG, each None where it isn't set. ValueError when the file can't be used, so a
    typo in it stops the run instead of deleting by the defaults."""
    try:
        with open(path or CONFIG) as f:
            found = json.load(f)
    except FileNotFoundError:
        return None, None
    except OSError as e:
        raise ValueError(str(e))
    if not isinstance(found, dict) or set(found) - {"floor_gib", "repos"}:
        raise ValueError('it takes only "floor_gib" and "repos"')
    floor, repos = found.get("floor_gib"), found.get("repos")
    if floor is not None and (isinstance(floor, bool) or not isinstance(floor, (int, float)) or not floor >= 0):
        raise ValueError('"floor_gib" must be a number, 0 or more')
    if repos is not None and not (isinstance(repos, list) and all(isinstance(r, str) and r[:1] in ("~", "/") for r in repos)):
        raise ValueError('"repos" must be a list of paths that start with ~ or /')
    return floor, repos


def apply_settings():
    global FLOOR_GIB, CACHE_BELOW_GIB, ALERT_BELOW_GIB, URGENT_BELOW_GIB, REPO_GLOBS
    floor, repos = settings()
    if floor is not None:
        FLOOR_GIB = CACHE_BELOW_GIB = ALERT_BELOW_GIB = floor
        URGENT_BELOW_GIB = min(URGENT_BELOW_GIB, floor)
    if repos is not None:
        REPO_GLOBS = repos


def take_lock():
    """The open lock file, or None when another run holds it."""
    import fcntl
    if DRY:
        return open(os.devnull, "w")  # a preview changes nothing, so it needs no lock
    os.makedirs(STATE, exist_ok=True)
    lock = open(os.path.join(STATE, ".lock"), "w")
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)  # one run at a time
    except OSError:
        return None
    return lock


def main():
    stale = STALE_HOURS
    parser = argparse.ArgumentParser(description="Keep this Mac's disk from filling up.", allow_abbrev=False)
    parser.add_argument("--delete", action="store_true", help="remove things; without it, only say what would go")
    parser.add_argument("--dry-run", action="store_true", help="only say what would go, even with --delete")
    parser.add_argument("--stale-hours", type=float, default=stale, help="how long a worktree sits untouched first")
    stale = parser.parse_args().stale_hours
    if not stale >= 1:
        parser.error("--stale-hours must be 1 or more")
    try:
        apply_settings()
    except ValueError as e:
        sys.exit(f"disk guard did nothing: can't use {CONFIG}: {e}")
    lock = take_lock()
    if lock is None:
        print("another run holds the lock", flush=True)
        return
    for path in (LOG, AGENT_LOG):
        cap_log(path)
    start = gib_free()
    began = time.monotonic()
    timer = watchdog(start)
    builds_dropped = 0
    # Quick, at any free space, and before any thin, so the thin also frees what a snapshot kept of them.
    PHASE[0] = "removing apps' leftover launch copies"
    clones = prune_code_sign_clones()
    leftovers = prune_temp_leftovers()
    PHASE[0] = "removing dead Claude Code sessions' temp folders"
    claude_tmp = prune_claude_tmp(days=CLAUDE_TMP_LOW_DAYS if gib_free() < FLOOR_GIB else CLAUDE_TMP_DAYS)
    if gib_free() < FLOOR_GIB:   # after any thin, so space it freed keeps young worktrees (land review 1)
        stale = min(stale, LOW_STALE_HOURS)
    PHASE[0] = "capping tsx's cache"
    tsx_entries = cap_tsx_cache()
    PHASE[0] = "removing stale agent worktrees"
    removed = prune_agent_worktrees(stale)
    if gib_free() < CACHE_BELOW_GIB:
        PHASE[0] = "clearing caches"
        b = gib_free()
        clear_caches()
        log("cleared_caches", freed_gib=round(gib_free() - b, 2))
    if gib_free() < FLOOR_GIB:
        PHASE[0] = "dropping idle worktree builds"
        prune_device_support()
        builds_dropped += drop_idle_worktree_builds()
    PHASE[0] = "writing the status"
    end = gib_free()
    problems = problem_list(end)
    status = {"t": time.strftime("%Y-%m-%dT%H:%M:%S"), "ts": round(time.time()), "finished_ts": round(time.time()),
              "free_gib": round(end, 1),
              "start_gib": round(start, 1), "floor_gib": FLOOR_GIB, "worktrees_removed": removed,
              "builds_dropped": builds_dropped, "tsx_cache_entries": tsx_entries, "launch_copies_removed": clones,
              "temp_leftovers_removed": leftovers,
              "claude_tmp_removed": claude_tmp,
              "low": end < ALERT_BELOW_GIB, "problems": problems, "dry": DRY}
    if not DRY:
        write_status(status)
    log("run", **status)


if __name__ == "__main__":
    main()
