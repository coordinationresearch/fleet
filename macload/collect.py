#!/usr/bin/python3
"""One Mac's load, swap, top CPU groups, booted simulators, and project locks,
printed as JSON. Machine-wide: everything project-specific is in PROJECTS.

The same file serves both Macs. On Laptop the menu runs it in process. For
the worker it pipes the file over ssh, so nothing is installed there:

    ssh ember /usr/bin/python3 - --macmon < collect.py

With no action it only reads. `--macmon` also samples /opt/homebrew/bin/macmon
(CPU %, temperature, watts, RAM) in parallel and adds it as "macmon", plus
"readings", "energy_groups" and "watchdog" for Fleet's Macs item (see
"readings for Fleet's Macs item" below). Two
actions change things, and the menu runs them only when the user clicks:

    collect.py stop PID START      SIGTERM a worktree test runner and its tree
    collect.py sim-shutdown UDID   shut down one simulator ("all" for every one)
    collect.py fans MODE           set the fans' mode (follow, pinned or auto)
    collect.py powermode MODE [SOURCE]   set the power mode (low, auto or high) for battery or charger,
                                   the current source when left out, through fleet-powermode
    collect.py speedtest           run networkQuality once (about 1 GB) and keep the result

nice.py imports this file for the process table and the exempt rules.
Written for /usr/bin/python3 (3.9), so no newer syntax.
"""
import contextlib
import ctypes
import json
import os
import fcntl
import re
import shutil
import signal
import subprocess
import sys
import time

HOME = os.path.expanduser("~")
# mac-load's folder, relative to home: the source the sampler, heavy and the hooks run from.
MACLOAD_REL = ".local/share/fleet/mac-load"
ME = os.getuid()
TOP_GROUPS = 8

# ---------------------------------------------------------------- projects
# Everything project-specific. Adding a project is one entry; every key but
# "name" is optional.
#   repo_dirs   folder names its checkouts and worktrees use, for menu labels
#   priority    (label, command regex): these commands get the CPU first. The
#               watchdog never renices them, their ancestors, or anything
#               under them, and the menu offers no Stop for their trees.
#   background  (label, command regex): started by a priority command but
#               background work all the same. The exempt tree stops there.
#   temp_trees  (label, path regex with one group): copies of the repo outside
#               a worktree, treated as one for grouping, renice, and Stop.
#   tests       command regexes that count as test runners, beside the
#               generic ones (vitest, Playwright, *.test.*, "test").
#   apps        app bundles the watchdog never renices, wherever they live.
#   locks       (label, holder JSON {"pid", "phase"}, regex for the processes
#               waiting on it): shown in the menu with the holder's phase.
PROJECTS = []
# Machine-wide: (label, path) never reniced or stopped, and grouped under label.
NEVER_PATHS = []
SHARED_RUNTIMES = re.compile(r"(?!)")
# ParaDev moved ~/.superset to ~/.paradev on 2026-11-05 (a symlink keeps the
# old name), so processes show either path.
WORKTREE_DIRS = ["/.superset/worktrees/", "/.paradev/worktrees/", "/.claude/worktrees/", "/.scratch/worktrees/"]

# ---------------------------------------------------------------- kernel reads

_libc = ctypes.CDLL("/usr/lib/libSystem.B.dylib", use_errno=True)
_libc.proc_pidpath.argtypes = [ctypes.c_int, ctypes.c_void_p, ctypes.c_uint32]
_libc.proc_pidinfo.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_uint64, ctypes.c_void_p, ctypes.c_int]
_libc.sysctl.argtypes = [ctypes.POINTER(ctypes.c_int), ctypes.c_uint, ctypes.c_void_p,
                         ctypes.POINTER(ctypes.c_size_t), ctypes.c_void_p, ctypes.c_size_t]
_libc.sysctlbyname.argtypes = [ctypes.c_char_p, ctypes.c_void_p, ctypes.POINTER(ctypes.c_size_t),
                               ctypes.c_void_p, ctypes.c_size_t]

PROC_PIDTBSDINFO = 3          # struct proc_bsdinfo, 136 bytes
PROC_PIDVNODEPATHINFO = 9     # struct proc_vnodepathinfo, 2352 bytes; cwd path at offset 152
_path_buf = ctypes.create_string_buffer(4096)
_vnode_buf = ctypes.create_string_buffer(2352)
_bsd_buf = ctypes.create_string_buffer(136)


def _argmax():
    val = ctypes.c_int(0)
    size = ctypes.c_size_t(ctypes.sizeof(val))
    mib = (ctypes.c_int * 2)(1, 8)  # CTL_KERN, KERN_ARGMAX
    if _libc.sysctl(mib, 2, ctypes.byref(val), ctypes.byref(size), None, 0) != 0:
        return 1 << 20
    return val.value


_ARGMAX = _argmax()
_args_buf = ctypes.create_string_buffer(_ARGMAX)


def exe_path(pid):
    n = _libc.proc_pidpath(pid, _path_buf, 4096)
    return _path_buf.raw[:n].decode("utf-8", "replace") if n > 0 else ""


def _procargs(pid):
    """(argc, strings) from KERN_PROCARGS2: argv, then the environment, then an empty string. (0, []) for processes
    of other users."""
    mib = (ctypes.c_int * 3)(1, 49, pid)  # CTL_KERN, KERN_PROCARGS2
    size = ctypes.c_size_t(_ARGMAX)
    if _libc.sysctl(mib, 3, _args_buf, ctypes.byref(size), None, 0) != 0 or size.value < 4:
        return 0, []
    raw = ctypes.string_at(_args_buf, size.value)
    argc = int.from_bytes(raw[:4], "little")
    rest = raw[4:]
    end = rest.find(b"\0")  # the exec path, then NUL padding
    if end < 0:
        return 0, []
    i = end
    while i < len(rest) and rest[i] == 0:
        i += 1
    return argc, rest[i:].split(b"\0")


def proc_args(pid):
    """argv from KERN_PROCARGS2. Empty for processes of other users."""
    argc, parts = _procargs(pid)
    return [p.decode("utf-8", "replace") for p in parts[:argc]]




def proc_cwd(pid):
    n = _libc.proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, _vnode_buf, 2352)
    if n < 2352:
        return ""
    return _vnode_buf.raw[152:152 + 1024].split(b"\0", 1)[0].decode("utf-8", "replace")


def proc_start(pid):
    """Start time in microseconds since epoch, or 0. Identifies a pid across reuse."""
    n = _libc.proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, _bsd_buf, 136)
    if n < 136:
        return 0
    raw = _bsd_buf.raw
    return int.from_bytes(raw[120:128], "little") * 1000000 + int.from_bytes(raw[128:136], "little")


def proc_parent(pid):
    """The process's parent pid, or 0 when it can't be read."""
    n = _libc.proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, _bsd_buf, 136)
    return int.from_bytes(_bsd_buf.raw[16:20], "little") if n >= 136 else 0


SAMPLE_DIR = os.path.join(HOME, MACLOAD_REL, "logs/load")  # sample.py's minute records
SAMPLE_SLACK = 150  # seconds a record may sit from the moment it stands for


def swap_growth(used, now=None, folder=SAMPLE_DIR):
    """{"swap_5m", "swap_15m"}: swap used now (bytes) less what sample.py logged 5 and 15 minutes ago, each
    None without a record within SAMPLE_SLACK of that moment. Reads the end of today's and yesterday's logs."""
    now = time.time() if now is None else now
    recs = []
    for day in (now - 86400, now):
        path = os.path.join(folder, time.strftime("%Y-%m-%d", time.localtime(day)) + ".jsonl")
        try:
            with open(path, "rb") as f:
                f.seek(0, 2)
                f.seek(max(0, f.tell() - 65536))
                lines = f.read().decode(errors="replace").splitlines()[1:]
        except OSError:
            continue
        for line in lines:
            try:
                r = json.loads(line)
                if r.get("swap_gb") is not None:
                    recs.append((float(r["ts"]), float(r["swap_gb"])))
            except (ValueError, KeyError, TypeError, AttributeError):
                pass
    out = {}
    for key, secs in (("swap_5m", 300), ("swap_15m", 900)):
        near = min(recs, key=lambda r: abs(r[0] - (now - secs)), default=None)
        out[key] = (int(used - near[1] * GIB) if used is not None and near and abs(near[0] - (now - secs)) <= SAMPLE_SLACK
                    else None)
    return out


def swap_usage():
    buf = ctypes.create_string_buffer(32)  # struct xsw_usage: total, avail, used (uint64), ...
    size = ctypes.c_size_t(32)
    if _libc.sysctlbyname(b"vm.swapusage", buf, ctypes.byref(size), None, 0) != 0:
        return None
    raw = buf.raw
    return {"total": int.from_bytes(raw[0:8], "little"), "used": int.from_bytes(raw[16:24], "little")}



_libc.proc_pid_rusage.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_void_p]
_rusage_buf = ctypes.create_string_buffer(256)  # struct rusage_info_v2 is 160 bytes


def footprint(pid):
    """The process's physical footprint in bytes, compressed and swapped pages included, as Activity Monitor's
    Memory column counts it; None when it can't be read. ps's RSS leaves those out: on 2026-11-23 a typecheck
    showed 1 GB of RSS and a 4.8 GB footprint on a swapping Laptop."""
    if _libc.proc_pid_rusage(pid, 2, _rusage_buf) != 0:  # RUSAGE_INFO_V2
        return None
    return int.from_bytes(_rusage_buf.raw[72:80], "little")  # ri_phys_footprint, after the uuid and 7 counters


def pressure():
    """macOS's memory pressure level: 1 normal, 2 warning, 4 critical; None when unread."""
    val, size = ctypes.c_int(0), ctypes.c_size_t(4)
    if _libc.sysctlbyname(b"kern.memorystatus_vm_pressure_level", ctypes.byref(val), ctypes.byref(size), None, 0) != 0:
        return None
    return val.value


PLACEMENT_LOG = os.path.expanduser("~/.local/state/mac-load/placements.jsonl")  # heavy's log_placement


def placements(now=None, path=PLACEMENT_LOG, window=3600):
    """The last hour of runs this Mac's heavy placed: how many ran here, went to the other Mac, or were refused to
    the cloud lane, with the Linux checks (heavy's cloud_check) among the first two counted apart, and the Linux
    checks that ran here, newest first, at most 5. None when heavy has logged nothing."""
    now = time.time() if now is None else now
    try:
        with open(path, "rb") as f:
            f.seek(0, 2)
            f.seek(max(0, f.tell() - 400_000))
            lines = f.read().decode("utf-8", "replace").splitlines()
    except OSError:
        return None
    out = {"here": 0, "there": 0, "cloud": 0, "here_linux": 0, "there_linux": 0, "linux_here": []}
    for line in lines:
        try:
            e = json.loads(line)
            if now - e["t"] > window or e.get("where") not in ("here", "there", "cloud"):
                continue
        except (ValueError, KeyError, TypeError):
            continue
        out[e["where"]] += 1
        if e.get("linux") and e["where"] != "cloud":
            out[e["where"] + "_linux"] += 1
            if e["where"] == "here":
                out["linux_here"].insert(0, {"cmd": e.get("cmd", ""), "project": e.get("project"),
                                             "peak_mb": e.get("peak_mb"), "t": e["t"]})
    out["linux_here"] = out["linux_here"][:5]
    return out


# ---------------------------------------------------------------- disk, battery, heavy

HEAVY_SLOTS = os.path.expanduser("~/.local/state/mac-load/heavy-slots")  # heavy's slot locks (hostload.SLOT_DIR); each holds its heavy pid


