# Changelog

What each release of Fleet changed, newest first.

## 0.8.0, 2027-01-01

### What you'll notice

Fleet 0.8.0 comes with Fleet Launcher, a panel that starts and finds your ParaDev sessions from any app.

- Press ⌃⌥N, type what you want done, and press Return. ParaDev starts the session while you stay where you are.
- Press ↓ in the launcher to see which sessions wait on you, or Tab to find one by what was said in it.
- It's off until you turn it on in Pipeline, and needs macOS 26 and ParaDev.

### All changes

#### New

- **Fleet Launcher.** Press ⌃⌥N in any app to start a ParaDev session, find a thread, or see what waits on you. Turn it on in Pipeline.

#### Improved

- **App icon.** The first of the three sails is orange, as on the website.
- **Machine icons.** Every Mac and iPhone in the Macs list has an outline icon, with no grey fill on its screen.
- **Quick commands start sooner.** heavy lets a command use the express slot after one run under 60 seconds, not three under 20.
- **Sections that move.** Sections in the popovers open and close smoothly, and the popover grows and shrinks with them.
- **Times as ages.** Readings, resets and renewals say "5m ago" or "in 3h" instead of a clock time or a date.

#### Fixed

- **Gaps in Quotas.** An account Fleet can't refresh for a while keeps its last reading in Runway and History, instead of showing no use and then a jump.

## 0.7.2, 2027-01-01

### What you'll notice

Fleet 0.7.2 shows your own Mac's load with no repo to clone, and uses less of its processor.

- The Macs item shows this Mac's load and memory right after you download Fleet. All it needs is Xcode's command line tools.
- Each Mac in the Macs popover shows its last two hours of CPU and GPU, with memory beside them, once the collector is installed.
- Fleet's popovers stop drawing a minute after you close them, so Fleet uses much less of your Mac's processor.

### All changes

#### Improved

- **Build timing.** `heavy`'s log now counts the time a Mac spent asleep, and records when each command it runs on your own Mac starts.
- **Disk guard.** If you turned it on, it now removes finished worktrees in repos whose main branch has another name, and ended sessions' temp folders sooner when space is low.
- **Idle Xcode builds.** When space is low, Disk guard now also clears builds nobody has used for a while from worktrees in `~/Library/Caches`.
- **Last words.** The stage hook can now give ParaDev's sidebar what each session last asked or reported. Run `hooks/install.sh` again to update.
- **Lighter while closed.** Fleet's popovers stop drawing a minute after you close them, so Fleet uses much less of your Mac's processor.
- **Load over time.** Each Mac in the Macs popover shows its last two hours of CPU and GPU, with memory beside them. Without the collector installed, it's the last 10 minutes.
- **Shorter disk checks.** Disk guard now rules out a worktree it can't safely remove in about a second, where it used to copy and compare every file first.
- **Your Mac without setup.** The Macs item shows this Mac's load and memory right after you download Fleet, with no repo to clone. It needs Xcode's command line tools.

#### Fixed

- **Burn after a flight.** Readings dated ahead of the clock no longer add to the rate or make a stopped log look current.
- **Burn.** Fleet now counts quota used between a weekly reset and the first reading after it, even when it misses the zero reading.
- **Charging time.** Battery now shows when your Mac will reach its charge limit and draws the dashed line to that percentage.
- **Claude turned off.** On a Mac without claude-swap, turning off Claude in CodexBar now lets the menu bar show what's left on Codex or Devin.
- **Dated times.** The stage hook now reads a time that comes after its date, such as "tomorrow, January 1, 3:00 PM".
- **Finds new ParaDev installs.** The stage hook and Pipeline now look in ParaDev's current folder too.
- **Last hour's lands.** Pipeline shows a dash instead of an old count while GitHub isn't answering.
- **Old usage readings.** Quotas' footer says from when its oldest reading is when an account or service stops answering.
- **Pipeline crash.** Opening Pipeline no longer quits Fleet when you merged in a repo that shares a project's name.
- **Pipeline's old readings.** Landing and Sessions say how old their numbers are when reads fail, and which Mac's starts are missing.
- **Running apps' sockets.** Disk guard no longer deletes a running app's socket from the temp folder, which could let a second copy of the app open.
- **Same usernames.** Two Claude accounts whose emails start the same way now keep separate histories in Quotas.
- **Seven-day totals.** Pipeline's 7d tile now counts the same hours as the chart below it.
- **Spend.** The closed Spend card's 30-day and 90-day totals now include today's live Claude spend, as the open card's do.
- **Waiting questions.** A session stays in Grill, Quick, Review or Peek when several background tasks finish in one turn, instead of moving to Running.
- **Worktree tests.** Macs offers Stop for a runaway test in a scratch worktree, or in the copy sent to another Mac.

