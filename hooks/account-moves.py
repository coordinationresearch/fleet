#!/usr/bin/env python3
"""Approves every move between your Claude accounts, so a cswap switch never stops a session.

Since Claude Code 2.1.339, a session started under one account stops at its next send once the Mac is
logged in as another ("This session belongs to another account"), and waits for someone to pick an
option. cswap switches accounts as each one's week runs out, so every open session stopped at once.

The dialog's "Continue, and don't ask again for A → B" saves `"login:<account>:<org>>login:<account>:<org>":
true` under `approvedAccountMoves` in Claude Code's config, `~/.claude/.config.json` or, on a Mac set up fresh, `~/.claude.json` (default_config). This writes that
entry for every ordered pair of the accounts cswap manages (`~/.claude-swap-backup/sequence.json`) and
the ones Claude Code already knows (`knownAccounts`), so the dialog never shows. Continuing in another
account sends the conversation's history to that account, which is what a cswap switch is for.

A cswap session profile (`~/.claude-swap-backup/sessions/<slot>-<email>/`, where `cswap run` and session
pinning start Claude) reads its own `.claude.json`, not the default config, so the same pairs go into
every profile's `.claude.json` too. Without them an interactive `--resume` of a session on another
account stops at the same dialog. A profile with no
`.claude.json` yet is skipped: cswap creates it at the profile's first launch, and the next run fills it.

A linked profile folder or config is skipped too, so a write never lands outside the profiles folder.

Each write changes only `approvedAccountMoves`: it takes the lock Claude Code and cswap take for that
file (the `<file>.lock` folder, proper-lockfile's protocol), reads the file again under it, and replaces it
atomically. When a live writer holds the lock, that file waits for the next run; a lock untouched for 10
seconds is a dead writer's and is taken over, as cswap does. A run that lost its lock while it held it (stopped
for seconds, then taken over) writes nothing. Each config is settled on its own: one that can't be written, or
whose `approvedAccountMoves` isn't a mapping, is named in the line and the others still go ahead. A null
`approvedAccountMoves` counts as an empty one and is replaced with the pairs.
Run it every few minutes (a launch agent, cron): a Claude process that saves its own config copy can drop the
entries, and the next run puts them back.

  account-moves.py            add the missing pairs, print how many
  account-moves.py --check    print how many are missing in each config, change nothing
"""

import hashlib
import json
import os
import sys
import tempfile
import time




def default_config(home=None):
    """Claude Code's own config, as it picks it: `~/.claude/.config.json` where that exists (an older install), else
    `~/.claude.json`, where a fresh install keeps it."""
    home = home or os.path.expanduser("~")
    legacy = os.path.join(home, ".claude", ".config.json")
    return legacy if os.path.exists(legacy) else os.path.join(home, ".claude.json")


CONFIG = default_config()
CSWAP = os.path.expanduser("~/.claude-swap-backup/sequence.json")
PROFILES = os.path.expanduser("~/.claude-swap-backup/sessions")
# proper-lockfile's defaults, which Claude Code's config lock keeps: a holder touches its lock every 5 seconds, so
# one untouched for 10 is a dead holder's. Takeovers go through a `.takeover` folder beside the lock, as cswap's
# claude_locks.py does, and one older than 5 seconds is a dead taker's.
STALE = 10.0
TAKEOVER_STALE = 5.0


# Keys taken out of every config under the same lock.
DROPPED = ()
# Keys set once in each config, under the same lock. ONCE_RECORDS holds a file per config with what it was given, read and
# written only under that config's lock, so a value the user changes afterwards stays.
ONCE = {}
ONCE_RECORDS = os.path.expanduser("~/.local/state/account-moves/once")
# Keys every config must hold, set again whenever one lacks them.
ALWAYS = {}




class Malformed(ValueError):
    pass


def mapping(value):
    return value if isinstance(value, dict) else {}


def logins(config, sequence, others=()):
    """Every "login:<account>:<org>" id, from cswap's accounts and the known ones of each config."""
    found = set()
    for acc in mapping(mapping(sequence).get("accounts")).values():
        uuid, org = mapping(acc).get("uuid"), mapping(acc).get("organizationUuid")
        if uuid and org and isinstance(uuid, str) and isinstance(org, str):
            found.add(f"login:{uuid}:{org}")
    for each in (config, *others):
        for uuid, acc in mapping(mapping(each).get("knownAccounts")).items():
            for org in mapping(mapping(acc).get("organizations")):
                found.add(f"login:{uuid}:{org}")
    return sorted(found)


