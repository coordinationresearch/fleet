#!/bin/sh
# Installs the stage hook for Claude Code and ParaDev: copies it into ~/.claude/hooks/fleet/, adds a launch agent
# that runs its sweep every 2 minutes, and wires its entries into ~/.claude/settings.json (every other entry stays as
# it is). Run it again to update.
#
#   hooks/install.sh               install or update
#   hooks/install.sh --uninstall   take the hook, its entries and the launch agent out again;
#                                  ~/.config/fleet/stage.json and ~/.local/state/session-stage stay
set -eu

here=$(cd "$(dirname "$0")" && pwd)
if [ -z "${HOME:-}" ] || [ ! -d "$HOME" ]; then
  echo "install.sh: HOME isn't a folder" >&2
  exit 1
fi
python=/usr/bin/python3
dest="$HOME/.claude/hooks/fleet"
files="duetime.py session-stage.py wire.py wiring.json"
mark="$dest/.installed"  # this script made the folder: only then does it write or delete files in it
label="dev.fleet.stage-sweep"
plist="$HOME/Library/LaunchAgents/$label.plist"
domain="gui/$(id -u)"

# Takes a first install's files and launch agent back out.
undo_fresh() {
  launchctl bootout "$domain/$label" >/dev/null 2>&1 || true
  rm -f "$plist"
  for f in $files .created-settings .installed; do
    rm -f "$dest/$f"
  done
  rmdir "$dest" 2>/dev/null || true
}

# Unloads the sweep's launch agent, and fails when launchd still has it afterwards.
unload() {
  launchctl bootout "$domain/$label" >/dev/null 2>&1 || true
  if launchctl print "$domain/$label" >/dev/null 2>&1; then
    echo "install.sh: launchd still runs $label; try again, or log out and back in" >&2
    exit 1
  fi
}

case "${1:-}" in
  --uninstall)
    # The launch agent and the installed wire.py are this script's only when its mark is there; without it, this
    # copy's wire.py takes out the entries it marked, and anything else at those paths stays the user's.
    wire="$here/wire.py"
    if [ -f "$mark" ]; then
      unload
      rm -f "$plist"
      [ -f "$dest/wire.py" ] && wire="$dest/wire.py"
    elif [ -e "$plist" ]; then
      echo "Left $plist: this script didn't install it."
    fi
    "$python" "$wire" --uninstall
    if [ -f "$dest/.created-settings" ] && [ ! -L "$HOME/.claude/settings.json" ] && \
        [ "$(tr -d ' \n' < "$HOME/.claude/settings.json" 2>/dev/null)" = "{}" ]; then
      rm -f "$HOME/.claude/settings.json"
    fi
    # Only the files this script put there, and only in a folder it made: anything else is the user's.
    if [ -f "$mark" ]; then
      for f in $files .created-settings .installed; do
        rm -f "$dest/$f"
      done
      rmdir "$dest" 2>/dev/null || echo "Left $dest: it holds files this script didn't put there."
    fi
    echo "Uninstalled. ~/.config/fleet/stage.json and ~/.local/state/session-stage are still there."
    exit 0
    ;;
  "") ;;
  *)
    echo "usage: install.sh [--uninstall]" >&2
    exit 2
    ;;
esac

if [ ! -x "$python" ]; then
  echo "install.sh: the hooks run under /usr/bin/python3; install the Command Line Tools (xcode-select --install)" >&2
  exit 1
fi
if [ ! -x "$HOME/.superset/bin/paradev" ] && [ ! -x "$HOME/.paradev/bin/paradev" ]; then
  echo "install.sh: the stage hook files ParaDev workspaces, and ParaDev's CLI isn't at ~/.paradev/bin/paradev" >&2
  exit 1
fi

if [ -e "$HOME/.claude/settings.json" ] && \
    ! "$python" -c 'import json, sys; json.load(open(sys.argv[1]))' "$HOME/.claude/settings.json" 2>/dev/null; then
  echo "install.sh: ~/.claude/settings.json isn't valid JSON; fix it and run this again" >&2
  exit 1