def disk_free():
    """{"free", "total"} in bytes for the data volume, or None."""
    for path in ("/System/Volumes/Data", "/"):
        try:
            u = shutil.disk_usage(path)
            return {"free": u.free, "total": u.total}
        except OSError:
            continue
    return None


def parse_pmset(text):
    """{"pct", "ac"} from `pmset -g batt`, or None on a Mac without a battery."""
    m = re.search(r"(\d+)%;", text)
    if not m:
        return None
    return {"pct": int(m.group(1)), "ac": "'AC Power'" in text}


def battery():
    try:
        out = subprocess.run(["/usr/bin/pmset", "-g", "batt"], stdout=subprocess.PIPE,
                             stderr=subprocess.DEVNULL, timeout=2, check=False).stdout.decode(errors="replace")
    except (OSError, subprocess.TimeoutExpired):
        return None
    return parse_pmset(out)


def heavy_command(args):
    """What heavy runs: the words after its "--", basenamed."""
    words = args.split()
    if "--" in words:
        words = words[words.index("--") + 1:]
    words = [os.path.basename(w) if w.startswith("/") else w for w in words]
    if len(words) > 2 and words[0] in ("sh", "bash", "zsh") and words[1] in ("-c", "-lc"):
        words = words[2:]
    text = " ".join(words)
    return text if len(text) <= 60 else text[:57] + "..."


def heavy_jobs(table, folder=HEAVY_SLOTS):
    """The heavy jobs holding a slot on this Mac: [{"slot", "pid", "cmd", "where", "secs"}]."""
    jobs = []
    try:
        names = sorted(os.listdir(folder))
    except OSError:
        return jobs
    now = time.time()
    for name in names:
        m = re.fullmatch(r"slot(\d+)\.lock", name)
        if not m:
            continue
        path = os.path.join(folder, name)
        try:
            fd = os.open(path, os.O_RDONLY)
        except OSError:
            continue
        try:
            try:
                fcntl.flock(fd, fcntl.LOCK_SH | fcntl.LOCK_NB)
                fcntl.flock(fd, fcntl.LOCK_UN)
                continue  # free
            except OSError:
                pass
            raw = os.read(fd, 32).decode(errors="replace").strip()
        finally:
            os.close(fd)
        pid = int(raw) if raw.isdigit() else 0
        p = table.get(pid)
        args = (p.args if p else "") or " ".join(proc_args(pid)) if pid else ""
        loc = location(args) or (location(p.cwd) if p else None)
        start = proc_start(pid) / 1e6 if pid else 0
        jobs.append({"slot": int(m.group(1)), "pid": pid, "cmd": heavy_command(args) if args else "?",
                     "where": loc[1] if loc else "", "secs": int(now - start) if start else None})
    return jobs


def load_hostload():
    """hostload, which sits beside this file in the installed copy (install.sh) and in MACLOAD_REL, where it is when
    this file arrives over ssh on stdin. Raises ImportError on a Mac without it."""
    for folder in (os.path.dirname(os.path.realpath(__file__)) if "__file__" in globals() else "",
                   os.path.join(HOME, MACLOAD_REL)):
        if folder and os.path.isfile(os.path.join(folder, "hostload.py")) and folder not in sys.path:
            sys.path.insert(0, folder)
    import hostload
    return hostload


def untracked_jobs():
    """Builds and test runs that hold no heavy slot (hostload.untracked_jobs), or [] without hostload. From the shared
    process table builds_state() reads too, so the two cost one ps."""
    try:
        return load_hostload().process_table()["untracked"]
    except Exception:  # noqa: BLE001 - the menu still shows heavy's own jobs
        return []


def builds_state():
    """hostload.builds_state(), or None without it or on an error, which the Macs item shows as unknown."""
    try:
        return load_hostload().builds_state()
    except Exception:  # noqa: BLE001 - the rest of the reading still counts
        return None


# ---------------------------------------------------------------- process table

class Proc(object):
    __slots__ = ("pid", "ppid", "uid", "nice", "cpu", "rss", "_exe", "_args", "_cwd")

    def __init__(self, pid, ppid, uid, nice, cpu, rss):
        self.pid, self.ppid, self.uid, self.nice, self.cpu, self.rss = pid, ppid, uid, nice, cpu, rss
        self._exe = self._args = self._cwd = None

    @property
    def exe(self):
        if self._exe is None:
            self._exe = exe_path(self.pid)
        return self._exe

    @property
    def base(self):
        return os.path.basename(self.exe) if self.exe else ""

    @property
    def args(self):
        """argv joined with spaces; only read for your own processes."""
        if self._args is None:
            self._args = " ".join(proc_args(self.pid)) if self.uid == ME else ""
        return self._args

    @property
    def cwd(self):
        if self._cwd is None:
            self._cwd = proc_cwd(self.pid) if self.uid == ME else ""
        return self._cwd


# 30, not 5: at a load of 300 to 400 on Forge a whole ps took over 5 s, so nice.py's tick, and memguard
# inside it, died on TimeoutExpired 33 times while swap filled to 12.5 of 13.3 GB: blind exactly when it was needed.
# A tick runs every 15 s and launchd never overlaps one, and the load cap's dead-man counts in minutes, so 30 s costs
# nothing there.
PS_TIMEOUT_S = 30


def process_table():
    """{pid: Proc} from one ps. A ps that hangs is killed after PS_TIMEOUT_S and raises subprocess.TimeoutExpired:
    an empty table would read as every process gone."""
    out = subprocess.run(["/bin/ps", "-axo", "pid=,ppid=,uid=,nice=,pcpu=,rss="], stdout=subprocess.PIPE,
                         stderr=subprocess.DEVNULL, check=False, timeout=PS_TIMEOUT_S).stdout
    table = {}
    for line in out.decode().splitlines():
        f = line.split()
        if len(f) != 6:
            continue
        try:
            nice = int(f[3])
        except ValueError:  # ps prints letters for some kernel threads
            nice = 0
        p = Proc(int(f[0]), int(f[1]), int(f[2]), nice, float(f[4]), int(f[5]))
        table[p.pid] = p
    return table


def children_map(table):
    kids = {}
    for p in table.values():
        kids.setdefault(p.ppid, []).append(p.pid)
    return kids


def ancestors(table, pid):
    """pid's parent chain, nearest first, stopping before launchd."""
    seen = []
    p = table.get(pid)
    while p is not None and p.ppid > 1 and p.ppid not in seen and len(seen) < 64:
        seen.append(p.ppid)
        p = table.get(p.ppid)
    return seen


def descendants(table, kids, pid):
    out, stack = [], list(kids.get(pid, []))
    while stack:
        c = stack.pop()
        if c in out or c == pid:
            continue
        out.append(c)
        stack.extend(kids.get(c, []))
    return out



# ---------------------------------------------------------------- rules built from PROJECTS

def _command_re(rx):
    """A script named as a whole word in a command line, with any path before it."""
    return re.compile(r"(?:^|\s)(?:\S*/)?(?:%s)(?:\s|$)" % rx)


PRIORITY = [(pr["name"], label, _command_re(rx)) for pr in PROJECTS for label, rx in pr.get("priority", [])]
# The same scripts without _command_re's whole-word test. A command with none of these can't match PRIORITY, and they
# search this Mac's command lines about 30 times faster.
PRIORITY_NAMES = [re.compile(rx) for pr in PROJECTS for _, rx in pr.get("priority", [])]
BACKGROUND = [(pr["name"], label, re.compile(rx)) for pr in PROJECTS for label, rx in pr.get("background", [])]
TEMP_TREES = [(pr["name"], label, re.compile(rx)) for pr in PROJECTS for label, rx in pr.get("temp_trees", [])]
REPO_NAMES = dict((d, pr["name"]) for pr in PROJECTS for d in pr.get("repo_dirs", []))
PROTECTED_APPS = ["/%s/Contents/MacOS/" % a for pr in PROJECTS for a in pr.get("apps", [])]
LOCKS = [(pr["name"], label, os.path.expanduser(path), re.compile(rx))
         for pr in PROJECTS for label, path, rx in pr.get("locks", [])]
_TEST_RE = re.compile("|".join([r"vitest", r"playwright", r"\.test\.", r"(?:^|[\s:/])tests?(?:[\s:]|$)"]
                               + [rx for pr in PROJECTS for rx in pr.get("tests", [])]
                               + [rx for pr in PROJECTS for _, rx in pr.get("background", [])]))


def priority_match(args):
    if not any(rx.search(args) for rx in PRIORITY_NAMES):
        return None
    if any(rx.search(args) for _, _, rx in BACKGROUND):
        return None
    for name, label, rx in PRIORITY:
        if rx.search(args):
            return name, label
    return None


def background_match(args):
    for name, label, rx in BACKGROUND:
        if rx.search(args):
            return name, label
    return None


# heavy's copies of a checkout on another Mac (projects.py): the project's folder, then the worktree's.
_OFFLOAD = re.compile(r"/Library/Caches/mac-load/offload(?:\.noindex)?/([^/\s]+)/([^/\s]+)")

_BUILD_PROJECT = re.compile(r"\s-(?:project|workspace)\s+(\S+)")


def xcode_label(label, p):
    """An xcodebuild's label with the folder of the project it builds, else the one it runs in. The pattern matches any
    project's build, and until 2026-12-29 the report named them all after the project that listed it."""
    project = _BUILD_PROJECT.search(p.args or "")
    for text in (project and os.path.normpath(os.path.join(p.cwd or "/", project.group(1))), p.cwd):
        loc = (location(text) or (None, None))[1]
        if loc:
            return "%s (%s)" % (label, loc)
    return label


def in_worktree(text):
    return (any(d in text for d in WORKTREE_DIRS) or any(rx.search(text) for _, _, rx in TEMP_TREES)
            or _OFFLOAD.search(text) is not None)


def exempt_pids(table, kids=None, keep=None):
    """Pids the watchdog and the Stop action never touch: priority commands,
    their ancestors, and their descendants down to a background boundary.
    keep((project, label)) -> bool narrows which priority commands count (memguard's runaways)."""
    if kids is None:
        kids = children_map(table)
    roots = [p.pid for p in table.values() if p.uid == ME and p.args and (m := priority_match(p.args))
             and (keep is None or keep(m))]
    exempt = set(roots)
    for r in roots:
        exempt.update(ancestors(table, r))
    stack = list(roots)
    while stack:
        for c in kids.get(stack.pop(), []):
            cp = table.get(c)
            if c in exempt or cp is None:
                continue
            if background_match(cp.args):
                continue  # e.g. Notes's detached deploy suite stays background work
            exempt.add(c)
            stack.append(c)
    return exempt


_SUPERSET_WT = re.compile(r"/\.(?:superset|paradev)/worktrees/([^/\s]+)/([^/\s]+)")
_CLAUDE_WT = re.compile(r"/(?:([^/\s]+)/)?([^/\s]+)/\.claude/worktrees/([^/\s]+)")
_SCRATCH_WT = re.compile(r"/((?:[^/\s]+/)?([^/\s]+))/\.scratch/worktrees/([^/\s]+)")
_MAIN_CHECKOUT = re.compile(r"/Desktop/Repos/([^/\s]+)")


def short_ws(ws):
    ws = re.sub(r"-[0-9a-f]{8}$", "", ws)          # Paradev workspace hash
    m = re.match(r"(agent-[0-9a-f]{6})[0-9a-f]+$", ws)  # Claude agent worktree id
    return m.group(1) if m else ws


