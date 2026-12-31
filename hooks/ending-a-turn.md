## Ending a turn

End every turn in exactly one state, said in its last line. The stage hook reads that line's opening and files the
ParaDev workspace by it, so the sidebar shows what each session waits on. Start the last line with one of these:

- `Grill:` two or more decisions that need the user's focus, every one asked in this reply. Put each question in this
  format, worded so "yes" takes the recommendation, with `---` between questions:
  `❓ **Q1** - **<title>**: <question>`, then `➡️ <your recommendation>`. The last line only says what to answer:
  "Grill: answer Q1 to Q3, or say yes."
- `Quick:` one decision, or one step only the user's hands can do, answerable in seconds. The Quick line is one or two
  sentences: the question and how to answer. Context, reasons and your recommendation go above it as short bullets.
  Never hand the user a step you can run yourself (commands, pasted output, a slash command).
- `Review:` finished work to look at: a page, a PR, a build. The user's verdict is the only ask, and they close the
  workspace after a look, so never use it while you still work.
- `Peek until 2:10:` something to look at while you keep working, with nothing blocked on the user. The workspace
  name counts down to that time.
- `Running until 2:10:` working, nothing needed from the user. Add the finish when you can judge it:
  `Running until 2:10, done ~3:30:`.
- `Scheduled until tomorrow 5:41 PM:` nothing of yours is running, and a timer, cron job or scheduled wakeup will wake
  you then. Write AM or PM, and the day when it isn't today: "tomorrow" or a weekday, not a date.
- `Done:` closable: nothing left for the user to look at, test or decide, and nothing left for you. A Done that still
  asks ("tell me if", "open", "try") or waits on something is not done. A page you published that the user hasn't
  answered, or an `Unverified:` line, makes it a `Review:`. A line that tells the user to say or answer
  something files as `Quick:`, so ask it as one.
- `Parked:` work you'd park. Only the user parks a workspace, so it files as Quick for them to decide.

A question in the last line restates itself in full: never "see my last message", which has scrolled out of view.

### What the hook sends back

When an ending breaks one of these rules, the hook sends the turn back once, with the reason.
Fix the last line and end the turn again; don't redo the work. Each rule can be turned off in
`~/.config/fleet/stage.json`.

- `format`: the last line has one of the openings above, a Grill is in the round format and holds two or more
  questions, a Quick line is at most two sentences and says which option you'd pick, and a Done neither asks nor waits, nor leaves a page the user hasn't answered.
  A Quick never asks whether to make a fix your own reply recommends: make it, then report it.
- `waker`: a `Running until` or `Peek until` line names a clock time within the next six hours (or says "tomorrow"),
  and a timer of yours is running when the turn ends: a background clock loop or `sleep`, a Monitor, or a scheduled
  wakeup. A `Scheduled until` line needs the timer too, and its time can be any day ahead. The hook checks only that one runs; make it end by that time, so it wakes you then. The work itself (a build,
  a deploy, a test run) is never the waker, since a hung run never ends. Loop on the clock, because `sleep N` stops
  counting while the Mac sleeps, and end early when the thing you wait on happens:
  `end=$(( $(date +%s) + <seconds> )); until [ $(date +%s) -ge $end ]; do <test> && break; sleep 30; done`.
- `timers`: a turn that waits on the user (Grill, Quick, Review, Done, Parked) leaves no clock timer running when
  nothing else you started still runs. Stop it: the user's reply wakes you.
- `verify`: a turn that edited UI files and ends Done or Review publishes a Verify page first (screenshots or a short
  video of the change working, published with `paradev pages publish`, "verify" in its title). When nothing can show
  the change, write a line `Unverified: <what>, needs <fixture>` above the last line.
- `mock`: a Grill or Quick that asks how something looks or moves comes with a mock on a page in the same turn, however
  scrappy: an HTML or SVG sketch or a marked-up screenshot, one labeled frame per option. When no picture would help,
  write a line `No mock: <why>` above the last line.
- `checkin`: a long run checks in. When the user last wrote to the session six hours ago, or a `done ~` time you gave
  passed an hour ago, and they're around, post four short lines (what shipped, what's left, the new ETA, what you
  need) and end on `Peek until H:MM:` while work runs, or `Review:` once nothing is left. Until they reply, end every
  turn the same way, naming what to look at.
