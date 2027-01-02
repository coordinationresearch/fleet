# Fleet

A macOS menu bar app for people who run AI coding agents across one or more Macs.

### Fleet and [ParaFleet](https://github.com/coordinationresearch/parafleet) work best as a duo

<table>
<tr>
<td width="50%" valign="top">

**Fleet, in your menu bar**

Shows how your Macs, quotas and battery are doing, and which agents wait on you.

[**Download Fleet**](https://github.com/coordinationresearch/fleet/releases/latest/download/Fleet.dmg)

</td>
<td width="50%" valign="top">

**[ParaFleet](https://github.com/coordinationresearch/parafleet), where your agents run**

Our build of ParaDev. Its sidebar sorts every session by what it waits on, using Fleet's [stage hook](#stage-hook-see-what-each-session-waits-on).

[**Download ParaFleet**](https://github.com/coordinationresearch/parafleet/releases/latest/download/ParaFleet-arm64.dmg) · [See the repo](https://github.com/coordinationresearch/parafleet)

</td>
</tr>
</table>

Both are free, for Apple silicon Macs. See them at [fleet.coordination.inc](https://fleet.coordination.inc).

<img src="docs/images/fleet.jpg" alt="Fleet's four menu bar items with their popovers open: Pipeline (merges per hour, sessions working and the workspaces waiting on you), Macs (four Macs' load and each section's numbers), Quotas (pace, runway and spend by day) and Battery (power, charge, power mode and energy use)">

Fleet adds four items to the menu bar:

- **Macs**: a tile per Mac with its load per core. This Mac's tile is larger, with bars for CPU and memory in use. The popover shows each Mac's last two hours of CPU and GPU, and opens any Mac for its cores, memory, GPU, sensors, disk, network and the process groups using the most of each.
- **Quotas**: how much of each Claude, Codex and Devin subscription is left, how fast you're spending it, and how many Claude accounts your last 24 hours of use would need. History charts every account since Fleet's first reading, and the week ahead. When a Claude login expires, its account says so and how to log in again.
- **Battery**: percent and time left, draw against the adapter, macOS's charge limit, and the processes using the most energy.
- **Pipeline**: how fast your agents' work lands, how many sessions are working, and which ones wait on you.

Each item has a shortcut: <kbd>⌃</kbd><kbd>⌘</kbd><kbd>[</kbd> for Macs, <kbd>⌃</kbd><kbd>⌘</kbd><kbd>]</kbd> for Quotas, <kbd>⌃</kbd><kbd>⌘</kbd><kbd>-</kbd> for Battery, <kbd>⌃</kbd><kbd>⌘</kbd><kbd>I</kbd> for Pipeline. With a popover open, its buttons have single keys, such as <kbd>[</kbd> and <kbd>]</kbd> for the time range and <kbd>F</kbd> for fans. Hold <kbd>⌘</kbd> to see them.

And this is ParaFleet:

<a href="https://github.com/coordinationresearch/parafleet"><img src="https://raw.githubusercontent.com/coordinationresearch/parafleet/fleet/docs/images/parafleet-window.png" alt="ParaFleet's window. Its sidebar lists marked and recent sessions, then each project's sessions by stage. An agent's chat is open beside it, with the plan it wrote as a page on the right."></a>

[CHANGELOG.md](CHANGELOG.md) says what each release changed.

How I run my own agents around it – the turn-ending rules, the hooks that enforce them, how I measure what my agents wait on, and the code: [Chappy's Dev Fleet](https://chappyasel.notion.site/fleet).

## Requirements

- macOS 15 on Apple silicon. To build it yourself, Xcode 26 and [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`).
- For Quotas: [CodexBar](https://github.com/steipete/CodexBar), signed in to at least one of Claude, Codex or Devin. Quotas shows the ones you use. With several Claude accounts, add [claude-swap](https://github.com/realiti4/claude-swap) (`cswap`), which also records the pace numbers.
- For temperatures, fan speeds and GPU detail: [macmon](https://github.com/vladkens/macmon) (`brew install macmon`) on each Mac.
- For the Macs item, on each Mac: Xcode's command line tools (`xcode-select --install`), whose Python runs the collector. Without them the item says so, and Fleet never opens the installer itself.
- For Macs beyond this one: SSH from this Mac to each other Mac by an alias in `~/.ssh/config`, with key login.
- For Pipeline's Lands and Landing: the [GitHub CLI](https://cli.github.com) (`gh`), signed in. For its waiting sessions, Workspaces and Blockers: ParaDev and the stage hook below.
- For the optional [launcher](#launcher-optional): macOS 26, ParaDev and the stage hook.

## Install

Download Fleet from [Releases](https://github.com/coordinationresearch/fleet/releases). It shows Quotas, Battery, and the load and memory of the Mac it's on, with the last 10 minutes in graphs. For your other Macs, longer load history and `heavy`, clone this repository and follow these steps. Step 3 is only for building the app yourself.

1. List your Macs: copy `macload/hosts.example.json` to `macload/hosts.json` and give each Mac its LocalHostName prefix, `ssh` alias and `role` (`daily` for the one you use, `worker` for the rest).
2. On every Mac, run `macload/install.sh`. It copies the collector and `heavy` to `~/.local/share/fleet/mac-load`, links `heavy` into `~/.local/bin`, and starts a launch agent that records each minute's load. `macload/install.sh --uninstall` stops the sampler and removes its launch agent and `heavy`'s link; the load records stay.
3. Build and run the app:

   ```sh
   cd Mac
   xcodegen generate
   xcodebuild -project Fleet.xcodeproj -scheme Fleet -configuration Release -derivedDataPath build/dd build
   open "build/dd/Build/Products/Release/Fleet.app"
   ```

The build is signed ad hoc. To sign with your own team, set `DEVELOPMENT_TEAM` and `CODE_SIGN_IDENTITY` in `Mac/project.yml`.

To see your sessions by stage where your agents run, [download ParaFleet](https://github.com/coordinationresearch/parafleet/releases/latest/download/ParaFleet-arm64.dmg) too. It installs beside the official ParaDev app and needs a ParaDev account. The [stage hook](#stage-hook-see-what-each-session-waits-on) below fills its sidebar.

## Fleet on your iPhone

An iPhone app is being built in this repository, and isn't out yet. It will show the sessions waiting on you and how your Macs are doing, read from Fleet on one Mac you pair it with. It only reads: nothing in it can type, press or run anything on a Mac. A tap on a session opens it in ParaDev's own iPhone app, which needs ParaDev Pro and Remote Access turned on in ParaDev on that Mac.

- **No server of ours.** Your iPhone asks your Mac directly, over your local network. Away from home, both need [Tailscale](https://tailscale.com).
- **If your Mac doesn't answer,** it may be asleep, Fleet may not be open, or the Wi-Fi may keep devices apart, as guest and office networks often do. The app keeps the last readings and says how old they are.

Pairing isn't finished. Until it is, a build from here opens on its first screen, where See a demo shows the app with invented data. It needs Xcode 26 and its iOS 26 simulator:

```sh
cd Mac
xcodegen generate
xcodebuild -project Fleet.xcodeproj -scheme FleetPhone -destination 'generic/platform=iOS Simulator' -derivedDataPath build/dd CODE_SIGNING_ALLOWED=NO build
```

To see one of its other states, open a debug build with `-state` and a name from `Mac/PublicPhone/States.swift`, such as `-state no-answer`.

## Updates

The Fleet you download from Releases looks for a new version once a day, through [Sparkle](https://sparkle-project.org). Versions up to 0.6.1 don't, so download the next one by hand. When there is one, each popover shows a row above its footer with an Update button. Update opens a window with what changed. Press Install Update there, then Install and Relaunch, and Fleet reopens as the new version with your settings kept. Nothing opens by itself, and the menu bar items don't change. The version at the end of each footer opens [what changed in it](https://fleet.coordination.inc/notes).

Fleet can replace itself only where it's installed, so move it to Applications first. To turn the daily check off:

```sh
defaults write org.coordinationresearch.fleet SUEnableAutomaticChecks -bool false
```

A copy you build yourself never checks. Pull and build again to update it.

## heavy: run builds where there's room

`heavy` runs a build or test on whichever of your Macs has room, so several agents don't pile onto one:

```sh
heavy -- npm test
heavy -- swift build
```

When another Mac has more room, it sends your worktree there over SSH, uncommitted changes included, runs the command, and streams the output back with the command's own exit code. Otherwise it waits for one of this Mac's slots and runs it here at low priority. When several projects have builds waiting, they take turns, oldest first within each project. `--here` and `--there` choose for it.

Only repositories you list move. Copy `macload/projects.example.json` to `macload/projects.json`, add yours, and run `macload/install.sh` on every Mac again. Each Mac needs the same `heavy`. The other Mac also needs the code: your own clone at `main_clone`, or Git access to the repository's origin. A repository that isn't listed still gets a slot on this Mac. `heavy --help` has the rest.

To have Claude Code use it, add a line to your `CLAUDE.md`: "Run builds, tests and typechecks as `heavy -- <command>`."

## Stage hook: see what each session waits on

A Claude Code hook for [ParaDev](https://github.com/ParadevAI/Paradev) that files every workspace by what it waits on. Each agent ends its turn on a line that starts with one of eight openings, and the hook reads that line when the turn stops:

| Opening | The workspace |
|---|---|
| `Grill:` | 🔥 two or more decisions for you, asked in a fixed format |
| `Quick:` | ✋ one decision or one step only you can do, answerable in seconds |
| `Review:` | 👀 finished work to look at |
| `Peek until 2:10:` | 🔍 something to look at while the agent keeps working; counts down |
| `Running until 2:10:` | 🏃 working, nothing needed; counts down, with `done ~3:30` when it can tell |
| `Scheduled until tomorrow 9:00 AM:` | 🕒 nothing running; a timer or cron job wakes it, and the name counts down to that |
| `Done:` | ✅ closable |
| `Parked:` | ✋ a park the agent proposes; only you park a workspace in 💤 Parked |

This is the sidebar in [ParaFleet](https://github.com/coordinationresearch/parafleet), a ParaDev build made for these stages. The hook works in the official app too, without the Priority and Recent lists, the counts on closed projects, or the four-session grid.

<img src="https://raw.githubusercontent.com/coordinationresearch/parafleet/fleet/docs/images/paradev-fleet.png" width="320" alt="The sidebar: two marked sessions under Priority, two under Recent, then each project's sessions in folders by stage, such as Quick, Grill, Review, Done and Running. Closed projects show a count for each stage.">

A turn that ends without an opening, or breaks a rule, goes back to the agent once with the reason: a Quick over two sentences, a Done that still asks something, a Running time with no timer behind it, a Grill outside the format, UI changes with no Verify page, a question about looks with no mock, a long run with no check-in. Each rule can be switched off. Dialogs and failed turns file as Quick, a page the agent publishes files as Review, and Claude Haiku renames a workspace when its work moves to something else, or when its name says only what you sent.

It needs ParaDev and Claude Code. The workspaces file into stage folders for the projects you name, and every other workspace gets the stage icon before its name.

1. Run `hooks/install.sh`. It copies the hook to `~/.claude/hooks/fleet/`, adds its entries to `~/.claude/settings.json` (your own entries stay), and starts a launch agent that sweeps the stages every 2 minutes. `hooks/install.sh --uninstall` takes all three out again.
2. Paste `hooks/ending-a-turn.md` into `~/.claude/CLAUDE.md`, so agents know the openings and rules.
3. Copy `hooks/stage.example.json` to `~/.config/fleet/stage.json`: `folders` lists the ParaDev projects that get stage folders, `rules` the send-backs to keep, `rename` turns Haiku's renames off (they spend your quota), and `archive` names a folder that keeps the hook's log by day.

[Chappy's Dev Fleet](https://chappyasel.notion.site/fleet) has the reasoning behind each rule, and a single-file version of the hook that works without ParaDev. `hooks/agent-brief.py`, `hooks/answer-removal-check.py` and `hooks/account-moves.py` are smaller hooks the installer leaves unwired; each one's docstring says what it does and which event it goes on.

## Pipeline: what lands and what waits on you

The Pipeline item shows merges in the last hour over a bar of the projects that landed them, and the sessions working beside the ones waiting on you. Its popover has a section per reading, and each needs something different:

| Section | What it shows | Needs |
|---|---|---|
| Lands | Merges per hour over 24 hours, and per day over 90, one bar per project | `gh` signed in, and projects with `lands` in `projects.json` |
| Landing | How long changes took to build, review and land, with the median and the slowest 10% charted separately | `gh`; the review stage only in a repo whose land adds a `land-ready` label |
| Working | Sessions and subagents working on each Mac | Nothing beyond the Macs item |
| Workspaces | Each ParaDev workspace by the stage it waits in | ParaDev and the stage hook |
| Blockers | What held your sessions up each day: you, systems, tokens or compute | ParaDev's stage log, which the stage hook writes, and `hosts.json` for the other Macs |
| Sessions | Claude Code and Codex sessions started per hour on each Mac | Nothing beyond the Macs item |

Blockers reads only ParaDev's stage log, so without ParaDev it stays hidden. Without `gh`, the bars count what git's reflogs show: each `main` project's main branch, and for every other ParaDev project on this Mac the branch its checkout has out, so a commit there counts in Other. Landing then reads only the `main` projects; the popover says once which tools it is missing.

Projects come from the same `macload/projects.json` that `heavy` reads, with two optional keys:

```json
"my-app": {"origins": ["you/my-app"], "main_clone": "~/code/my-app", "lands": "prs", "color": "green"}
```

`lands` is `prs` (pull requests merged on GitHub) or `main` (fast-forwards and merges on main, from the main clone's reflog). `color` is one of `hosts.json`'s color names or `#rrggbb`. The first three projects with `lands` get their own bars; everything else, including every other PR your `gh` account merged, adds into Other. Run `macload/install.sh` again after editing it.

## Launcher (optional)

A panel over whatever you're doing that starts ParaDev sessions, finds running ones, and shows a card when one waits on you. It comes inside the Fleet you download, as an app of its own named Fleet Launcher. It's off until you turn it on.

<picture>
<source media="(prefers-color-scheme: dark)" srcset="docs/images/launcher-prompt-dark.png">
<img src="docs/images/launcher-prompt-light.png" width="760" alt="The launcher's panel with a prompt typed in it. Under the prompt are the project, Garden, and the model the session starts with.">
</picture>

Press <kbd>⌃</kbd><kbd>⌥</kbd><kbd>N</kbd> to open it.

- **Start a session.** Type a prompt and press Return. The row under it says which project and model it starts with, and each can be changed there or with `@` and `/` in the prompt. Screenshots from the last 3 minutes are attached, and you can remove them.
- **See the queue.** <kbd>↓</kbd> on the empty field lists the sessions that wait on you, then the ones running. Return opens the one you pick.
- **Find a session.** <kbd>Tab</kbd> lists your threads, and typing finds one by its name or by what was said in it. <kbd>⌘</kbd><kbd>Return</kbd> writes a follow-up to it. A message that couldn't be sent is kept, and the panel shows it until you send or discard it.
- **Cards.** Within a minute of stopping to wait on you, a session marked 🚨 shows a card, which stays until you open or dismiss it. One marked ⭐ shows for a few seconds, and once more 30 minutes later if it still waits. To mark one, type the emoji before the workspace's name, or run `~/.claude/hooks/fleet/session-stage.py priority urgent` (or `important`, `normal`) in it. With ParaDev in front and no input for 5 seconds, the card counts down from 3 and opens the 🚨 session by itself. Any input stops it.

<picture>
<source media="(prefers-color-scheme: dark)" srcset="docs/images/launcher-queue-dark.png">
<img src="docs/images/launcher-queue-light.png" width="760" alt="The launcher's queue: five sessions that wait on you and one that runs, each with its stage, its name and how long it has been there. The first is marked urgent and the second important.">
</picture>

<picture>
<source media="(prefers-color-scheme: dark)" srcset="docs/images/launcher-card-dark.png">
<img src="docs/images/launcher-card-light.png" width="440" alt="The launcher's card, with an urgent session and the question it asks above an important one.">
</picture>

What it needs:

- macOS 26. On macOS 15 Fleet works as before, without the launcher.
- [ParaDev](https://github.com/ParadevAI/Paradev), signed in, with a project. Its app comes with the `paradev` command that the launcher runs. With [ParaFleet](https://github.com/coordinationresearch/parafleet) installed beside it, sessions open there.
- For the cards and the queue, the [stage hook](#stage-hook-see-what-each-session-waits-on), which works with Claude Code. If you installed it before the launcher came out, run `hooks/install.sh` from a current copy of this repository again. Until then no cards show.

To turn it on, open the Pipeline popover from the menu bar and use the switch above its footer:

<picture>
<source media="(prefers-color-scheme: dark)" srcset="docs/images/launcher-switch-dark.png">
<img src="docs/images/launcher-switch-light.png" width="408" alt="The launcher's row in the Pipeline popover: its name, the word On, and a switch.">
</picture>

Fleet then opens the launcher whenever Fleet starts, and quits it when Fleet quits. The same switch turns it off. That deletes nothing, so the messages it kept are there when you turn it on again. macOS asks once whether it may read your Desktop, or wherever you save screenshots. If you say no, only the automatic screenshots stop. Allow Fleet Launcher under Accessibility in System Settings if you want no card for the session already on your screen.

What it doesn't do:

- It works with the sessions on one Mac, the one it runs on.
- It answers no questions. Picking one in the queue opens its session, and you answer there.
- It sends follow-ups to Claude Code only. For a Codex session it opens the thread and keeps your words in the field.

## Fan and power controls (optional)

Fleet shows fan speeds and power mode without these. To change them from the app, each Mac needs a helper that runs as root. Nothing installs one until you run its installer, and the Macs popover's "Copy install command" gives you the line for each Mac. Read the scripts first.

- **Power** (`macload/power/install-power.sh`) sets Low, Automatic or High power mode through `pmset`.
- **Fans** (`macload/fans/install-fans.sh`) pins the fans at max, follows temperature, or leaves them to macOS, which is the default. It writes undocumented SMC keys, so a macOS update or a newer chip may break it. Use it at your own risk.

Each installer puts its helper in `/usr/local/sbin`, owned by root, and adds a file in `/etc/sudoers.d` that lets your account run that helper's listed commands without a password. Any program running as you can then run those commands too.

To remove them:

```sh
sudo /usr/local/sbin/worker-fans auto
sudo rm /usr/local/sbin/worker-fans /etc/sudoers.d/worker-fans
sudo rm /usr/local/sbin/fleet-powermode /etc/sudoers.d/fleet-powermode
```

## Disk guard (optional)

Claude Code subagents leave worktrees behind, often 1 to 3 GB each. Disk guard removes the stale ones, and cleans up more when the disk is nearly full. It deletes files, so it stays off until you turn it on:

```sh
diskguard/install.sh              # list what it would remove on this Mac, and change nothing
diskguard/install.sh --enable     # turn it on: it runs every 30 minutes
diskguard/install.sh --uninstall  # turn it off
```

- **Always:** it removes subagent worktrees (`<repo>/.claude/worktrees/agent-*`) that nothing has touched for 24 hours, or 2 hours under 50 GiB free. Worktrees with other names there, linked worktrees in `~/Library/Caches` untouched for 3 days, and ones in `~/.paradev/worktrees` that no ParaDev workspace uses, untouched for 24 hours, go only once their commits are on `main`, `master`, the branch `origin` calls its default, or a pushed branch. It first saves uncommitted work as a commit: `git show refs/disk-guard/<name>` in that repo. Files git ignores aren't saved: once a worktree's commits are on one of those main branches, they are deleted with it, `.env.local` and logs included. Before that, and always in `~/.paradev/worktrees`, an ignored file that isn't build output keeps the worktree. It also clears tsx's temp cache past 50,000 files.
- **Under 50 GiB free:** it empties package manager and developer caches (Homebrew, npm, pip, uv, pnpm, bun and others listed in `disk-guard.py`), and removes temp folders and Xcode DerivedData untouched for 3 days, simulators whose runtime is gone, old iOS device support, and build output such as `node_modules` in idle Claude Code worktrees, and idle Xcode builds in linked worktrees in `~/Library/Caches`.

It looks for repos in `~/Developer`, `~/Projects`, `~/Repos`, `~/Code`, `~/src`, `~/dev` and `~/.paradev/worktrees`, and skips any that a link leads to on a network drive. To change that or the 50 GiB line, write `~/.config/fleet/disk-guard.json`:

```json
{"floor_gib": 30, "repos": ["~/work/*"]}
```

Fleet's Macs popover shows its last run, and Fleet notifies you if the disk is still low after cleanup.

## Where data lives

- `~/.local/share/fleet/mac-load/logs/load/`: one JSON line per minute per Mac, kept until you delete it.
- `~/.local/state/session-stage/`: the stage hook's state and log.
- `~/.local/state/fleet/`: Pipeline's last reading and its caches of merges, land times and session starts.
- `~/.local/state/paradev-launcher/`: the launcher's messages and prompts that haven't arrived yet, in `messages` and `launches`, and how long its last openings took.
- `~/.local/state/pinned-priority/`: which marked sessions wait on you, for the launcher's cards, with a log of how each wait ended.
- `~/Library/Caches/org.coordinationresearch.fleet.launcher/`: copies of the pictures and files you attach, deleted after 3 days once sent, and project pictures.
- `~/Library/Application Support/Fleet/`: Quotas' readings and spend history, and the battery, Macs and live-session archives the installed app on the `daily` Mac writes.

Fleet makes two kinds of network requests of its own:

- **Updates,** in the app you download from Releases, after 0.6.1. Once a day, and when you press Update, it asks `https://fleet.coordination.inc/appcast.xml` for the newest version, and that address redirects to GitHub. The request names Fleet's version and Sparkle's, and sends nothing about you or your Mac. As with any web request, both servers see the address it comes from. GitHub sends the new version only after you press Install Update.
- **The speed test** in a Mac's Network section, which runs macOS's `networkQuality` (about 1 GB) when you ask for it.

The launcher, when it's on, makes two more:

- **Project pictures.** For a project with a GitHub repository and no icon of its own in ParaDev, it asks `github.com` for the owner's avatar once a day, which tells GitHub that owner's name.
- **The AI project picker,** only if you give it a key. Without one, it picks the project your prompt names, or else the best match by your recent work, and what you type goes only to the session you start or write to.

To turn the AI picker on, put a [Vercel AI Gateway](https://vercel.com/docs/ai-gateway) key in `~/.config/fleet/gateway.key`. The launcher then sends these to Vercel, which passes them to Anthropic, or to OpenAI when Anthropic doesn't answer:

- While you type a prompt: the prompt, the names of the apps your attached screenshots show, and for each project its name, the first 900 characters of its README, `CLAUDE.md` or `AGENTS.md`, its recent workspaces' names and how many sessions it had in two weeks.
- While you look for a thread: what you typed, and your threads' names and projects.
- After `route:`, which finds the thread a message belongs to: the message, and for up to 100 threads the name, the project, and the start of your first message, your newest one and the agent's last reply.

It first takes out what looks like a password, key or token in what you typed, and any long unbroken string or login in a thread's text. That is pattern matching, so it can miss one, and project names and READMEs go as they are. Screenshots themselves are never sent there. Vercel bills you for each request. Delete the file to turn the picker off.

While ParaFleet is installed, the launcher also answers it over a socket in `~/.local/state/paradev-launcher` that only your account can open. ParaFleet asks it which project a new session is about and for your latest screenshots.

Otherwise Fleet runs CodexBar, `cswap` and `gh` locally, and reads other Macs over your own SSH.

## Tests

```sh
scripts/test.sh
```

On a Mac older than macOS 26 it builds the launcher, skips the launcher's own tests, and says so. Every other test runs.

## License

MIT. See `LICENSE`. The fan helper follows code from Stats, and the app updates itself with Sparkle, both also MIT: see `THIRD_PARTY.md`.