def missing(config, ids):
    """The ordered pairs `config` lacks. Raises Malformed when its approvedAccountMoves isn't a mapping: that
    config is left alone rather than have a value this doesn't understand replaced."""
    moves = config.get("approvedAccountMoves")
    if moves is None:
        moves = {}
    elif not isinstance(moves, dict):
        raise Malformed("approvedAccountMoves isn't a mapping")
    return [f"{a}>{b}" for a in ids for b in ids if a != b and moves.get(f"{a}>{b}") is not True]


def dropped(config):
    return [k for k in DROPPED if k in config]


def lacking(config):
    return {k: v for k, v in ALWAYS.items() if config.get(k) != v}


def once_record(path):
    return os.path.join(ONCE_RECORDS, hashlib.sha256(path.encode()).hexdigest()[:16] + ".json")


def unset(path):
    """The ONCE keys this config hasn't been given yet."""
    given = mapping(mapping(load(once_record(path))).get("given"))
    return {k: v for k, v in ONCE.items() if k not in given}


def record_once(path, values):
    record = once_record(path)
    given = dict(mapping(mapping(load(record)).get("given")), **values)
    os.makedirs(ONCE_RECORDS, exist_ok=True)
    tmp = "%s.%d" % (record, os.getpid())
    with open(tmp, "w") as f:
        json.dump({"config": path, "given": given}, f, indent=1, sort_keys=True)
    os.replace(tmp, record)


def load(path):
    try:
        with open(path) as f:
            data = json.load(f)
        return data if isinstance(data, dict) else None
    except (OSError, ValueError, RecursionError):
        return None


def linked(folder, path):
    """A profile whose folder or config is a link, or no longer a folder: a write could land outside the profiles
    folder. The default config (no folder) isn't checked, as before."""
    return folder is not None and (os.path.islink(folder) or not os.path.isdir(folder) or os.path.islink(path))


def profiles():
    """(folder name, folder, path) of each profile's `.claude.json`, slot order. A missing or linked one is skipped."""
    try:
        names = os.listdir(PROFILES)
    except OSError:
        return []
    found = []
    for name in names:
        folder = os.path.join(PROFILES, name)
        path = os.path.join(folder, ".claude.json")
        if os.path.isfile(path) and not linked(folder, path):
            slot = name.split("-", 1)[0]
            found.append((int(slot) if slot.isdigit() else 1 << 30, name, folder, path))
    return [(name, folder, path) for _, name, folder, path in sorted(found)]


def take_over(lock):
    """Remove a dead writer's lock if it is still stale under the `.takeover` folder (cswap's
    _remove_if_still_stale), so two takers that saw the same dead lock can't remove each other's fresh one."""
    takeover = lock + ".takeover"
    try:
        os.mkdir(takeover)
    except FileExistsError:
        try:
            if time.time() - os.lstat(takeover).st_mtime > TAKEOVER_STALE:
                os.rmdir(takeover)  # its taker died mid-takeover; the next run takes the lock
        except OSError:
            pass
        return False
    except OSError:
        return False
    try:
        if time.time() - os.stat(lock).st_mtime <= STALE:
            return False
        os.rmdir(lock)
        return True
    except OSError:
        return False
    finally:
        try:
            os.rmdir(takeover)
        except OSError:
            pass


def identity(lock):
    st = os.stat(lock)
    return (st.st_dev, st.st_ino, getattr(st, "st_birthtime", None)), st.st_mtime


def take(lock):
    """Take a config's lock without waiting: the lock folder's identity, or None while a live writer holds it."""
    for _ in range(2):
        try:
            os.mkdir(lock)
            return identity(lock)[0]
        except FileExistsError:
            pass
        except OSError:
            return None
        try:
            fresh = time.time() - os.stat(lock).st_mtime <= STALE
        except FileNotFoundError:
            continue  # released in between
        except OSError:
            return None
        if fresh or not take_over(lock):
            return None
    return None