def location(text):
    """(key, label) for the first worktree, temp tree, or checkout path in text.
    Keys starting wt: or tmp: are worktrees; repo: is a main checkout."""
    if not text:
        return None
    m = _SCRATCH_WT.search(text)  # first: it can be inside another worktree
    if m:
        return ("wt:%s/.scratch/%s" % m.group(1, 3), "%s %s" % (REPO_NAMES.get(m.group(2), short_ws(m.group(2))), m.group(3)))
    m = _SUPERSET_WT.search(text)
    if m:
        repo = REPO_NAMES.get(m.group(1), m.group(1))
        return ("wt:%s/%s" % (m.group(1), m.group(2)), "%s %s" % (repo, short_ws(m.group(2))))
    m = _CLAUDE_WT.search(text)
    if m:
        repo = REPO_NAMES.get(m.group(2)) or REPO_NAMES.get(m.group(1) or "") or m.group(2)
        return ("wt:%s/%s" % (m.group(2), m.group(3)), "%s %s" % (repo, short_ws(m.group(3))))
    for name, label, rx in TEMP_TREES:
        m = rx.search(text)
        if m:
            tag = m.group(1) if m.groups() else ""
            return ("tmp:%s:%s:%s" % (name, label, tag), "%s %s %s" % (name, label, tag[:8]))
    m = _OFFLOAD.search(text)
    if m:
        return ("tmp:offload:%s/%s" % m.groups(), "%s/%s" % m.groups())
    m = _MAIN_CHECKOUT.search(text)
    if m:
        return ("repo:" + m.group(1), "%s main checkout" % REPO_NAMES.get(m.group(1), m.group(1)))
    return None


SWIFT_TOOLS = {"swift-frontend", "swift-build", "xcodebuild", "swift-plugin-server", "clang", "ld",
               "swift-test", "swift-driver", "SWBBuildService", "XCBBuildService", "swift-autolink-extract"}
RUNNER_BASES = {"node", "npm", "npx", "tsx", "vitest", "bun", "pnpm", "yarn"}
GENERIC_BASES = RUNNER_BASES | SWIFT_TOOLS | {"sh", "zsh", "bash", "python3", "Python", "python", "make",
                                              "esbuild", "git", "tee", "caffeinate"}


def is_electron(p):
    return p.base.startswith("Electron")


def is_claude(p):
    # Claude only: is_codex() below finds Codex.
    return p.base == "claude" or "/.local/share/claude/versions/" in p.exe


def is_codex(p):
    """Codex itself, the program it runs commands from, or the script that started it (ParaDev's wrapper, npm's launcher)."""
    if p.base in ("codex", "codex-code-mode-host"):
        return True
    if p.base not in ("", "bash", "zsh", "sh", "node"):
        return False
    words = p.args.split(None, 2)
    if not p.base:  # Once an update replaces a program, macOS gives no path for the ones still running it.
        return bool(words) and os.path.basename(words[0]) in ("codex", "codex-code-mode-host")
    return len(words) > 1 and words[1].endswith(("/bin/codex", "/bin/codex.js"))


def never_label(p):
    """The NEVER_PATHS label a process falls under, or None."""
    exe = SHARED_RUNTIMES.sub("", p.exe)
    args = SHARED_RUNTIMES.sub("", p.args)
    for label, marker in NEVER_PATHS:
        if marker in exe or (p.uid == ME and (marker in args or (p.cwd + "/").find(marker) >= 0)):
            return label
    return None


def is_never(p):
    return never_label(p) is not None


def is_simulator(p):
    return "/CoreSimulator/" in p.exe or ".simruntime/" in p.exe


def is_test_runner(p):
    return is_electron(p) or (p.base in RUNNER_BASES and bool(_TEST_RE.search(p.args)))


_APP_RE = re.compile(r"^(?:/System)?/Applications/(?:[^/]+/)*?([^/]+)\.app/")
APP_NAMES = {"Superset": "Paradev"}


# ---------------------------------------------------------------- grouping for the menu

_SIM_DEVICE = re.compile(r"/CoreSimulator/Devices/([0-9A-F-]{36})/")
STICKY = ("prio:", "bg:", "sim:", "never:")


class Grouper(object):
    def __init__(self, table):
        self.table = table
        self.memo = {}

    def group(self, pid):
        if pid in self.memo:
            return self.memo[pid]
        self.memo[pid] = ("proc:?", "?")  # cycle guard
        p = self.table.get(pid)
        parent = self.table.get(p.ppid) if p is not None and p.ppid > 1 else None
        g = self._marker(p) if p is not None else None
        if g is None and parent is not None:
            # A priority, background, or simulator tree keeps its name all the
            # way down, even where a compiler's arguments name a checkout.
            pg = self.group(p.ppid)
            if pg[0].startswith(STICKY):
                g = pg
        if g is None and p is not None:
            g = self._own(p)
        if g is None:
            if parent is not None:
                g = self.group(p.ppid)
            else:
                name = (p.base if p is not None else "") or "pid %d" % pid
                g = ("proc:" + name, name)
        self.memo[pid] = g
        return g

    def _marker(self, p):
        """Groups named by the process itself, before any inherited name."""
        label = never_label(p)
        if label:
            return ("never:" + label, label)
        if is_claude(p):
            return ("claude", "Claude Code")
        if is_codex(p):  # Before the patterns below: the wrapper's arguments hold the prompt.
            return ("codex", "Codex")
        if p.uid == ME and p.base in GENERIC_BASES and p.args:
            m = background_match(p.args)
            if m:
                if m[1] == "Xcode build":
                    return ("bg:%d" % p.pid, xcode_label(m[1], p))
                loc = location(p.args) or location(p.cwd)
                return ("bg:%d" % p.pid, "%s %s%s" % (m[0], m[1], " (%s)" % loc[1] if loc else ""))
            m = priority_match(p.args)
            if m:
                return ("prio:%s:%s" % m, "%s %s" % m)
        return None

    def _own(self, p):
        exe = p.exe
        if is_simulator(p):
            m = _SIM_DEVICE.search(exe) or _SIM_DEVICE.search(p.args)
            if m:
                return ("sim:" + m.group(1), "Simulator " + m.group(1)[:8])
            for a in ancestors(self.table, p.pid):
                m = _SIM_DEVICE.search(self.table[a].args)
                if m:
                    return ("sim:" + m.group(1), "Simulator " + m.group(1)[:8])
            return ("sim:services", "Simulator services")
        loc = location(exe)
        if loc and loc[0].startswith(("wt:", "tmp:")):
            return loc
        m = _APP_RE.match(exe)
        if m and "/Xcode.app/Contents/Developer/" not in exe and "/Xcode.app/Contents/SharedFrameworks/" not in exe:
            name = APP_NAMES.get(m.group(1), m.group(1))
            return ("app:" + name, name)
        if p.uid == ME and (p.base in GENERIC_BASES or is_electron(p)):
            loc = location(p.args) or location(p.cwd)
            if loc:
                return loc
        return None


_KIND_MARKERS = [("vitest", "vitest"), ("ui-check", "UI check"), ("ui:", "UI check"), ("check-jumps", "UI check"),
                 ("tsc", "tsc"), ("convex", "convex"), ("playwright", "Playwright")]


def kind(p):
    if is_electron(p):
        return "Electron"
    if p.base in SWIFT_TOOLS:
        return "Swift build"
    if p.base in RUNNER_BASES:
        a = p.args
        m = background_match(a)
        if m:
            return m[1]
        for marker, name in _KIND_MARKERS:
            if marker in a:
                return name
        return "node"
    return p.base or "?"


def group_label(base_label, members):
    by_kind = {}
    for p in members:
        k = kind(p)
        by_kind[k] = by_kind.get(k, 0.0) + p.cpu
    kinds = set(by_kind)
    total = sum(by_kind.values()) or 1.0
    if "Electron" in kinds:
        main = "Electron UI checks" if "UI check" in kinds else "Electron tests"
        by_kind.pop("UI check", None)
        by_kind[main] = by_kind.pop("Electron")
    top = [k for k, v in sorted(by_kind.items(), key=lambda kv: -kv[1]) if v >= 0.1 * total][:2]
    return "%s: %s" % (base_label, ", ".join(top)) if top else base_label


def short_command(p, width=60):
    words = p.args.split()
    if not words:
        return p.base
    words[0] = os.path.basename(words[0])
    words = [os.path.basename(w) if w.startswith("/") and len(w) > 30 else w for w in words]
    text = " ".join(words)
    return text if len(text) <= width else text[:width - 3] + "..."


def stop_refusal(table, kids, p, exempt):
    """Why the Stop action must not touch p's tree, or None if it may."""
    if p.uid != ME:
        return "not your process"
    if not (p.base in RUNNER_BASES or is_electron(p)):
        return "not a node or Electron process"
    if not in_worktree(p.exe + " " + p.args + " " + p.cwd):
        return "not inside a worktree"
    tree = [p.pid] + descendants(table, kids, p.pid)
    procs = [table[t] for t in tree if t in table]
    if any(t in exempt for t in tree):
        return "a priority command (release, deploy) is in or above its tree"
    if any(is_never(q) or is_claude(q) or is_codex(q) for q in procs):
        return "Claude Code, Codex or a never-touch path is in its tree"
    if not is_test_runner(p):
        return "its top process is not a test command"  # e.g. a landing that runs tests on the way
    return None


def stop_targets(table, kids, members, exempt):
    """Test runner trees in a worktree group the user may stop: the topmost
    node or Electron process of each tree, with its CPU and process count."""
    member_pids = set(p.pid for p in members)
    out = []
    for p in members:
        parent = table.get(p.ppid)
        if parent is not None and parent.pid in member_pids and (parent.base in RUNNER_BASES or is_electron(parent)):
            continue
        if stop_refusal(table, kids, p, exempt):
            continue
        tree = [p.pid] + descendants(table, kids, p.pid)
        cpu = sum(table[t].cpu for t in tree if t in table)
        out.append({"pid": p.pid, "start": proc_start(p.pid), "cpu": round(cpu, 1), "procs": len(tree),
                    "desc": short_command(p)})
    out.sort(key=lambda t: -t["cpu"])
    return [t for t in out if t["cpu"] >= 5.0][:3]


# ---------------------------------------------------------------- collection

def booted_simulators(table):
    """Booted simulators from their launchd_sim processes and each device's
    plist. simctl takes 1-3 s under load; this takes milliseconds."""
    import plistlib
    devices = os.path.join(HOME, "Library/Developer/CoreSimulator/Devices")
    sims, seen = [], set()
    for p in table.values():
        if p.uid != ME or p.base != "launchd_sim":
            continue
        m = _SIM_DEVICE.search(p.args)
        if not m or m.group(1) in seen:
            continue
        udid = m.group(1)
        seen.add(udid)
        name, rt = udid[:8], "?"
        try:
            with open(os.path.join(devices, udid, "device.plist"), "rb") as f:
                d = plistlib.load(f)
            name = d.get("name", name)
            rt = d.get("runtime", "?").rsplit(".", 1)[-1]  # iOS-27-0
            rt = re.sub(r"^([A-Za-z]+)-(\d+)-(\d+)$", r"\1 \2.\3", rt)
        except (OSError, ValueError):
            pass
        sims.append({"udid": udid, "name": name, "runtime": rt, "pid": p.pid})
    sims.sort(key=lambda x: x["name"])
    return sims


def pid_alive(pid, table):
    if pid in table:
        return True
    try:
        os.kill(pid, 0)
        return True
    except PermissionError:
        return True
    except OSError:
        return False


