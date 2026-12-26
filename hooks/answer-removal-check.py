#!/usr/bin/env python3
"""PermissionRequest hook on Bash: in bypass mode, refuse the command for the agent, with a
fix, instead of leaving a dialog for the user.

Bypass mode approves every Bash command except the ones Claude Code's removal check can't
read the way the shell will ("can't rule out a dangerous removal"), such as a zsh `${(f)...}`
loop, `rm` on a variable path, or `cd` and `rm` in one command. Those stop on a Yes/No
dialog. A session nobody watches sits on it, and a tool that continues idle sessions can't
continue it, because the session isn't idle at its input box. Claude Code already refuses the same commands outright
where it can't ask, and the agent rewrites them. This answers the dialog the same way, so the turn
goes on.

It answers only in bypass mode. In any other mode a Bash dialog is an ordinary permission
ask, which stays for a person to answer. Each answer adds a line to
~/.local/state/removal-check/log.jsonl.
"""
import json
import os
import sys
import time


MESSAGE = (
    "Not run: Claude Code's removal check couldn't read this command the way the shell will, and nobody "
    "answers these dialogs here (hooks/answer-removal-check.py refused it). Send it again in a form the check "
    "reads: `rm` full literal paths, no zsh parameter flags such as `${(f)...}` anywhere (use `while read f; do ...; done < list` or "
    "`xargs`), `cd <dir>` as its own call before an `rm`, and a script file instead of a long inline one. If it "
    "must run exactly as written, don't retry it: ask in your reply."
)
LOG = os.path.expanduser("~/.local/state/removal-check/log.jsonl")


def answer(event):
    """The hook's output for a PermissionRequest event, or None to leave the dialog up."""
    if event.get("tool_name") != "Bash" or event.get("permission_mode") != "bypassPermissions":
        return None
    return {"hookSpecificOutput": {"hookEventName": "PermissionRequest",
                                   "decision": {"behavior": "deny", "message": MESSAGE}}}


def note(event):
    try:
        os.makedirs(os.path.dirname(LOG), exist_ok=True)
        with open(LOG, "a") as f:
            f.write(json.dumps({
                "at": time.strftime("%Y-%m-%dT%H:%M:%S"), "cwd": event.get("cwd"),
                "workspace": os.environ.get("SUPERSET_WORKSPACE_ID"),
                "agent": event.get("agent_id") or event.get("agent_type"),
                "fields": sorted(event), "command": (event.get("tool_input") or {}).get("command", "")[:500],
            }) + "\n")
    except OSError:
        pass


def main():
    try:
        event = json.load(sys.stdin)
    except ValueError:
        return
    out = answer(event)
    if out:
        note(event)
        print(json.dumps(out))


if __name__ == "__main__":
    main()
