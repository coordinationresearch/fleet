#!/usr/bin/python3
"""Puts wiring.json's hook entries into ~/.claude/settings.json. Every entry this copy owns (see owned()) is dropped
and wiring.json's are added, so a run leaves no stale or missing entry; every other entry stays as it is.
settings.json is rewritten only when that changes, after a copy to settings.json.bak-<stamp>-pre-fleet.

    wire.py [--check | --uninstall]   --check prints what would change and exits 1 if anything would;
                                      --uninstall takes every owned entry out
"""
import json
import os
import sys
import tempfile
import time

HERE = os.path.dirname(os.path.abspath(__file__))
# install.sh puts the hooks in a folder of their own, so the user's own hooks in ~/.claude/hooks stay theirs.
OWNED = ".claude/hooks/fleet/"
def owned(hook, event=None):
    """Whether this copy wrote the entry: wire_claude marks each one "_fleet", so no command of the user's,
    whatever it names, is ever taken for one."""
    return hook.get("_fleet") is True


def wired(hooks, wiring):
    """hooks (settings.json's "hooks") with the owned entries replaced by wiring's."""
    out = {}
    for event, groups in hooks.items():
        kept = []
        for group in groups:
            rest = [h for h in group.get("hooks", []) if not owned(h, event)]
            if rest:
                kept.append(dict(group, hooks=rest))
        if kept:
            out[event] = kept
    for event, groups in wiring.items():
        out.setdefault(event, []).extend(groups)
    return out


def same(a, b):
    """Whether two "hooks" maps run the same hooks per event, each with its group's matcher, however they're grouped
    or ordered. Claude Code runs every matching hook in parallel, so neither changes anything."""
    def canon(hooks):
        out = {}
        for e, gs in hooks.items():
            pairs = []
            for g in gs:
                rest = {k: v for k, v in g.items() if k != "hooks"} if isinstance(g, dict) else g
                inner = g.get("hooks") if isinstance(g, dict) and isinstance(g.get("hooks"), list) else [None]
                pairs += [json.dumps([rest, h], sort_keys=True) for h in inner]
            out[e] = sorted(pairs)
        return out
    return canon(a) == canon(b)




def backup(path, data=None):
    """Copies path, or the bytes already read from it, to <path>.bak-<stamp>-pre-fleet with its own mode, so a 0600
    config stays private. A second backup in the same second gets a number rather than replacing the first."""
    if not os.path.exists(path):
        return
    if data is None:
        with open(path, "rb") as src:
            data = src.read()
    mode = os.stat(path).st_mode & 0o777
    base = "%s.bak-%s-pre-fleet" % (path, time.strftime("%Y%m%d%H%M%S"))
    for n in range(100):
        dest = base if n == 0 else "%s-%d" % (base, n)
        try:
            fd = os.open(dest, os.O_WRONLY | os.O_CREAT | os.O_EXCL, mode)
        except FileExistsError:
            continue
        with os.fdopen(fd, "wb") as f:
            f.write(data)
        os.chmod(dest, mode)
        return


def write_atomic(path, data, mode=None, still=None):
    """Writes data to path through a temp file of its own, with mode, or the old file's mode, or 0644. `still` is asked
    right before the temp file takes path's place: when it says no, path stays as it is and this returns False."""
    if mode is None:
        mode = os.stat(path).st_mode & 0o777 if os.path.exists(path) else 0o644
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path), prefix=os.path.basename(path) + ".", suffix=".fleet-tmp")
    try:
        with os.fdopen(fd, "wb") as f:
            f.write(data)
        os.chmod(tmp, mode)
        if still and not still():
            os.unlink(tmp)
            return False
        os.replace(tmp, path)
        return True
    except BaseException:
        if os.path.exists(tmp):
            os.unlink(tmp)
        raise




FLAGS = ("--check", "--uninstall", "--rules")


def main(argv):
    # Before anything is written: on 2026-12-30 `wire.py --help` rewired a Mac's settings.
    if any(a not in FLAGS for a in argv):
        print("usage: wire.py [%s]. With none it rewires ~/.claude/settings.json." % " | ".join(FLAGS))
        return 0 if argv in (["--help"], ["-h"]) else 2
    return wire_claude(argv)


def read_raw(path):
    try:
        with open(path, "rb") as f:
            return f.read()
    except FileNotFoundError:
        return None


def wire_claude(argv, tries=3):
    # Through a link: a settings.json kept in a dotfiles folder stays the file Claude Code reads.
    path = os.path.realpath(os.path.expanduser("~/.claude/settings.json"))
    raw = read_raw(path)
    wiring = {} if "--uninstall" in argv else json.load(open(os.path.join(HERE, "wiring.json")))
    wiring = {e: [dict(g, hooks=[dict(h, _fleet=True) for h in g["hooks"]]) for g in gs] for e, gs in wiring.items()}
    settings = {} if raw is None else json.loads(raw)
    new = wired(settings.get("hooks", {}), wiring)
    in_step = same(new, settings.get("hooks", {}))
    if in_step:
        print("settings.json hooks: in step")
        return 0
    if "--check" in argv:
        print("settings.json hooks: would change")
        return 1
    # The backup and the new file keep the old one's mode: settings.json can hold keys under "env". A temp file of its
    # own, so two runs at once never write through the same one.
    mode = os.stat(path).st_mode & 0o777 if os.path.exists(path) else None
    settings["hooks"] = new
    if not new and "--uninstall" in argv:
        settings.pop("hooks")  # The install added the key; nothing else is left under it.
    os.makedirs(os.path.dirname(path), exist_ok=True)

    def again():
        """A save that landed since the first read (Claude Code's /config, the user's editor) is read in and kept."""
        if tries > 1:
            return wire_claude(argv, tries - 1)
        print("settings.json hooks: kept changing while this ran; left as it is")
        return 1
    if read_raw(path) != raw:
        return again()
    if raw is not None:
        backup(path, raw)
    # Asked again with the new file already written: Claude Code takes no lock, so this only shortens the gap in which a
    # save would be replaced.
    if not write_atomic(path, (json.dumps(settings, indent=2) + "\n").encode(), mode, lambda: read_raw(path) == raw):
        return again()
    print("settings.json hooks: %s" % ("unwired" if "--uninstall" in argv else "rewired"))
    return 0




if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
