#!/bin/bash
# Disk guard: removes stale Claude Code worktrees and, on a nearly full disk, caches and build output.
#
#   diskguard/install.sh              preview: list what it would remove on this Mac, and change nothing
#   diskguard/install.sh --enable     turn it on: launchd runs it every 30 minutes, and it deletes
#   diskguard/install.sh --uninstall  turn it off (its log and the refs/disk-guard/ snapshots stay)
#
# disk-guard.py's docstring says what each run does.
set -euo pipefail
src="$(cd "$(dirname "$0")" && pwd)"
dest="$HOME/.local/share/fleet/disk-guard"
state="$HOME/.local/state/disk-guard"
label="org.coordinationresearch.fleet.disk-guard"
plist="$HOME/Library/LaunchAgents/$label.plist"

[ "$#" -le 1 ] || { sed -n '2,6s/^# \{0,1\}//p' "$0" >&2; exit 2; }
case "${1:-}" in
  "")
    echo "Looking at this Mac. On a nearly full disk this can take several minutes."
    /usr/bin/python3 -I -B "$src/disk-guard.py" --dry-run | /usr/bin/python3 -I -c '
import json, sys
rows, skipped, run = [], 0, None
for line in sys.stdin:
    try:
        e = json.loads(line)
    except ValueError:
        print(line.rstrip())
        continue
    kind = e["event"]
    if kind == "removed_worktree":
        rows.append("worktree, idle %.0f h: %s" % (e["age_h"], e["path"]))
    elif kind == "pruned_device_support":
        rows.append("device support: " + e["path"])
    elif kind == "would_delete" and "/iOS DeviceSupport/" not in e["path"]:
        rows.append(e["path"])
    elif kind in ("skip_busy", "skip_unsafe"):
        skipped += 1
    elif kind == "run":
        run = e
if run is None:
    sys.exit("The preview did not finish.")
print("%.0f GiB free. Caches and build output go only under %g GiB." % (run["free_gib"], run["floor_gib"]))
for r in rows:
    print("  would remove " + r)
print("%d to remove%s. Nothing was changed." % (len(rows), ", %d worktrees kept because they are in use or could not be saved" % skipped if skipped else ""))
'
    echo "To turn it on: $0 --enable"
    ;;
  --enable)
    mkdir -p "$dest" "$state" "$HOME/Library/LaunchAgents"
    cp "$src/disk-guard.py" "$dest/disk-guard.py.tmp" && mv "$dest/disk-guard.py.tmp" "$dest/disk-guard.py"
    cat > "$plist.tmp" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$label</string>
  <key>ProgramArguments</key>
  <array><string>/usr/bin/python3</string><string>-I</string><string>$dest/disk-guard.py</string><string>--delete</string></array>
  <key>EnvironmentVariables</key>
  <dict><key>PATH</key><string>/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin</string></dict>
  <key>StartInterval</key><integer>1800</integer>
  <key>ProcessType</key><string>Background</string>
  <key>LowPriorityIO</key><true/>
  <key>StandardOutPath</key><string>$state/agent.log</string>
  <key>StandardErrorPath</key><string>$state/agent.log</string>
</dict>
</plist>
PLIST
    /usr/bin/plutil -lint -s "$plist.tmp"
    mv "$plist.tmp" "$plist"
    launchctl bootout "gui/$(id -u)/$label" 2>/dev/null || true
    launchctl bootstrap "gui/$(id -u)" "$plist"
    echo "Disk guard is on. Its first run is in 30 minutes, and it logs to $state/disk-guard.jsonl."
    echo "To turn it off: $0 --uninstall"
    ;;
  --uninstall)
    launchctl bootout "gui/$(id -u)/$label" 2>/dev/null || true
    rm -f "$plist" "$dest/disk-guard.py"
    rmdir "$dest" 2>/dev/null || true
    echo "Disk guard is off. Its log stays in $state, and its snapshots stay in each repo under refs/disk-guard/."
    ;;
  *)
    sed -n '2,6s/^# \{0,1\}//p' "$0" >&2
    exit 2
    ;;
esac
