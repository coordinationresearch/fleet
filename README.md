# Fleet

A macOS menu bar app for people who run AI coding agents across one or more Macs. It adds three items:

- **Macs**: one small graph per Mac for CPU, GPU and memory, with load per core and free memory beside it. The popover opens any Mac for its cores, memory, GPU, sensors, disk, network and the process groups using the most of each.
- **Quotas**: how much of each Claude, Codex and Devin subscription is left, how fast you're spending it, and how many Claude accounts your last 24 hours of use would need.
- **Battery**: percent and time left, draw against the adapter, macOS's charge limit, and the processes using the most energy.

<img src="docs/images/menubar.png" width="216" alt="Fleet's three menu bar items">

| Macs | Quotas | Battery |
| --- | --- | --- |
| <img src="docs/images/macs.png" width="260" alt="The Macs popover: two Macs' load, and each section's numbers in its header"> | <img src="docs/images/quotas.png" width="260" alt="The Quotas popover: pace, runway, what each account has left, and spend by day"> | <img src="docs/images/battery.png" width="260" alt="The Battery popover: power, charge, power mode and energy use"> |

The numbers in these pictures are made up. `scripts/test.sh`, then `scripts/screenshots.py`, draws them again.

Each item has a shortcut: ⌃⌘[ for Macs, ⌃⌘] for Quotas, ⌃⌘- for Battery.

How I run my own agents around it – the turn-ending rules, the hooks that enforce them, how I measure what my agents wait on, and the code: [Chappy's Dev Fleet](https://chappyasel.notion.site/fleet).

## Requirements

- macOS 15 on Apple silicon. To build it yourself, Xcode 26 and [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`).
- For Quotas: [CodexBar](https://github.com/steipete/CodexBar), signed in to at least one of Claude, Codex or Devin. Quotas shows the ones you use. With several Claude accounts, add [claude-swap](https://github.com/realiti4/claude-swap) (`cswap`), which also records the pace numbers.
- For temperatures, fan speeds and GPU detail: [macmon](https://github.com/vladkens/macmon) (`brew install macmon`) on each Mac.
- For the Macs item, on each Mac: Xcode's command line tools (`xcode-select --install`), whose Python runs the collector.
- For Macs beyond this one: SSH from this Mac to each other Mac by an alias in `~/.ssh/config`, with key login.

## Install

For Quotas and Battery alone, download Fleet from [Releases](https://github.com/coordinationresearch/fleet/releases). For the Macs item too, clone this repository and follow these steps. Step 3 is only for building the app yourself.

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

## heavy: run builds where there's room

`heavy` runs a build or test on whichever of your Macs has room, so several agents don't pile onto one:

```sh
heavy -- npm test
heavy -- swift build
```

When another Mac has more room, it sends your worktree there over SSH, uncommitted changes included, runs the command, and streams the output back with the command's own exit code. Otherwise it waits for one of this Mac's slots and runs it here at low priority. `--here` and `--there` choose for it.

Only repositories you list move. Copy `macload/projects.example.json` to `macload/projects.json`, add yours, and run `macload/install.sh` on every Mac again. Each Mac needs the same `heavy`. The other Mac also needs the code: your own clone at `main_clone`, or Git access to the repository's origin. A repository that isn't listed still gets a slot on this Mac. `heavy --help` has the rest.

To have Claude Code use it, add a line to your `CLAUDE.md`: "Run builds, tests and typechecks as `heavy -- <command>`."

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

- **Always:** it removes subagent worktrees (`<repo>/.claude/worktrees/agent-*`) that nothing has touched for 24 hours, or 2 hours under 20 GiB free. It first saves uncommitted work as a commit: `git show refs/disk-guard/<name>` in that repo. A worktree it can't save in full stays. It also clears tsx's temp cache past 50,000 files.
- **Under 50 GiB free:** it empties package manager and developer caches (Homebrew, npm, pip, uv, pnpm, bun and others listed in `disk-guard.py`), and removes temp folders and Xcode DerivedData untouched for 3 days, simulators whose runtime is gone, old iOS device support, and build output such as `node_modules` in idle Claude Code worktrees.

It looks for repos in `~/Developer`, `~/Projects`, `~/Repos`, `~/Code`, `~/src`, `~/dev` and `~/.paradev/worktrees`. To change that or the 50 GiB line, write `~/.config/fleet/disk-guard.json`:

```json
{"floor_gib": 30, "repos": ["~/work/*"]}
```

Fleet's Macs popover shows its last run, and Fleet notifies you if the disk is still low after cleanup.

## Where data lives

- `~/.local/share/fleet/mac-load/logs/load/`: one JSON line per minute per Mac, kept until you delete it.
- `~/Library/Application Support/Fleet/`: Quotas' spend history, and the battery, Macs and live-session archives the installed app on the `daily` Mac writes.

Fleet's only network traffic of its own is the speed test in a Mac's Network section, which runs macOS's `networkQuality` (about 1 GB) when you ask for it. Otherwise it runs CodexBar and `cswap` locally, and reads other Macs over your own SSH.

## Tests

```sh
scripts/test.sh
```

## License

MIT. See `LICENSE`. The fan helper follows code from Stats, also MIT: see `THIRD_PARTY.md`.
