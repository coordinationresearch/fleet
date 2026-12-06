#!/bin/bash
# Installs mac-load's collector and minute sampler, which Fleet's Macs item reads, and heavy on this Mac.
#
#   macload/install.sh                copy the scripts to ~/.local/share/fleet/mac-load and start the sampler
#   macload/install.sh --uninstall    stop the sampler, and remove its launch agent and heavy's link (records stay)
#
# Run it on every Mac in hosts.json. The other Macs need SSH from this one by each entry's ssh alias.
set -euo pipefail
src="$(cd "$(dirname "$0")" && pwd)"
dest="$HOME/.local/share/fleet/mac-load"
label="org.coordinationresearch.fleet.mac-load-sample"
plist="$HOME/Library/LaunchAgents/$label.plist"

if [ "${1:-}" = "--uninstall" ]; then
  launchctl bootout "gui/$(id -u)/$label" 2>/dev/null || true
  rm -f "$plist"
  if [ "$(readlink "$HOME/.local/bin/heavy" 2>/dev/null)" = "$dest/heavy" ]; then rm -f "$HOME/.local/bin/heavy"; fi
  echo "removed $label; records stay in $dest/logs"
  exit 0
fi

if [ ! -f "$src/hosts.json" ] && [ ! -f "$dest/hosts.json" ]; then
  echo "No hosts.json: copy $src/hosts.example.json to $src/hosts.json and list your Macs first." >&2
  exit 1
fi

mkdir -p "$dest/logs/load"
for f in collect.py menu.py hostload.py sample.py projects.py heavy; do
  /usr/bin/python3 -m py_compile "$src/$f"
  cp "$src/$f" "$dest/$f.tmp" && mv "$dest/$f.tmp" "$dest/$f"
done
for f in hosts.json projects.json; do
  if [ -f "$src/$f" ]; then
    /usr/bin/python3 -m json.tool "$src/$f" >/dev/null || { echo "$src/$f isn't valid JSON." >&2; exit 1; }
    cp "$src/$f" "$dest/$f"
  fi
done
# heavy on your PATH, unless something else there has that name.
mkdir -p "$HOME/.local/bin"
link="$HOME/.local/bin/heavy"
if [ -L "$link" ] && [ "$(readlink "$link")" = "$dest/heavy" ]; then
  :
elif [ -e "$link" ] || [ -L "$link" ]; then
  echo "$link already exists, so it stays; run heavy as $dest/heavy"
else
  ln -s "$dest/heavy" "$link"
fi
# The fan and power controls' own installers, which Fleet's "Copy install command" points at. Nothing here runs them.
for d in fans power; do
  mkdir -p "$dest/$d"
  cp "$src/$d/"* "$dest/$d/"
done
rm -rf "$dest/__pycache__"

mkdir -p "$HOME/Library/LaunchAgents"
cat > "$plist.tmp" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$label</string>
  <key>ProgramArguments</key>
  <array><string>/usr/bin/python3</string><string>-I</string><string>$dest/sample.py</string></array>
  <key>StartInterval</key><integer>60</integer>
  <key>RunAtLoad</key><true/>
  <key>StandardErrorPath</key><string>$dest/logs/sample.err</string>
</dict>
</plist>
PLIST
mv "$plist.tmp" "$plist"
launchctl bootout "gui/$(id -u)/$label" 2>/dev/null || true
launchctl bootstrap "gui/$(id -u)" "$plist"
echo "installed $dest; sampling every minute as $label"