def project_locks(table):
    """Each configured lock whose folder exists on this Mac: holder and waiters."""
    out = []
    for name, label, path, waiting_re in LOCKS:
        info = {"project": name, "label": label, "holder": None, "waiting": 0}
        holder_pid = None
        try:
            with open(path) as f:
                h = json.load(f)
            holder_pid = int(h.get("pid", 0))
            info["holder"] = {"pid": holder_pid, "phase": h.get("phase", "?"),
                              "alive": pid_alive(holder_pid, table), "since": os.path.getmtime(path)}
        except FileNotFoundError:
            pass
        except Exception as e:
            info["error"] = str(e)[:120]
        for p in table.values():
            if p.uid == ME and p.pid != holder_pid and p.base in GENERIC_BASES and waiting_re.search(p.args):
                info["waiting"] += 1
        if info["holder"] or info["waiting"] or os.path.isdir(os.path.dirname(path)):
            out.append(info)
    return out


MACMON = "/opt/homebrew/bin/macmon"


def memory_groups(table, grouper, top=3):
    """The groups holding the most memory by footprint, idle processes included, since an idle session or a
    stalled typecheck holds memory without CPU: [{"label", "mb", "procs"}], largest first."""
    sums = {}
    for p in table.values():
        if p.pid == os.getpid():
            continue
        size = footprint(p.pid)
        if size is None:
            size = p.rss * 1024
        key, label = grouper.group(p.pid)
        g = sums.setdefault(key, {"label": label, "bytes": 0, "procs": 0})
        g["bytes"] += size
        g["procs"] += 1
    ranked = sorted(sums.values(), key=lambda g: -g["bytes"])[:top]
    return [{"label": g["label"], "mb": int(g["bytes"] / 1048576), "procs": g["procs"]} for g in ranked]


# ---------------------------------------------------------------- readings for Fleet's Macs item
# With --macmon, collect() also returns "readings": the CPU split and clusters, memory breakdown, GPU, sensors,
# power, disk and network, for Fleet's per-Mac sections. Counters (CPU ticks, disk bytes, network bytes,
# per-process energy) are read when collect() starts and again once macmon's 0.8 s sample is back, so every rate
# covers the same window. This file runs alone over ssh, so the thermal, power and free-memory rules below
# repeat hostload.py's (thermal_state, POWER_MAX_AGE, free_bytes); tests/test_macs.py checks they agree.

_libc.host_statistics.argtypes = [ctypes.c_uint32, ctypes.c_int, ctypes.c_void_p, ctypes.POINTER(ctypes.c_uint32)]
_libc.mach_host_self.restype = ctypes.c_uint32
_libc.notify_register_check.argtypes = [ctypes.c_char_p, ctypes.POINTER(ctypes.c_int)]
_libc.notify_get_state.argtypes = [ctypes.c_int, ctypes.POINTER(ctypes.c_uint64)]
_energy_buf = ctypes.create_string_buffer(512)  # struct rusage_info_v6 is 464 bytes
THERMAL = {0: "nominal", 1: "fair", 2: "serious", 3: "critical", 4: "critical"}  # OSThermalPressureLevel
PRESSURE = {1: "normal", 2: "warning", 4: "critical"}


def cpu_ticks():
    """(user, system, idle, nice) ticks summed over every core since boot, or None (HOST_CPU_LOAD_INFO)."""
    info = (ctypes.c_uint32 * 4)()
    count = ctypes.c_uint32(4)
    if _libc.host_statistics(_libc.mach_host_self(), 3, info, ctypes.byref(count)) != 0:
        return None
    return list(info)


def cpu_split(before, after):
    """{"user", "system", "idle"} in % of CPU time between two cpu_ticks() reads, nice counted as user; None
    when either is missing, no time passed, or a 32-bit counter wrapped."""
    if not before or not after:
        return None
    d = [b - a for a, b in zip(before, after)]
    total = sum(d)
    if total <= 0 or any(x < 0 for x in d):
        return None
    return {"user": round((d[0] + d[3]) * 100.0 / total, 1), "system": round(d[1] * 100.0 / total, 1),
            "idle": round(d[2] * 100.0 / total, 1)}


def uptime_seconds(now=None):
    buf = ctypes.create_string_buffer(16)  # struct timeval
    size = ctypes.c_size_t(16)
    if _libc.sysctlbyname(b"kern.boottime", buf, ctypes.byref(size), None, 0) != 0:
        return None
    return int((now or time.time()) - int.from_bytes(buf.raw[0:8], "little"))


_thermal_token = None  # one notify registration per process


def thermal_state():
    """macOS's thermal pressure as ProcessInfo names it: nominal, fair, serious or critical; None when unread or
    a value this code doesn't know. Same as hostload.thermal_state."""
    global _thermal_token
    if _thermal_token is None:
        token = ctypes.c_int(0)
        if _libc.notify_register_check(b"com.apple.system.thermalpressurelevel", ctypes.byref(token)) != 0:
            return None
        _thermal_token = token
    state = ctypes.c_uint64(0)
    if _libc.notify_get_state(_thermal_token, ctypes.byref(state)) != 0:
        return None
    return THERMAL.get(state.value)


def parse_smart_battery(d):
    """The power facts from ioreg's AppleSmartBattery dictionary (None on a Mac without a battery). Same as
    hostload.parse_smart_battery. adapter_deficit is the watts the system draws beyond what comes in from the
    adapter (SystemLoad less SystemPowerIn), 0 when the adapter covers it, None on battery or unread."""
    if not d:
        return {"has_battery": False, "on_battery": False, "battery_pct": None, "charging": None,
                "adapter_w": None, "adapter_name": None, "sys_in_w": None, "sys_load_w": None,
                "adapter_deficit": None}
    on_ac = bool(d.get("ExternalConnected"))
    adapter = d.get("AdapterDetails") or {}
    tele = d.get("PowerTelemetryData") or {}
    sys_in = tele.get("SystemPowerIn")
    sys_load = tele.get("SystemLoad")
    deficit = None
    if on_ac and sys_in is not None and sys_load is not None:
        deficit = round(max(0.0, (sys_load - sys_in) / 1000.0), 1)
    # A Mac Studio has the entry with BatteryInstalled false and 0%, but its power-in telemetry is live.
    present = d.get("BatteryInstalled") is not False
    return {"has_battery": present, "on_battery": present and not on_ac,
            "battery_pct": d.get("CurrentCapacity") if present else None,
            "charging": bool(d.get("IsCharging")) if present else None,
            "adapter_w": adapter.get("Watts") if on_ac else None,
            "adapter_name": adapter.get("Name") if on_ac else None,
            "sys_in_w": round(sys_in / 1000.0, 1) if sys_in is not None else None,
            "sys_load_w": round(sys_load / 1000.0, 1) if sys_load is not None else None,
            "adapter_deficit": deficit}


def smart_battery():
    """ioreg's AppleSmartBattery dictionary, {} on a Mac without one, None when ioreg fails. About 20 ms. A Mac Studio
    has the entry with BatteryInstalled false and 0%, and live PowerTelemetryData (Forge, 2026-12-16), so it's kept
    for the watts in and parse_smart_battery reads it as no battery."""
    import plistlib
    try:
        out = subprocess.run(["/usr/sbin/ioreg", "-rn", "AppleSmartBattery", "-a"], stdout=subprocess.PIPE,
                             stderr=subprocess.DEVNULL, timeout=2, check=False).stdout
    except (OSError, subprocess.TimeoutExpired):
        return None
    if not out.strip():
        return {}
    try:
        found = plistlib.loads(out)
    except Exception:  # noqa: BLE001 - a bad plist reads as unknown
        return None
    d = found[0] if isinstance(found, list) and found else {}
    return d if isinstance(d, dict) else {}


def power_state():
    d = smart_battery()
    return None if d is None else parse_smart_battery(d)


POWER_FILE = os.path.expanduser("~/.local/state/mac-load/power.json")  # nice.py's tick (hostload.power_tick)
POWER_MAX_AGE = 60.0  # same as hostload.POWER_MAX_AGE


def power_facts(path=None, now=None, live=None):
    """power_state's fields for Fleet: from nice.py's power.json while it is under POWER_MAX_AGE old, so a Fleet
    read usually runs no ioreg, else a live read (live, default power_state)."""
    try:
        with open(path or POWER_FILE) as f:
            saved = json.load(f)
        age = (time.time() if now is None else now) - saved["ts"]
        if -5 <= age <= POWER_MAX_AGE and saved.get("has_battery") is not None:
            return saved
    except (OSError, ValueError, KeyError, TypeError, AttributeError):
        pass
    return (live or power_state)()


def free_bytes(ram, used, pressure_level, swap):
    """hostload.memory's free memory: the RAM less Memory Used (app, wired and compressed), less swap beyond
    half the RAM, none at critical pressure or when used is unread. Same as hostload.free_bytes."""
    if (pressure_level or 1) >= 4 or used is None:
        return 0.0
    return max(0.0, ram - used - max(0, swap - ram / 2))


def _sysctl_int(name):
    buf = ctypes.create_string_buffer(8)
    size = ctypes.c_size_t(8)
    if _libc.sysctlbyname(name.encode(), buf, ctypes.byref(size), None, 0) != 0:
        return None
    return int.from_bytes(buf.raw[:size.value], "little")


def parse_vm_stat(text):
    """{"app", "wired", "compressed", "cached", "vm_free"} in bytes from `vm_stat`, as Activity Monitor splits
    memory: app is anonymous pages less purgeable ones, cached is file-backed plus purgeable. None when unread."""
    m = re.search(r"page size of (\d+) bytes", text)
    if not m:
        return None
    page = int(m.group(1))
    pages = dict((k.strip().strip('"'), int(v)) for k, v in re.findall(r"^([^:\n]+):\s+(\d+)\.", text, re.M))

    def get(name):
        return pages.get(name, 0) * page

    purgeable = get("Pages purgeable")
    return {"app": max(0, get("Anonymous pages") - purgeable), "wired": get("Pages wired down"),
            "compressed": get("Pages occupied by compressor"), "cached": get("File-backed pages") + purgeable,
            "vm_free": get("Pages free") + get("Pages speculative")}


def vm_stat():
    try:
        return parse_vm_stat(subprocess.run(["/usr/bin/vm_stat"], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                                            timeout=2, check=False).stdout.decode(errors="replace"))
    except (OSError, subprocess.TimeoutExpired):
        return None


def parse_netstat(text):
    """(bytes in, bytes out) summed over the en* interfaces' link rows of `netstat -ibn`. Tunnels (utun, which
    Tailscale uses) and loopback are left out, since their traffic also crosses an en interface."""
    rx = tx = 0
    found = False
    for line in text.splitlines():
        f = line.split()
        if len(f) < 10 or not f[0].startswith("en") or not f[2].startswith("<Link#"):
            continue
        try:
            # With an address the row has 11 fields; a link row with no MAC address has 10.
            ib, ob = (int(f[6]), int(f[9])) if len(f) >= 11 else (int(f[5]), int(f[8]))
        except ValueError:
            continue
        rx, tx, found = rx + ib, tx + ob, True
    return (rx, tx) if found else None


def net_bytes():
    try:
        return parse_netstat(subprocess.run(["/usr/sbin/netstat", "-ibn"], stdout=subprocess.PIPE,
                                            stderr=subprocess.DEVNULL, timeout=2, check=False).stdout.decode(
            errors="replace"))
    except (OSError, subprocess.TimeoutExpired):
        return None


