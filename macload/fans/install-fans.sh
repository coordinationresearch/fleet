#!/bin/bash
# One-time install of worker-fans on one Mac, so Fleet's fan picker can pin the fans, follow load or go automatic.
# Run it on each Mac with your password; Fleet's "Copy install command" gives the line for that Mac:
#   this Mac:   sudo ~/.local/share/fleet/mac-load/fans/install-fans.sh
#   the worker: ssh -t ember 'sudo ~/.local/share/fleet/mac-load/fans/install-fans.sh'
# It builds worker-fans.swift as you, installs it root-owned at /usr/local/sbin/worker-fans, and adds
# /etc/sudoers.d/worker-fans so your account can run exactly `sudo -n worker-fans max|auto|status|set 30-100`.
# Undo: sudo /usr/local/sbin/worker-fans auto; sudo rm /usr/local/sbin/worker-fans /etc/sudoers.d/worker-fans
set -euo pipefail
[ "$(id -u)" = 0 ] || { echo "run it with sudo"; exit 1; }
user="${SUDO_USER:?run it with sudo from your own account}"
case "$user" in root | *[!A-Za-z0-9._-]*) echo "unexpected SUDO_USER $user"; exit 1 ;; esac
src="$(cd "$(dirname "$0")" && pwd)"
tool=/usr/local/sbin/worker-fans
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
# The build goes in a folder the user owns, since root's own temp folder is closed to the user. The sudoers file
# is written in one only root can touch, so nothing running as the user can swap it.
build="$(/usr/bin/sudo -u "$user" /usr/bin/mktemp -d /tmp/worker-fans-build.XXXXXX)"
tmp="$(/usr/bin/mktemp -d /tmp/worker-fans.XXXXXX)"
trap 'rm -rf "$tmp"; /usr/bin/sudo -u "$user" /bin/rm -rf "$build"' EXIT
/usr/bin/sudo -u "$user" /usr/bin/swiftc -O "$src/worker-fans.swift" -o "$build/worker-fans"
cat > "$tmp/sudoers" <<SUDO
# worker-fans: lets Fleet and the mac-load sampler pin the fans at max, step them down, or hand them back.
$user ALL=(root) NOPASSWD: $tool max, $tool auto, $tool status, $tool set [3-9][0-9], $tool set 100
SUDO
/usr/sbin/visudo -cf "$tmp/sudoers"
/usr/bin/install -d -o root -g wheel -m 755 /usr/local/sbin
check_dir /usr/local/sbin
/usr/bin/install -o root -g wheel -m 755 "$build/worker-fans" "$tool"
/usr/bin/install -o root -g wheel -m 440 "$tmp/sudoers" /etc/sudoers.d/worker-fans
/usr/bin/sudo -u "$user" /usr/bin/sudo -n "$tool" status
echo "installed. Fleet's Macs popover shows the fan picker on its next reading."