def held(lock, ident, within):
    """The lock is still the one this run made, and younger than `within` seconds. This run never touches it, so
    its age is the time since it was taken."""
    try:
        now, (got, mtime) = time.time(), identity(lock)
    except OSError:
        return False
    return got == ident and now - mtime < within


def approve(path, ids, folder=None):
    """Add the missing pairs to one config, take out its DROPPED keys, set the ONCE keys it hasn't had and the ALWAYS
    keys it lacks, under its lock. How many pairs it added, or None when a live writer holds the lock or this run lost it while holding it."""
    lock = path + ".lock"
    ident = take(lock)
    if ident is None:
        return None
    try:
        config = load(path)  # again, under the lock: a writer may have saved since the first read
        if config is None:
            return 0
        once = unset(path)  # under the lock too: another run may have set them, and the user changed one, since main looked
        gaps = missing(config, ids)
        if not gaps and not dropped(config) and not lacking(config) and all(config.get(k) == v for k, v in once.items()):
            if once:
                record_once(path, once)
            return 0
        for key in dropped(config):
            del config[key]
        config.update(once)
        config.update(lacking(config))
        if config.get("approvedAccountMoves") is None:  # missing, or null: missing() read both as empty
            config["approvedAccountMoves"] = {}
        config["approvedAccountMoves"].update({k: True for k in gaps})
        # Atomic: a Claude process reading the file mid-write gets the old or the new one, never half.
        fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path), prefix=os.path.basename(path) + ".")
        try:
            with os.fdopen(fd, "w") as f:
                json.dump(config, f, indent=2)
            os.chmod(tmp, os.stat(path).st_mode & 0o777)
            if linked(folder, path):
                raise Malformed("profile folder became a link")
            # Half the stale time: a run stopped for seconds (a sleep, a stalled disk) may have had its lock judged
            # dead and taken over by a writer that saved since, and its copy would undo that save.
            if not held(lock, ident, STALE / 2):
                os.unlink(tmp)
                return None
            if once:  # before the save: a run killed between the two leaves the user's value, never undoes it later
                record_once(path, once)
            os.replace(tmp, path)
        except BaseException:
            try:
                os.unlink(tmp)
            except OSError:
                pass
            raise
        return len(gaps)
    finally:
        # Only this run's own lock, and only while no taker can be mid-takeover of it.
        if held(lock, ident, STALE):
            try:
                os.rmdir(lock)
            except OSError:
                pass


def main(argv):
    config, sequence = load(CONFIG), load(CSWAP) or {}
    targets = ([("default", None, CONFIG, config)] if config is not None else []) + [
        (name, folder, path, load(path)) for name, folder, path in profiles()]
    # A config that exists but can't be read is reported, never dropped: its approvals are unknown.
    unread = [(t[0], "unreadable") for t in targets if t[3] is None and os.path.exists(t[2])]
    targets = [t for t in targets if t[3] is not None]
    if not targets and not unread:
        print(f"no Claude config at {CONFIG}")
        return 0
    ids = logins(config or {}, sequence, [t[3] for t in targets])
    gaps, failed = [], list(unread)
    for label, folder, path, data in targets:
        try:
            gaps.append((label, folder, path, len(missing(data, ids)), dropped(data) or lacking(data)))
        except Malformed as e:
            failed.append((label, str(e)))
    if "--check" in argv:
        for label, _, _, n, _ in gaps:
            print(f"{label}: {n} account moves missing")
        for label, why in failed:
            print(f"{label}: left alone, {why}")
        return 0
    added, busy = [], []
    for label, folder, path, n, extra in gaps:
        if not n and not extra and not unset(path):
            continue
        try:
            got = approve(path, ids, folder)
        except Exception as e:  # noqa: BLE001 - one config's failure must not stop the others
            failed.append((label, str(e) or type(e).__name__))
            continue
        if got is None:
            busy.append(label)
        elif got:
            added.append((label, got))
    if added:
        line = f"approved {sum(n for _, n in added)} account moves ({', '.join(f'{l} {n}' for l, n in added)})"
    else:  # no "approved" here, so a caller that logs "approved" lines logs nothing for a run that wrote nothing
        line = f"{sum(g[3] for g in gaps)} account moves missing"
    if busy:
        line += f"; busy, next run: {', '.join(busy)}"
    if failed:
        line += f"; failed: {', '.join(f'{l} ({why})' for l, why in failed)}"
    print(line)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
