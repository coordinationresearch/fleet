#!/usr/bin/python3
"""SubagentStart: adds the foreground-wait line to every subagent's context.

A subagent that stops with background work still running wakes its lead with an "is waiting on its own background
work" notice. The hook hands every subagent LINE as
SubagentStart's additionalContext. It doesn't rewrite the Agent call's prompt (PreToolUse updatedInput): in auto
mode, a hook that changes a call's input after the classifier read it gets the call refused, and the lead has to
send it again (tried with Claude Code 2.1.346). It prints the same line whatever the event says, so there is nothing
to fail.
"""
import json
import sys


# A Monitor stop still woke the lead, and builders sent their report by SendMessage as well as in their final message,
# so one result woke it twice.
LINE = ("Wait on every build, land or timer in the foreground (an `until` loop under the Bash timeout, and another when "
        "it times out; a Monitor or background run doesn't count) and end your turn only on a result: each stop with "
        "background work still running wakes the lead. Your final message reaches the lead by itself, so never "
        "SendMessage it your report, a summary of it, or progress notes.")




def main():
    sys.stdin.read()  # Take the event, so Claude Code's write never meets a closed pipe.
    line = LINE
    print(json.dumps({"hookSpecificOutput": {"hookEventName": "SubagentStart", "additionalContext": line}}))
    return 0


if __name__ == "__main__":
    sys.exit(main())
