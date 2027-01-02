#!/usr/bin/env python3
"""Both Macs' load and the one rule that picks where heavy work runs.

The session-start hook, the build-time hook, `heavy`, and the watchdog read
load through this file, so the threshold lives in one place.

Load per core here is max(1-minute, 5-minute) load divided by cores. A Mac
reads busy as soon as a burst starts and stays busy until the burst has passed.
Before 2026-12-08 it took the lower of the two, which read Atlas at 1.4 per core
with its 5- and 15-minute loads near 70 on 18 cores: it dropped the moment a
burst ended, so `heavy` piled the next builds onto the same Mac (16 Swift
compiles at once that night, load 110). Reading the higher one sends that work
to another Mac or the cloud lane instead (user, 2026-12-08).

Workers count as overloaded at BUSY even with idle cores. Disk waits can make remote sessions unusable
while CPU usage stays below SATURATED. One whose burst is over (SETTLED_LOAD on the one-minute load, under
SETTLED_CPU in use) opens before its five-minute load falls, for one new job each RECENT seconds. The daily Mac still needs saturated cores at BUSY, or RUNAWAY
at any CPU usage. Saturation persists until usage falls below UNSATURATED.

Memory gates (user, 2026-12-10, after Atlas sat at 24 to 37 GB of swap all day): heavy
starts or sends no new job to a Mac whose swap is over SWAP_GATE of its RAM or whose free
memory is under FREE_GATE of it (mem_gate), whatever its slots say. "A Mac running none
always has room for one" holds for a gated Mac only when every Mac that answered is gated
too (all_over). Among the Macs with room, routing picks the one with the most free memory,
counted in whole JOB_GB jobs, then the fastest (rank).

The daily Mac takes builds again since 2026-12-10, at nice 10: up to DAILY_JOBS jobs while it
is under DAILY_UNDER per core and passes the gates, and only when no worker has room: it ranks after
every worker (is_daily; user, 2026-12-10, "more as last resort"). With no Mac free but a worker answering, the choice is "wait": heavy
waits up to DAILY_WAIT for a slot, then runs here at nice 10. From 2026-12-08 to 2026-12-10
it built only when no worker answered, which swapped Atlas into the ground while Laptop's
128 GB sat at 1.2 to 2.7 per core.

Power and heat (power_busy, added 2026-11-23): a Mac at thermal state serious or
above, drawing more than ADAPTER_MARGIN_W beyond what its adapter gives, or on
battery counts as busy. Other Macs send it no heavy work, and its own heavy
sends new jobs to another Mac with room, running them here only when none has.
That covers your three rules: the daily Mac on battery sends new jobs
elsewhere, a worker on battery counts as busy, and a throttling Mac or one
draining its battery on the charger takes nothing new. Every reading carries
"thermal" (read live: macOS already smooths its thermal pressure level), and
"on_battery", "adapter_deficit" and "adapter_busy" from power.json, which nice.py
rewrites every 15 s (power_tick). adapter_busy turns on after two consecutive
ticks over the line and off after two under it, so one power spike doesn't flip
routing. No hook, probe or heavy path runs ioreg: on a loaded Laptop it took
up to 1.7 s. A power.json missing or over POWER_MAX_AGE old reads as unread,
and an unread value, or a reading from an older copy, counts as fine.

A UI hold (ui-hold, in this folder) lasts while the process that took it lives.
Since 2026-12-08 a plain hold no longer stops builds: heavy runs them beside it at
nice 10. An exclusive hold (a pixel or timing capture) makes its Mac count as busy:
heavy and the build hook start no new heavy work there, and the other Macs send it
none. See the README's "UI hold".

The Macs are the entries of hosts.json beside this file, keyed by the start of
each Mac's LocalHostName. Adding a Mac is one entry there, copied to every Mac.

Slots: each reading carries free cores (from the CPU's idle ticks), free
memory (the RAM less Activity Monitor's Memory Used, less swap beyond half the RAM), and
how many of heavy's slots are in use. slot_math() turns those into heavy's
slot count: at least min_slots (Laptop 3, the worker 2, else cores // 6),
raised by one per JOB_CORES free cores up to max_slots, and lowered below
the floor only when free memory (JOB_GB per job) runs short, and to none while the Mac is overloaded
with a job running. Routing runs a job here while this Mac has room and isn't
overloaded, else on the Mac with room that has the most free memory, then the fastest (rank).
No Mac that fails a memory gate (mem_gate) takes a new job unless every Mac does.

    hostload.py          prints every Mac and the choice as JSON
    hostload.py --brief  prints one line, as the hooks show it
    hostload.py --holds  prints this Mac's live UI holds as one JSON line
    hostload.py --holds --probe  also prints this Mac's resources as a second JSON line
"""
import ctypes
import fcntl
import json
import os
import re
import shlex
import shutil
import socket
import subprocess
import sys
import threading
import stat
import time

BUSY = 4.0          # load per core at which a Mac whose cores are saturated counts as overloaded
SATURATED = 0.9     # share of CPU time in use at which a Mac's cores count as saturated (cpu_busy)
UNSATURATED = 0.8   # share under which saturated cores stop counting as saturated (cpu_saturated's hysteresis)
SETTLED_LOAD = 2.0  # one-minute load per core under which a worker's burst counts as over (slot_math's settled)
SETTLED_CPU = 0.5   # and the share of CPU time in use it must be under too
# (start, end) in epoch seconds of the trial in which a worker over its cap takes one job at a time while the threads ready to
# run above macOS's background priority are under BUSY per core and its CPU is under SATURATED. None is off, and only the user
# turns it on (docs/plans/background-load.md, slice 2). It runs on a Mac only while its lease there is renewed, and never past
# its end.
BACKGROUND_TRIAL = None
TRIAL_LEASE = 1800.0  # seconds a renewal lasts
READY_FRESH = 5.0   # seconds a count of ready threads is shared before the next reader takes one (0.4 s of ps)
READY_PAIR = 30.0   # the most seconds between two counts that are read together
RUNAWAY = 10.0      # load per core that counts as overloaded whatever the CPU reads
CLEAR_RATIO = 0.5   # the other Mac must be at most this share of this one's load per core
RENTED_FLOOR = 1.0  # load per core from which a worker with room still sends a run to a clear rented Mac (rented())
SPREAD_FLOOR = 2.0  # and from which it sends one to a clear worker of your own, as fresh sessions do (early_floor)
DAILY_WAIT = 10 * 60.0  # seconds the daily Mac's heavy waits for a worker slot before it runs here
DAILY_UNDER = 1.5   # load per core under which the daily Mac takes builds, a last resort
BURN_UNDER = 2.5    # DAILY_UNDER while the daily Mac spends its battery on builds (saver.py's builds_here, 2026-12-26)
BURN_STOP = 30      # battery percent at which it stops, so its builds go to the workers again
BURN_RESUME = 35    # and at which it starts again, so a battery hovering at BURN_STOP doesn't flip the routing
DAILY_JOBS = 2      # most jobs the daily Mac runs at once, heavy's and untracked ones together
SWAP_GATE = 0.25    # share of its RAM in swap over which a Mac takes no new job (mem_gate; user, 2026-12-10)
FREE_GATE = 0.20    # share of its RAM free under which a Mac takes no new job (mem_gate; user, 2026-12-10)
SSH_CAP = 42        # connections macOS's Remote Login takes at once (launchd's limit on com.openssh.sshd)
SSH_GATE = 32       # open connections from which a Mac takes no other Mac's run (ssh_full, 2026-12-24)
SSH_TURN_BACK = 38  # and past which it gives one that still arrives back to its sender (heavy's serve_run)
CACHE_TTL = 15.0    # seconds a remote reading stays fresh
SSH_TIMEOUT = 3.0
# What one heavy job takes, measured 2026-11-19: a test or UI run used 1 to 3 cores and 2 to 5 GB, a Swift
# build spikes to every core for a minute, and Xcode's SourceKit beside it holds 4 GB.
JOB_CORES = 4.0     # free cores per extra job
JOB_GB = 8.0        # free memory per extra job
RECENT = 30.0       # seconds a newly taken slot counts as a full job before its load shows
JOB_MIN = 0.25      # the least share of a slot a running job fills, however little CPU it uses
JOB_LIMIT = 2       # a Mac runs at most this many times max_slots jobs, however light they are
SIM_HOURS = 6.0     # a simulator booted longer than this is reported, and reap.py shuts it down when unused
ADAPTER_MARGIN_W = 3.0  # watts drawn beyond what the adapter gives before a Mac counts as busy (power_busy)
POWER_GAP = 2.0     # seconds two power ticks must be apart to count as consecutive (power_tick)
POWER_MAX_AGE = 60.0  # seconds after which power.json no longer counts, for readers and for the next tick
HOT = ("serious", "critical")  # thermal states at which a Mac counts as busy: macOS is throttling it

HERE_DIR = os.path.dirname(os.path.realpath(__file__))
HOSTS = os.environ.get("MAC_LOAD_HOSTS") or os.path.join(HERE_DIR, "hosts.json")


def load_hosts(path=HOSTS):
    """hosts.json: LocalHostName prefix -> {"name", "ssh", "host_id", optional "max_slots"}."""
    try:
        with open(path) as f:
            data = json.load(f)
    except (OSError, ValueError):
        return {}
    return {k: v for k, v in data.items() if not k.startswith("_") and isinstance(v, dict)}


MACS = load_hosts()
# The rented Macs ("rented": true, README's "A rented Mac") that may take this process's command: heavy's main fills
# it with allow_rented(). A rented Mac outside it takes no run (takes_builds), so the hooks, the briefs and the menu,
# which fill nothing, never send it one.
ALLOWED = set()


def rented_takes(mac, project, command):
    """Whether the rented Mac mac may run command from project: its hosts.json "projects" has, for project, a pattern
    that each of the command's checks starts with (builder_checks). Patterns and not whole projects, because a rented
    Mac holds no signing key: a Release build sent there would fail. A path from / or ~ anywhere in the command
    (_LOCAL_PATH) keeps the run off too: the path is this Mac's file, and the rented Mac's checkout of the branch is
    somewhere else."""
    checks = builder_checks(command)
    if not checks or any(_LOCAL_PATH.search(c) for c in [*checks, " ".join(command)]):
        return False
    patterns = ((MACS.get(mac) or {}).get("projects") or {}).get(project) or []
    return all(any(re.match(p, c) for p in patterns) for c in checks)


def allow_rented(project, command):
    """Puts in ALLOWED each rented Mac that may run command from project (rented_takes)."""
    ALLOWED.update(mac for mac in MACS if rented(mac) and rented_takes(mac, project, command))


def off_list(mac):
    """Whether mac is a rented Mac this process's command may not run on (rented(), ALLOWED). On the rented Mac
    itself, such a run goes to another Mac as from a held one, never runs there (2026-12-18)."""
    return rented(mac) and mac not in ALLOWED


# What a `sh -c` string may hold besides checks: output, exit codes, a folder inside the checkout, and a filter that
# reads a pipe (_FILTER, only right after one). Anything else (another command, a comment, a substitution, a redirect
# to a file, a background job) keeps the run off.
_HARMLESS = re.compile(r"(echo|printf)( .*)?|true|exit( \S+)?|\w+=\$\?|cd (?!.*\.\.)\w[\w./-]*")
_FILTER = re.compile(r"(tail|head)( -n)?( -?\d+)?|(grep|rg)( -[A-Za-z]+)* [^-\s]\S*")
_ASSIGN = re.compile(r"[A-Za-z_]\w*=[\s\S]*")  # one word already, so a value may hold spaces
# A word, a flag's or setting's value (an env prefix's too), or a part after a colon (a file: URL, a PATH-style
# list) that starts at / or ~, other than a program in /usr/bin or /bin and /dev/null. On 2026-12-15 every run sent
# to VForge with one failed at once: test files in a scratch folder or another worktree. A slash-delimited test
# name pattern (--test-name-pattern=/x/i) stays here too, the safe side.
_LOCAL_PATH = re.compile(r"(^|[\s=:])(~|/(?!((usr/)?bin/[\w.+-]+|dev/null)(?![^\s;|&])))")


def builder_checks(command):
    """The checks a command runs, each as heavy joins its words, for matching a rented Mac's patterns: the command
    itself, without an `env` or VAR=value prefix, or for `sh -c`, `bash -c` or `zsh -c` with one string, each
    command in it other than _HARMLESS ones and pipe _FILTERs. [] when the string holds anything else, so the run
    stays off."""
    words = _strip_env(list(command))
    if len(words) != 3 or os.path.basename(words[0]) not in ("sh", "bash", "zsh") or words[1] != "-c":
        return [" ".join(words)] if words else []
    # The shell drops a backslash-newline outright, joining the words on either side.
    text = re.sub(r"\d?>&\d(?![^\s;|&])|\d?>\s*/dev/null(?![^\s;|&])", " ", words[2].replace("\\\n", ""))
    if re.search(r"`|\$\(|(^|[\s;|&])#", text):
        return []
    checks, part, piped = [], [], False
    for token in _shell_tokens(text):
        if token is None or (token and set(token) <= set("();<>|&") and token not in (";", "&&", "||", "|")):
            return []
        if token not in (";", "&&", "||", "|"):
            part.append(token)
            continue
        line = " ".join(_strip_env(part))
        if line and not _HARMLESS.fullmatch(line) and not (piped and _FILTER.fullmatch(line)):
            checks.append(line)
        part, piped = [], token == "|"
    return checks


def _shell_tokens(text):
    """The words and operators of a shell string, ended by `;`, with each newline that ends a command as `;`. None
    stands for a string shlex can't read."""
    tokens = []
    for row in text.split("\n"):
        lex = shlex.shlex(row, posix=True, punctuation_chars=True)
        lex.whitespace_split, lex.commenters = True, ""
        try:
            found = list(lex)
        except ValueError:  # a quote left open, perhaps across lines
            return [None]
        tokens += found
        if found and found[-1] not in ("|", "&&", "||", ";"):
            tokens.append(";")
    return tokens + [";"]


def _strip_env(words):
    """words without a leading `env` and VAR=value assignments."""
    words = list(words)
    if words[:1] == ["env"]:
        words = words[1:]
    while words and _ASSIGN.fullmatch(words[0]):
        words = words[1:]
    return words


STATE = os.path.expanduser("~/.local/state/mac-load")
# heavy's slot locks, slot1.lock and up. In your home, not the shared /tmp, where another account
# could make the folder first and plant a lock name that links to one of your files.
SLOT_DIR = os.path.join(STATE, "heavy-slots")
# The land queue's reserved slot in SLOT_DIR (heavy's Slots): one job at a time from a land queue (heavy's land_job) may
# hold it once every numbered slot is held, and no other job ever takes it. slot_holders counts it as a job running.
LAND_SLOT = "slotland.lock"
# True while this process's heavy runs a land-queue job: room() then counts a Mac whose numbered slots are full but whose
# land slot is free (its reading's land_free) as room for one, so the choice of Mac sees the reserved slot too.
LAND = [False]
TICKS = os.path.join(STATE, "cpu-ticks.json")
READY = os.path.join(STATE, "ready-threads.json")  # ordinary_ready's last two counts
POWER_FILE = os.path.join(STATE, "power.json")  # nice.py's power tick (power_tick) writes it
POWER = os.environ.get("MAC_LOAD_POWER") or POWER_FILE  # the one power_reading reads; the variable is for tests that start a real heavy
CACHE = os.path.join(STATE, "remote-load.json")
# This Mac's process table, which every waiting heavy's resources() shares (process_table). MAC_LOAD_PROCS moves it,
# for tests that start a real heavy.
PROCS = os.environ.get("MAC_LOAD_PROCS") or os.path.join(STATE, "process-table.json")
PROCS_MAX_AGE = 5.0  # seconds a shared table stands for a new reading: under heavy's 7 s poll
PROCS_WAIT = 1.0     # seconds a reader waits for another process's refresh before it reads for itself
LOOK_KEPT = 20.0     # seconds a table look() read still counts: under RECENT, so a slot taken since is a whole job anyway
LOOK_SOON = 3.0      # seconds any other look() waits for a refresh, as long as its own ps may take, so a burst of asks runs few
LOOK_WAIT = 10.0     # seconds a patient look() gives ps, which took over 3 on Atlas at 10 per core
# One file per holding pid, named by the pid. MAC_LOAD_HOLD_DIR moves it, for tests.
HOLD_DIR = os.environ.get("MAC_LOAD_HOLD_DIR") or os.path.join(STATE, "ui-hold")
# A hold older than this lapses unless renewed (taken again; `ui-hold run` renews its own). MAC_LOAD_HOLD_MAX_AGE
# shortens it, for tests.
HOLD_MAX_AGE = float(os.environ.get("MAC_LOAD_HOLD_MAX_AGE") or 3600)
# ps prints lstart in the reader's locale and time zone, so a reader in another one would take a live hold for a
# reused pid. Every ps here runs in this one.
PS_ENV = dict(os.environ, LC_ALL="C", TZ="UTC")
# The connection to each other Mac that menu.py, hostload and the sampler share. ServerAlive closes one whose Mac
# or network went away after a minute; without it, every read through it timed out until TCP gave up.
SHARED_SSH = ["-o", "BatchMode=yes", "-o", "ControlMaster=auto",
              "-o", "ControlPath=" + os.path.expanduser("~/.ssh/cm-swiftbar-%r@%h"), "-o", "ControlPersist=600",
              "-o", "ServerAliveInterval=15", "-o", "ServerAliveCountMax=4"]
SSH_OPTS = SHARED_SSH + ["-o", "ConnectTimeout=2"]
# Away from the LAN a new connection to a worker takes 4 to 5 s, more than
# SSH_TIMEOUT, so with no shared connection open every read missed and heavy took idle workers for silent ones. A read
# that finds none starts one apart from itself (connect), and a caller that can wait, heavy, gives it CONNECT_WAIT[0]
# seconds and reads again. 0 for the hooks, which must answer within 5 s.
CONNECT_WAIT = [0.0]
CONNECT_SECS = 12.0         # what heavy sets CONNECT_WAIT to
CONNECT_AGAIN = 5 * 60.0    # seconds no run waits again for a Mac that a wait found silent

