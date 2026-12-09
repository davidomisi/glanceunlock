#!/usr/bin/env bash
# On the Mac, in a terminal of your own: over ssh the login keychain refuses codesign the key.
# Builds glanced and glance-session for release, signs both with the hardened runtime, links the
# app certificate's hash into glanced (its client check) and compiles the SFace model.
# Inputs: GLANCE_IDENTITY (required): the name of a code signing identity in your keychain, as
#           `security find-identity -v -p codesigning` prints it. glanced accepts only an app
#           signed by this certificate. README.md says how to make a self-signed one.
#           "-" signs ad hoc: good for testing the packaging only, because that glanced accepts no app.
#         GLANCE_MODEL (default ~/glance-models/models/SFace.mlpackage, made by tools/convert-sface.py).
#         GLANCE_TIMESTAMP=1 asks Apple's timestamp server for a secure timestamp (a release
#           needs one, tools/release.sh sets it); unset signs without one and needs no network.
# Output: build/payload/{glanced,glance-session,SFace.mlmodelc}, what sudo tools/install.sh installs,
# and build/Glance.app (App/Bundle/bundle.sh), which stays where it is built.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
identity=${GLANCE_IDENTITY:-}
model=${GLANCE_MODEL:-$HOME/glance-models/models/SFace.mlpackage}
out="$root/build/payload"
die() { echo "build: $*" >&2; exit 1; }

[ "$(uname)" = Darwin ] || die "run this on the Mac"
[ "$(id -u)" != 0 ] || die "run this as yourself, not with sudo"
[ -n "$identity" ] || die "GLANCE_IDENTITY is not set. Set it to the name of your code signing identity (list them: security find-identity -v -p codesigning; make one: README.md, Build from source)"
[ -d "$model" ] || die "no model at $model (tools/convert-sface.py makes it; GLANCE_MODEL overrides the path)"
timestamp=--timestamp=none
[ -z "${GLANCE_TIMESTAMP:-}" ] || timestamp=--timestamp

if [ "$identity" = - ]; then
  # No certificate, so no hash a client could match: forty zeros keep every app out.
  hash=0000000000000000000000000000000000000000
  echo "build: ad hoc signature. This glanced accepts no app; use it to test packaging only." >&2
else
  security find-identity -v -p codesigning | grep -q "\"$identity\"" || die "no '$identity' signing identity in the keychain"
  # The same certificate signs Glance.app, so its SHA-1 is the hash glanced demands of its clients.
  hash=$(security find-certificate -c "$identity" -Z | awk '/^SHA-1 hash:/ { print tolower($NF); exit }')
  [[ "$hash" =~ ^[0-9a-f]{40}$ ]] || die "could not read the certificate hash of '$identity'"
fi

cd "$root"
tools/build-libusb.sh
rm -rf "$out"
mkdir -p "$out"
plist="$root/build/glanced-Info.plist"
cat > "$plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>app.glanceunlock.glance.daemon</string>
<key>CFBundleName</key><string>glanced</string>
<key>GlanceClientLeafHash</key><string>$hash</string>
</dict></plist>
EOF

swift build -c release --product glance-session
cp "$(swift build -c release --show-bin-path)/glance-session" "$out/"
# The plist goes into the binary itself (__TEXT,__info_plist), so the signature covers the hash.
link=(-Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker "$plist")
swift build -c release --product glanced "${link[@]}"
cp "$(swift build -c release --show-bin-path "${link[@]}")/glanced" "$out/"

codesign --force --options runtime "$timestamp" -s "$identity" -i app.glanceunlock.glance.daemon "$out/glanced"
codesign --force --options runtime "$timestamp" -s "$identity" -i app.glanceunlock.glance.session "$out/glance-session"
if [ "$identity" != - ]; then
  codesign --verify --strict -R="certificate leaf = H\"$hash\"" "$out/glanced" || die "glanced is not signed by the certificate whose hash it carries"
fi
# Into a variable first: grep -q leaving early kills codesign on the pipe, and pipefail calls that a failure.
info=$(codesign -dv "$out/glanced" 2>&1)
grep -q "Info.plist entries" <<<"$info" || die "glanced carries no Info.plist"
grep -qa "<string>$hash</string>" "$out/glanced" || die "the certificate hash did not make it into glanced"

xcrun coremlcompiler compile "$model" "$out" >/dev/null
[ -d "$out/SFace.mlmodelc" ] || die "the model did not compile to $out/SFace.mlmodelc"

# Glance.app, signed by the same certificate glanced demands of its clients.
GLANCE_SIGN="$identity" GLANCE_TIMESTAMP="${GLANCE_TIMESTAMP:-}" App/Bundle/bundle.sh release

echo "built $out and $root/build/Glance.app"
echo "client certificate leaf: $hash"
echo "next: sudo tools/install.sh"
