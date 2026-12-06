#!/bin/bash
# One-time install of fleet-powermode on one Mac, so Fleet's power picker can set Low, Automatic or High.
# Run it on each Mac with your password; Fleet's "Copy install command" gives the line for that Mac:
#   this Mac:   sudo ~/.local/share/fleet/mac-load/power/install-power.sh
#   the worker: ssh -t ember 'sudo ~/.local/share/fleet/mac-load/power/install-power.sh'
# It copies fleet-powermode root-owned to /usr/local/sbin/fleet-powermode and adds /etc/sudoers.d/fleet-powermode,
# which lets your account run exactly `sudo -n fleet-powermode low|auto|high [battery|charger]` and nothing else.
# Undo: sudo rm /usr/local/sbin/fleet-powermode /etc/sudoers.d/fleet-powermode
set -euo pipefail
[ "$(id -u)" = 0 ] || { echo "run it with sudo"; exit 1; }
user="${SUDO_USER:?run it with sudo from your own account}"
case "$user" in root | *[!A-Za-z0-9._-]*) echo "unexpected SUDO_USER $user"; exit 1 ;; esac
src="$(cd "$(dirname "$0")" && pwd)"
tool=/usr/local/sbin/fleet-powermode
tmp="$(/usr/bin/mktemp -d /tmp/fleet-powermode.XXXXXX)"
trap 'rm -rf "$tmp"' EXIT
/bin/bash -n "$src/fleet-powermode"
# Check this Mac has a power mode before installing anything.
/usr/bin/sudo -u "$user" /bin/bash "$src/fleet-powermode" --print auto
# sudo runs whatever sits at $tool, so every folder above it must be a real folder, root's alone.
check_dir() {
    if [ -L "$1" ]; then echo "$1 is a symlink; not installing"; exit 1; fi
    read -r owner mode < <(/usr/bin/stat -f '%u %Lp' "$1")
    if [ "$owner" != 0 ] || (( (8#$mode & 8#022) != 0 )); then
        echo "$1 isn't root-owned and closed to others (owner $owner, mode $mode); not installing"
        exit 1
    fi
}
for d in / /usr /usr/local; do check_dir "$d"; done
if [ -e /usr/local/sbin ] || [ -L /usr/local/sbin ]; then check_dir /usr/local/sbin; fi
/usr/bin/install -d -o root -g wheel -m 755 /usr/local/sbin
check_dir /usr/local/sbin
{
    echo "# fleet-powermode: lets Fleet's power picker set Low, Automatic or High for one power source."
    printf '%s ALL=(root) NOPASSWD:' "$user"
    sep=" "
    for mode in low auto high; do
        for source in "" " battery" " charger"; do
            printf '%s%s %s%s' "$sep" "$tool" "$mode" "$source"
            sep=", "
        done
    done
    echo
} > "$tmp/sudoers"
/usr/sbin/visudo -cf "$tmp/sudoers"
# Each file goes in under a dotted name, which sudo skips, then moves into place in one step.
# The sudoers rule goes first and the helper last: Fleet shows the picker once the helper is there.
/usr/bin/install -o root -g wheel -m 440 "$tmp/sudoers" /etc/sudoers.d/.fleet-powermode.new
/bin/mv -f /etc/sudoers.d/.fleet-powermode.new /etc/sudoers.d/fleet-powermode
/usr/bin/install -o root -g wheel -m 755 "$src/fleet-powermode" /usr/local/sbin/.fleet-powermode.new
/bin/mv -f /usr/local/sbin/.fleet-powermode.new "$tool"
if ! /usr/bin/sudo -u "$user" /usr/bin/sudo -n -l "$tool" auto >/dev/null; then
    echo "sudo rule not active; removing the helper"
    /bin/rm -f "$tool"
    exit 1
fi
echo "installed. helper sha256: $(/usr/bin/shasum -a 256 "$tool" | /usr/bin/cut -c1-16)"
echo "Fleet's Battery and Macs popovers show the power picker on their next reading."
