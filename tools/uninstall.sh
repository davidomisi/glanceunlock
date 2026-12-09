#!/usr/bin/env bash
# On the Mac: sudo tools/uninstall.sh. Stops glanced and removes everything Glance installed:
# the LaunchDaemon, the binaries, the sealed password, the templates, the key handle, the logs.
# Safe to run again. Glance.app in /Applications is not touched.
# Inputs: none. Output: nothing of Glance left under /Library.
set -euo pipefail
base="/Library/Application Support/Glance"
logs=/Library/Logs/Glance
label=app.glanceunlock.glance.daemon
plist="/Library/LaunchDaemons/$label.plist"

[ "$(id -u)" = 0 ] || { echo "uninstall: run with sudo" >&2; exit 1; }

launchctl bootout "system/$label" 2>/dev/null || true
# Builds before 0.1 ran as net.omisi.glance.daemon: stop and remove that one too.
launchctl bootout system/net.omisi.glance.daemon 2>/dev/null || true
rm -f /Library/LaunchDaemons/net.omisi.glance.daemon.plist
rm -f "$plist"
[ -L "$base/state" ] || [ ! -d "$base/state" ] || tmutil removeexclusion -p "$base/state" 2>/dev/null || true
# rm takes a symlink away and never walks through it, at the top or inside the tree: a link
# planted here costs its maker the link and nothing else.
rm -rf "$base" "$logs"
# The receipt of the release package, if that is how Glance got here.
pkgutil --forget "${label%.daemon}.pkg" >/dev/null 2>&1 || true
echo "uninstalled: $label"