## 0.7.1, 2026-12-31

### What you'll notice

Fleet 0.7.1 keeps your sessions' stages and waits up to date, and has a new icon.

- With the stage hook, a session moves to its new stage as soon as its turn ends or you reply, and its wait counts from the first second.
- Fleet's icon is now three glass sails over a green coast.
- Disk guard, if you turned it on, no longer makes macOS ask to let Python read a network drive.

### All changes

#### Improved

- **Build queue.** `heavy`'s log now counts the slots a run lost before its command began, and marks runs whose command never started.
- **Clearer session names.** A name that says only what you sent, such as "Link check", changes to what the session is about once the agent has answered.
- **Faster session status.** With the stage hook, a session moves to its new stage as soon as its turn ends or you reply, without the old 5-second wait.
- **New app icon.** Fleet's icon is now three glass sails over a green coast.
- **Times from the start.** A session that just finished shows its wait right away. With many sessions open, their times update sooner.

#### Fixed

- **Done that asks.** A Done line that only mentions the word "say" stays Done, and one that does ask you something is sent back to become a Quick.
- **Network drives.** Disk guard, if you turned it on, skips folders that a link leads to on a network drive, so macOS no longer asks to let Python read them.
- **Timers in scripts.** The stage hook no longer sends back a Running turn whose timer script has another loop inside it.

## 0.7.0, 2026-12-30

### What you'll notice

Fleet 0.7.0 can update itself. Download this version by hand, and get later ones from a button in each popover.

- Once a day Fleet looks for a new version. Update shows what changed before anything installs, and Fleet reopens with your settings kept.
- The check sends Fleet's version and Sparkle's, and nothing about you or your Mac. The README says how to turn it off.
- In Pipeline, the bars under each range now match the Lands chart's projects and colors.

### All changes

#### New

- **Updates.** Fleet looks for a new version once a day. Each popover then shows an Update button, and Fleet reopens as the new version.
- **Scheduled sessions.** A session with nothing running that a timer or cron job will wake gets its own Scheduled folder with a countdown. The Later folder is now called Parked.

#### Improved

- **Forgotten worktrees go.** If you turned disk guard on, it removes ParaDev worktrees no workspace uses, once their commits are on main or pushed.
- **Pipeline colors.** The bars under each range use the same projects and colors as the Lands chart's legend.
- **Stacked bars.** Each stacked bar has rounded corners once, on the whole bar, and its colors meet in straight lines.

#### Fixed

- **Times with a day.** "Running until tomorrow, 5:41 PM" and "until Thursday 9 AM" now count down to the right time.
- **Done means seen.** An agent that says Done while a page it published still waits for you is asked to say Review, so the chat and the sidebar agree.

## 0.6.1, 2026-12-29

### What you'll notice

Fleet 0.6.1 makes slow landings easier to spot and shares your build slots between projects.

- Landing, in Pipeline, charts the median and the slowest 10% separately. Each turns from green to red as landing gets slower than usual.
- When several projects have builds waiting in `heavy`, they take turns, and each project's oldest build goes first.

### All changes

#### Improved

- **Build queue.** When several projects have builds waiting in `heavy`, they take turns, oldest first within each project. Updated workers reserve space before your Mac copies the files.
- **Codex and Devin use.** Their rows in Quotas show what each account used in the last 2 hours and its rate now, as Claude's do.
- **Landing's charts.** The median and the slowest 10% each fill their own chart, green when landing is faster than usual and red when it's far slower.
- **Matching bars.** Every chart's bars have the same rounded corners, in the menu bar and in each popover.

#### Fixed

- **Adrafinil.** If you use Adrafinil, Fleet no longer makes its background service quit when your Mac is busy.
- **Fewer wrong send-backs.** The stage hook no longer sends back a Quick over an "or" that only says how to answer.
- **Runway.** The shading between adjacent hours now looks the same whether you open Quotas before or after the first refresh.
- **Steadier builds.** A run no longer goes to a Mac that lacks the memory to start it, and it tries again when that Mac has room.