fi

fresh=no
if [ ! -e "$dest" ]; then
  fresh=yes
  if [ -e "$plist" ] || launchctl print "$domain/$label" >/dev/null 2>&1; then
    echo "install.sh: a launch agent named $label is already there and this script didn't make it" >&2
    exit 1
  fi
elif [ ! -f "$mark" ]; then
  echo "install.sh: $dest is there and this script didn't make it; move it aside and run this again" >&2
  exit 1
fi
mkdir -p "$dest" "$HOME/.local/state/session-stage" "$HOME/Library/LaunchAgents"
touch "$mark"
# A link counts as there even when it points nowhere: it's the user's.
if [ ! -e "$HOME/.claude/settings.json" ] && [ ! -L "$HOME/.claude/settings.json" ] && [ "$fresh" = yes ]; then
  touch "$dest/.created-settings"  # so --uninstall can take away the file this install made
fi
# Each file lands whole through a rename, so a hook Claude Code runs mid-update reads the old copy or the new one.
for f in $files; do
  cp "$here/$f" "$dest/.$f.new" && mv -f "$dest/.$f.new" "$dest/$f"
done
chmod 755 "$dest/session-stage.py" "$dest/wire.py"

# The launch agent first: when launchd refuses it, settings.json is still as it was. An update keeps the working
# plist aside, to put back if launchd refuses the new one.
old="$dest/.previous.plist"  # in the folder this script owns, so it never takes a file of the user's
rm -f "$old"
[ "$fresh" = yes ] || [ ! -f "$plist" ] || cp -p "$plist" "$old"
"$python" - "$plist" "$label" "$python" "$dest/session-stage.py" "$HOME/.local/state/session-stage/sweep.err" <<'EOF'
import plistlib, sys
path, label, python, hook, err = sys.argv[1:]
with open(path, "wb") as f:
    plistlib.dump({"Label": label, "ProgramArguments": [python, hook, "sweep"], "StartInterval": 120,
                   "EnvironmentVariables": {"PATH": "/usr/bin:/bin:/usr/sbin:/sbin"},
                   "StandardErrorPath": err}, f)
EOF
# A first install that fails from here on takes itself back out. An update that fails puts the old launch agent
# back and leaves the new files for the next run.
unload
if ! launchctl bootstrap "$domain" "$plist"; then
  if [ "$fresh" = yes ]; then
    undo_fresh
  elif [ -f "$old" ]; then
    mv -f "$old" "$plist"
    launchctl bootstrap "$domain" "$plist" || echo "install.sh: launchd refused the old launch agent too" >&2
  fi
  echo "install.sh: launchd refused the sweep's launch agent; run this again" >&2
  exit 1
fi
rm -f "$old"

if ! "$python" "$dest/wire.py"; then
  [ "$fresh" = no ] || undo_fresh
  echo "install.sh: couldn't wire ~/.claude/settings.json" >&2
  exit 1
fi

# The settings file is optional (the hook runs on its defaults without it), so failing to write it fails nothing.
if [ ! -e "$HOME/.config/fleet/stage.json" ]; then
  if mkdir -p "$HOME/.config/fleet" 2>/dev/null && cp "$here/stage.example.json" "$HOME/.config/fleet/stage.json" 2>/dev/null; then
    echo "Wrote ~/.config/fleet/stage.json: list the projects that get stage folders under \"folders\"."
  else
    echo "Couldn't write ~/.config/fleet/stage.json; the hook runs on its defaults. Copy hooks/stage.example.json there to change them." >&2
  fi
fi

echo "Installed the stage hook in ~/.claude/hooks/fleet. New Claude Code sessions run it; paste"
echo "hooks/ending-a-turn.md into ~/.claude/CLAUDE.md so agents end their turns the way it reads."