BANDS = {1: "2.4", 2: "5", 3: "6"}  # CWChannelBand, in GHz
WIDTHS = {1: 20, 2: 40, 3: 80, 4: 160}  # CWChannelWidth, in MHz


def wifi_link():
    """The Wi-Fi link as CoreWLAN reads it, through the Objective-C runtime so nothing is installed: {"on": False}
    while Wi-Fi is off, {"on": True, "joined": False} with no network, else signal and noise (dBm), the link rate
    (Mbps), band (GHz), channel, width (MHz) and "default_route", whether the default route leaves through it (False
    on Ethernet, None when the route doesn't read). None with no Wi-Fi interface. About 15 ms."""
    objc = ctypes.cdll.LoadLibrary("/usr/lib/libobjc.A.dylib")
    ctypes.cdll.LoadLibrary("/System/Library/Frameworks/CoreWLAN.framework/CoreWLAN")
    objc.objc_getClass.restype = objc.sel_registerName.restype = ctypes.c_void_p
    objc.objc_getClass.argtypes = objc.sel_registerName.argtypes = [ctypes.c_char_p]
    objc.objc_autoreleasePoolPush.restype = ctypes.c_void_p
    objc.objc_autoreleasePoolPop.argtypes = [ctypes.c_void_p]

    def send(obj, sel, restype=ctypes.c_void_p):
        f = ctypes.CFUNCTYPE(restype, ctypes.c_void_p, ctypes.c_void_p)(("objc_msgSend", objc))
        return f(obj, objc.sel_registerName(sel))

    pool = objc.objc_autoreleasePoolPush()
    try:
        iface = send(send(objc.objc_getClass(b"CWWiFiClient"), b"sharedWiFiClient"), b"interface")
        if not iface:
            return None
        if not send(iface, b"powerOn", ctypes.c_bool):
            return {"on": False}
        rssi = send(iface, b"rssiValue", ctypes.c_long)
        ch = send(iface, b"wlanChannel")
        if not rssi or not ch:
            return {"on": True, "joined": False}
        name = send(send(iface, b"interfaceName"), b"UTF8String", ctypes.c_char_p)
        return {"on": True, "joined": True, "rssi": rssi, "noise": send(iface, b"noiseMeasurement", ctypes.c_long) or None,
                "tx_mbps": round(send(iface, b"transmitRate", ctypes.c_double)),
                "band": BANDS.get(send(ch, b"channelBand", ctypes.c_long)),
                "channel": send(ch, b"channelNumber", ctypes.c_long),
                "width_mhz": WIDTHS.get(send(ch, b"channelWidth", ctypes.c_long)),
                "default_route": default_route_via(name.decode() if name else None)}
    finally:
        objc.objc_autoreleasePoolPop(pool)


def default_route_via(name):
    """Whether the default route leaves through interface `name`, or None when the route doesn't read or leaves
    through a tunnel (a VPN's utun, which hides the interface under it)."""
    try:
        out = subprocess.run(["/sbin/route", "-n", "get", "default"], stdout=subprocess.PIPE,
                             stderr=subprocess.DEVNULL, timeout=2, check=False).stdout.decode(errors="replace")
    except (OSError, subprocess.TimeoutExpired):
        return None
    m = re.search(r"interface:\s*(\S+)", out)
    if not m or not name or not m.group(1).startswith("en"):
        return None
    return m.group(1) == name


SPEEDTEST = os.path.expanduser("~/.local/state/mac-load/speedtest.json")


def speedtest_result(path=None):
    """The last speed test this Mac ran (action_speedtest's file), or None."""
    try:
        with open(path or SPEEDTEST) as f:
            saved = json.load(f)
        return saved if isinstance(saved, dict) and saved.get("t") else None
    except (OSError, ValueError):
        return None


def parse_speedtest(text, now):
    """speedtest.json's dict from `networkQuality -c`'s JSON: the time, down and up in bits per second, responsiveness
    in round trips per minute, and the interface; {"t", "error"} when it doesn't read."""
    try:
        d = json.loads(text)
        down, up = d.get("dl_throughput"), d.get("ul_throughput")
        if not isinstance(down, (int, float)) or not isinstance(up, (int, float)):
            raise ValueError("no throughput in its output")
        rpm = d.get("responsiveness")
        return {"t": now, "down_bps": int(down), "up_bps": int(up),
                "rpm": int(rpm) if isinstance(rpm, (int, float)) else None, "interface": d.get("interface_name")}
    except ValueError as e:
        return {"t": now, "error": "networkQuality: %s" % (str(e)[:120] or "unreadable output")}


def mbps(bps):
    return "%d Mbps" % round(bps / 1e6) if bps >= 1e7 else "%.1f Mbps" % (bps / 1e6)


def action_speedtest(path=None):
    """Runs Apple's networkQuality once (about 20 s and 1 GB of traffic) and keeps its result for the Network
    section, failure included, so the section shows the last test's age either way."""
    now = time.time()
    try:
        r = subprocess.run(["/usr/bin/networkQuality", "-c", "-M", "40"], stdout=subprocess.PIPE,
                           stderr=subprocess.DEVNULL, timeout=60, check=False)
        result = parse_speedtest(r.stdout.decode(errors="replace"), now)
    except subprocess.TimeoutExpired:
        result = {"t": now, "error": "networkQuality timed out"}
    except OSError as e:
        return Refused("networkQuality didn't start: %s" % (e.strerror or type(e).__name__))
    path = path or SPEEDTEST
    try:
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path + ".tmp", "w") as f:
            json.dump(result, f)
        os.replace(path + ".tmp", path)
    except OSError:
        pass
    if result.get("error"):
        return Refused(result["error"])
    return "↓ %s · ↑ %s" % (mbps(result["down_bps"]), mbps(result["up_bps"]))


def parse_block_stats(plist_bytes):
    """(bytes read, bytes written) summed over every IOBlockStorageDriver, from ioreg's plist."""
    import plistlib
    try:
        drivers = plistlib.loads(plist_bytes)
    except Exception:  # noqa: BLE001
        return None
    rd = wr = 0
    for d in drivers if isinstance(drivers, list) else []:
        s = d.get("Statistics") or {}
        rd += int(s.get("Bytes (Read)") or 0)
        wr += int(s.get("Bytes (Write)") or 0)
    return rd, wr


def disk_bytes():
    try:
        out = subprocess.run(["/usr/sbin/ioreg", "-c", "IOBlockStorageDriver", "-r", "-k", "Statistics", "-a"],
                             stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=2, check=False).stdout
    except (OSError, subprocess.TimeoutExpired):
        return None
    return parse_block_stats(out) if out.strip() else None


def energy_nj(pid):
    """The process's energy since it started, in nanojoules (rusage_info_v6's ri_energy_nj), or None. Other
    users' processes (WindowServer, root daemons) read as None."""
    if _libc.proc_pid_rusage(pid, 6, _energy_buf) != 0:
        return None
    return int.from_bytes(_energy_buf.raw[336:344], "little")


def energy_watts(before, after, secs):
    """{pid: watts} from two {pid: nanojoules} reads secs apart, for pids in both."""
    if secs <= 0:
        return {}
    out = {}
    for pid, b in after.items():
        a = before.get(pid)
        if a is not None and b is not None and b >= a:
            out[pid] = (b - a) / 1e9 / secs
    return out


def rate(before, after, secs):
    """Per-second deltas of two equal-length counter tuples, or None."""
    if not before or not after or secs <= 0:
        return None
    return [max(0, b - a) / secs for a, b in zip(before, after)]


def counters():
    return {"t": time.time(), "ticks": cpu_ticks(), "net": net_bytes(), "disk": disk_bytes()}


def tiers(mm):
    """[{"label", "cores", "freq_mhz", "active", "usage"}] per CPU cluster, and the per-core list, from macmon.
    macmon 0.10 names clusters in cpu_tiers (M5: S and P, M1: E and P); older ones only have ecpu_*/pcpu_*."""
    found = mm.get("cpu_tiers")
    if not found:
        found = [{"label": label, "cores": mm.get(pre + "_cores") or [], "freq_mhz": mm.get(pre + "_freq_mhz"),
                  "active_ratio": mm.get(pre + "_active_ratio"), "scaled_ratio": (mm.get(pre + "_usage") or [0, 0])[1]}
                 for pre, label in (("ecpu", "E"), ("pcpu", "P")) if mm.get(pre + "_usage")]
    out, cores = [], []
    for t in found:
        cs = t.get("cores") or []
        out.append({"label": t.get("label"), "cores": len(cs), "freq_mhz": t.get("freq_mhz"),
                    "active": _pct(t.get("active_ratio")), "usage": _pct(t.get("scaled_ratio"))})
        cores += [{"tier": t.get("label"), "active": _pct(c.get("active_ratio")), "usage": _pct(c.get("scaled_ratio")),
                   "freq_mhz": c.get("freq_mhz")} for c in cs]
    return out, cores


def _pct(ratio):
    return None if ratio is None else round(ratio * 100.0, 1)


def _w(val):
    return None if val is None else round(val, 2)


def build_readings(mm, before, after, vm, power, thermal, load, disk, swap, pressure_level, ram, uptime, wifi=None,
                   speed=None):
    """The "readings" dict for one Mac; every input may be None and its fields read None then."""
    secs = (after or {}).get("t", 0) - (before or {}).get("t", 0)
    split = cpu_split((before or {}).get("ticks"), (after or {}).get("ticks"))
    net = rate((before or {}).get("net"), (after or {}).get("net"), secs)
    dio = rate((before or {}).get("disk"), (after or {}).get("disk"), secs)
    mm = mm or {}
    cl, cores = tiers(mm) if mm else ([], [])
    swap = swap or {}
    vm = vm or {}
    used = sum(vm.get(k, 0) for k in ("app", "wired", "compressed"))
    temp = mm.get("temp") or {}
    power = power or {}
    return {
        "window_s": round(secs, 2),
        "cpu": dict(split or {"user": None, "system": None, "idle": None},
                    usage=_pct(mm.get("cpu_usage_pct")), clusters=cl, cores=cores,
                    load=[round(x, 2) for x in load] if load else None, uptime_s=uptime),
        "memory": {"total": ram, "app": vm.get("app"), "wired": vm.get("wired"), "compressed": vm.get("compressed"),
                   "cached": vm.get("cached"), "free": max(0, ram - used) if ram and vm else None,
                   "swap_used": swap.get("used"), "swap_total": swap.get("total"),
                   "swap_5m": swap.get("swap_5m"), "swap_15m": swap.get("swap_15m"),
                   "pressure": PRESSURE.get(pressure_level) if pressure_level else None,
                   "free_gb": round(free_bytes(ram, used, pressure_level, swap.get("used") or 0) / GIB, 1)
                   if ram and vm else None},
        "gpu": {"util": _pct(mm.get("gpu_active_ratio")), "usage": _pct((mm.get("gpu_usage") or [None, None])[1]),
                "freq_mhz": mm.get("gpu_freq_mhz"), "watts": _w(mm.get("gpu_power"))},
        "sensors": {"cpu_temp": _w(temp.get("cpu_temp_avg")), "gpu_temp": _w(temp.get("gpu_temp_avg")),
                    "fans": [{"name": f.get("name"), "rpm": f.get("rpm"), "max_rpm": f.get("max_rpm")}
                             for f in mm.get("fans") or []],
                    "thermal": thermal},
        "power": {"cpu_w": _w(mm.get("cpu_power")), "gpu_w": _w(mm.get("gpu_power")), "ane_w": _w(mm.get("ane_power")),
                  "sys_w": _w(mm.get("sys_power")), "adapter_w": power.get("adapter_w"),
                  "adapter_name": power.get("adapter_name"), "sys_in_w": power.get("sys_in_w"),
                  "has_battery": power.get("has_battery"), "on_battery": power.get("on_battery"),
                  "battery_pct": power.get("battery_pct"), "charging": power.get("charging"),
                  "adapter_deficit": power.get("adapter_deficit")},
        "disk": {"free": (disk or {}).get("free"), "total": (disk or {}).get("total"),
                 "read_mbps": round(dio[0] / 1e6, 2) if dio else None,
                 "write_mbps": round(dio[1] / 1e6, 2) if dio else None},
        "network": {"down_bps": int(net[0]) if net else None, "up_bps": int(net[1]) if net else None,
                    "wifi": wifi, "speedtest": speed},
    }