## 0.6.0, 2026-12-28

### What you'll notice

Fleet 0.6.0 adds a history of your quota, and single keys for the buttons in every popover.

- History, under Runway, opens a window with your quota since Fleet's first reading and the week ahead.
- Buttons in the popovers have single keys, such as F for fans. Hold ⌘ to see them.
- Pace band charts your last 24 hours against the pace that lets no quota expire and doesn't run dry.

### All changes

#### New

- **Quotas history.** History, under Runway, opens a window with your quota since Fleet's first reading and the week ahead. Runway scrolls back too.
- **Single keys.** Buttons in the popovers have single keys, such as F for fans and [ or ] for the time range. Hold ⌘ to see them.
- **Expired logins.** An account whose Claude login expired gets a red triangle, and its details say on which Mac and how to log in again.

#### Improved

- **Pace band.** It charts your last 24 hours against the pace that lets no quota expire and doesn't run dry.
- **7-day averages.** Spend, Lands and Sessions draw a 7-day average over 30 and 90 days. Lands and Sessions also show where today should end.
- **Landing's stage times.** They open into a table by repo when you hover over them.
- **The Macs list.** It shows each Mac's load in the menu bar's colors, with CPU over memory.

#### Fixed

- **Closing a popover.** Clicking an open item closes its popover instead of reopening it.
- **7-day charts.** They put each weekday under its own day.
- **Quiet nights.** A quiet night no longer turns the accounts' bars orange.

## 0.5.0, 2026-12-23

### What you'll notice

Fleet 0.5.0 gives every Mac its own tile in the menu bar.

- The Macs item shows a tile for each Mac with its load. Your own Mac's tile is larger, with bars for CPU and memory.
- Quotas forecasts count the holiday half-cost offer (Dec 21 to Jan 3) and show the free weekly resets you have left.
- Sections stay open or closed when you relaunch Fleet.

### All changes

#### New

- **Mac tiles.** The Macs item shows a tile for each Mac with its load. Your own Mac's tile is larger, with bars for CPU and memory.

#### Improved

- **Quotas forecasts.** They count the holiday half-cost offer (Dec 21 to Jan 3) and show the free weekly resets you have left.
- **Sections.** They stay open or closed when you relaunch Fleet.

## 0.4.0, 2026-12-19

### What you'll notice

Fleet 0.4.0 shows how fast your agents' work lands and which sessions wait on you.

- The new Pipeline item shows merges in the last hour, and the sessions working beside the ones waiting on you.
- The stage hook files each ParaDev workspace by what its agent waits on.

### All changes

#### New

- **Pipeline.** A fourth menu bar item shows merges in the last hour, and the sessions working beside the ones waiting on you.
- **Stage hook.** It files each ParaDev workspace by what its agent waits on. The README says how to install it.

## 0.3.0, 2026-12-18

### What you'll notice

Fleet 0.3.0 stops a crash at launch on Macs with no charge limit, and makes the Macs and Quotas popovers easier to read.

- Fleet no longer crashes at launch on a Mac that has no battery charge limit.
- Each account in Quotas starts with its service's logo.
- Memory, GPU, temperatures, power and free disk change color as they near their warnings, as CPU does.

### All changes

#### Improved

- **Service logos.** Each account in Quotas starts with its service's logo.
- **Warning colors.** Memory, GPU, temperatures, power and free disk change color as they near their warnings, as CPU does.
- **Load charts.** Load per core uses a log scale, so the busy and overloaded marks stay readable under a spike.

#### Fixed

- **Launch crash.** Fleet no longer crashes at launch on a Mac that has no battery charge limit.

## 0.2.0, 2026-12-12

### What you'll notice

Fleet 0.2.0 adds Wi-Fi signal and a speed test for each Mac.

- A Mac's Network section shows its Wi-Fi signal, and runs a speed test when you ask for one.

### All changes

#### New

- **Speed test.** A Mac's Network section shows its Wi-Fi signal and runs a speed test. Both are charted over time.

#### Improved

- **Power charts.** Battery's power charts top out at your adapter's wattage, so a short spike no longer flattens them.

## 0.1.0, 2026-12-06

### What you'll notice

The first release of Fleet puts Macs, Quotas and Battery in your menu bar.

- Macs shows the load on each of your Macs, Quotas what's left of your Claude, Codex and Devin subscriptions, and Battery the time you have left.