# A remote read's watchdog on the far Mac. Killing the local ssh, multiplexed or not, doesn't stop a command there:
# sshd signals nothing to a command without a pty, so it runs until it ends or next writes to the closed pipe. On
# 2026-12-15 the daily Mac held about 760 Macs-item reads (collect.py --macmon, hostload.py --holds --probe) that their
# callers had given up on, each living up to ~35 minutes, and they used up its pipe memory. This runs the command
# in its own process group and kills the group, children too, when the deadline passes or the command ends.
WATCHDOG = ('($s, @c) = @ARGV; $p = fork; defined $p or die "fork: $!\\n";'
            ' if (!$p) { setpgrp(0, 0); exec { $c[0] } @c or die "exec $c[0]: $!\\n" }'
            ' setpgrp($p, $p); $SIG{ALRM} = sub { kill "KILL", -$p; print STDERR "stopped after $s s\\n"; exit 124 };'
            ' alarm $s; waitpid $p, 0; $r = $?; kill "KILL", -$p; exit($r & 127 ? 128 + ($r & 127) : $r >> 8)')


def remote_deadline(wait):
    """Whole seconds a remote command may run: past the caller's wait, so it never cuts a read the caller still
    takes."""
    return int(-(-wait // 1)) + 1


def bounded(wait, command):
    """command (shell words for the far Mac) under WATCHDOG, stopped remote_deadline(wait) seconds after it
    starts."""
    return "/usr/bin/perl -e %s %d %s" % (shlex.quote(WATCHDOG), remote_deadline(wait), command)


_LOCAL_NAME = []  # this process's LocalHostName, once scutil has read it


def this_mac():
    # The LocalHostName first: gethostname() follows the network and read
    # "Mac-NN.lan" on Laptop on 2026-11-06. scutil runs once a process: a waiting heavy asked every 7 s.
    if not _LOCAL_NAME:
        try:
            name = subprocess.run(["/usr/sbin/scutil", "--get", "LocalHostName"], capture_output=True,
                                  text=True, timeout=1).stdout.strip()
            if name:  # a failed read isn't kept: the next call tries again, as before
                _LOCAL_NAME.append(name)
        except (subprocess.SubprocessError, OSError):
            pass
    return match_mac(_LOCAL_NAME + [socket.gethostname().split(".")[0]])


def match_mac(names, macs=None):
    """The hosts.json key whose `hostnames` (or, without them, the key itself) starts one of names.

    `hostnames` lets an entry keep its role's key ("Laptop" for the daily Mac) on a Mac named otherwise:
    on 2026-11-25 Nova took Laptop's role and Atlas became a worker."""
    macs = MACS if macs is None else macs
    for name in names:
        # The longest prefix wins, since one Mac's name can start with another's.
        fits = [(len(prefix), key) for key, facts in macs.items() for prefix in (facts.get("hostnames") or [key])
                if name.startswith(prefix)]
        if fits:
            return max(fits)[1]
    return None


def others(here=None):
    """Every configured Mac but this one, in hosts.json's order."""
    here = here or this_mac()
    return [mac for mac in MACS if mac != here] if here else []


def other_mac(here=None):
    """The first other Mac, for callers that name one, never a rented Mac this command may not run on (off_list):
    heavy --there sends its run to it."""
    found = [mac for mac in others(here) if not off_list(mac) and not cant_sign(mac)]
    return found[0] if found else None


def cant_sign(mac):
    """A HEAVY_SIGNS run (Fleet's Release, Fleet Guard) on a Mac whose hosts.json says "signs": false. Every fallback
    honors it too: on 2026-12-20 Fleet's install went to Forge when Atlas didn't answer in time, built ad hoc, and
    failed to sign on the daily Mac over SSH (errSecInternalComponent)."""
    return bool(os.environ.get("HEAVY_SIGNS")) and (MACS.get(mac) or {}).get("signs") is False


def ui_macs():
    """The Macs marked "ui" in hosts.json, where agents' UI checks run (the worker)."""
    return [mac for mac, facts in MACS.items() if facts.get("ui")]


def runs_ui_checks(mac):
    """Whether agents' UI checks and captures run on mac: the "ui" Mac, or one marked "ui_checks", which takes the
    checks without that Mac's other jobs (away's pinned sessions, Check-in); relogin's Safari uses one only while the
    "ui" Mac's screen is locked. Added 2026-12-23: of
    40 checks Forge sent to Atlas, 36 ran on Forge after all, most after waiting 20 minutes for Atlas."""
    facts = MACS.get(mac) or {}
    return bool(facts.get("ui") or facts.get("ui_checks"))


def ui_check_macs():
    """The Macs that run agents' UI checks, in file order (runs_ui_checks)."""
    return [mac for mac in MACS if runs_ui_checks(mac)]


def mac_name(mac):
    return MACS[mac].get("name") or MACS[mac].get("label") or mac if mac in MACS else "this Mac"


def mac_id(mac):
    """The name records keep for a Mac: hosts.json's label (Nova), whatever the user reads."""
    facts = MACS.get(mac) or {}
    return facts.get("label") or facts.get("name") or "this Mac"


def mac_label(mac):
    """The name the user reads for a Mac: hosts.json's `shown` (the daily Mac is Laptop to him), else its label.
    Files and records keep the label."""
    facts = MACS.get(mac) or {}
    return facts.get("shown") or facts.get("label") or facts.get("name") or "this Mac"


# saver.py's modes in which the daily Mac takes no builds or tests, and "desk": the user is using the daily Mac and
# the command is a test run that opens windows (heavy's desk_test, projects.py's desk_tests), so only that run stays off.
# "asleep": the daily Mac is on battery while the user is asleep (asleep_state), so nothing heavy starts there.
DESK_MODE = "desk"
ASLEEP_MODE = "asleep"
SAVER_MODES = ("out", "check-in", DESK_MODE, ASLEEP_MODE)
DESK_IDLE = 5 * 60  # seconds with no key press or mouse movement before the user counts as away from the daily Mac
# heavy sets DESK[0] to desk_state for a command projects.py lists as a desk test, so saver_state() reads the desk mode
# for this process alone; every other process, and every other command, sees only saver.py's modes.
DESK = [None]


def idle_seconds(timeout=3):
    """Seconds since the last key press or mouse movement on this Mac (IOHIDSystem's HIDIdleTime), or None."""
    try:
        text = subprocess.run(["/usr/sbin/ioreg", "-c", "IOHIDSystem", "-d", "4", "-k", "HIDIdleTime"],
                              capture_output=True, text=True, timeout=timeout).stdout
    except (OSError, subprocess.SubprocessError):
        return None
    match = re.search(r'"HIDIdleTime" = (\d+)', text)
    return int(match.group(1)) / 1e9 if match else None


def desk_state(idle=None):
    """The desk mode while the user is using this Mac: a key press or mouse movement under DESK_IDLE ago, or an
    idle time ioreg can't read, since a test window on your screen costs more than a wait. None once he's away."""
    idle = idle_seconds() if idle is None else idle
    if idle is not None and idle >= DESK_IDLE:
        return None
    why = f"a key or the mouse moved {age_text(idle)} ago" if idle is not None else "ioreg couldn't read its idle time"
    return {"mode": DESK_MODE, "why": why}


# The daily Mac's last mode that read cleanly, and when. MAC_LOAD_SAVER_LAST moves it, for tests that start a real heavy.
SAVER_LAST = os.environ.get("MAC_LOAD_SAVER_LAST") or os.path.join(STATE, "saver-last.json")
SAVER_REMEMBER = 30 * 60  # seconds a remembered saver mode stands in for reads that fail
SAVER_REFRESH = 60  # seconds between rewrites of SAVER_LAST while the mode stays the same
SAVER_SKEW = 10  # seconds a remembered mode may sit in the future: another heavy's read that finished after this one began
# The daily Mac's latest clean read, {"ts": when it began, "state": the mode's dict or None for off}, which heavy's
# polls reuse while it is under SAVER_SHARED old (saver_state's max_age), rather than each run pmset every 7 s.
# MAC_LOAD_SAVER_NOW moves it, for tests that start a real heavy.
SAVER_NOW = os.environ.get("MAC_LOAD_SAVER_NOW") or os.path.join(STATE, "saver-now.json")
SAVER_SHARED = 5.0
SAVER_LOCK_WAIT = 0.2  # seconds share_saver tries for the lock beside SAVER_NOW before it shares nothing


# Where the user is, as this Mac last heard: {"ts": when it was asked for, "presence": {"state", "at", "reason"}}. With no
# such file nothing reads as asleep. MAC_LOAD_PRESENCE moves it, for tests that start a real heavy.
PRESENCE = os.environ.get("MAC_LOAD_PRESENCE") or os.path.join(STATE, "presence.json")
# Seconds after which a reading no longer says where he is. A live read allows 180: this copy may be 45 s
# behind a file that was itself 127 s old on a loaded Mac, and one stale moment would start a waiting build.
PRESENCE_STALE = 300.0


def kept_presence():
    try:
        with open(PRESENCE) as f:
            kept = json.load(f)
        return {"ts": float(kept["ts"]), "presence": dict(kept["presence"])}
    except Exception:  # noqa: BLE001 - whatever is there reads as nothing kept
        return {"ts": 0.0, "presence": {}}


def asleep_state(now=None, power=None):
    """The asleep mode while this Mac is on battery and the user is asleep, else None. Builds that start
    after a charger drops overnight help drain the battery. Power or a presence that can't be read, or is stale, changes
    nothing. It reads two local files and nothing else."""
    now = time.time() if now is None else now
    if (power or power_reading)(now=now)["on_battery"] is not True:
        return None
    found = kept_presence()["presence"]
    at = found.get("at")
    fresh = isinstance(at, (int, float)) and not isinstance(at, bool) and abs(now - at) <= PRESENCE_STALE
    if not fresh or found.get("state") != "asleep":
        return None
    return {"mode": ASLEEP_MODE, "why": found["reason"] if isinstance(found.get("reason"), str) else "asleep"}


def saver_phrase(mode):
    """"in battery saver (out mode)", or "on battery while the user is asleep"."""
    return "on battery while the user is asleep" if mode == ASLEEP_MODE else f"in battery saver ({mode} mode)"


def saver_state(mac=None, now=None, max_age=0.0, burn=False):
    """The daily Mac's battery saver mode, or the asleep mode when it has none (asleep_state), else None. Any other Mac
    reads as None. now and max_age are saver_read's.
    Out whose builds run here (saver.py's builds_here) reads as no saver mode, except with burn, for the callers that
    must tell it from Out being off: resources(), and heavy taking another Mac's run. It needs a charger, so a reading
    that says battery while he's asleep wins over it."""
    mac = mac or this_mac()
    if (MACS.get(mac) or {}).get("role") != "daily":
        return None
    found = saver_read(now, max_age)
    if found and not found.get("builds_here"):
        return found
    return asleep_state(now) or (found if burn else None)


def saver_read(now=None, max_age=0.0):
    """saver.state() on the daily Mac when it is in one of saver.py's modes, or the desk mode, else None. A daily Mac
    without saver.py (not deployed yet; deploy-agents.py deploys it with heavy and this file) reads as no saver mode.
    A read counts only when it is clean: a dict whose mode is check-in, out, or off with pmset's power mode and Out's
    flag read (a saver.py before 2026-12-16 sends no out_flag).
    Each clean read is kept in SAVER_LAST. A read that fails (saver raises, returns something else, or says off
    because pmset timed out) gives the last clean mode while that is under SAVER_REMEMBER old, else no mode. So a
    slow pmset never lets the daily Mac build when it was in a saver mode a moment ago, and no saver bug crashes
    heavy or the build hook.
    Each clean read is also shared in SAVER_NOW. With max_age, a shared read that began at most max_age seconds
    ago stands in for pmset; a failed read and the desk mode are never shared. A run's first read passes none.
    SAVER_LAST never keeps builds_here, so after a read that fails Out holds builds off this Mac: the charger or the
    battery may have changed since."""
    desk = DESK[0]() if DESK[0] else None
    if desk:
        return desk  # never kept in SAVER_LAST: it stands only for this process's command
    began = time.time() if now is None else now
    if max_age > 0:
        shared = shared_saver(began, max_age)
        if shared is not None:
            return shared[0]
    try:
        import saver  # here, since saver imports this module
    except ModuleNotFoundError as error:
        if error.name == "saver":
            return None
        saver = None
    found = None
    try:
        found = saver.state(role="daily") if saver else None
    except Exception:  # noqa: BLE001
        pass
    # Stamped once pmset has answered, so a mode another heavy recorded during this read is never newer than now.
    now = time.time() if now is None else now
    mode = found.get("mode") if isinstance(found, dict) else None
    if mode in SAVER_MODES or (mode == "off" and found.get("powermode") and found.get("out_flag", False) is not None):
        remember_saver(found, now)
        state = found if mode in SAVER_MODES else None
        share_saver(state, began)
        return state
    last = recall_saver(now)
    if last:
        return dict(last, why=f"{last.get('why') or 'saver.py'}, as of {age_text(now - last['ts'])} ago; "
                              "the latest read failed")
    return None


def remember_saver(found, now):
    try:
        with open(SAVER_LAST) as f:
            kept = json.load(f)
        if kept.get("mode") == found["mode"] and -SAVER_SKEW <= now - kept.get("ts", 0) < SAVER_REFRESH:
            return
    except Exception:  # noqa: BLE001 - whatever another process left there is written over
        pass
    try:
        os.makedirs(os.path.dirname(SAVER_LAST), exist_ok=True)
        tmp = f"{SAVER_LAST}.{os.getpid()}"
        with open(tmp, "w") as f:
            json.dump({"mode": found["mode"], "why": found.get("why") or "", "ts": now}, f)
        os.replace(tmp, SAVER_LAST)
    except OSError:
        pass


def recall_saver(now):
    """The last clean saver mode, when it was out or check-in and is under SAVER_REMEMBER old, else None."""
    try:
        with open(SAVER_LAST) as f:
            kept = json.load(f)
        if kept.get("mode") in SAVER_MODES and -SAVER_SKEW <= now - float(kept["ts"]) <= SAVER_REMEMBER:
            return kept
    except Exception:  # noqa: BLE001 - whatever another process left there reads as nothing remembered
        pass
    return None


def share_saver(state, began):
    """Writes a clean read to SAVER_NOW, unless the read there began after this one: the newer read stays, whichever
    finishes last and however long this one was paused before sharing. A stamp more than SAVER_SKEW past the clock is
    a clock step, and is replaced, as is one that doesn't read as a time. The check and the write hold a flock on the
    lock file beside it, tried every 10 ms for up to SAVER_LOCK_WAIT: another read's write, which takes microseconds,
    never costs this one its place, and a stopped writer holds up a poll SAVER_LOCK_WAIT at most, after which this
    read shares nothing. A write that fails shares nothing and changes nothing else."""
    fd = None
    try:
        os.makedirs(os.path.dirname(SAVER_NOW), exist_ok=True)
        fd = os.open(os.path.splitext(SAVER_NOW)[0] + ".lock", os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600)
        end = time.monotonic() + SAVER_LOCK_WAIT
        while True:
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                break
            except OSError:
                if time.monotonic() >= end:
                    raise
                time.sleep(0.01)
        try:
            with open(SAVER_NOW) as f:
                if began < float(json.load(f)["ts"]) <= time.time() + SAVER_SKEW:
                    return
        except Exception:  # noqa: BLE001 - a stamp that doesn't read as a time is written over
            pass
        tmp = f"{SAVER_NOW}.{os.getpid()}"
        with open(tmp, "w") as f:
            json.dump({"ts": began, "state": state}, f)
        os.replace(tmp, SAVER_NOW)
    except Exception:  # noqa: BLE001 - sharing is best effort and never stops the read it shares
        pass
    finally:
        if fd is not None:
            os.close(fd)


def shared_saver(now, max_age):
    """(the state, None for off) from SAVER_NOW when its read began 0 to max_age seconds before now and holds out,
    check-in or off, else None, so the caller reads for itself."""
    try:
        with open(SAVER_NOW) as f:
            kept = json.load(f)
        age = now - float(kept["ts"])
        state = kept["state"]
    except Exception:  # noqa: BLE001 - whatever another process left there is nothing usable
        return None
    if not 0 <= age <= max_age:
        return None
    if state is None:
        return (None,)
    if isinstance(state, dict) and state.get("mode") in ("out", "check-in"):
        return (state,)
    return None


def saver_mode(mac=None):
    """saver_state()'s mode ("out", "check-in", "asleep"), else None. It takes a read under SAVER_SHARED old."""
    found = saver_state(mac, max_age=SAVER_SHARED)
    return found["mode"] if found else None


def per_core(one, five, cores):
    return max(one, five) / max(cores, 1)


def reading(one, five, cores, source):
    return {"one": round(one, 2), "five": round(five, 2), "cores": cores,
            "per_core": round(per_core(one, five, cores), 2), "source": source}


def still_saturated(busy, before):
    """Whether cores at busy (a share of CPU time in use) count as saturated, given whether they did at the last
    sample: from SATURATED up, and once there, until under UNSATURATED."""
    return busy >= SATURATED or (bool(before) and busy >= UNSATURATED)


def saturated(r):
    """Whether a reading's cores count as saturated: its cpu_saturated, which the Mac that took it keeps with
    hysteresis (still_saturated), else cpu_busy at SATURATED or more. A reading with neither, from a copy older
    than 2026-11-23 or one whose tick read failed, counts as saturated, so its load decides, as before."""
    flag = r.get("cpu_saturated")
    if flag is not None:
        return bool(flag)
    cpu = r.get("cpu_busy")
    return cpu is None or cpu >= SATURATED


def worker_cap(mac):
    """Workers serve remote sessions even when no one touches their keyboard."""
    return BUSY if (MACS.get(mac) or {}).get("role") == "worker" else None


def overloaded(r):
    """Whether a reading's Mac takes no new heavy work while any runs: it reached its worker cap, or BUSY with
    its cores saturated, or at RUNAWAY. Free memory needs no rule here: slot_math gives a Mac no more room than
    one job per JOB_GB free, and none at critical pressure. A worker whose burst is over (settled) isn't."""
    if r.get("settled"):
        return False
    load = r["per_core"]
    return bool(r.get("worker_capped")) or load >= RUNAWAY or (load >= BUSY and saturated(r))


# A `ps -M` row from its start: user, pid and terminal on a process's first row, only the pid on the rest, then %CPU, the
# thread's state, and its priority with its policy's letter ("R     4T"). A command's own words can't match.
_THREAD = re.compile(r"^(?:\S+\s+\d+\s+\S+|\s+\d+)\s+[\d.,]+\s+([A-Z])\S*\s+(\d+)[A-Z]\s")
BACKGROUND = 4  # macOS's lowest band: a thread at this priority or under runs only on time nothing else wants


def ready_threads(text=None):
    """The threads running or ready to run right now, which is what the load average counts, as (ordinary, background):
    those over BACKGROUND, and those at it or under. (None, None) when they can't be read. A booting simulator adds
    hundreds of background ones, which can close the Mac to builds at the load cap (docs/plans/background-load.md)."""
    if text is None:
        try:
            text = subprocess.run(["/bin/ps", "-axM"], capture_output=True, text=True, errors="replace", timeout=10,
                                  check=True, stdin=subprocess.DEVNULL).stdout
        except (subprocess.SubprocessError, OSError):
            return None, None
    found = [m for m in map(_THREAD.match, text.splitlines()) if m]
    if not found:
        return None, None
    ready = [int(m[2]) for m in found if m[1] == "R"]
    low = sum(1 for priority in ready if priority <= BACKGROUND)
    return len(ready) - low, low


def trial_lease(start):
    """The file whose date keeps the trial that began at start running on this Mac."""
    return os.path.join(STATE, "background-trial-%d.on" % start)


def background_trial(now=None):
    """Whether BACKGROUND_TRIAL is on here at now: inside its hours and renewed in the last TRIAL_LEASE seconds."""
    now = time.time() if now is None else now
    if not BACKGROUND_TRIAL or not BACKGROUND_TRIAL[0] <= now < BACKGROUND_TRIAL[1]:
        return False
    try:
        return abs(now - os.stat(trial_lease(BACKGROUND_TRIAL[0])).st_mtime) < TRIAL_LEASE
    except OSError:
        return False


def ordinary_ready(path=None, now=None, count=None):
    """The higher of this Mac's last two counts of ordinary ready threads (ready_threads), taken READY_FRESH to READY_PAIR
    seconds apart, or None when either is missing, so one quiet moment opens nothing. Every heavy that waits shares them
    through READY. One that finds another counting, or can't count or save, gets None."""
    path, clock = path or READY, now or time.time
    fd = None
    try:
        os.makedirs(os.path.dirname(path), exist_ok=True)
        fd = os.open(os.path.splitext(path)[0] + ".lock", os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600)
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        try:
            with open(path) as f:
                kept = [(float(t), int(n)) for t, n in json.load(f)][-2:]
        except (OSError, ValueError, TypeError):
            kept = []
        if not kept or not 0 <= clock() - kept[-1][0] < READY_FRESH:
            ready = (count or ready_threads)()[0]
            if ready is None:
                return None
            # The time it ended, so the next count starts READY_FRESH after it however slow this one was.
            at = clock()
            kept = [k for k in kept[-1:] if 0 < at - k[0] <= READY_PAIR] + [(at, ready)]
            tmp = f"{path}.{os.getpid()}"
            with open(tmp, "w") as f:
                json.dump(kept, f)
            os.replace(tmp, path)
        return max(n for _, n in kept) if len(kept) == 2 else None
    except OSError:
        return None
    finally:
        if fd is not None:
            os.close(fd)


# ---------------------------------------------------------------- UI holds

def process_start(pid):
    """The process's start time as ps prints it in the C locale and UTC, or None when no such process runs."""
    try:
        out = subprocess.run(["/bin/ps", "-o", "lstart=", "-p", str(pid)], capture_output=True, text=True,
                             timeout=2, stdin=subprocess.DEVNULL, env=PS_ENV).stdout.strip()
    except (subprocess.SubprocessError, OSError):
        return None
    return out or None


def ancestors(pid=None):
    """pid (this process by default) and every process above it. A job of gui-run.sh's is under the gui-run.sh that waits for it
    (under_caller), so ui-hold and heavy give one answer about whose hold a run is under."""
    pid = os.getpid() if pid is None else pid
    try:
        parent = {r["pid"]: r["ppid"] for r in process_rows()}
    except (subprocess.SubprocessError, OSError):
        return {pid}
    found = set()
    while pid and pid not in found:
        found.add(pid)
        pid = parent.get(pid)
    return found


# A plain UI hold no longer stops builds: heavy runs them beside it at nice 10, as it runs every
# job. From 2026-11-30 a hold shared its Mac with one heavy job and stopped the second. A hold that times something
# (a pixel or timing capture) keeps the whole Mac: one taken with --exclusive yes, or one whose "what" is listed here.
EXCLUSIVE_HOLDS = ("quick-add-bench", "details-bench", "real-keys")


def exclusive(hold):
    """Whether a UI hold keeps every heavy job off its Mac (an exclusive hold), rather than letting builds run beside it."""
    what = hold.get("what") or ""
    return bool(hold.get("exclusive")) or what in EXCLUSIVE_HOLDS or what.endswith("-bench")


def hold_blocks(held):
    """Whether live holds stop heavy jobs on their Mac: only an exclusive one does."""
    return any(exclusive(h) for h in held or ())


def reading_held(r):
    """Whether a reading's holds stop heavy jobs there (hold_blocks)."""
    return hold_blocks((r or {}).get("held"))


def ui_held(r):
    """Whether a reading's Mac has any live UI hold, which a UI check moving there waits out: two checks that drive
    windows at once spoil each other, though a build beside one runs (hold_blocks)."""
    return bool((r or {}).get("held"))


# The longest a new exclusive hold lets the runs start that can't leave its Mac and were waiting before it (lets_in,
# 2026-12-30). In a replay of 9 of the Screen checks' holds with one slot, 5 minutes started 9 runs, 10 started 12 and 20 no more.
LET_MAX = 10 * 60.0


def take_hold(pid, what="", folder=None, exclusive_hold=False, let=None):
    """Records a UI hold for pid, which lasts while that process lives, until release_hold, or for HOLD_MAX_AGE
    seconds. Taking it again renews it. exclusive_hold keeps every heavy job off this Mac (EXCLUSIVE_HOLDS).
    let gives a new hold an opening of that many seconds (lets_in). A renewal never makes or moves one."""
    return os.path.join(folder or HOLD_DIR, str(record_hold(pid, what, folder, exclusive_hold, let)["pid"]))


def record_hold(pid, what="", folder=None, exclusive_hold=False, let=None):
    """take_hold, returning what the hold's file says now. A caller that gives let holds heavy's take.lock from before this call,
    as closing an opening does: what this decides from the hold it finds, and both files it writes, can't then cross another
    take's or a close's."""
    start = process_start(pid)
    if start is None and not pid_alive(pid):
        raise ValueError(f"no process {pid}")
    folder = folder or HOLD_DIR
    os.makedirs(folder, exist_ok=True)
    path = os.path.join(folder, str(pid))
    now = time.time()
    since, new = now, True
    try:
        with open(path) as f:
            old = json.load(f)
        start = start or old.get("start")  # A renewal while ps times out keeps the stored start (pid reuse check).
        if old.get("start") == start and now - (old.get("renewed") or old.get("since") or 0) <= HOLD_MAX_AGE:
            since = old.get("since") or now  # a renewal keeps the hold's age
            what = what or old.get("what") or ""
            exclusive_hold = exclusive_hold or bool(old.get("exclusive"))
            new = False
    except (OSError, ValueError, AttributeError):
        pass
    tmp = f"{path}.{os.getpid()}.tmp"
    with open(tmp, "w") as f:
        record = {"pid": pid, "what": what, "since": since, "renewed": now, **({"start": start} if start else {}),
                  **({"exclusive": True} if exclusive_hold else {})}
        json.dump(record, f)
    if new and let is not None:  # before the hold shows, so nobody sees it without its opening
        sweep_openings(folder)
        write_opening(record, now + min(let, LET_MAX), folder)
    os.replace(tmp, path)
    return record


# A hold's opening is in a file of its own, <pid>.let, holding {"since", "until"}: the hold it belongs to, by its start, and when
# it ends. Closing it writes 0 there and leaves the hold's file alone. A renewal reads and rewrites that file with no lock, so an
# end kept in it could be put back by a renewal at the same moment, or closing could bring back a hold just released.
# Only the holder of heavy's take.lock writes one or sweeps up others'. Anyone may remove a hold's own, which can only close it.
def write_opening(hold, until, folder=None):
    path = os.path.join(folder or HOLD_DIR, f"{hold['pid']}.let")
    tmp = f"{path}.{os.getpid()}.tmp"
    with open(tmp, "w") as f:
        json.dump({"since": hold["since"], "until": until}, f)
    os.replace(tmp, path)


def sweep_openings(folder):
    """Removes the openings whose hold is gone, as a take killed between its two files leaves."""
    for name in os.listdir(folder):
        if name.endswith(".let") and not os.path.lexists(os.path.join(folder, name[:-4])):
            try:
                os.unlink(os.path.join(folder, name))
            except OSError:
                pass


def close_opening(hold, folder=None):
    """Ends hold's opening for good. Under take.lock no run can be between its last look at the hold and its slot (heavy's
    Slots.shut_late), so once this is done there, each run has its slot already or gets none."""
    write_opening(hold, 0, folder)


def openings(folder=None):
    """Whether any hold here was taken with an opening, open or closed."""
    try:
        return any(name.endswith(".let") for name in os.listdir(folder or HOLD_DIR))
    except OSError:
        return False


def let_until(folder, pid, since):
    """{"let_until"} from the opening of pid's hold that began at since, or {} without one."""
    try:
        with open(os.path.join(folder, f"{pid}.let")) as f:
            found = json.load(f)
        if found["since"] == since and type(found["until"]) in (int, float):
            return {"let_until": found["until"]}
    except (OSError, ValueError, KeyError, TypeError):
        pass
    return {}


def unlink_hold(path):
    """Removes a hold's opening, then the hold. The other way round, a new hold of that pid could come between and lose its own."""
    for name in (path + ".let", path):
        try:
            os.unlink(name)
        except OSError:
            pass


def release_hold(pid, folder=None):
    path = os.path.join(folder or HOLD_DIR, str(pid))
    there = os.path.lexists(path)
    unlink_hold(path)
    return there and not os.path.lexists(path)


def holds(folder=None, skip=()):
    """This Mac's live UI holds, oldest first, as {"pid", "what", "since", "renewed"}. A hold whose process has
    exited, whose pid now names a different process, or that is older than HOLD_MAX_AGE without renewal, is
    stale: it is removed and doesn't count. Holds by a pid in skip (a caller's own ancestors) are left out. One taken
    with an opening (lets_in) has "let_until" too, 0 once that is closed."""
    folder = folder or HOLD_DIR
    try:
        names = os.listdir(folder)
    except OSError:
        return []
    found = []
    for name in names:
        path = os.path.join(folder, name)
        if not name.isdigit():
            continue
        try:
            with open(path) as f:
                record = json.load(f)
        except (OSError, ValueError):
            record = {}
        pid = int(name)
        start = process_start(pid)
        expired = time.time() - (record.get("renewed") or record.get("since") or 0) > HOLD_MAX_AGE
        gone = not pid_alive(pid) if start is None else bool(record.get("start") and record["start"] != start)
        if expired or gone:
            unlink_hold(path)
            continue
        if pid in skip:
            continue
        found.append({"pid": pid, "what": record.get("what") or "", "since": record.get("since") or 0,
                      "renewed": record.get("renewed") or record.get("since") or 0,
                      **({"exclusive": True} if record.get("exclusive") else {}),
                      **let_until(folder, pid, record.get("since"))})
    return sorted(found, key=lambda h: h["since"])


def opening(hold, now=None):
    """Whether an exclusive hold is still in its opening, LET_MAX after it began at most, whatever its file says."""
    now, since, until = time.time() if now is None else now, hold.get("since") or 0, hold.get("let_until")
    return until is not None and exclusive(hold) and since <= now < min(until, since + LET_MAX)


def lets_in(hold, run, now=None):
    """Whether hold, in its opening, lets run take a slot here: one that can't leave this Mac ("stays"), is no landing and
    began waiting before the hold. run is as waiting_runs gives it, from its wait marker. heavy asks this for its own
    run and ui-hold for every run in line, both by the whole time in that marker's name (ns)."""
    return opening(hold, now) and run["stays"] is not False and not run["land"] and run["ns"] / 1e9 < (hold.get("since") or 0)


def hold_options(args, allowed):
    """({flag: value}, the command after --) from ui-hold's arguments. Raises ValueError for one it doesn't know."""
    found, rest = {}, list(args)
    while rest and rest[0] != "--":
        flag = rest.pop(0)
        if flag not in allowed or not rest:
            raise ValueError(f"unknown option or missing value: {flag}")
        found[flag] = rest.pop(0)
    return found, rest[1:]


def ui_run(args):
    """What the arguments of a `ui-hold run` ask for. ui-hold and heavy both read them here, so they agree on what a run is called
    and whether it waits its turn: a bench known by name never does."""
    found, command = hold_options(args, {"--what", "--exclusive"})
    if not command:
        raise ValueError("run needs a command after --")
    what = found.get("--what") or os.path.basename(command[0])
    return {"what": what, "exclusive": found.get("--exclusive") == "yes", "waits": not exclusive({"what": what}), "command": command}


def take_turn(pid, what="", exclusive_hold=False):
    """Gives pid a UI hold when nobody else has one (2026-12-31): [] once it does, the holds in the way, or None while another
    run is being given its own. Looking and taking are one step, under the flock of a file beside the holds' folder, so of two
    runs that see a free Mac together one waits. When a process above this one holds, pid starts beside whatever else is on,
    since that one waits for it."""
    os.makedirs(HOLD_DIR, exist_ok=True)
    fd = os.open(HOLD_DIR.rstrip("/") + ".lock", os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o644)
    try:
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            return None
        live = [h for h in holds() if h["pid"] != pid]
        if live and not {h["pid"] for h in live} & ancestors():
            return live
        record_hold(pid, what, exclusive_hold=exclusive_hold)
        return []
    finally:
        os.close(fd)


def hold_text(held):
    """"a UI check (mac:smoke, pid 123)" for the oldest hold."""
    first = held[0]
    what = f"{first['what']}, pid {first['pid']}" if first["what"] else f"pid {first['pid']}"
    more = f", and {len(held) - 1} more" if len(held) > 1 else ""
    return f"a UI check ({what}{more})"


# ---------------------------------------------------------------- free cores, memory, simulators, slots

_libc = ctypes.CDLL("/usr/lib/libSystem.B.dylib", use_errno=True)
_libc.sysctlbyname.argtypes = [ctypes.c_char_p, ctypes.c_void_p, ctypes.POINTER(ctypes.c_size_t),
                               ctypes.c_void_p, ctypes.c_size_t]
_libc.mach_host_self.restype = ctypes.c_uint32
_libc.host_statistics64.argtypes = [ctypes.c_uint32, ctypes.c_int, ctypes.c_void_p, ctypes.POINTER(ctypes.c_uint32)]
GB = float(1 << 30)


def _sysctl_raw(name, size):
    buf = ctypes.create_string_buffer(size)
    n = ctypes.c_size_t(size)
    if _libc.sysctlbyname(name.encode(), buf, ctypes.byref(n), None, 0) != 0:
        return None
    return buf.raw[:n.value]


def _sysctl_int(name):
    raw = _sysctl_raw(name, 8)
    return int.from_bytes(raw, "little") if raw else None


def cpu_ticks():
    """(user, system, idle, nice) ticks summed over every core since boot, or None."""
    info = (ctypes.c_uint32 * 4)()
    count = ctypes.c_uint32(4)
    if _libc.host_statistics(_libc.mach_host_self(), 3, info, ctypes.byref(count)) != 0:  # HOST_CPU_LOAD_INFO
        return None
    return list(info)


def idle_share(sample=0.4, path=None):
    """The share of CPU time spent idle lately, from 0 to 1, or None (cpu_sample)."""
    return cpu_sample(sample, path)["idle"]


def cpu_sample(sample=0.4, path=None, ticks_now=None):
    """{"idle": the share of CPU time spent idle lately, from 0 to 1, or None; "saturated": whether the cores
    count as saturated (still_saturated), or None}. It compares the kernel's tick counters with the last sample
    in ~/.local/state/mac-load/cpu-ticks.json, which nice.py refreshes every 15 s, so a reader rarely waits, and
    keeps "saturated" there for the next reading's hysteresis. With no sample from 2 to 120 s ago it samples for
    `sample` seconds. A counter that went backwards (the 32-bit tick counters wrap about every 58 days) gives
    no reading for that window."""
    path = path or TICKS
    ticks_now = ticks_now or cpu_ticks
    now, ticks = time.time(), ticks_now()
    if ticks is None:
        return {"idle": None, "saturated": None}
    try:
        with open(path) as f:
            saved = json.load(f)
        age = now - saved["ts"]
    except (OSError, ValueError, KeyError, TypeError, AttributeError):
        saved, age = None, None
    if saved and age is not None and age < 2 and saved.get("idle") is not None:
        return {"idle": saved["idle"], "saturated": saved.get("saturated")}
    if saved and age is not None and 2 <= age <= 120 and len(saved.get("ticks") or ()) == 4:
        before = saved["ticks"]
    else:
        before = ticks
        time.sleep(sample)
        now, ticks = time.time(), ticks_now() or ticks
    delta = [b - a for a, b in zip(before, ticks)]
    total = sum(delta)
    wrapped = any(d < 0 for d in delta)
    idle = round(delta[2] / total, 3) if total > 0 and not wrapped else None
    before_saturated = saved.get("saturated") if saved and age is not None and age <= 120 else None
    sat = still_saturated(1.0 - idle, before_saturated) if idle is not None else None
    # Keep the older sample while it is under 10 s old, so the next reading has a window to compare.
    keep = saved if saved and age is not None and 2 <= age < 10 and not wrapped else None
    record = dict(keep, idle=idle, saturated=sat) if keep else {"ts": now, "ticks": ticks, "idle": idle,
                                                               "saturated": sat}
    try:
        os.makedirs(os.path.dirname(path), exist_ok=True)
        tmp = f"{path}.{os.getpid()}"
        with open(tmp, "w") as f:
            json.dump(record, f)
        os.replace(tmp, path)
    except OSError:
        pass
    return {"idle": idle, "saturated": sat}


def vm_used():
    """(used, wired) in bytes, or None when unread, from HOST_VM_INFO64: Activity Monitor's Memory Used, which is app
    memory (anonymous pages less purgeable ones), wired and compressed, and the wired part alone. collect.parse_vm_stat
    reads the same from vm_stat."""
    info = (ctypes.c_uint32 * 38)()  # struct vm_statistics64, HOST_VM_INFO64_COUNT
    count = ctypes.c_uint32(38)
    if _libc.host_statistics64(_libc.mach_host_self(), 4, info, ctypes.byref(count)) != 0:  # HOST_VM_INFO64
        return None
    page = _sysctl_int("hw.pagesize") or 16384
    wired, purgeable, compressor, internal = info[3], info[22], info[32], info[35]
    return (max(0, internal - purgeable) + wired + compressor) * page, wired * page


def memory():
    """{"ram_gb", "free_gb", "used_pct", "wired_gb", "headroom_gb", "swap_gb", "pressure"}. free_gb is the RAM less
    Activity Monitor's Memory Used (free pages plus file cache macOS can drop), less swap beyond half the
    RAM: a Mac swapping that much pages a new job's memory out as fast as it fills it. pressure 4 (critical)
    leaves nothing free. headroom_gb is the kernel's memorystatus_level of the RAM, how far the Mac is from
    memory pressure; it reads near 90% until the Mac is close to trouble, so only memguard uses it."""
    ram = _sysctl_int("hw.memsize") or 0
    level = _sysctl_int("kern.memorystatus_level")
    pressure = _sysctl_int("kern.memorystatus_vm_pressure_level") or 1
    raw = _sysctl_raw("vm.swapusage", 32)
    swap = int.from_bytes(raw[16:24], "little") if raw and len(raw) >= 24 else 0
    used, wired = vm_used() or (None, None)
    free = free_bytes(ram, used, pressure, swap)
    headroom = 0.0 if pressure >= 4 else max(0.0, (level or 0) / 100.0 * ram - max(0, swap - ram / 2))
    return {"ram_gb": round(ram / GB, 1), "free_gb": round(free / GB, 1),
            "used_pct": round(100.0 * used / ram, 1) if ram and used is not None else None,
            "wired_gb": round(wired / GB, 1) if wired is not None else None,
            "headroom_gb": round(headroom / GB, 1), "swap_gb": round(swap / GB, 1), "pressure": pressure}


THERMAL = {0: "nominal", 1: "fair", 2: "serious", 3: "critical", 4: "critical"}  # OSThermalPressureLevel
_libc.notify_register_check.argtypes = [ctypes.c_char_p, ctypes.POINTER(ctypes.c_int)]
_libc.notify_get_state.argtypes = [ctypes.c_int, ctypes.POINTER(ctypes.c_uint64)]


_thermal_token = None  # one notify registration per process, reused by every thermal_state() call


def thermal_state():
    """macOS's thermal pressure as ProcessInfo names it: nominal, fair, serious or critical; None when unread or
    a value this code doesn't know. It registers for the notification once per process (notify_register_check
    hands out a new handle on every call, and a heavy that waits an hour would pile them up).
    collect.thermal_state is the same."""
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


def power_hits(r):
    """{"thermal": whether this instant's thermal state is HOT, "adapter": whether the Mac draws more than
    ADAPTER_MARGIN_W beyond its adapter}, each None when unread."""
    thermal, deficit = r.get("thermal"), r.get("adapter_deficit")
    return {"thermal": None if thermal is None else thermal in HOT,
            "adapter": None if deficit is None else deficit > ADAPTER_MARGIN_W}


def _read_power(path):
    try:
        with open(path) as f:
            saved = json.load(f)
    except (OSError, ValueError):
        return None
    return saved if isinstance(saved, dict) and isinstance(saved.get("ts"), (int, float)) else None


def spare_stopped(r, was):
    """Whether the battery has been down to BURN_STOP percent and not back at BURN_RESUME since. The last answer (was)
    holds between the two and through an unread percent, on battery and on a charger alike."""
    pct = r.get("battery_pct")
    if pct is None or BURN_STOP < pct < BURN_RESUME:
        return bool(was)
    return pct <= BURN_STOP


def power_tick(r, path=None, now=None):
    """Writes power.json from r, nice.py's live power read every 15 s (collect.power_state's fields with
    "thermal"), adding "ts", "adapter_hit" and "adapter_busy", and returns the record. adapter_busy turns on only
    when two consecutive ticks hit (power_hits) and off only when two consecutive ticks miss, so one spike or one
    dip doesn't flip routing. Ticks count as consecutive when POWER_GAP to POWER_MAX_AGE seconds apart; a tick
    under POWER_GAP after the last one changes nothing, and after a longer gap the flag starts off. An unread
    shortfall turns it off. "spare" says whether a Mac on a charger has battery to spend beyond what the charger gives, from
    "spare_stopped", which outlasts any gap between ticks. The file is replaced atomically, and nothing else writes it."""
    path = path or POWER
    now = time.time() if now is None else now
    last = _read_power(path)
    age = now - last["ts"] if last else None
    if age is not None and 0 <= age < POWER_GAP:
        return last
    before = last if age is not None and 0 <= age <= POWER_MAX_AGE else {}
    hit, was, busy = power_hits(r)["adapter"], before.get("adapter_hit"), bool(before.get("adapter_busy"))
    if hit is None:
        busy = False
    elif hit and was:
        busy = True
    elif not hit and was is False:
        busy = False
    stopped = spare_stopped(r, (last or {}).get("spare_stopped"))
    spare = r.get("on_battery") is False and r.get("battery_pct") is not None and not stopped
    record = dict(r, ts=now, adapter_hit=hit, adapter_busy=busy, spare=spare, spare_stopped=stopped)
    try:
        os.makedirs(os.path.dirname(path), exist_ok=True)
        tmp = f"{path}.{os.getpid()}"
        with open(tmp, "w") as f:
            json.dump(record, f)
        os.replace(tmp, path)
    except OSError:
        pass
    return record


def power_reading(path=None, now=None):
    """{"on_battery", "adapter_deficit", "adapter_busy"} from nice.py's power.json, each None when the file is
    missing, unreadable or over POWER_MAX_AGE old. It never runs ioreg, so hooks and probes stay fast."""
    saved = _read_power(path or POWER)
    now = time.time() if now is None else now
    fresh = saved is not None and -5 <= now - saved["ts"] <= POWER_MAX_AGE
    return {k: (saved.get(k) if fresh else None) for k in ("on_battery", "adapter_deficit", "adapter_busy")}


def power_busy(r):
    """Why a reading's Mac counts as busy for its power or heat, as a phrase, or None: thermal state serious
    or above (macOS is throttling it; its current level counts, since macOS already smooths it), drawing more
    than ADAPTER_MARGIN_W beyond what its adapter gives, or on battery. The adapter uses the reading's
    adapter_busy (power_tick's hysteresis) when it has one, else the instant value. A reading without any of these
    fields, from a copy older than 2026-11-23, reads as fine."""
    if not r:
        return None
    hits = power_hits(r)
    if hits["thermal"]:
        return f"throttling (thermal state {r.get('thermal') or 'unread'})"
    over = r.get("adapter_busy") if r.get("adapter_busy") is not None else hits["adapter"]
    if over:
        deficit = r.get("adapter_deficit")
        if deficit is not None and deficit > ADAPTER_MARGIN_W:
            return f"drawing {deficit:.0f} W more than its adapter gives"
        return "drawing more than its adapter gives"
    if r.get("on_battery"):
        return "on battery"
    return None


def free_bytes(ram, used, pressure, swap):
    """memory()'s free memory in bytes: the RAM less Memory Used (vm_used), less swap beyond half the RAM,
    none at critical pressure or when used is unread. collect.free_bytes is the same."""
    if (pressure or 1) >= 4 or used is None:
        return 0.0
    return max(0.0, ram - used - max(0, swap - ram / 2))


def etime_seconds(text):
    """ps's etime, [[dd-]hh:]mm:ss, in seconds."""
    days, _, rest = text.strip().rpartition("-")
    parts = [int(p) for p in rest.split(":")]
    while len(parts) < 3:
        parts.insert(0, 0)
    return (int(days) if days else 0) * 86400 + parts[0] * 3600 + parts[1] * 60 + parts[2]


_SIM = re.compile(r"/CoreSimulator/Devices/([0-9A-F-]{36})/")


def booted_simulators():
    """[{"udid", "name", "hours", "pid"}] from each booted simulator's launchd_sim, oldest first."""
    try:
        return _simulators()
    except (subprocess.SubprocessError, OSError):
        return []


def _simulators(strict=False):
    """booted_simulators(), raising when ps fails, and with strict when it exits nonzero too."""
    done = subprocess.run(["/bin/ps", "-x", "-o", "pid=,etime=,command="], capture_output=True, text=True,
                          timeout=3, stdin=subprocess.DEVNULL, env=PS_ENV)
    if strict and done.returncode:
        raise subprocess.CalledProcessError(done.returncode, done.args)
    out = done.stdout
    found = {}
    for line in out.splitlines():
        parts = line.split(None, 2)
        if len(parts) < 3 or "launchd_sim" not in parts[2].split(" ", 1)[0]:
            continue
        m = _SIM.search(parts[2])
        if not m or m.group(1) in found:
            continue
        try:
            hours = round(etime_seconds(parts[1]) / 3600.0, 1)
        except ValueError:
            continue
        found[m.group(1)] = {"udid": m.group(1), "name": sim_name(m.group(1)), "hours": hours, "pid": int(parts[0])}
    return sorted(found.values(), key=lambda s: -s["hours"])


def sim_name(udid):
    import plistlib
    try:
        with open(os.path.expanduser(f"~/Library/Developer/CoreSimulator/Devices/{udid}/device.plist"), "rb") as f:
            return plistlib.load(f).get("name") or udid[:8]
    except (OSError, ValueError):
        return udid[:8]


def slots_in_use(folder=SLOT_DIR, recent=RECENT):
    """(slots held, of those how many were taken in the last `recent` seconds). A slot is an flock that
    heavy holds on slotN.lock; testing one takes and drops the lock in microseconds."""
    used = fresh = 0
    try:
        names = os.listdir(folder)
    except OSError:
        return 0, 0
    now = time.time()
    for name in names:
        if not (name.startswith("slot") and name.endswith(".lock")):
            continue
        path = os.path.join(folder, name)
        try:
            fd = os.open(path, os.O_RDONLY)
        except OSError:
            continue
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            fcntl.flock(fd, fcntl.LOCK_UN)
        except OSError:
            used += 1
            try:
                if now - os.fstat(fd).st_mtime < recent:
                    fresh += 1
            except OSError:
                pass
        finally:
            os.close(fd)
    return used, fresh


# What heavy writes in a slot's file, PID_ROOM characters in, while the run that holds the slot is still being copied from another
# Mac or readied. Every reader of a holder's pid, older copies included, reads only those first characters.
PID_ROOM, COPYING = 32, "copying"


def slot_holders(folder=SLOT_DIR, recent=RECENT, names=None, copying=None):
    """[(pid, fresh)] for each held slot: the pid heavy wrote in the lock file (None when unreadable),
    and whether it took the slot in the last `recent` seconds. names, a list, gets each held slot's file name, from the
    same pass, so a reading's land_free always agrees with its slots_used. copying, a list, gets the name of each held slot that is
    not fresh and whose run hasn't begun (COPYING): one pass, so no slot is both or, as it ages or its run begins, neither."""
    out = []
    try:
        files = os.listdir(folder)
    except OSError:
        return out
    now = time.time()
    for name in files:
        if not (name.startswith("slot") and name.endswith(".lock")):
            continue
        path = os.path.join(folder, name)
        try:
            fd = os.open(path, os.O_RDONLY)
        except OSError:
            continue
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            fcntl.flock(fd, fcntl.LOCK_UN)
        except OSError:
            try:
                said = os.read(fd, 200)  # before its time: a run that begins makes its slot new first, and then drops the word
                text = said[:PID_ROOM].decode(errors="replace").strip()
                pid = int(text) if text.isdigit() else None
                fresh = now - os.fstat(fd).st_mtime < recent
                if copying is not None and not fresh and said[PID_ROOM:].decode(errors="replace").strip() == COPYING:
                    copying.append(name)
            except OSError:
                pid, fresh = None, False
            out.append((pid, fresh))
            if names is not None:
                names.append(name)
        finally:
            os.close(fd)
    return out


# heavy's live wait markers in SLOT_DIR (heavy's WaitMarker): run-<20-digit ns>-<pid>.wait, one per heavy run that is
# waiting to start, under its heavy's flock, holding {"v": 1, "pid", "since", "mac", "where", "cmd", "land", "pinned", "stays"}.
# Land jobs' land-<ns>-<pid>.wait queue markers are a separate thing (heavy's land_waiting): a waiting land job has both.
RUN_WAIT = re.compile(r"run-(\d{20})-(\d+)\.wait")


def pid_alive(pid):
    """Whether a process with this pid exists (one owned by another user counts). 0 and below name process groups,
    not one process, so they never count. UI holds ask it when ps is too slow to say (Atlas at load ~180,
    2026-12-19)."""
    if not isinstance(pid, int) or pid <= 0:
        return False
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    except (OSError, OverflowError):
        return False
    return True


def waiting_runs(folder=SLOT_DIR, now=None, over=0.0):
    """[{"pid", "since", "ns", "secs", "mac", "where", "cmd", "land", "pinned", "stays"}] for each heavy run waiting to start on
    this Mac for at least over seconds, oldest first. since is rounded, and ns is the whole time in its name. stays is whether it can't leave this Mac, None when its marker doesn't read
    (yet), and False from a heavy older than the field. A marker counts only while its pid is alive and its flock is held, so one a
    killed heavy left, or one whose pid was reused, doesn't count. pid and since come from the file name, so a marker
    caught mid-rewrite still counts, with only its name's fields. It writes and deletes nothing. An absent folder is no
    runs; one that can't be listed raises OSError, so a failed read never looks like an empty queue."""
    now = time.time() if now is None else now
    found = []
    try:
        names = sorted(os.listdir(folder))
    except FileNotFoundError:
        return found
    for name in names:
        match = RUN_WAIT.fullmatch(name)
        if not match:
            continue
        pid, since = int(match.group(2)), int(match.group(1)) / 1e9
        if now - since < over or not pid_alive(pid):
            continue
        try:
            # Nonblocking, so a FIFO or device named like a marker can't hang the read; only a plain file counts.
            fd = os.open(os.path.join(folder, name), os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW)
        except OSError:
            continue
        try:
            if not stat.S_ISREG(os.fstat(fd).st_mode):
                continue
            try:
                fcntl.flock(fd, fcntl.LOCK_SH | fcntl.LOCK_NB)
                fcntl.flock(fd, fcntl.LOCK_UN)
                continue  # free: its heavy is gone
            except OSError:
                pass
            try:
                body = json.loads(os.read(fd, 4096).decode(errors="replace"))
            except (OSError, ValueError):
                body = {}
        finally:
            os.close(fd)
        body = body if isinstance(body, dict) else {}
        found.append({"pid": pid, "since": round(since, 3), "ns": int(match.group(1)), "secs": round(now - since),
                      "mac": body.get("mac"), "where": body.get("where"), "cmd": body.get("cmd"),
                      "land": bool(body.get("land")), "pinned": bool(body.get("pinned")),
                      "stays": body.get("stays") is True if body else None})
    return found


def tree_cpu(rows, pid):
    """% CPU summed over pid and everything under it, from process_rows()."""
    kids = {}
    for r in rows:
        kids.setdefault(r["ppid"], []).append(r)
    cpu, stack, seen = 0.0, [pid], set()
    by_pid = {r["pid"]: r for r in rows}
    while stack:
        p = stack.pop()
        if p in seen:
            continue
        seen.add(p)
        if p in by_pid:
            cpu += by_pid[p]["cpu"]
        stack.extend(r["pid"] for r in kids.get(p, ()))
    return cpu


def job_weight(cpu, fresh=False):
    """How much of a slot a running job fills: its tree's CPU in JOB_CORES-sized jobs, at least JOB_MIN.
    A job that took its slot in the last RECENT seconds counts as one whole job, since its load
    hasn't shown yet. On 2026-11-20 three of Notes's offloaded checks at about a core each filled
    the worker's two slots while it sat at 1.0 per core with 6 cores free."""
    if fresh:
        return 1.0
    return max(JOB_MIN, cpu / 100.0 / JOB_CORES)


# Heavy work that holds no slot: a build or test run started some other way, such as Planner's release
# suite running its steps on the worker over its own ssh (scripts/release-suite.py, SuiteHost), or an agent
# running `npm run typecheck` without heavy. On 2026-11-20 the suite's Swift tests took the worker to a
# load of 111 on 10 cores while heavy read "0 running" and kept the worker open to more. Each such tree
# fills slots by the CPU it uses (untracked_slots). A tree counts only while it uses UNTRACKED_CPU, so an orchestrator that
# waits on ssh or a watcher sitting idle takes no slot.
UNTRACKED_CPU = 50.0  # % CPU summed over the tree
_HEAVY_SCRIPTS = re.compile(
    r"^(test(:\S*)?|typecheck|build(:\S*)?|check(:\S*)?|lint|ui:check\S*|mac:(suite|build|land|test)\S*|"
    r"ios:(build|test|install)\S*)$")
_HEAVY_TOOLS = {"vitest", "tsc", "playwright", "tsx", "jest"}
_RUNNERS = {"npm", "pnpm", "yarn", "bun"}


def _words(command):
    return [os.path.basename(w) if i == 0 or w.startswith("/") else w
            for i, w in enumerate(command.split()[:6])]


def is_heavy_process(command):
    """Whether a command line is heavy itself (`heavy ...` or `python3 .../heavy ...`)."""
    w = _words(command)
    # macOS's /usr/bin/python3 shows as .../Python.app/Contents/MacOS/Python with the script after it.
    return bool(w) and (w[0] == "heavy" or (w[0].lower().startswith("python") and len(w) > 1 and w[1] == "heavy"))


def is_heavy_work(command):
    """Whether a command line starts a build or test run, read from its first words only, so a prompt or
    a shell's text that merely mentions one doesn't count."""
    w = _words(command)
    if not w:
        return False
    tool = w[0]
    if tool in ("xcodebuild", "swift-build", "swift-test"):
        return True
    if tool == "swift":
        return len(w) > 1 and w[1] in ("build", "test")
    if tool in _RUNNERS:
        if len(w) > 2 and w[1] == "run":
            return bool(_HEAVY_SCRIPTS.match(w[2]))
        return len(w) > 1 and w[1] in ("test", "t")
    if tool == "npx":
        return len(w) > 1 and os.path.basename(w[1]) in _HEAVY_TOOLS
    if tool == "node":
        for word in w[1:4]:
            name = os.path.basename(word)
            if name in _HEAVY_TOOLS or name.split(".")[0] in _HEAVY_TOOLS:
                return True
            if word == "--test" or word.startswith("--test-"):
                return True
    return False


def untracked_jobs(rows, min_cpu=UNTRACKED_CPU):
    """The heavy-class process trees on this Mac that no heavy process is above, busiest first.

    rows: [{"pid", "ppid", "cpu", "secs", "command"}]. A tree is the topmost heavy-work process in a chain
    and everything under it, so `npm run test:swift` and the Swift build and Convex backend under it are
    one job. A tree under heavy (it holds the slot) is heavy's own and not counted again."""
    by_pid = {r["pid"]: r for r in rows}
    kids = {}
    for r in rows:
        kids.setdefault(r["ppid"], []).append(r["pid"])
    roots = {}
    for r in rows:
        if not is_heavy_work(r["command"]):
            continue
        root, tracked, seen = r["pid"], False, set()
        p = r
        while p is not None and p["pid"] not in seen and p["pid"] > 1:
            seen.add(p["pid"])
            if is_heavy_process(p["command"]):
                tracked = True
                break
            if p is not r and is_heavy_work(p["command"]):
                root = p["pid"]
            p = by_pid.get(p["ppid"])
        if not tracked:
            roots[root] = True
    jobs = []
    for root in roots:
        cpu, stack, seen = 0.0, [root], set()
        while stack:
            pid = stack.pop()
            if pid in seen:
                continue
            seen.add(pid)
            cpu += by_pid[pid]["cpu"] if pid in by_pid else 0.0
            stack.extend(kids.get(pid, []))
        if cpu >= min_cpu:
            r = by_pid[root]
            text = " ".join(_words(r["command"]) + r["command"].split()[6:])
            jobs.append({"pid": root, "cmd": text if len(text) <= 60 else text[:57] + "...",
                         "cpu": round(cpu), "secs": r.get("secs")})
    return sorted(jobs, key=lambda j: -j["cpu"])


def untracked_slots(jobs):
    """The slots untracked jobs fill: their CPU in JOB_CORES-sized jobs, rounded, and at least one while
    any runs. A lone typecheck uses a core where a slot is sized for JOB_CORES, so eight agents' typechecks
    at a core each fill two slots, not eight."""
    if not jobs:
        return 0
    return max(1, int(sum(j["cpu"] for j in jobs) / 100.0 / JOB_CORES + 0.5))


GUI_WAIT = re.compile(r"(?:\S*/)?zsh (?:\S.*/)?gui-run\.sh(?: |$)")
GUI_JOB = re.compile(r"/bin/zsh -f \S.*/gui-run\.\w+/run\.zsh (\d+)")


def under_caller(rows):
    """rows with each job of Fleet's gui-run.sh moved from launchd to the gui-run.sh that waits for it, so a run's tree
    holds its work. Until 2026-12-30 every Fleet test sent over SSH, about 155 a day, ran 16 workers and filled a quarter of a
    slot, and five runs heavy put at 2.9 cores had all 18 of Forge's in use."""
    waits = {r["pid"] for r in rows if GUI_WAIT.match(r["command"])}
    for r in rows:
        job = GUI_JOB.fullmatch(r["command"].strip()) if r["ppid"] == 1 else None
        if job and int(job.group(1)) in waits:
            r["ppid"] = int(job.group(1))
    return rows


def process_rows(strict=False, timeout=3):
    """This Mac's processes for untracked_jobs, from one ps. strict, for a reading other processes share
    (read_processes), raises when ps exits nonzero or lists no process, since a partial table hides jobs."""
    done = subprocess.run(["/bin/ps", "-ax", "-o", "pid=,ppid=,pcpu=,etime=,command="], capture_output=True,
                          text=True, timeout=timeout, stdin=subprocess.DEVNULL, env=PS_ENV)
    if strict and done.returncode:
        raise subprocess.CalledProcessError(done.returncode, done.args)
    out = done.stdout
    rows = []
    for line in out.splitlines():
        parts = line.split(None, 4)
        if len(parts) < 5:
            continue
        try:
            rows.append({"pid": int(parts[0]), "ppid": int(parts[1]), "cpu": float(parts[2]),
                         "secs": etime_seconds(parts[3]), "command": parts[4]})
        except ValueError:
            continue
    if strict and not rows:
        raise subprocess.CalledProcessError(done.returncode, done.args, "no processes")
    return under_caller(rows)


SSHD = re.compile(r"(?:/usr/(?:sbin|libexec)/)?sshd(?:-session|-auth)?(?::|\s|$)")


def read_processes(timeout=3):
    """{"v": 1, "ts", "rows": [[pid, ppid, cpu]], "untracked": untracked_jobs, "sims": booted_simulators} from
    this Mac's two ps, with ts taken before the first, or None when ps -ax fails, exits nonzero or lists nothing.
    "sims" is None when ps -x failed or exited nonzero."""
    ts = time.time()
    try:
        rows = process_rows(strict=True, timeout=timeout)
    except (subprocess.SubprocessError, OSError):
        return None
    try:
        sims = _simulators(strict=True)
    except (subprocess.SubprocessError, OSError):
        sims = None
    return {"v": 1, "ts": ts, "rows": [[r["pid"], r["ppid"], r["cpu"]] for r in rows],
            "untracked": untracked_jobs(rows) if rows else [], "sims": sims, "ssh": ssh_connections(rows)}


def ssh_connections(rows):
    """How many SSH connections this Mac has open: launchd starts one sshd for each, so they're the ones whose parent
    is process 1. It matched launchd's own count on Forge (38) and ForgeB (42) on 2026-12-24."""
    return sum(1 for r in rows if r["ppid"] == 1 and SSHD.match(r["command"]))


def _number(x):
    """Whether x is an int or float, not a bool, strictly between -1e9 and 1e9: false for NaN, both infinities and
    an integer too big for a float, which json reads but sums and int() can't take."""
    return isinstance(x, (int, float)) and not isinstance(x, bool) and -1e9 < x < 1e9


def _pid(x):
    return isinstance(x, int) and not isinstance(x, bool)


def _fields(entry, checks):
    """Whether entry is a dict with each field in checks passing its check."""
    return isinstance(entry, dict) and all(check(entry.get(k)) for k, check in checks.items())


# The fields readers take from a shared table's entries: untracked_jobs's (untracked_slots, resources, the menu) and
# booted_simulators's (mac_line).
_JOB_FIELDS = {"pid": _pid, "cmd": lambda x: isinstance(x, str), "cpu": _number,
               "secs": lambda x: x is None or _number(x)}
_SIM_FIELDS = {"udid": lambda x: isinstance(x, str), "name": lambda x: isinstance(x, str), "hours": _number,
               "pid": _pid}


def _table_file(path, now, max_age):
    """The table at path when it is whole and its ps began 0 to max_age seconds before now, else None. Whole means
    every field a reader takes is there with its type, entries included, and each number is finite and under 1e9
    (_number), so a reader never fails partway through resources() and skips the memory gate."""
    try:
        with open(path) as f:
            table = json.load(f)
        age = now - float(table["ts"])
        ok = (table["v"] == 1 and isinstance(table["untracked"], list) and isinstance(table["sims"], list)
              and all(_fields(j, _JOB_FIELDS) for j in table["untracked"])
              and all(_fields(s, _SIM_FIELDS) for s in table["sims"])
              and isinstance(table["rows"], list)
              and all(isinstance(r, list) and len(r) == 3 and all(_number(x) for x in r) for r in table["rows"])
              and (table.get("ssh") is None or _number(table["ssh"])))
    except Exception:  # noqa: BLE001 - whatever another process left there is nothing usable
        return None
    return table if ok and 0 <= age <= max_age else None


def process_table(max_age=PROCS_MAX_AGE, path=None, now=None, stale=0, patient=False):
    """This Mac's process table as read_processes() gives it, shared through PROCS by every process that asks
    within max_age seconds of one another (docs/plans/heavy-express.md, D20 to D22): with 38 heavies waiting, each
    running its own two ps every 7 s took 0.75 of 18 cores on 2026-12-14.

    A caller that finds no whole table under max_age old refreshes it under a non-blocking flock on the lock file
    beside it: it reads the file again, runs both ps and replaces the file. A caller that finds the lock held waits
    up to PROCS_WAIT for the refresh and reads for itself, writing nothing, when there is still none. A failed ps is
    never written, a failed write still returns the reading, and max_age 0 reads and writes nothing. When ps -ax
    fails, "rows" is None and "untracked" empty, as resources() had them before.

    stale, for look(): a caller that finds another one refreshing, or whose own ps fails, takes a table up to that many
    seconds old. patient: the refresher's ps and the wait for it get LOOK_WAIT seconds."""
    if max_age > 0:
        path = path or PROCS
        clock = time.time if now is None else (lambda: now)
        old = max(max_age, stale)
        found = _table_file(path, clock(), max_age)
        if found:
            return found
        fd = None
        try:
            os.makedirs(os.path.dirname(path), exist_ok=True)
            fd = os.open(os.path.splitext(path)[0] + ".lock", os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600)
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            if fd is not None:
                found = _table_file(path, clock(), old) if stale else None
                if found:
                    os.close(fd)
                    return found
                deadline = time.monotonic() + (LOOK_WAIT if patient else LOOK_SOON if stale else PROCS_WAIT)
                while time.monotonic() < deadline:
                    time.sleep(0.05)
                    try:
                        fcntl.flock(fd, fcntl.LOCK_SH | fcntl.LOCK_NB)  # the refresher let go
                        break
                    except OSError:
                        pass
                os.close(fd)
                fd = None
                found = _table_file(path, clock(), old)
                if found:
                    return found
        if fd is not None:
            try:
                found = _table_file(path, clock(), max_age)  # another refresher finished between the read and the lock
                if found:
                    return found
                table = read_processes(LOOK_WAIT) if patient else read_processes()
                if table is not None and table["sims"] is not None:
                    try:
                        tmp = path + ".tmp"
                        with open(tmp, "w") as f:
                            json.dump(table, f)
                        os.replace(tmp, path)
                    except (OSError, TypeError, ValueError):
                        pass
                    return table
            finally:
                os.close(fd)
            found = _table_file(path, clock(), old) if stale and table is None else None
            return found or _own_table(table)
    return _own_table(read_processes())


def _own_table(table):
    """A reading of this caller's own, never written: read_processes()'s, or with ps -ax failed, no rows."""
    if table is None:
        return {"v": 1, "ts": time.time(), "rows": None, "untracked": [], "sims": booted_simulators()}
    return dict(table, sims=table["sims"] or [])


def min_slots(mac, cores):
    """The floor: the fixed count heavy used before 2026-11-19 (Laptop 3, the worker 2, in hosts.json),
    or cores // 6 for a Mac that names none."""
    configured = (MACS.get(mac) or {}).get("min_slots")
    if isinstance(configured, int) and configured > 0:
        return configured
    return max(1, int(cores // 6))


def max_slots(mac, cores):
    """The ceiling: max_slots in hosts.json (the worker 5), or cores // JOB_CORES."""
    configured = (MACS.get(mac) or {}).get("max_slots")
    if isinstance(configured, int) and configured > 0:
        return max(configured, min_slots(mac, cores))
    return max(min_slots(mac, cores), int(cores // JOB_CORES))


def mem_gate(r, fresh=0):
    """Why a reading's Mac takes no new job for memory, or None: swap over SWAP_GATE of its RAM, or free memory
    (free_gb, less JOB_GB for each job started in the last RECENT seconds) under FREE_GATE of it. Added 2026-12-10
    (user: "we ideally should have protections against something like this ever happening"), after Atlas (64 GB)
    sat at 24 to 37 GB of swap all day and memguard paused builds 121 times. A reading without ram_gb, from an
    older copy, passes."""
    ram = (r or {}).get("ram_gb")
    if not ram:
        return None
    swap, free = r.get("swap_gb"), r.get("free_gb")
    if swap is not None and swap > SWAP_GATE * ram:
        return f"swap at {swap:.0f} GB, over {SWAP_GATE:.0%} of its {ram:.0f} GB of RAM"
    if free is not None and free - fresh * JOB_GB < FREE_GATE * ram:
        return f"only {max(0.0, free - fresh * JOB_GB):.0f} GB free, under {FREE_GATE:.0%} of its {ram:.0f} GB of RAM"
    return None


def no_memory(r, fresh=0):
    """Why a reading's Mac has no memory for a run whose own JOB_GB is one of the fresh ones, as a phrase after its name, or None."""
    gate = mem_gate(r)
    if gate or r.get("mem_gate"):
        return f"its memory gate is closed ({gate or r['mem_gate']})"
    after = mem_gate(r, fresh)
    return f"one more run would leave it {after}" if after else None


def idle_short(r, new=1):
    """no_memory for a Mac that runs nothing, so no run that ends will make the room, or None. new is the runs to start. None also when
    the reading leaves out what this rests on, or a hold or load that will end stops the Mac: it is a Mac to wait for then."""
    if not r or not r.get("ram_gb") or r.get("free_gb") is None or r.get("jobs") != 0 or r.get("slots_used") or r.get("slots_recent") \
            or reading_held(r) or overloaded(r):
        return None
    return no_memory(r, new)


def daily_under(r):
    """The load per core under which the daily Mac takes builds, at reading r."""
    return BURN_UNDER if r.get("burn") else DAILY_UNDER


def slot_math(r, mac=None):
    """Adds "room" (how many more heavy jobs start now), "slots" (the jobs running plus room),
    "jobs" (the jobs running), "slots_load" (what they fill, by the CPU they use), "min_slots", and
    "max_slots" to a reading with cores, free_cores, free_gb, slots_used, and optionally slots_recent,
    slots_untracked, untracked, slot_weights, and untracked_load.

    Jobs fill slots by the CPU their trees use (job_weight): a job on one core fills a quarter of a slot,
    a Swift build on eight fills two. A reading without slot_weights, from a copy older than 2026-11-20,
    counts each heavy slot as one. The jobs running are heavy's slots in use plus the builds and test
    runs heavy didn't start (untracked_jobs), so no Mac sends work into a Mac they fill.

    The capacity, in slots, is the floor (min_slots) whatever the CPU reads: idle ticks sit near zero
    whenever agents and reniced background work keep the cores busy, which on 2026-11-19 cut Laptop to
    one slot at 2.6 per core and left jobs waiting 17 to 30 minutes. Free cores raise it above the floor,
    one slot per JOB_CORES, up to max_slots. Room is the capacity the jobs leave, in whole jobs. Free
    memory, which is what fails, can lower it below the floor: room is never more than one job per JOB_GB
    free. A slot taken in the last RECENT seconds counts as a whole job, and its memory and cores as
    spent, since its load hasn't shown yet. No Mac runs more than JOB_LIMIT times max_slots jobs, and a
    Mac running none has room for one (room_any), so work never stalls.

    Since 2026-12-10 two rules close room on top of that, whatever the slots say: a Mac that fails a memory gate
    (mem_gate: swap over SWAP_GATE of its RAM, or under FREE_GATE of it free) and the daily Mac at DAILY_UNDER per
    core or more. The daily Mac also runs at most DAILY_JOBS jobs. room_any keeps the room without the two rules,
    for a run that can't go anywhere else."""
    floor, cap = min_slots(mac, r["cores"]), max_slots(mac, r["cores"])
    used, fresh = r.get("slots_used", 0), r.get("slots_recent", 0)
    weights = r.get("slot_weights")
    tracked = sum(weights) if weights is not None else float(used)
    if r.get("untracked_load") is not None:
        untracked = r["untracked_load"]
    else:
        untracked = float(r.get("slots_untracked", 0))
    count = used + (len(r["untracked"]) if r.get("untracked") is not None else r.get("slots_untracked", 0))
    load = tracked + untracked
    capacity = float(floor)
    if r.get("free_cores") is not None:
        spare = max(0.0, r["free_cores"] - fresh * JOB_CORES) / JOB_CORES
        capacity = max(capacity, min(float(cap), load + spare))
    room = int(capacity - load + 1e-9)
    if r.get("free_gb") is not None:
        room = min(room, int(max(0.0, r["free_gb"] - fresh * JOB_GB) // JOB_GB))
    room = max(0, min(room, JOB_LIMIT * cap - count))
    extra = (MACS.get(mac) or {}).get("extra_job_gb")
    if extra:  # Ember: a job beside another only with this much memory free, and never more than max_slots
        spare_gb = None if r.get("free_gb") is None else r["free_gb"] - fresh * JOB_GB
        if count and (spare_gb is None or spare_gb < extra):
            room = 0
        room = max(0, min(room, 1, cap - count))
    # An overloaded Mac (overloaded()) takes no new job while any runs, and one at most when none does. The
    # CPU-weighted count reads a thrashing Mac as nearly empty, since jobs stalled on memory and disk use little
    # CPU: on 2026-11-21 Laptop sat at 11 per core with 7 heavy jobs on 5 cores and still showed room for 1
    # more. Workers also protect remote sessions from queues of processes waiting on disk at low CPU use.
    limit = worker_cap(mac)
    high = limit is not None and r.get("per_core") is not None and r["per_core"] >= limit
    # The five-minute load outlasts its burst: on 2026-12-27 and 28 it alone kept VForge closed for 117 minutes with
    # the one-minute load under 2 per core and over half the CPU idle, while runs waited 5 to 40 minutes for a slot.
    # A settled worker takes one new job each RECENT seconds, so the next builds don't all land on it at once, which is
    # why the higher of the two loads is read.
    now, cpu = r.get("one_per_core"), r.get("cpu_busy")
    r["settled"] = high and now is not None and now < SETTLED_LOAD and cpu is not None and cpu < SETTLED_CPU
    # Work at macOS's background priority gives way to a build, so a load made of it says nothing about room. resources()
    # adds ordinary_ready only while BACKGROUND_TRIAL is on. RUNAWAY stays closed whatever the load is made of.
    ready = r.get("ordinary_ready")
    r["gives_way"] = bool(high and not r["settled"] and ready is not None and ready < BUSY * r["cores"]
                          and cpu is not None and cpu < SATURATED and r["per_core"] < RUNAWAY)
    r["settled"] = r["settled"] or r["gives_way"]
    r["worker_capped"] = high and not r["settled"]
    over = r.get("per_core") is not None and overloaded(r)
    if over:
        room = 0 if count else min(room, 1)
    elif r["settled"]:
        room = 0 if fresh else min(room, 1)
    r["overloaded"] = over
    if count == 0:
        room = max(room, 1)
    daily = (MACS.get(mac) or {}).get("role") == "daily"
    if daily:  # your laptop: never more than DAILY_JOBS at once
        room = max(0 if count else 1, min(room, DAILY_JOBS - count))
    # room_any is what a Mac runs when the run can't go anywhere else: the rules above, with the floor of one job.
    # room, what routing reads, also closes a Mac that fails a memory gate (mem_gate) and the daily Mac at
    # DAILY_UNDER per core or more. heavy's own slot count reads room_any, except on a gated Mac.
    r["room_any"] = room
    gate = mem_gate(r, fresh)
    r["mem_gate"] = gate
    r["daily_busy"] = bool(daily and r.get("per_core") is not None and r["per_core"] >= daily_under(r))
    if gate or r["daily_busy"]:
        room = 0
    r["room"] = room
    r["jobs"] = count
    r["slots"] = used + r.get("slots_untracked", 0) + room
    r["slots_load"] = round(load, 2)
    r["min_slots"], r["max_slots"] = floor, cap
    return r


def _table_math(table, holders):
    """resources()'s keys from a process table: the untracked jobs and their slots, the simulators, and with rows,
    each slot's weight, the untracked load and the cores heavy's jobs use."""
    rows = None if table["rows"] is None else [{"pid": p, "ppid": pp, "cpu": c} for p, pp, c in table["rows"]]
    untracked = table["untracked"]
    out = {"slots_untracked": untracked_slots(untracked), "untracked": untracked, "sims": table["sims"],
           "ssh": table.get("ssh")}
    if rows is not None:
        cpus = [tree_cpu(rows, pid) if pid else 0.0 for pid, _ in holders]
        out["slot_weights"] = [round(job_weight(c, fresh), 2) for c, (_, fresh) in zip(cpus, holders)]
        out["untracked_load"] = round(sum(job_weight(j["cpu"]) for j in untracked), 2)
        out["heavy_cores"] = round((sum(cpus) + sum(j["cpu"] for j in untracked)) / 100.0, 1)
    return out


def trial_ready(mac):
    """ordinary_ready() on a worker that the load cap closes and the background load trial may open, else None."""
    if not background_trial():
        return None
    one, five, _ = os.getloadavg()
    cap = worker_cap(mac)
    return ordinary_ready() if cap is not None and cap <= per_core(one, five, os.cpu_count() or 1) < RUNAWAY else None


def look(mac=None, patient=False):
    """What resources() needs ps for, as its seen. heavy looks just before it takes take.lock. Until 2027-01-01 it ran ps
    while it held the lock: with Atlas at 10 per core that took 1.2 s a turn, so each of 96 waiting runs had its turn every
    two minutes, and a slot kept for a run elsewhere (ASK_KEPT, 29 s) ended before that run looked again."""
    ready = trial_ready(mac or this_mac())
    return {"at": time.time(), "ready": ready, "table": process_table(stale=LOOK_KEPT, patient=patient)}


def _seen_table(seen):
    """The newer of seen's process table and the one another run has shared since, or a new reading when both are over LOOK_KEPT
    old. That one runs ps under heavy's take.lock, as every try did before, and only for a try that waited that long for it."""
    now = time.time()
    age = now - seen["table"]["ts"]
    kept = seen["table"] if 0 <= age <= LOOK_KEPT else None
    return _table_file(PROCS, now, age if kept else LOOK_KEPT) or kept or process_table()


def resources(mac=None, slot_dir=None, power=True, seen=None):
    """This Mac's free cores, memory, swap, booted simulators, and slots, with the slot math, and with power its
    live thermal state and nice.py's last power tick (power_reading; a file read, no ioreg). heavy's slot count
    passes power=False: it holds take.lock while it reads, and slot math never uses them. It passes seen, what it read
    before the lock (look), so no ps runs here."""
    cores = os.cpu_count() or 1
    mac = mac or this_mac()
    # Counted first, since it can take seconds: the load, CPU and memory that slot_math decides on are read after it.
    if seen is None:
        ready = trial_ready(mac)
    else:
        ready = seen["ready"] if 0 <= time.time() - seen["at"] <= READY_FRESH else None  # an older count opens nothing
    cpu = cpu_sample()
    idle = cpu["idle"]
    held_names, copying = [], []
    holders = slot_holders(slot_dir or SLOT_DIR, names=held_names, copying=copying)
    land_free = LAND_SLOT not in held_names
    out = {"free_cores": round(cores * idle, 1) if idle is not None else None,
           "cpu_busy": round(1.0 - idle, 3) if idle is not None else None, "cpu_saturated": cpu["saturated"],
           "slots_used": len(holders),
           "slots_recent": sum(1 for _, fresh in holders if fresh),
           "slots_copying": len(copying),  # past RECENT and yet to begin: only a claim's memory counts them (heavy's slot_count)
           "land_free": land_free}
    # The process table may be another heavy's, up to PROCS_MAX_AGE old; the slots above are this call's own, and a
    # slot taken since the table was read counts as a whole job (job_weight's fresh), so none goes uncounted. Whatever
    # in the shared table makes the math fail, this call reads its own, so the memory read below always happens.
    try:
        out.update(_table_math(process_table() if seen is None else _seen_table(seen), holders))
    except Exception:  # noqa: BLE001 - any content of the shared file
        out.update(_table_math(process_table(max_age=0), holders))
    out.update(memory())
    saving = None
    if power:
        out["disk_free_gib"] = disk_free_gib()
        out.update(power_reading())
        out["thermal"] = thermal_state()
        found = saver_state(mac, max_age=SAVER_SHARED, burn=True)
        if found and found.get("builds_here"):
            out["burn"] = True  # before slot_math, which gives it more load to build under
        elif found:
            saving = found["mode"]
    out["cores"] = cores
    one, five, _ = os.getloadavg()
    out["per_core"], out["one_per_core"] = round(per_core(one, five, cores), 2), round(one / cores, 2)
    if ready is not None and background_trial():  # the trial can end while the count runs
        out["ordinary_ready"] = ready
    slot_math(out, mac)
    del out["cores"]
    if saving:
        # The daily Mac in a battery saver mode runs no builds or tests (docs/plans/battery-saver.md, decision 5).
        out["saver"], out["room"] = saving, 0
    return out


def local_load(skip=None, with_resources=True):
    """This Mac's reading. held lists its live UI holds, leaving out those of skip, which defaults to
    this process's own ancestors so a UI check's own builds aren't held up by its hold. With resources,
    it also has free cores and memory, swap, simulators, and the slot math."""
    one, five, _ = os.getloadavg()
    result = reading(one, five, os.cpu_count() or 1, "local")
    held = holds()
    if held:  # ps -A only when something holds this Mac
        skip = ancestors() if skip is None else skip
        held = [h for h in held if h["pid"] not in skip]
    result["held"] = held
    result["health"] = health()
    if with_resources:
        try:
            result.update(resources())
        except Exception:  # noqa: BLE001 - a reading without them still routes by load
            pass
    return result


HEALTH = os.path.expanduser("~/.local/state/fleet-health/status.json")
HEALTH_FRESH = 20 * 60  # the check runs every 5 minutes; older than this, it isn't running


def health(path=HEALTH, now=None):
    """This Mac's last health check (the Fleet repo's scripts/fleet-health) as {"stops", "failing"}: the work
    its failures stop ("sessions", "builds", "ui") and each failing check's name and detail. None when it
    hasn't run in HEALTH_FRESH, so a Mac without the check routes as before. Added 2026-11-25."""
    try:
        with open(path) as f:
            s = json.load(f)
        if (now or time.time()) - float(s["time"]) > HEALTH_FRESH:
            return None
    except (OSError, ValueError, KeyError, TypeError):
        return None
    failing = [f"{c['name']} ({c['detail']})" if c.get("detail") else c["name"]
               for c in s.get("checks", []) if c.get("ok") is False]
    return {"stops": s.get("stops") or [], "failing": failing,
            "stopping": dict((c["name"], c["stops"]) for c in s.get("checks", []) if c.get("stops"))}


def with_screen(h, console_uid=None):
    """health() with a failing "screen" check added when nobody is logged in to this Mac's screen (/dev/console
    is root's): a GUI test there fails at once ("gui-run: nobody is logged in"), as the Studio's did on
    2026-12-15 after its session logged out. It stops builds, so heavy sends this Mac none."""
    try:
        uid = os.stat("/dev/console").st_uid if console_uid is None else console_uid
    except OSError:
        return h
    if uid != 0:
        return h
    h = dict(h or {"stops": [], "failing": [], "stopping": {}})
    h["failing"] = [*h.get("failing", []), "screen (nobody is logged in)"]
    h["stopping"] = {**h.get("stopping", {}), "screen": ["builds", "ui"]}
    h["stops"] = sorted(set(h.get("stops", [])) | {"builds", "ui"})
    return h


def health_stops(r, work):
    """The failing checks' names that stop work ("builds", "sessions" or "ui") on a reading's Mac, or []."""
    h = (r or {}).get("health") or {}
    return [name for name, stops in (h.get("stopping") or {}).items() if work in stops]


# Load per core one session adds to a Mac in spread()'s plan: 1.8 load on 18 cores. An estimate, not a measurement
# (docs/plans/away-spread.md decision 4); the first spread Check-in's sample.py --history says whether to change it.
SESSION_STEP = 0.1


# The projects whose sessions a rented Mac takes, as {ParaDev project ID: name}: the ones that land from it through
# GitHub or its own logins, with no shell into your Macs (docs/plans/rented-sessions.md). The rented Mac's own
# ParaDev has exactly these set up, and away sends nothing to one that has another. A slice that makes another project
# land from there adds its line here and sets it up there. IDs, since two projects can share a name ("website").
RENTED_PROJECTS = {}


def takes_project(facts, project_id):
    """Whether the Mac with this hosts.json entry takes a session of this ParaDev project: a rented Mac only one in
    RENTED_PROJECTS, and never one whose project isn't known; any other Mac takes them all."""
    return (facts or {}).get("rented") is not True or project_id in RENTED_PROJECTS


def starts_project(facts, project_id):
    """Whether a fresh session of this project may be sent to the Mac with this hosts.json entry: one it takes and that
    its "starts_elsewhere" doesn't list. That holds a project whose work keeps needing another Mac (docs/adr/macs-and-load.md,
    2026-12-25). A session already there still lands as before, and naming the Mac with "@" in the launcher still starts
    one there."""
    elsewhere = (facts or {}).get("starts_elsewhere")
    return takes_project(facts, project_id) and project_id not in (elsewhere if isinstance(elsewhere, list) else [])


def takes_sessions(facts, spare=False, rented=False):
    """The fixed part of session_targets' rule, from a Mac's hosts.json entry alone: not the daily Mac, not one marked
    "sessions": false, and, unless spare, not one marked "spare". A rented Mac is one only for a caller that passes
    rented, and then by "rented_projects": true: away and a fresh session's pick (session-load.py) do, since they ask
    which project the session is in. Its "sessions" stays false for the readers that don't call this."""
    if not isinstance(facts, dict) or facts.get("role") == "daily" or (facts.get("spare") and not spare):
        return False
    if facts.get("rented") is True:
        return rented and facts.get("rented_projects") is True
    return facts.get("sessions") is not False


def session_targets(readings, here=None, macs=None, spare=False, rented=False):
    """[(mac, load per core)] of the Macs that take sessions moved off here, in hosts.json's order: each passes
    takes_sessions, answered its load read (readings[mac] isn't None and has a load), and isn't stopped by its health
    check. away spreads its moves over them, rented Macs included, and session-load.py's session_worker picks a fresh
    session's Mac from them, spare Macs included."""
    macs = MACS if macs is None else macs
    here = here or this_mac()
    found = []
    for mac, facts in macs.items():
        if mac == here or not takes_sessions(facts, spare, rented):
            continue
        r = readings.get(mac)
        if r is None or r.get("per_core") is None or health_stops(r, "sessions"):
            continue
        found.append((mac, r["per_core"]))
    return found


def spread(sessions, targets, step=SESSION_STEP):
    """{session: mac}: one plan for a batch of moves, made before the first. sessions maps each session to the Macs it
    may go to, in listing order; targets is session_targets' list. A session with one allowed Mac (one pinned to the
    ui worker, or blocked on every other) is placed first. Each other session, in order, goes to the allowed Mac with
    the lowest projected load: its load per core at the start plus step for each session this plan already gave it.
    Ties go to the Mac earlier in targets. A session with no allowed Mac among targets is left out."""
    start = dict(targets)
    rank = {mac: number for number, (mac, load) in enumerate(targets)}
    given = {mac: 0 for mac in start}
    plan = {}

    def place(session, allowed):
        options = [mac for mac in allowed if mac in start]
        if not options:
            return
        # Rounded, so 0.4 + 10 steps ties 1.4 rather than losing to float error.
        mac = min(options, key=lambda m: (round(start[m] + step * given[m], 9), rank[m]))
        plan[session] = mac
        given[mac] += 1

    forced = [(s, allowed) for s, allowed in sessions.items() if len([m for m in allowed if m in start]) == 1]
    for session, allowed in forced:
        place(session, allowed)
    for session, allowed in sessions.items():
        if session not in plan:
            place(session, allowed)
    return {session: plan[session] for session in sessions if session in plan}


def builds_state(mac=None):
    """What Fleet's Macs item shows about builds on this Mac: {"waiting", "room", "full"}. waiting is how many heavy
    runs wait here (waiting_runs), None when their folder can't be listed. room is how many more jobs heavy would
    start now, and full says in refusal()'s order why that's 0: "held", "saver", "heat", "adapter", "battery",
    "health", "load", "memory" or "jobs"."""
    mac = mac or this_mac()
    try:
        waiting = len(waiting_runs())
    except OSError:
        waiting = None
    r = resources(mac)
    r["held"], r["health"] = holds(), with_screen(health())
    full = []
    if reading_held(r):
        full.append("held")
    if r.get("saver") in SAVER_MODES:
        full.append("saver")
    if power_busy(r):
        full.append("heat" if power_hits(r)["thermal"] else "battery" if r.get("on_battery") else "adapter")
    if health_stops(r, "builds"):
        full.append("health")
    if r["overloaded"] and r["room"] < 1 or r.get("daily_busy"):
        full.append("load")
    if gated(r):
        full.append("memory")
    if not full and r["room"] < 1:
        full.append("memory" if r.get("free_gb") is not None and r["free_gb"] < JOB_GB else "jobs")
    return {"waiting": waiting, "room": 0 if full else r["room"], "full": full}


# Another Mac's load, its core count, its live UI holds, and its resources, in one round trip. A copy of this
# file older than 2026-11-19 ignores --probe and prints only the holds.
# mac-load's folder, relative to home: the source the sampler, heavy and the hooks run from.
MACLOAD_REL = ".local/share/fleet/mac-load"
def remote_command(wait):
    """The one round trip, its python stopped on the far Mac once the caller's wait is over (bounded)."""
    return ("sysctl -n vm.loadavg hw.ncpu; "
            + bounded(wait, "/usr/bin/python3 ~/%s/hostload.py --holds --probe" % MACLOAD_REL) + " 2>/dev/null")


def parse_remote(out):
    """remote_command's output: "{ 1.23 4.56 7.89 }", the core count, the holds as JSON, then the resources
    as JSON. An older copy of this file prints no resources, and one older still no holds."""
    lines = out.splitlines()
    load = lines[0].split()
    result = reading(float(load[1]), float(load[2]), int(lines[1].strip()), "ssh")
    try:
        held = json.loads(lines[2]) if len(lines) > 2 else []
    except ValueError:
        held = []
    result["held"] = held if isinstance(held, list) else []
    try:
        extra = json.loads(lines[3]) if len(lines) > 3 else None
    except ValueError:
        extra = None
    if isinstance(extra, dict):
        result.update({k: v for k, v in extra.items() if k not in result})
    return result


def connected(alias, limit=1.0):
    """Whether the shared connection to a Mac is open, asked within limit seconds. It asks the local ssh only, so it
    takes milliseconds."""
    try:
        return subprocess.run(["ssh", *SSH_OPTS, "-O", "check", alias], stdout=subprocess.DEVNULL,
                              stderr=subprocess.DEVNULL, stdin=subprocess.DEVNULL, timeout=limit).returncode == 0
    except (subprocess.SubprocessError, OSError):
        return False


READERS = {}  # {mac: (the last patient read this process started for it, when)}
READER_SECS = 150.0  # twice what menu.py gives a patient read (PATIENT_SECS): one still running then is stuck


def connect(mac):
    """Starts menu.py's patient read of a Mac, which has a minute to open the shared connection and runs once at a
    time per Mac. It outlives this process, which doesn't wait for it. The one-at-a-time lock is taken by menu.py
    itself, so a reader that hangs before its first line holds none: while the last one this process started is still
    running, it starts no other. On 2026-12-25 one waiting heavy had 827 of them on a Mac whose protected reads hung.
    One still running after READER_SECS is ended, and the next call after it's gone starts another."""
    last, began = READERS.get(mac, (None, 0.0))
    if last is not None and last.poll() is None:
        if time.monotonic() - began > READER_SECS:
            last.kill()
        return
    try:
        READERS[mac] = (subprocess.Popen(
            ["/usr/bin/python3", "-I", os.path.join(os.path.dirname(os.path.realpath(__file__)), "menu.py"), "patient", mac],
            stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True),
            time.monotonic())
    except OSError:
        pass


def wait_connected(mac, alias, wait):
    """Whether the shared connection opens within wait seconds. A Mac that stayed silent through a wait in the last
    CONNECT_AGAIN seconds gets none, so one that's off doesn't hold up every run."""
    silent = os.path.join(STATE, "silent-%s" % mac)
    try:
        if 0 <= time.time() - os.path.getmtime(silent) < CONNECT_AGAIN:
            return False
    except OSError:
        pass
    until = time.monotonic() + wait
    while True:
        left = until - time.monotonic()
        if left <= 0:
            break
        if connected(alias, min(1.0, left)):  # never past wait, which snapshot()'s join counts on
            return True
        time.sleep(0.5)
    try:
        os.makedirs(STATE, exist_ok=True)
        with open(silent, "w"):
            pass
        os.utime(silent)
    except OSError:
        pass
    return False


def probe(alias):
    """One read of a Mac over ssh, or None when it misses SSH_TIMEOUT or fails."""
    try:
        r = subprocess.run(["ssh", *SSH_OPTS, alias, remote_command(SSH_TIMEOUT)], capture_output=True,
                           text=True, timeout=SSH_TIMEOUT, stdin=subprocess.DEVNULL)
        if r.returncode != 0:  # a probe that failed or was stopped leaves the load lines alone, not a reading
            return None
        return parse_remote(r.stdout)
    except (subprocess.SubprocessError, OSError, ValueError, IndexError):
        return None


def remote_load(mac, use_cache=True):
    """The other Mac's reading, or None when it doesn't answer. With no shared connection open it starts one, and
    after a miss waits CONNECT_WAIT[0] seconds for it and reads once more."""
    alias = MACS[mac]["ssh"]
    if use_cache:
        try:
            with open(CACHE) as f:
                cached = json.load(f).get(mac)
            if cached and time.time() - cached["ts"] < CACHE_TTL:
                return dict(cached["reading"], source="cache")
        except (OSError, ValueError, KeyError, TypeError):
            pass
    opening = not connected(alias)
    if opening:
        connect(mac)
    result = probe(alias)
    if result is None and CONNECT_WAIT[0] > 0:
        if not opening and not connected(alias):  # the connection closed between the check and the read
            connect(mac)
            opening = True
        if opening and wait_connected(mac, alias, CONNECT_WAIT[0]):
            result = probe(alias)
    if result is None:
        return None
    try:
        os.makedirs(STATE, exist_ok=True)
        try:
            with open(CACHE) as f:
                data = json.load(f)
        except (OSError, ValueError):
            data = {}
        data[mac] = {"ts": time.time(), "reading": result}
        tmp = CACHE + f".{os.getpid()}"
        with open(tmp, "w") as f:
            json.dump(data, f)
        os.replace(tmp, CACHE)
    except OSError:
        pass
    return result


def choose(here_per_core, there_per_core, here_held=False, there_held=False):
    """"here", "there", or "busy" (both overloaded: queue here, or narrow the run).
    A Mac a UI check holds counts as busy whatever its load: work leaves it for the other Mac when that
    one is under BUSY, and the other Mac never sends it any."""
    if there_held:
        there_per_core = None
    if here_held:
        return "there" if there_per_core is not None and there_per_core < BUSY else "busy"
    if here_per_core < BUSY:
        return "here"
    if there_per_core is not None and there_per_core < BUSY and there_per_core <= here_per_core * CLEAR_RATIO:
        return "there"
    return "busy"


def room(r, fallback=False):
    """How many more heavy jobs a reading's Mac takes now. A reading from a copy of this file older than
    2026-11-19 has no slot math; it counts as room for one while under BUSY. With fallback (every Mac fails a
    memory gate, all_over), a gated Mac running no job has room for one, as every Mac did before 2026-12-10.
    For a land-queue job (LAND), a Mac with no room whose land slot is free has room for one, unless a memory gate
    or the daily Mac's load closes it."""
    if not r:
        return 0
    found = slot_room(r, fallback)
    if found < 1 and LAND[0] and r.get("land_free") and not gated(r) and not r.get("daily_busy"):
        return 1
    return found


def slot_room(r, fallback=False):
    """room() for any job: the slot math's room, without the land slot."""
    if fallback and gated(r) and not r.get("jobs") and not r.get("daily_busy"):
        return max(1, r.get("room") or 0)
    if r.get("room") is not None:
        return r["room"]
    return 0 if overloaded(r) else 1


def gated(r):
    """A reading's memory gate phrase (mem_gate), from its slot math or worked out from its memory fields."""
    if not r:
        return None
    return r.get("mem_gate") or mem_gate(r)


def all_over(mine, theirs):
    """True when this Mac and every other Mac that answered and takes builds fail a memory gate: only then does a
    gated Mac running no job get room for one (user, 2026-12-10)."""
    return bool(gated(mine)) and all(gated(r) for mac, r in theirs.items() if r and takes_builds(mac))


# The daily Mac travels, so its link to your Macs at home can drop packets while a rented Mac's is clean. On
# 2026-12-19 the home line lost 18 to 28% past its router and VForge's lost none; over 6 hours, runs sent home took a
# median of 21 s to start against 4 s there. sample.py pings each worker once a minute (link_tick), and rank puts a
# worker whose link is losing packets after every other worker with room, until it recovers.
LINKS = os.environ.get("MAC_LOAD_LINKS") or os.path.join(STATE, "link-loss.json")  # {mac: [[time, sent, answered]]}
LINK_PINGS, LINK_EVERY = 20, 0.2   # one minute's pings to a Mac, 4 s in all
LINK_SECS = 360.0                  # how far back a Mac's loss counts: its last 5 or 6 minutes, about 100 pings
LINK_MIN_SENT = 60                 # fewer pings than this is no reading
LINK_LOSSY = 0.05                  # the share lost from which a link is lossy; 100 pings at 1% lose 5 about once in 300


def ping_counts(text):
    """(sent, answered) from ping's summary line, or None. A Mac that answered none is None too: asleep, or a network
    that drops pings, which says nothing about a link ssh may still cross."""
    m = re.search(r"(\d+) packets transmitted, (\d+) packets received", text or "")
    return (int(m[1]), int(m[2])) if m and int(m[2]) else None


def ping_link(alias, run=subprocess.run):
    """ping_counts for alias's hostname, or None. Your Macs at home have a ProxyCommand that tries a cable and the
    home network first and then that same hostname over Tailscale, which takes the home network too when both are on it."""
    try:
        config = run(["ssh", "-G", alias], capture_output=True, text=True, timeout=5, stdin=subprocess.DEVNULL).stdout
        facts = dict(line.split(" ", 1) for line in config.splitlines() if " " in line)
        host = facts.get("hostname")
        if not host or host.startswith("-"):
            return None
        return ping_counts(run(["/sbin/ping", "-q", "-c", str(LINK_PINGS), "-i", str(LINK_EVERY), host], capture_output=True,
                               text=True, timeout=LINK_PINGS * LINK_EVERY + 6, stdin=subprocess.DEVNULL).stdout)
    except (subprocess.SubprocessError, OSError):
        return None


def link_tick(path=None, now=None, ping=ping_link):
    """On the daily Mac, adds one ping reading of each other Mac to LINKS and drops the old ones. sample.py runs it each
    minute. Does nothing on a worker, which shares the home network."""
    here = this_mac()
    if here is None or not is_daily(here):
        return
    path, now = path or LINKS, time.time() if now is None else now
    found = {}
    threads = [threading.Thread(target=lambda mac=mac: found.update({mac: ping(MACS[mac]["ssh"])}), daemon=True)
               for mac in others(here)]
    for t in threads:
        t.start()
    for t in threads:
        t.join(LINK_PINGS * LINK_EVERY + 12)
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path + ".lock", "w") as lock:  # a sample run by hand can overlap launchd's
        fcntl.flock(lock, fcntl.LOCK_EX)
        kept = {mac: [row for row in rows if now - LINK_SECS < row[0]] for mac, rows in read_links(path).items()}
        for mac, counts in list(found.items()):
            if counts:
                kept.setdefault(mac, []).append([now, *counts])
        with open(path + ".tmp", "w") as f:
            json.dump(kept, f)
        os.replace(path + ".tmp", path)


def read_links(path=None):
    try:
        with open(path or LINKS) as f:
            return {mac: [(float(t), int(sent), int(got)) for t, sent, got in rows] for mac, rows in json.load(f).items()}
    except (OSError, ValueError, TypeError, AttributeError):
        return {}


def link_losses(path=None, now=None):
    """{mac: share of pings lost over LINK_SECS}, only for Macs with LINK_MIN_SENT pings that recent."""
    now, out = time.time() if now is None else now, {}
    for mac, rows in read_links(path).items():
        recent = [row for row in rows if now - LINK_SECS < row[0] <= now + 60]
        sent = sum(row[1] for row in recent)
        if sent >= LINK_MIN_SENT:
            out[mac] = 1 - sum(row[2] for row in recent) / sent
    return out


def lossy(r):
    """Whether a reading's "link_loss" (snapshot()) is bad enough to send its Mac's runs elsewhere first."""
    return ((r or {}).get("link_loss") or 0.0) >= LINK_LOSSY


def rank(mac, r):
    """The sort key for Macs with room, best first under max(): the daily Mac after every worker (is_daily), then a
    worker whose link is losing packets after the others (lossy), then the most free memory in whole JOB_GB jobs, then the
    fastest (speed_rank), then the most room, then the lowest load per core. Whole jobs, so the speed decides between
    Macs a few GB apart. Added 2026-12-10: picking the fastest first sent every run to Atlas while it swapped 37 GB and
    Laptop's 128 GB sat idle."""
    free = (r or {}).get("free_gb")
    jobs = int(free // JOB_GB) if free is not None else 0
    return (not is_daily(mac), not lossy(r), jobs, -speed_rank(mac), room(r), -(r or {}).get("per_core", 0.0))


def is_daily(mac):
    """Whether mac is the daily Mac: hosts.json's "daily" role, or None, which choose_among passes for the daily Mac
    ranking itself. It ranks after every worker with room, a last resort (user, 2026-12-10: "just want to have a
    higher perf threshold and generally more as last resort")."""
    return mac is None or (MACS.get(mac) or {}).get("role") == "daily"


def speed_rank(mac):
    """A Mac's place among the Macs a run can go to, 0 the fastest: hosts.json lists the Macs most powerful first.
    The daily Mac ranks last, so a worker never prefers your laptop, and a Mac not in hosts.json ranks with
    it. Added 2026-11-25: picking by room alone sent runs to Ember, whose slots go to 5, over the faster Atlas."""
    keys = [k for k in MACS if MACS[k].get("role") != "daily"]
    return keys.index(mac) if mac in keys else len(keys)


def rented(mac):
    """Whether mac is a Mac the user rents ("rented": true). A worker sends one of its runs there whenever that Mac
    is at most CLEAR_RATIO of the worker's load per core and the worker is at RENTED_FLOOR per core or more, even with
    slots of its own free (choose_among). A rented Mac takes only a command its patterns take (ALLOWED,
    takes_builds), so the rule never sends it anything else. Added 2026-12-18 (user): a rented Mac sat at 0.7 per
    core while a worker ran 556 runs itself at around 4 per core, because the worker had free slots."""
    return (MACS.get(mac) or {}).get("rented") is True


def early_floor(mac):
    """The load per core from which a worker with room of its own still sends a run to mac, once mac is at most
    CLEAR_RATIO of that load: RENTED_FLOOR for a rented Mac, SPREAD_FLOOR for a worker of your own, None for a
    spare Mac or the daily one, which take only what fits nowhere else. Own workers since 2026-12-19 (user: "why aren't
    they automatically balancing"): Atlas sat at 4 to 5 per core for hours with its CPU under SATURATED, so it never
    counted as overloaded, always had a slot free, and kept 310 minutes of runs in 6 hours while Forge had room."""
    facts = MACS.get(mac) or {}
    if facts.get("rented") is True:
        return RENTED_FLOOR
    return None if is_daily(mac) or facts.get("spare") or not facts else SPREAD_FLOOR


DISK_MIN_GIB = 30  # heavy's MIN_FREE, the least free disk it takes a sent build with


def takes_builds(mac):
    """Whether heavy may send another Mac's runs to mac: hosts.json's "builds", true unless set false. No Mac sets
    it now. Ember had it on 2026-11-30 for ten minutes, when two offloaded builds took its 10 cores and 32 GB to
    load 210, and from the morning of 2026-12-08 until that afternoon, when Atlas sat at 6.3 per core and Laptop
    at 3.8 while Ember idled at 0.8 (the lead). Ember is overflow now: speed_rank puts Atlas first whenever it has
    room, and slot_math gives Ember one job, a second only with extra_job_gb free.
    With HEAVY_SIGNS set (Fleet's Release and Fleet Guard builds, which sign with a Developer ID), a Mac whose hosts.json
    says "signs": false takes none: on 2026-12-17 every Fleet install in a saver mode went to Forge, which has no
    signing identity until your Xcode sign-in there, and failed in 9 seconds.
    A rented Mac takes only the commands its hosts.json "projects" lists (ALLOWED, off_list)."""
    facts = MACS.get(mac) or {}
    if cant_sign(mac):
        return False
    if off_list(mac):
        return False
    return facts.get("builds", True) is not False


def worth_waiting(mac, r):
    """Whether the daily Mac's heavy waits for this worker to have room rather than build here: it answered over
    SSH, takes builds, and nothing that outlasts a wait refuses it (a battery saver mode, battery power, a failing
    health check). A full, overloaded or exclusively held worker clears in minutes."""
    return bool(r) and takes_builds(mac) and r.get("saver") not in SAVER_MODES and not r.get("burn") and not r.get("on_battery") \
        and not health_stops(r, "builds")


def ssh_full(r):
    """Why a Mac takes no other Mac's run for its SSH connections, or None. Each sent run holds one until it ends, and
    past SSH_CAP launchd starts no more: on 2026-12-24 ForgeB sat at 42, about 39 of them runs, and dropped new
    connections from every Mac. SSH_GATE keeps the rest for readings, syncs and sessions. A reading without the count,
    from an older copy, passes. Several senders can read 31 at once, so the Mac counts again as each run arrives
    (SSH_TURN_BACK). A run started on the Mac itself needs no connection, so its own room doesn't change."""
    n = (r or {}).get("ssh")
    if n is None or n < SSH_GATE:
        return None
    return f"{n} SSH connections open (it stops at {SSH_CAP}, and takes no sent run from {SSH_GATE})"


def disk_free_gib(path=None):
    """GiB free on the disk that holds the home folder, rounded down so 29.96 stays under a floor of 30, or None when it
    can't be read."""
    try:
        return shutil.disk_usage(path or os.path.expanduser("~")).free * 10 // (1 << 30) / 10
    except OSError:
        return None


def disk_short(r):
    """Why a reading's Mac has too little disk for a build, as a phrase, or None. A reading without the field, from a
    copy older than 2026-12-27, reads as fine. Until then only the receiving Mac's heavy checked its disk, so a full
    Mac kept its own builds: two iPhone builds, 6 GB each, took Atlas to 1 GiB free."""
    free = (r or {}).get("disk_free_gib")
    return f"at {int(free)} GB of free disk, under the {DISK_MIN_GIB} a build needs" if free is not None and free < DISK_MIN_GIB else None


def takes_now(mac, r, fallback=False):
    """Whether mac, at reading r, takes another Mac's run now: it answered, takes builds, isn't held, saving, short of
    power or disk, failing health, overloaded or near its SSH limit, and has room (choose_among's fits)."""
    return bool(r and takes_builds(mac) and not reading_held(r) and r.get("saver") not in SAVER_MODES and not r.get("burn")
                and not power_busy(r) and not disk_short(r) and not health_stops(r, "builds") and not overloaded(r)
                and not ssh_full(r)
                and room(r, fallback) >= 1)


def forced_target(snap):
    """snap with "other" and "theirs" naming the Mac a --there run goes to. A choice of "there" keeps its Mac. Otherwise
    (this Mac has room, or nowhere did) snapshot() names the least loaded Mac, slots or not, which was mostly the daily
    one: here the run goes to the best Mac that takes it now (rank), else waits at the least loaded worker worth
    waiting for (worth_waiting), and at the daily Mac only when there is none. Added 2026-12-19, after 71 of Atlas's
    91 --there runs in two days went to the daily Mac and waited 148 minutes there."""
    macs = {mac: r for mac, r in (snap.get("macs") or {}).items() if r and takes_builds(mac)}
    if snap.get("choice") == "there" or not macs:
        return snap
    free = [mac for mac, r in macs.items() if takes_now(mac, r, snap.get("all_over", False))]
    waits = [mac for mac, r in macs.items() if worth_waiting(mac, r)] or list(macs)
    target = max(free, key=lambda mac: rank(mac, macs[mac])) if free else \
        min(waits, key=lambda mac: (is_daily(mac), macs[mac]["per_core"]))
    return dict(snap, other=target, theirs=macs[target])


def choose_among(mine, theirs, daily=False):
    """(choice, target Mac) for this Mac's reading and {mac: reading or None} for the others.

    here   this Mac isn't held, isn't overloaded, and has room (or no other Mac has room and this one passes its
           memory gates).
    there  among the other Macs not held, not overloaded, with room, the one with the most free memory, then the
           fastest (rank). When this Mac is overloaded, that Mac must also have cores that aren't
           saturated (saturated()) or be at most CLEAR_RATIO of this one's load per core, so a run doesn't
           move between two loaded Macs. A worker with room of its own at RENTED_FLOOR per core or more sends
           the run to a rented Mac at most CLEAR_RATIO of its load per core (user, 2026-12-18), and from
           SPREAD_FLOOR to a worker of your own that clear, other than the spare (early_floor).
    wait   the daily Mac only: no Mac has room, but a worker is worth waiting for (worth_waiting). heavy waits up to
           DAILY_WAIT for a worker slot, then runs here at nice 10.
    busy   nowhere has room: heavy queues here and moves if another Mac clears first.
    Memory gates (mem_gate, 2026-12-10): a Mac whose swap is over SWAP_GATE of its RAM or whose free memory is under
    FREE_GATE of it has no room, whatever its slots say. Only when every Mac that answered is gated (all_over) does a
    gated Mac running no job get room for one again.
    A Mac in a battery saver mode (its reading's "saver", resources()) counts as held: its work goes to any Mac
    that takes it, else the choice is busy and heavy waits for one, and no Mac sends it work. So does a rented Mac
    for a command off its list (mine's "off_list", snapshot()): it never runs there (2026-12-18).
    daily (this Mac is hosts.json's "daily" Mac, your laptop) ranks itself after every worker with room, a
    last resort (user, 2026-12-10), with room only under DAILY_UNDER per core and DAILY_JOBS jobs (slot_math); with
    no Mac free the choice is wait. From 2026-12-08 to 12-10 it built only when no worker answered. Installs, signing and
    deploys stay here, since heavy runs those with --here or as LOCAL_COMMANDS.
    A daily Mac in Out at full power with battery to spare (the reading's "burn", saver.py's builds_here) keeps its own
    runs while it has room, over its adapter too, and takes none from another Mac (user, 2026-12-26).
    A Mac that power_busy() names (on battery, throttling, over its adapter) takes no job from another Mac,
    and sends its own to any Mac that would take one before the rules below. So does one disk_short() names.
    Workers at their load cap count as overloaded even when some cores are idle. A Mac near Remote Login's
    connection limit takes no sent run (ssh_full)."""
    fallback = all_over(mine, theirs)
    fits = [(mac, r) for mac, r in theirs.items() if takes_now(mac, r, fallback)]

    def best(found):
        return max(found, key=lambda mr: rank(mr[0], mr[1]))[0] if found else None

    if reading_held(mine) or mine.get("saver") in SAVER_MODES or mine.get("off_list"):
        target = best(fits)
        return ("there", target) if target else ("busy", None)
    short = disk_short(mine)
    if mine.get("burn") and not mine.get("on_battery") and not power_hits(mine)["thermal"] and not overloaded(mine) and room(mine, fallback) >= 1:
        target = best(fits) if short else None
        return ("there", target) if target else ("here", None)
    if daily:
        # The daily Mac is the last resort: it keeps a run only when no worker has room, and has
        # room itself only under DAILY_UNDER per core, under DAILY_JOBS, past the gates (slot_math).
        me = None if power_busy(mine) or overloaded(mine) or room(mine, fallback) < 1 else [(None, mine)]
        target = best(fits + ([] if short else me or []))
        if target:
            return "there", target
        if me:
            return "here", None
        if any(worth_waiting(mac, r) for mac, r in theirs.items()):
            return "wait", None
    if power_busy(mine) or short:
        # On battery, throttling, over its adapter, or short of disk: send the job to any Mac that takes it, and with none,
        # decide as if this Mac were fine, so work never stalls.
        target = best(fits)
        if target:
            return "there", target
    if not overloaded(mine):
        if room(mine, fallback) < 1:
            target = best(fits)
        elif not daily:
            # A loaded worker with room still sends a run to a Mac at half its load or less (early_floor).
            here = mine.get("per_core", 0.0)
            target = best([(mac, r) for mac, r in fits if early_floor(mac) is not None
                           and here >= early_floor(mac) and r["per_core"] <= here * CLEAR_RATIO])
        else:
            target = None
        if target:
            return "there", target
        # A gated Mac keeps no run another Mac could take later: it waits (busy) for one to clear.
        return ("busy", None) if gated(mine) and not fallback else ("here", None)
    target = best([(mac, r) for mac, r in fits
                   if not saturated(r) or r["per_core"] <= mine["per_core"] * CLEAR_RATIO])
    return ("there", target) if target else ("busy", None)


def age_text(seconds):
    """"45 s", "12 min", "1.3 h"."""
    seconds = max(0, int(seconds))
    if seconds < 60:
        return f"{seconds} s"
    minutes = seconds // 60
    if minutes < 60:
        return f"{minutes} min"
    return f"{minutes // 6 / 10:g} h" if minutes < 600 else f"{minutes // 60} h"


def refusal(mine, r, now=None, daily=False, fallback=False):
    """Why choose_among wouldn't send a run from this Mac (reading mine) to another Mac (reading r), as a
    phrase, or None when that Mac would take it. Checked in choose_among's order: no answer, a UI hold,
    overloaded, no room (short memory named apart from full slots), then, with this Mac overloaded too,
    cores saturated at over CLEAR_RATIO of this Mac's load, which doesn't apply to the daily Mac. Added 2026-11-23:
    heavy printed only load per core, and 85 of 88 runs stayed on Laptop with no word on why (Planner's
    factory-speed issue 09)."""
    if not r:
        return "didn't answer over SSH"
    if reading_held(r):
        only = [h for h in r["held"] if exclusive(h)]
        since = only[0].get("since")
        age = f" for {age_text((now or time.time()) - since)}" if since else ""
        return f"held by {hold_text(only)}{age}, an exclusive hold"
    if r.get("saver") in SAVER_MODES:
        return saver_phrase(r["saver"])
    if r.get("burn"):
        return "in battery saver (out mode), running only its own builds"
    hot = power_busy(r) or disk_short(r)
    if hot:
        return hot
    sick = health_stops(r, "builds")
    if sick:
        return "failing its health check: " + ", ".join(sick)
    if r.get("worker_capped"):
        return f"worker load cap ({r['per_core']:.1f} per core, cap {BUSY:g})"
    if overloaded(r):
        cpu = f", {r['cpu_busy'] * 100:.0f}% of its CPU in use" if r.get("cpu_busy") is not None else ""
        return f"overloaded ({r['per_core']:.1f} per core{cpu})"
    full = ssh_full(r)
    if full:
        return full
    gate = gated(r)
    if gate and room(r, fallback) < 1:
        return f"memory gate: {gate}"
    if r.get("daily_busy"):
        return f"at {r['per_core']:.1f} per core, and the daily Mac takes builds only under {daily_under(r):g}"
    if room(r, fallback) < 1:
        free_gb = r.get("free_gb")
        if free_gb is not None and free_gb < JOB_GB:
            return f"only {free_gb:.0f} GB of memory free ({JOB_GB:g} GB per job)"
        jobs = r.get("jobs")
        if jobs is None:
            jobs = r.get("slots_used", 0) + (r.get("slots_untracked") or 0)
        slots = r.get("slots")
        filled = f"0 of {slots} slots free" if slots else "no free slot"
        return f"{filled} ({jobs} heavy job{'s' if jobs != 1 else ''} running)"
    if not daily and overloaded(mine) and saturated(r) and r["per_core"] > mine["per_core"] * CLEAR_RATIO:
        cpu = f"{r['cpu_busy'] * 100:.0f}% of its CPU in use" if r.get("cpu_busy") is not None else "its cores busy"
        return (f"busy too ({r['per_core']:.1f} per core with {cpu}), over {CLEAR_RATIO:g} of this Mac's "
                f"{mine['per_core']:.1f}")
    return None


def refusals(mine, theirs, choice, target, now=None, daily=False):
    """{mac: phrase} for every other Mac a choice didn't send the run to: refusal()'s reason, "not needed"
    when this Mac kept it with room to spare, or that another Mac had more room."""
    out = {}
    fallback = all_over(mine, theirs)
    for mac, r in theirs.items():
        if choice == "there" and mac == target:
            continue
        why = refusal(mine, r, now, daily, fallback) if takes_builds(mac) else \
            "runs only the commands its hosts.json lists" if off_list(mac) else "takes no builds (hosts.json)"
        if why is None:
            spare = not reading_held(mine) and not mine.get("saver") and not mine.get("off_list") \
                and (mine.get("burn") or not power_busy(mine)) and room(mine, fallback) >= 1
            # A worker with room that sent the run to another Mac only because that one was clear (choose_among).
            early = spare and not daily and not overloaded(mine) and choice == "there"
            here, floor = mine.get("per_core", 0.0), early_floor(mac)
            if spare and choice == "here" or early and (floor is None or here < floor):
                why = f"not needed: this Mac has room for {room(mine, fallback)} more"
                if floor is not None and not daily:
                    why += (f", under {floor:g} per core" if here < floor
                            else f", and it is over {CLEAR_RATIO:g} of this Mac's {here:.1f} per core")
            elif early and r["per_core"] > here * CLEAR_RATIO:
                why = f"at {r['per_core']:.1f} per core, over {CLEAR_RATIO:g} of this Mac's {here:.1f}"
            elif target:
                target_jobs, their_jobs = rank(target, theirs.get(target))[2], rank(mac, r)[2]
                why = (f"its link is losing {r['link_loss'] * 100:.0f}% of packets" if lossy(r) and not lossy(theirs.get(target))
                       else f"{mac_name(target)} has more free memory" if target_jobs > their_jobs
                       else f"{mac_name(target)} is faster" if speed_rank(target) < speed_rank(mac)
                       else f"{mac_name(target)} had more room")
            else:
                why = "not chosen"
        out[mac] = why
    return out


def refused_text(refused):
    """"the worker refused: 0 of 5 slots free (5 heavy jobs running)", or "the worker not needed: this Mac has
    room for 2 more", for each Mac in refusals(), joined by "; ". "" when there are none."""
    parts = [f"{mac_name(mac)} {why}" if why.startswith("not needed") else f"{mac_name(mac)} refused: {why}"
             for mac, why in (refused or {}).items()]
    return "; ".join(parts)


def snapshot(use_cache=True, skip=()):
    """This Mac's reading, every other Mac's, and the choice. "other" and "theirs" name the Mac a run
    would move to (or, with nowhere to move, the least loaded other Mac that answered), as callers that
    know two Macs read them. "macs" holds every other Mac's reading, None where one didn't answer, and
    "refused" each other Mac the run didn't go to, with why (refusals()). The Macs in skip, which gave this
    run back (heavy's GIVE_BACK), are left out as if hosts.json didn't list them."""
    here = this_mac()
    found = {}
    rest = [mac for mac in others(here) if mac not in skip]

    def read(mac):
        found[mac] = remote_load(mac, use_cache)

    # The other Macs' probes start before this Mac's own reading, whose pmset (saver_state) can take seconds, so
    # the two waits overlap and the build hook answers inside its 5 s timeout.
    threads = [threading.Thread(target=read, args=(mac,), daemon=True) for mac in rest]
    for t in threads:
        t.start()
    mine = local_load()
    if off_list(here):
        mine = dict(mine, off_list=True)
    for t in threads:
        t.join(SSH_TIMEOUT + 1 + (CONNECT_WAIT[0] + SSH_TIMEOUT + 2 if CONNECT_WAIT[0] else 0))
    losses = link_losses() if here is not None and is_daily(here) else {}
    theirs = {mac: dict(found[mac], link_loss=losses[mac]) if found.get(mac) and mac in losses else found.get(mac)
              for mac in rest}
    daily = MACS.get(here, {}).get("role") == "daily"
    choice, target = choose_among(mine, theirs, daily)
    refused = refusals(mine, theirs, choice, target, daily=daily)
    if target is None:
        answered = [mac for mac, r in theirs.items() if r and takes_builds(mac)] or \
            [mac for mac, r in theirs.items() if r and not off_list(mac) and not cant_sign(mac)]
        target = min(answered, key=lambda mac: theirs[mac]["per_core"]) if answered else other_mac(here) \
            if not skip else next((mac for mac in rest if not off_list(mac) and not cant_sign(mac)), None)
    return {"here": here, "other": target, "mine": mine, "theirs": theirs.get(target), "choice": choice,
            "macs": theirs, "refused": refused, "all_over": all_over(mine, theirs)}


def mac_line(mac, r):
    """"Laptop is at 1.9 per core, 4 cores and 36 GB free, 2 heavy jobs on 3.1 cores, room for 1 more
    (up to 4 slots), swap 4.0 GB" and any simulators booted over SIM_HOURS."""
    name = mac_name(mac)
    if r is None:
        return f"{name} didn't answer over SSH"
    line = f"{name} is at {r['per_core']:.1f} per core"
    if r.get("cpu_busy") is not None:
        line += f" with {r['cpu_busy'] * 100:.0f}% of its CPU in use"
    if r.get("free_cores") is not None and r.get("free_gb") is not None:
        line += f", {r['free_cores']:.0f} cores and {r['free_gb']:.0f} GB free"
        if r.get("slots") is not None:
            jobs = r.get("jobs")
            if jobs is None:
                jobs = r.get("slots_used", 0) + (r.get("slots_untracked") or 0)
            untracked = len(r.get("untracked") or ()) or (r.get("slots_untracked") or 0)
            line += f", {jobs} heavy job{'s' if jobs != 1 else ''}"
            if r.get("heavy_cores") is not None and jobs:
                line += f" on {r['heavy_cores']:.1f} cores"
            if untracked:
                line += f" ({untracked} not started by heavy)"
            room_now = r.get("room")
            if room_now is None:
                room_now = max(0, r["slots"] - jobs)
            line += f", room for {room_now} more" if room_now else \
                (f", no room for more while {overload_text(r)}" if r.get("overloaded") else ", no room for more")
            if r.get("max_slots"):
                line += f" (up to {r['max_slots']} slots)"
    if r.get("swap_gb") is not None:
        line += f", swap {r['swap_gb']:.1f} GB"
    gate = gated(r)
    if gate:
        line += f", closed by its memory gate ({gate})"
    elif r.get("daily_busy"):
        line += f", over the {daily_under(r):g} per core it builds under"
    hot = power_busy(r)
    if hot:
        line += f", {hot}"
    if r.get("saver") in SAVER_MODES:
        line += f", {saver_phrase(r['saver'])}, so it takes no heavy work"
    if lossy(r):
        line += f", its link losing {r['link_loss'] * 100:.0f}% of packets"
    old = [s for s in r.get("sims") or () if s["hours"] > SIM_HOURS]
    if old:
        names = ", ".join(f"{s['name']} {s['hours']:.0f} h" for s in old[:3])
        line += f", {len(old)} simulator{'s' if len(old) > 1 else ''} booted over {SIM_HOURS:g} h ({names})"
    return line


def overload_text(r):
    """Why a reading's Mac is overloaded, for its status line."""
    if r.get("cpu_busy") is None or r["per_core"] >= RUNAWAY:
        return f"over {BUSY:g} per core"
    if r.get("worker_capped") and not saturated(r):
        return f"at the worker load cap of {BUSY:g} per core"
    return f"over {BUSY:g} per core with its cores busy"


def brief(snap):
    here = snap["here"]
    if here is None:
        return "Not on a Mac in hosts.json."
    macs = snap.get("macs")
    if macs is None:  # a snapshot from before 2026-11-19, or a test's
        macs = {snap["other"]: snap["theirs"]} if snap.get("other") else {}
    line = "; ".join([mac_line(here, snap["mine"])] + [mac_line(mac, r) for mac, r in macs.items()]) + "."
    line = line[:1].upper() + line[1:]
    for mac, r in [(here, snap["mine"])] + list(macs.items()):
        line += hold_sentence(mac, r)
    if snap.get("choice") == "there" and snap.get("other"):
        line += f" Heavy work goes to {mac_name(snap['other'])}."
    elif snap.get("choice") == "wait":
        line += (f" No Mac has room, so heavy waits up to {DAILY_WAIT / 60:g} minutes for a slot, then runs here.")
    return line


def hold_sentence(mac, r):
    """" A UI check (…) holds Atlas, an exclusive hold, so it takes no new heavy work." for a reading with a hold that
    stops builds, " A UI check (…) holds Atlas; builds run beside it at nice 10." for a plain one, else ""."""
    held = (r or {}).get("held")
    if not held:
        return ""
    if hold_blocks(held):
        text = hold_text([h for h in held if exclusive(h)])
        return f" {text[0].upper()}{text[1:]} holds {mac_name(mac)}, an exclusive hold, so it takes no new heavy work."
    text = hold_text(held)
    return f" {text[0].upper()}{text[1:]} holds {mac_name(mac)}; builds run beside it at nice 10."


if __name__ == "__main__":
    if "--waits" in sys.argv:
        # hostload.py --waits [--over SECONDS]: this Mac's heavy runs waiting to start (waiting_runs), as JSON.
        at = sys.argv.index("--over") + 1 if "--over" in sys.argv else 0
        try:
            over = float(sys.argv[at]) if at else 0.0
        except (IndexError, ValueError):
            print("usage: hostload.py --waits [--over SECONDS]", file=sys.stderr)
            sys.exit(2)
        # A folder that can't be listed prints `"waiting": null` with the error and exits 1, never an empty list.
        try:
            waiting = waiting_runs(over=over)
        except OSError as e:
            print(json.dumps({"v": 1, "t": round(time.time()), "waiting": None,
                              "error": "%s: %s" % (type(e).__name__, e)}))
            sys.exit(1)
        print(json.dumps({"v": 1, "t": round(time.time()), "waiting": waiting}))
        sys.exit(0)
    if "--builders" in sys.argv:
        # The rented Macs moved into hosts.json on 2026-12-18: a Fleet.app from before that, whose copy still has
        # builders.json for a moment during a deploy, reads none here and shows them as hosts.json Macs.
        print("[]")
        sys.exit(0)
    if "--holds" in sys.argv:
        print(json.dumps(holds()))
        if "--probe" in sys.argv:
            try:
                extra = resources()
            except Exception:  # noqa: BLE001 - the holds line still counts
                extra = {}
            extra["health"] = with_screen(health())
            print(json.dumps(extra))
        sys.exit(0)
    snap = snapshot(use_cache="--fresh" not in sys.argv)
    print(brief(snap) if "--brief" in sys.argv else json.dumps(snap, indent=2))