GIB = 1024 ** 3
WATCHDOG = os.path.join(HOME, ".local/state/mac-load/nice-state.json")


def watchdog():
    """nice.py's last tick on this Mac, or None."""
    try:
        with open(WATCHDOG) as f:
            return json.load(f)
    except (OSError, ValueError):
        return None


REUSED = ("groups", "mem_groups", "energy_groups", "locks", "sims", "heavy", "untracked", "builds")


def collect(with_macmon=False, reuse=None):
    """One Mac's reading. with_macmon (the Macs item's reads) also samples macmon for 0.8 s and adds "macmon",
    "readings", "fans", "watchdog", "energy" per CPU group and "energy_groups". reuse, a dict of REUSED's fields
    from an earlier full reading, skips the process table, its grouping, energy and ps, and copies those fields
    instead (menu.py's `json --only` for this Mac, polled every 2 s). An error in the readings leaves
    "readings_error" and the rest of the reading."""
    t0 = time.time()
    mm = None
    if with_macmon and os.path.exists(MACMON):
        mm = subprocess.Popen([MACMON, "pipe", "-s", "1", "-i", "800"], stdin=subprocess.DEVNULL,
                              stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    before = counters() if with_macmon else None
    result = {"cores": os.cpu_count(), "load": list(os.getloadavg()), "swap": swap_usage(),
              "host": os.uname()[1].split(".")[0]}
    table = grouper = energy0 = None
    out_groups, group_keys, t_energy0 = [], [], time.time()
    if reuse is None:
        table = process_table()
        energy0 = dict((pid, energy_nj(pid)) for pid in table) if with_macmon else None
        t_energy0 = time.time()
        kids = children_map(table)
        grouper = Grouper(table)
        groups = {}
        for p in table.values():
            if p.cpu <= 0.0 or p.pid == os.getpid() or (mm is not None and p.pid == mm.pid):
                continue
            key, label = grouper.group(p.pid)
            g = groups.setdefault(key, {"key": key, "label": label, "members": []})
            g["members"].append(p)
        ranked = sorted(groups.values(), key=lambda g: -sum(p.cpu for p in g["members"]))[:TOP_GROUPS]
        exempt = None
        out_groups, group_keys = [], []
        for g in ranked:
            members = g["members"]
            named_by_kind = g["key"].startswith(("wt:", "tmp:", "repo:"))
            entry = {"label": group_label(g["label"], members) if named_by_kind else g["label"],
                     "cpu": round(sum(p.cpu for p in members), 1), "procs": len(members),
                     "rss_mb": int(sum(p.rss for p in members) / 1024)}
            if g["key"].startswith(("wt:", "tmp:")):
                if exempt is None:
                    exempt = exempt_pids(table, kids)
                # Idle members count too, so each tree is whole.
                all_members = [table[pid] for pid, gg in grouper.memo.items() if gg[0] == g["key"] and pid in table]
                stops = stop_targets(table, kids, all_members, exempt)
                if stops:
                    entry["stop"] = stops
            out_groups.append(entry)
            group_keys.append(g["key"])
        result["groups"] = out_groups
        result["mem_groups"] = memory_groups(table, grouper, top=TOP_GROUPS if with_macmon else 3)
    else:
        result.update(dict((k, reuse.get(k)) for k in REUSED))
    result["pressure"] = pressure()
    result["placements"] = placements()
    if reuse is None:
        result["locks"] = project_locks(table)
        result["sims"] = booted_simulators(table)
    result["disk"] = disk_free()
    result["battery"] = battery()
    try:  # reap.py's last low-disk cleanup, while the disk stays under its mark
        with open(os.path.expanduser("~/.local/state/mac-load/low-disk.json")) as f:
            result["low_disk"] = json.load(f)
    except (OSError, ValueError):
        result["low_disk"] = None
    try:  # disk guard's last run (the Fleet repo's diskguard/), for Fleet's Disk section and notification
        with open(os.path.expanduser("~/.local/state/disk-guard/status.json")) as f:
            result["disk_guard"] = json.load(f)
    except (OSError, ValueError):
        result["disk_guard"] = None
    try:  # the health check's last run (the Fleet repo's scripts/fleet-health), for Fleet's Health section
        with open(os.path.expanduser("~/.local/state/fleet-health/status.json")) as f:
            result["health"] = json.load(f)
    except (OSError, ValueError):
        result["health"] = None
    if reuse is None:
        result["heavy"] = heavy_jobs(table)
        result["untracked"] = untracked_jobs()
        result["builds"] = builds_state()
    if with_macmon:
        result["fans"] = fan_state()
    result.update(powermode_state())
    names = dict((s["udid"][:8], "%s, %s" % (s["name"], s["runtime"])) for s in result.get("sims") or [])
    for g in out_groups:
        m = re.match(r"Simulator ([0-9A-F]{8})(.*)$", g["label"])
        if m and m.group(1) in names:
            g["label"] = "Simulator %s%s" % (names[m.group(1)], m.group(2))
    if mm is not None:
        try:
            out, _ = mm.communicate(timeout=3)
            result["macmon"] = json.loads(out.decode().strip().splitlines()[0])
        except Exception as e:  # timeout, no output, bad JSON
            mm.kill()
            result["macmon_error"] = str(e)[:120] or type(e).__name__
    elif with_macmon:
        result["macmon_error"] = "macmon not installed"
    if with_macmon:
        try:
            add_readings(result, table, grouper, out_groups, group_keys, before, energy0, t_energy0)
        except Exception as e:  # noqa: BLE001 - one bad reading empties "readings", not the whole reading
            result.pop("readings", None)
            result["readings_error"] = ("%s: %s" % (type(e).__name__, e))[:120]
    result["elapsed"] = round(time.time() - t0, 2)
    return result


def add_readings(result, table, grouper, out_groups, group_keys, before, energy0, t_energy0, top=TOP_GROUPS):
    """Adds "readings", "watchdog", "energy" (watts) to each CPU group, and "energy_groups": the top groups by
    energy, [{"label", "watts", "procs"}]. Waits until at least MIN_WINDOW has passed since the first counters,
    so the rates mean something when macmon is missing."""
    wait = MIN_WINDOW - (time.time() - before["t"])
    if wait > 0:
        time.sleep(wait)
    after = counters()
    if table is not None:  # with reuse, the earlier reading's energy stays
        add_energy(result, table, grouper, out_groups, group_keys, energy0, t_energy0, top)
    ram = _sysctl_int("hw.memsize")
    swap = result.get("swap")
    if swap:
        swap = dict(swap, **swap_growth(swap.get("used")))
    result["readings"] = build_readings(
        result.get("macmon"), before, after, vm_stat(), power_facts(), thermal_state(), result.get("load"),
        result.get("disk"), swap, result.get("pressure"), ram, uptime_seconds(), wifi_or_error(), speedtest_result())
    result["watchdog"] = watchdog()


def wifi_or_error():
    """wifi_link(), or {"error"} when CoreWLAN didn't answer, so a failed read shows as unknown, not as no Wi-Fi."""
    try:
        return wifi_link()
    except Exception as e:  # noqa: BLE001 - the rest of the readings stand
        return {"error": "%s: %s" % (type(e).__name__, str(e)[:120])}


MIN_WINDOW = 0.5  # seconds the rates in "readings" cover at least


def add_energy(result, table, grouper, out_groups, group_keys, energy0, t_energy0, top=TOP_GROUPS):
    energy1 = dict((pid, energy_nj(pid)) for pid in table)
    watts = energy_watts(energy0, energy1, time.time() - t_energy0)
    watts.pop(os.getpid(), None)
    for entry, key in zip(out_groups, group_keys):
        entry["energy"] = round(sum(w for pid, w in watts.items() if grouper.group(pid)[0] == key), 2)
    sums = {}
    for pid, w in watts.items():
        if w <= 0:
            continue
        key, label = grouper.group(pid)
        g = sums.setdefault(key, {"label": label, "watts": 0.0, "procs": 0})
        g["watts"] += w
        g["procs"] += 1
    ranked = sorted(sums.values(), key=lambda g: -g["watts"])[:top]
    result["energy_groups"] = [{"label": g["label"], "watts": round(g["watts"], 2), "procs": g["procs"]}
                               for g in ranked if g["watts"] >= 0.01]


# ---------------------------------------------------------------- fans
# worker-fans (fans/worker-fans.swift, installed root-owned by fans/install-fans.sh) reads the fans as
# any user and forces them to max or hands them back to macOS under `sudo -n`, which the sudoers drop-in
# allows for exactly those arguments. FAN_MODE holds one of three modes, which sample.py applies each
# minute (apply_fans):
#   follow  max once the CPU reads over 85 °C on 2 samples in a row, or at once while macOS's thermal state is
#           serious or critical (it is throttling the Mac), back to automatic once the CPU has been under 70 °C
#           and the thermal state under serious for 5 minutes (FAN_FOLLOW keeps that state). The thermal
#           trigger came on 2026-11-25, when Nova throttled at serious while macOS's own control held its
#           fans near 65%. After those 5 minutes the fans step down to 60% and then 35% of their max, 2 minutes
#           each (FOLLOW_STEPS), before macOS gets them back: handing them over straight from max let macOS
#           drop them from 5,350 rpm to 0. A step needs `worker-fans set`; where the installed tool can't, the
#           fans go back to automatic as before. The default since 2026-11-20, so the
#           fans aren't worn at max through idle hours. Until 2026-11-25 load per core over 2.0 also sent
#           them to max; Ember sits over that most of the day, so its fans ran at max 84% of Nov 21-24
#           while the CPU stayed at 67 °C or under 90% of the time. Load is recorded, not acted on.
#   pinned  always max; a wake or a reboot that hands the fans back lasts at most a minute.
#   auto    macOS decides; nothing is applied.
# Before 2026-11-20 the pin was the file FAN_PIN; with no FAN_MODE, that file still reads as pinned.

FAN_TOOL = "/usr/local/sbin/worker-fans"
FAN_STATE_DIR = os.path.expanduser("~/.local/state/mac-load")
FAN_PIN = os.path.join(FAN_STATE_DIR, "fans-pinned")
FAN_MODE = os.path.join(FAN_STATE_DIR, "fans-mode")
FAN_FOLLOW = os.path.join(FAN_STATE_DIR, "fans-follow.json")
FAN_MODES = ("follow", "pinned", "auto")
FOLLOW_UP_TEMP, FOLLOW_UP_SAMPLES = 85.0, 2       # °C, readings in a row over it send the fans to max
FOLLOW_DOWN_TEMP = 70.0                           # °C: under this ...
FOLLOW_CALM_SECS = 300                            # ... for this long hands them back
FOLLOW_HOT_STATES = ("serious", "critical")       # macOS thermal states that send the fans to max at once
FOLLOW_STEPS = (60, 35)                           # % of each fan's max on the way down from max ...
FOLLOW_STEP_SECS = 120                            # ... each held this long while still cool
FAN_INSTALL = "sudo ~/%s/fans/install-fans.sh" % MACLOAD_REL


def fan_status(tool=FAN_TOOL):
    """worker-fans status as a dict, or None when it isn't installed or fails."""
    if not os.path.exists(tool):
        return None
    try:
        r = subprocess.run([tool, "status"], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                           stderr=subprocess.DEVNULL, timeout=5, check=False)
        return json.loads(r.stdout.decode()) if r.returncode == 0 else None
    except (OSError, ValueError, subprocess.TimeoutExpired):
        return None


def fan_mode(mode_path=FAN_MODE, pin=FAN_PIN):
    try:
        with open(mode_path) as f:
            mode = f.read().strip()
        if mode in FAN_MODES:
            return mode
    except OSError:
        pass
    return "pinned" if os.path.exists(pin) else "auto"


def _write(path, text):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    tmp = "%s.%d" % (path, os.getpid())
    with open(tmp, "w") as f:
        f.write(text)
    os.replace(tmp, path)


def load_follow(path=FAN_FOLLOW):
    try:
        with open(path) as f:
            st = json.load(f)
        return st if isinstance(st, dict) else {}
    except (OSError, ValueError):
        return {}


def follow_step(state, per_core, temp, now, thermal=None):
    """follow's decision for one reading: the next state, whose "up" says whether follow holds the fans and
    "level" at what percent of their max (100, then each of FOLLOW_STEPS), None when macOS has them.
    Heat decides: FOLLOW_UP_SAMPLES readings in a row over FOLLOW_UP_TEMP, or one reading while macOS's
    thermal state is serious or critical (already smoothed by macOS), set level 100; FOLLOW_CALM_SECS of
    readings under FOLLOW_DOWN_TEMP with the thermal state under serious step it down to the first of
    FOLLOW_STEPS, each further FOLLOW_STEP_SECS of them to the next, and the last hands the fans back.
    A reading that isn't cool holds the current level. per_core is only recorded. A missing temperature
    counts as cool and breaks a run of hot readings; a missing thermal state counts as not throttling."""
    up = bool(state.get("up"))
    level = (state.get("level") or 100) if up else None
    throttling = thermal in FOLLOW_HOT_STATES
    hot = temp is not None and temp > FOLLOW_UP_TEMP
    cool = (temp is None or temp < FOLLOW_DOWN_TEMP) and not throttling
    hot_run = (state.get("hot_run") or 0) + 1 if hot else 0
    new = {"up": up, "calm_since": None, "hot_run": hot_run, "changed": state.get("changed"), "ts": now,
           "per_core": per_core, "temp": round(temp, 1) if temp is not None else None, "thermal": thermal,
           "level": level}
    if hot_run >= FOLLOW_UP_SAMPLES or throttling:
        new.update(up=True, level=100)
        if level != 100:
            new["changed"] = now
    elif up and cool:
        since = state.get("calm_since")
        since = now if since is None else since
        if now - since >= (FOLLOW_CALM_SECS if level >= 100 else FOLLOW_STEP_SECS):
            lower = [s for s in FOLLOW_STEPS if s < level]
            if lower:
                new.update(level=lower[0], calm_since=now, changed=now)
            else:
                new.update(up=False, level=None, changed=now)
        else:
            new["calm_since"] = since
    return new


def fan_state(tool=FAN_TOOL, pin=FAN_PIN, mode_path=FAN_MODE, follow_path=FAN_FOLLOW):
    st = fan_status(tool)
    mode = fan_mode(mode_path, pin)
    follow = load_follow(follow_path) if mode == "follow" else {}
    return {"installed": os.path.exists(tool), "mode": mode, "pinned": mode == "pinned",
            "up": bool(follow.get("up")), "level": (follow.get("level") or 100) if follow.get("up") else None,
            "since": follow.get("changed"),
            "forced": bool(st and st.get("forced")), "fans": (st or {}).get("fans", [])}


def fans_at_max(st):
    """True when every fan is forced with its target at its maximum."""
    fans = (st or {}).get("fans") or []
    return bool(fans) and all(f.get("mode") == 1 and f.get("target", 0) >= f.get("max", 1) - 1 for f in fans)


def fans_at(st, level):
    """True when every fan is forced with its target at level percent of its maximum, give or take 2%."""
    fans = (st or {}).get("fans") or []
    return bool(fans) and all(f.get("mode") == 1 and abs(f.get("target", 0) - f.get("max", 0) * level / 100.0)
                              <= f.get("max", 0) * 0.02 for f in fans)


def fan_run(mode, tool=FAN_TOOL):
    """(ok, message) from `sudo -n worker-fans max|auto|set PERCENT`; mode is those words, space separated. ok is True
    on exit 0, False only when worker-fans isn't installed (nothing ran), and None for any other ending: a timeout or
    a nonzero exit after it started may have moved some fans (max forces each fan in turn and can fail on the next)."""
    if not os.path.exists(tool):
        return False, "fan control not installed; run: " + FAN_INSTALL
    try:
        r = subprocess.run(["/usr/bin/sudo", "-n", tool] + mode.split(), stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                           stderr=subprocess.STDOUT, timeout=60, check=False)
    except subprocess.TimeoutExpired:
        return None, "worker-fans %s timed out" % mode
    out = r.stdout.decode(errors="replace").strip()
    return (True if r.returncode == 0 else None), "worker-fans %s: exit %d %s" % (mode, r.returncode, out[-300:])


def cpu_temp(macmon=MACMON):
    """The CPU's average temperature in °C from a 0.3 s macmon sample, or None."""
    if not os.path.exists(macmon):
        return None
    try:
        r = subprocess.run([macmon, "pipe", "-s", "1", "-i", "300"], stdin=subprocess.DEVNULL,
                           stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=10, check=False)
        text = r.stdout.decode(errors="replace")
        return float(json.loads(text[text.index("{"):].splitlines()[0])["temp"]["cpu_temp_avg"])
    except (OSError, ValueError, KeyError, TypeError, subprocess.TimeoutExpired):
        return None


def apply_fans(per_core, temp=cpu_temp, now=None, tool=FAN_TOOL, pin=FAN_PIN, mode_path=FAN_MODE,
               follow_path=FAN_FOLLOW, thermal=None):
    """sample.py's per-minute step. pinned: force max again if anything released the fans. follow: take one
    follow_step and move the fans to match. auto: nothing. temp and thermal are each a reading or a function
    that takes one, called only in follow; thermal None reads thermal_state() then. Returns (message when it
    acted else None, {"mode", "up", "temp", "thermal"} or None)."""
    if not os.path.exists(tool):
        return None, None
    mode = fan_mode(mode_path, pin)
    if mode == "auto":
        return None, {"mode": mode}
    st = fan_status(tool)
    if mode == "pinned":
        return (None if fans_at_max(st) else fan_run("max", tool)[1]), {"mode": mode, "up": True}
    now = time.time() if now is None else now
    reading = temp() if callable(temp) else temp
    thermal = thermal_state() if thermal is None else thermal() if callable(thermal) else thermal
    state = follow_step(load_follow(follow_path), per_core, reading, now, thermal)
    _write(follow_path, json.dumps(state))
    info = {"mode": mode, "up": state["up"], "temp": state["temp"], "thermal": thermal}
    why = "load %.2f per core, CPU %s, thermal %s" % (
        per_core or 0, "%.0f °C" % reading if reading is not None else "temp unknown", thermal or "unread")
    level = state.get("level") or 100
    info["level"] = level if state["up"] else None
    if state["up"] and level >= 100 and not fans_at_max(st):
        return "follow load: up (%s). %s" % (why, fan_run("max", tool)[1]), info
    if state["up"] and level < 100 and not fans_at(st, level):
        ok, out = fan_run("set %d" % level, tool)
        if ok:
            return "follow load: down to %d%% (%s). %s" % (level, why, out), info
        # An older worker-fans, or sudoers without `set`: hand the fans to macOS, as before the steps.
        state.update(up=False, level=None, calm_since=None, changed=now)
        _write(follow_path, json.dumps(state))
        info.update(up=False, level=None)
        return "follow load: couldn't step down to %d%% (%s); back to automatic. %s" % (
            level, out, fan_run("auto", tool)[1]), info
    if not state["up"] and st and st.get("forced"):
        return "follow load: back to automatic (%s). %s" % (why, fan_run("auto", tool)[1]), info
    return None, info


FAN_LOCK_WAIT = 10  # seconds a fan pick waits for another fan change before it gives up, changing nothing


class FanBusy(Exception):
    """Another fan change held fan_lock past the wait."""


@contextlib.contextmanager
def fan_lock(wait=0, mode_path=FAN_MODE):
    """Held by each pick (action_fans) and each minute's step (tick_fans), so a step that read `follow` can't send the
    fans to max after a pick of `auto`, which nothing would then correct. Raises FanBusy past `wait` seconds. Never
    taken inside apply_fans, which action_fans calls."""
    os.makedirs(os.path.dirname(mode_path), exist_ok=True)
    deadline = time.time() + wait
    with open(mode_path + ".lock", "a") as held:
        while True:
            try:
                fcntl.flock(held, fcntl.LOCK_EX | fcntl.LOCK_NB)
                break
            except BlockingIOError:
                if time.time() >= deadline:
                    raise FanBusy("another fan change is running") from None
                time.sleep(0.1)
        yield


def tick_fans(per_core, mode_path=FAN_MODE, **kw):
    """sample.py's apply_fans, under fan_lock; a minute when a pick is running does nothing."""
    try:
        with fan_lock(0, mode_path):
            return apply_fans(per_core, mode_path=mode_path, **kw)
    except FanBusy:
        return None, None


def repin_fans(tool=FAN_TOOL, pin=FAN_PIN, mode_path=FAN_MODE):
    """The pinned half of apply_fans, for callers that have no load reading."""
    if fan_mode(mode_path, pin) != "pinned":
        return None
    return apply_fans(None, None, tool=tool, pin=pin, mode_path=mode_path)[0]


def action_fans(mode, tool=FAN_TOOL, pin=FAN_PIN, mode_path=FAN_MODE, follow_path=FAN_FOLLOW, temp=cpu_temp):
    """The menu's three fan items. `follow` (follow load), `pin` or `max` (pin at max), `auto` (automatic).
    Each sets FAN_MODE and moves the fans now, under fan_lock."""
    mode = {"max": "pinned", "pin": "pinned"}.get(mode, mode)
    if mode not in FAN_MODES:
        return Refused("bad fan mode %r" % mode)
    try:
        with fan_lock(FAN_LOCK_WAIT, mode_path):
            return _set_fans(mode, tool, pin, mode_path, follow_path, temp)
    except FanBusy as error:
        return Refused("%s; try again in a moment" % error)


def _set_fans(mode, tool, pin, mode_path, follow_path, temp):
    """action_fans once it holds fan_lock."""
    if mode == "pinned":
        ok, msg = fan_run("max", tool)
        if not ok:
            return (Refused if ok is False else Unsure)("not pinned. " + msg)
    if mode == "follow":
        # Fans already at max stay there through the usual 5 calm minutes rather than dropping at once.
        _write(follow_path, json.dumps({"up": fans_at_max(fan_status(tool)), "calm_since": None,
                                        "changed": time.time()}))
    _write(mode_path, mode + "\n")
    try:
        os.remove(pin)
    except FileNotFoundError:
        pass
    if mode == "pinned":
        return "pinned at max. " + msg
    if mode == "auto":
        # The mode file says automatic now; fans worker-fans didn't hand back may still be forced.
        ok, msg = fan_run("auto", tool)
        return "automatic. " + msg if ok else Unsure("automatic. " + msg)
    msg, info = apply_fans(os.getloadavg()[0] / (os.cpu_count() or 1), temp, tool=tool, pin=pin,
                           mode_path=mode_path, follow_path=follow_path)
    held = info and info.get("up")
    at = "at max" if held and (info.get("level") or 100) >= 100 else "at %d%%" % info["level"] if held else "automatic"
    return "following load, fans %s. %s" % (at, msg or "")


# ---------------------------------------------------------------- power mode
# fleet-powermode (power/fleet-powermode, installed root-owned by power/install-power.sh) sets pmset's power mode
# for one power source under `sudo -n`, which the sudoers drop-in allows for exactly its arguments. Reading the
# mode needs no root: `pmset -g custom` lists it under "Battery Power:" and "AC Power:". Macs with High Power
# Mode show `powermode` 0 (automatic), 1 (low) or 2 (high); the rest, such as the M1 Pro, show `lowpowermode`
# 0 or 1. Nothing changes a Mac's mode on its own: only your click in Fleet runs action_powermode.

POWER_TOOL = "/usr/local/sbin/fleet-powermode"
POWER_SUDOERS = "/etc/sudoers.d/fleet-powermode"
POWER_MODES = ("low", "auto", "high")
POWER_SOURCES = ("battery", "charger")
POWER_VALUES = {"powermode": {"0": "auto", "1": "low", "2": "high"}, "lowpowermode": {"0": "auto", "1": "low"}}
POWER_SECTIONS = {"Battery Power:": "battery", "AC Power:": "charger"}
POWER_INSTALL_CMD = "~/%s/power/install-power.sh" % MACLOAD_REL


def parse_powermode(text):
    """({"battery": mode or None, "charger": mode or None}, the modes this Mac offers) from `pmset -g custom`,
    or (None, None) when it shows no power mode. A desktop has no "Battery Power:" section, so its battery is
    None."""
    out, key, section = {"battery": None, "charger": None}, None, None
    for line in text.splitlines():
        if not line[:1].isspace():
            section = POWER_SECTIONS.get(line.strip())
            continue
        parts = line.split()
        if section and len(parts) == 2 and parts[0] in POWER_VALUES:
            key = parts[0]
            out[section] = POWER_VALUES[key].get(parts[1])
    if key is None:
        return None, None
    return out, ["low", "auto", "high"] if key == "powermode" else ["low", "auto"]


def powermode_state(tool=POWER_TOOL, run=None, sudoers=POWER_SUDOERS):
    """{"powermode", "power_modes", "power_tool"} for collect: each source's mode, the modes this Mac offers,
    and whether fleet-powermode is installed: the helper and its sudoers rule both, since
    the helper alone (an install cut short) can't be run without a password. A pmset that fails leaves powermode None."""
    text = ""
    try:
        r = (run or subprocess.run)(["/usr/bin/pmset", "-g", "custom"], stdin=subprocess.DEVNULL,
                                    stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=3, check=False)
        text = r.stdout.decode(errors="replace")
    except (OSError, subprocess.TimeoutExpired):
        pass
    modes, offered = parse_powermode(text)
    return {"powermode": modes, "power_modes": offered, "power_tool": os.path.exists(tool) and os.path.exists(sudoers)}


# Held through every power-mode change, the picker's here and saver.py's, and handed to the root helper as its stdin.
# Nothing here can stop that helper once it starts: a timeout kills sudo, and the helper runs on as root. Its stdin then
# keeps the lock until it ends, so a change that timed out can't land after a newer one (Laptop, 2026-12-26: Automatic
# timed out at 16:26:19, High ran at 16:26:21, and the charger ended on Automatic).
POWER_LOCK = os.path.expanduser("~/.local/state/saver/power.lock")
POWER_LOCK_WAIT = 40  # seconds a pick waits; with the helper's 30 it stays under menu.py act's 90


class PowerBusy(Exception):
    """Another power change held power_lock past its wait."""


@contextlib.contextmanager
def power_lock(path=None, wait=None):
    """The open file that holds the lock. Raises PowerBusy, before anything changes, past `wait` seconds."""
    path = path or POWER_LOCK
    os.makedirs(os.path.dirname(path), exist_ok=True)
    deadline = time.time() + (POWER_LOCK_WAIT if wait is None else wait)
    with open(path, "a+") as held:
        while True:
            try:
                fcntl.flock(held, fcntl.LOCK_EX | fcntl.LOCK_NB)
                break
            except BlockingIOError:
                if time.time() >= deadline:
                    raise PowerBusy("another power change is running") from None
                time.sleep(0.1)
        yield held


def pick_path(source, lock=None):
    return "%s.pick-%s" % (lock or POWER_LOCK, source or "current")


def note_pick(source, lock=None):
    """Records a new pick for `source` before it waits its turn, and returns its mark. A pick whose mark is gone when
    its turn comes gives way to the newer one."""
    mark = "%d-%d" % (time.time_ns(), os.getpid())
    path = pick_path(source, lock)
    os.makedirs(os.path.dirname(path), exist_ok=True)
    tmp = "%s.%s" % (path, mark)
    with open(tmp, "w") as f:
        f.write(mark)
    os.replace(tmp, path)
    return mark


def action_powermode(mode, source=None, tool=POWER_TOOL, run=None, lock=None):
    """The power picker and the Low Power notification action: `sudo -n fleet-powermode MODE [SOURCE]`, one at a time
    under power_lock, the newest pick last."""
    if mode not in POWER_MODES:
        return Refused("bad power mode %r" % mode)
    if source is not None and source not in POWER_SOURCES:
        return Refused("bad power source %r" % source)
    if not os.path.exists(tool):
        return Refused("power mode helper not installed; run: sudo " + POWER_INSTALL_CMD)
    cmd = ["/usr/bin/sudo", "-n", tool, mode] + ([source] if source else [])
    try:
        mark = note_pick(source, lock)
        with power_lock(lock) as held:
            with open(pick_path(source, lock)) as f:
                if f.read() != mark:
                    return Refused("a newer power mode pick took this one's place")
            r = (run or subprocess.run)(cmd, stdin=held, stdout=subprocess.PIPE,
                                        stderr=subprocess.STDOUT, timeout=30, check=False)
    except PowerBusy as error:
        return Refused("power mode not changed: %s; try again in a moment" % error)
    except subprocess.TimeoutExpired:
        return Unsure("fleet-powermode %s timed out" % mode)
    out = r.stdout.decode(errors="replace").strip()
    if r.returncode != 0:
        # The helper started, so pmset may have run before it failed or was stopped: whatever the exit, it may have
        # changed. Only the checks above, before it starts, refuse.
        return Unsure("power mode not changed: exit %d %s" % (r.returncode, out[-300:]))
    return out or "power mode %s" % mode


# ---------------------------------------------------------------- actions
# Each action returns its one line. A line that's a Refused changed nothing, and only a check made before a helper
# starts or a file is written may say so (an argument, a missing helper, a process that never started, Stop's pid
# checks). An Unsure may have changed something it can't vouch for: once a helper has started (worker-fans,
# fleet-powermode, simctl), every ending but exit 0 is one, a nonzero exit, a signal and a timeout alike. Any other
# line ran. Both are plain strings to a caller that prints them (Fleet's popover, SwiftBar); `collect.py --outcome
# ACTION ...`, which `menu.py act --outcome` asks for, prints the kind as well, for a caller that needs it.

# The outcome protocol's version. A caller that needs the kind checks the worker's installed collect.py and menu.py
# for this text and runs nothing while either lacks it, so it never reads an older copy's outcomes, which refused
# after a helper had started.
OUTCOME = "act --outcome 2"


class Refused(str):
    """An action's line when it changed nothing."""


class Unsure(str):
    """An action's line when it may have changed something it can't vouch for."""


def outcome_of(line):
    """{"outcome": "ran" | "refused" | "unsure", "line"} for an action's line."""
    kind = "refused" if isinstance(line, Refused) else "unsure" if isinstance(line, Unsure) else "ran"
    return {"outcome": kind, "line": str(line)}


def action_stop(pid, start):
    table = process_table()
    p = table.get(pid)
    if p is None:
        return Refused("pid %d is gone" % pid)
    if p.uid != ME or proc_start(pid) != start:
        return Refused("pid %d is a different process now; not stopping" % pid)
    kids = children_map(table)
    if not Grouper(table).group(pid)[0].startswith(("wt:", "tmp:")):
        return Refused("pid %d is not in a worktree group; not stopping" % pid)
    why = stop_refusal(table, kids, p, exempt_pids(table, kids))
    if why:
        return Refused("pid %d: %s; not stopping" % (pid, why))
    tree = [pid] + descendants(table, kids, pid)
    sent = 0
    for t in tree:
        try:
            os.kill(t, signal.SIGTERM)
            sent += 1
        except OSError:
            pass
    line = "sent SIGTERM to %d of %d processes under pid %d (%s)" % (sent, len(tree), pid, p.args[:120])
    return line if sent else Refused(line)


def action_sim_shutdown(udid):
    if udid != "all" and not re.match(r"^[0-9A-F-]{36}$", udid):
        return Refused("bad simulator id %r" % udid)
    try:
        r = subprocess.run(["/usr/bin/xcrun", "simctl", "shutdown", udid], stdout=subprocess.PIPE,
                           stderr=subprocess.STDOUT, timeout=60, check=False)
    except subprocess.TimeoutExpired:
        return Unsure("simctl shutdown %s timed out" % udid)
    except OSError as e:
        return Refused("simctl shutdown %s didn't start: %s" % (udid, e.strerror or type(e).__name__))
    line = "simctl shutdown %s: exit %d %s" % (udid, r.returncode, r.stdout.decode(errors="replace")[-200:].strip())
    # simctl started: a nonzero exit may come after the simulator took the shutdown (a lost reply).
    return Unsure(line) if r.returncode else line


def action_line(argv):
    """The line of the action argv names, or None when it names none."""
    if len(argv) >= 3 and argv[0] == "stop":
        try:
            pid, start = int(argv[1]), int(argv[2])
        except ValueError:
            return Refused("stop takes a pid and its start time")
        return action_stop(pid, start)
    if len(argv) >= 2 and argv[0] == "sim-shutdown":
        return action_sim_shutdown(argv[1])
    if len(argv) >= 2 and argv[0] == "fans":
        return action_fans(argv[1])
    if 2 <= len(argv) <= 3 and argv[0] == "powermode":
        return action_powermode(argv[1], argv[2] if len(argv) == 3 else None)
    if argv == ["speedtest"]:
        return action_speedtest()
    return None


def main(argv):
    if argv[:1] == ["--outcome"]:
        try:
            line = action_line(argv[1:])
        except Exception as e:  # noqa: BLE001 - stopped partway through, it may have changed something
            line = Unsure("%s failed: %s: %s" % (" ".join(argv[1:2]), type(e).__name__, str(e)[:200]))
        print(json.dumps(outcome_of(Refused("no such action: %s" % " ".join(argv[1:3])) if line is None else line)))
        return
    line = action_line(argv)
    if line is not None:
        print(line)
    else:
        print(json.dumps(collect(with_macmon="--macmon" in argv)))


if __name__ == "__main__":
    main(sys.argv[1:])
