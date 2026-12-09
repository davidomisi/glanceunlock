#!/usr/bin/env bash
# On the Mac: sudo tools/install.sh, after tools/build.sh. Installs glanced as the LaunchDaemon
# app.glanceunlock.glance.daemon with the ownership and modes docs/security-design.md names, and starts
# it. Safe to run again: it replaces the binaries and keeps the state.
# Inputs: build/payload from tools/build.sh. Output: the running daemon.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
payload="$root/build/payload"
base="/Library/Application Support/Glance"
logs=/Library/Logs/Glance
label=app.glanceunlock.glance.daemon
plist="/Library/LaunchDaemons/$label.plist"
die() { echo "install: $*" >&2; exit 1; }

[ "$(id -u)" = 0 ] || die "run with sudo"
for f in glanced glance-session; do [ -f "$payload/$f" ] || die "no $payload/$f: run tools/build.sh first"; done
[ -d "$payload/SFace.mlmodelc" ] || die "no $payload/SFace.mlmodelc: run tools/build.sh first"
grep -q "<string>$label</string>" "$root/tools/launchd.plist" && grep -q "<string>$base/bin/glanced</string>" "$root/tools/launchd.plist" \
  || die "tools/launchd.plist does not name $label and $base/bin/glanced"
# Nothing is created or written through a link somebody planted.
for d in "$base" "$base/bin" "$base/state" "$base/bin/SFace.mlmodelc" "$logs" "$plist"; do
  [ ! -L "$d" ] || die "$d is a symlink: remove it and look at who made it"
done

launchctl bootout "system/$label" 2>/dev/null || true
# Builds before 0.1 ran as net.omisi.glance.daemon: stop it; its plist goes once the new daemon runs.
launchctl bootout system/net.omisi.glance.daemon 2>/dev/null || true

install -d -o root -g wheel -m 0700 "$base" "$base/state"
install -d -o root -g wheel -m 0755 "$base/bin" "$logs"
install -o root -g wheel -m 0755 "$payload/glanced" "$payload/glance-session" "$base/bin/"
rm -rf "$base/bin/SFace.mlmodelc"
cp -R "$payload/SFace.mlmodelc" "$base/bin/"
chown -R root:wheel "$base/bin" "$base/state" "$logs"
chmod -R u=rwX,go=rX "$base/bin"
find "$base/state" -type f -exec chmod 0600 {} +

# The sealed password and the templates stay out of backups.
tmutil addexclusion -p "$base/state" || echo "warning: $base/state could not be excluded from Time Machine; run sudo tmutil addexclusion -p on it by hand" >&2

# The same file goes into the release package (tools/release.sh).
cat "$root/tools/launchd.plist" > "$plist"
chown root:wheel "$plist"
chmod 0644 "$plist"

launchctl bootstrap system "$plist"
# The new daemon is up: the pre-0.1 one (stopped earlier) loses its plist.
rm -f /Library/LaunchDaemons/net.omisi.glance.daemon.plist
echo "installed: $label"
echo "why it would not start, if it does not: $logs/daemon.log"
