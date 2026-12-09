#!/usr/bin/env bash
# On the Mac: build Glance.app.
# Input: [release|debug] (default release). Debug keeps --demo and --snapshot.
#        GLANCE_SIGN: a codesign identity, "-" for ad hoc; unset leaves the bundle unsigned,
#        which is all an ssh session can do with a keychain identity (the login keychain is
#        locked to it). GLANCE_TIMESTAMP=1 asks for a secure timestamp, as in tools/build.sh.
# Output: build/Glance.app under the repo root, identifier app.glanceunlock.glance, hardened runtime
#         when signed, no sandbox and no entitlements.
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
config=${1:-release}
case "$config" in release|debug) ;; *) echo "usage: bundle.sh [release|debug]" >&2; exit 2 ;; esac
cd "$root"

# Built beside the last good bundle and moved into place only once it is complete (and signed):
# a failed step leaves build/Glance.app as it was. During the swap the last good bundle is
# build/previous; restore puts it back wherever a run stopped, this one or one cut off before.
final=build/Glance.app
app=build/partial/Glance.app
restore() { [ -e "$final" ] || [ ! -e build/previous ] || mv build/previous "$final"; }
restore

swift build -c "$config" --product GlanceApp
rm -rf build/partial
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$(swift build -c "$config" --show-bin-path)/GlanceApp" "$app/Contents/MacOS/Glance"
cp App/Bundle/Info.plist "$app/Contents/Info.plist"
# The licences travel with every copy of the binaries (NOTICE says what they cover).
cp LICENSE NOTICE "$app/Contents/Resources/"
cp -R docs/licenses "$app/Contents/Resources/licenses"

# The icon is drawn here, at build time: nothing binary in git. actool compiles the Icon Composer
# document into Assets.car (the layered glass icon) and emits the AppIcon.icns fallback.
icon=build/AppIcon.icon
rm -rf "$icon" build/actool
mkdir -p build/actool
swift App/Bundle/icon.swift "$icon"
xcrun actool "$icon" --compile "$app/Contents/Resources" --output-format human-readable-text \
  --platform macosx --target-device mac --minimum-deployment-target 26.0 \
  --app-icon AppIcon --include-all-app-icons \
  --output-partial-info-plist build/actool/partial.plist

if [ -n "${GLANCE_SIGN:-}" ]; then
  timestamp=--timestamp=none
  [ -z "${GLANCE_TIMESTAMP:-}" ] || timestamp=--timestamp
  codesign --force --options runtime "$timestamp" --sign "$GLANCE_SIGN" "$app"
  codesign --verify --strict "$app"
fi
trap 'restore; exit 1' INT TERM HUP
trap restore EXIT
rm -rf build/previous   # restore ran: with $final there, this is a stale copy
[ ! -e "$final" ] || mv "$final" build/previous
mv "$app" "$final"
rm -rf build/previous build/partial
trap - EXIT INT TERM HUP
echo "bundle: $root/$final ($config, signed by: ${GLANCE_SIGN:-nobody})"
