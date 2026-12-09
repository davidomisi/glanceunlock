#!/usr/bin/env bash
# On the Mac, in a terminal of your own, from a clean checkout: build the release installer.
# Builds with tools/build.sh, signs every binary with the hardened runtime and a secure
# timestamp, puts what sudo tools/install.sh installs (plus Glance.app in /Applications) into
# an installer package, signs it, has Apple notarise it, staples the ticket.
# Inputs: GLANCE_IDENTITY            "Developer ID Application: Name (TEAMID)"
#         GLANCE_INSTALLER_IDENTITY  "Developer ID Installer: Name (TEAMID)"
#         GLANCE_NOTARY_PROFILE      a keychain profile made with: xcrun notarytool store-credentials
#         GLANCE_MODEL               as in tools/build.sh
#         --dry-run                  needs none of the three: ad hoc signatures, an unsigned
#                                    package, no notarisation. Lists the package contents and
#                                    compares them with what tools/install.sh installs. The
#                                    result is for looking at, not for installing.
# Output: build/Glance.pkg, its sha256 and its path, and the libusb source tarball
#         to publish beside it. The version is
#         CFBundleShortVersionString in App/Bundle/Info.plist; it is in the package's metadata,
#         not its name, so the site can link the latest release's Glance.pkg.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
die() { echo "release: $*" >&2; exit 1; }
dry=""
case "${1:-}" in --dry-run) dry=1 ;; "") ;; *) die "usage: tools/release.sh [--dry-run]" ;; esac

[ "$(uname)" = Darwin ] || die "run this on the Mac"
[ "$(id -u)" != 0 ] || die "run this as yourself, not with sudo"
cd "$root"
if [ -z "$dry" ]; then
  for v in GLANCE_IDENTITY GLANCE_INSTALLER_IDENTITY GLANCE_NOTARY_PROFILE; do
    [ -n "${!v:-}" ] || die "$v is not set (the header of this script says what it is)"
  done
  security find-identity -v | grep -q "\"$GLANCE_INSTALLER_IDENTITY\"" || die "no '$GLANCE_INSTALLER_IDENTITY' identity in the keychain"
  [ -z "$(git status --porcelain)" ] || die "the tree is not clean: commit or stash first"
elif ! git rev-parse --git-dir >/dev/null 2>&1; then
  echo "release: not a git checkout, the clean-tree check is skipped (dry run only)"
elif [ -n "$(git status --porcelain)" ]; then
  echo "release: the tree is not clean (allowed in a dry run only)"
fi

# The paths come from install.sh itself, so the two cannot name different places.
eval "$(grep -E '^(base|logs|label|plist)=' tools/install.sh)"
version=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" App/Bundle/Info.plist)
minimum=$(/usr/libexec/PlistBuddy -c "Print :LSMinimumSystemVersion" App/Bundle/Info.plist)
payload=build/payload
stage=build/pkgroot
pkg="build/Glance.pkg"

if [ -n "$dry" ]; then
  GLANCE_IDENTITY=- GLANCE_TIMESTAMP="" tools/build.sh
else
  GLANCE_TIMESTAMP=1 tools/build.sh
fi

binaries=("$payload/glanced" "$payload/glance-session" build/Glance.app)
for b in "${binaries[@]}"; do
  codesign --verify --strict "$b" || die "$b does not verify"
  info=$(codesign -dvv "$b" 2>&1)
  grep -Eq "flags=0x[0-9a-f]+\(.*runtime" <<<"$info" || die "$b is signed without the hardened runtime"
  [ -n "$dry" ] && continue
  grep -q "^Timestamp=" <<<"$info" || die "$b has no secure timestamp"
  # Apple's own requirement for a Developer ID signature.
  codesign --verify --strict -R='anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists' "$b" \
    || die "$b is not signed with a Developer ID Application certificate"
done

# The package root: the tree install.sh makes, with the modes it sets. Owners are root:wheel
# from pkgbuild --ownership recommended; the postinstall script sets owners and modes again.
rm -rf "$stage" build/pkgscripts build/pkg-expanded "$pkg" build/Glance-component.pkg
install -d -m 0755 "$stage/Applications" "$stage/Library/LaunchDaemons" "$stage$logs" "$stage$base"
chmod 0775 "$stage/Applications"
chmod 0700 "$stage$base"
install -d -m 0700 "$stage$base/state"
install -d -m 0755 "$stage$base/bin"
install -m 0755 "$payload/glanced" "$payload/glance-session" "$stage$base/bin/"
cp -R "$payload/SFace.mlmodelc" "$stage$base/bin/"
chmod -R u=rwX,go=rX "$stage$base/bin"
install -m 0644 tools/launchd.plist "$stage$plist"
cp -R build/Glance.app "$stage/Applications/"
# Extended attributes would travel as ._ files beside the real ones; none is needed.
xattr -cr "$stage"
for b in "$stage$base/bin/glanced" "$stage$base/bin/glance-session" "$stage/Applications/Glance.app"; do
  codesign --verify --strict "$b" || die "$b lost its signature on the way into the package root"
done

install -d build/pkgscripts
install -m 0755 tools/pkg/preinstall tools/pkg/postinstall build/pkgscripts/
# Not relocatable: Installer must put Glance.app in /Applications, not over a copy it finds
# elsewhere. Not version checked: the app always arrives together with the glanced it talks to.
pkgbuild --analyze --root "$stage" build/pkg-components.plist >/dev/null
for key in BundleIsRelocatable BundleIsVersionChecked; do
  /usr/libexec/PlistBuddy -c "Delete :0:$key" build/pkg-components.plist 2>/dev/null || true
  /usr/libexec/PlistBuddy -c "Add :0:$key bool false" build/pkg-components.plist
done
pkgbuild --root "$stage" --component-plist build/pkg-components.plist --scripts build/pkgscripts \
  --identifier "${label%.daemon}.pkg" --version "$version" --install-location / --ownership recommended \
  build/Glance-component.pkg >/dev/null
# pkgbuild marks the package to push its modes onto folders that exist already, which would
# reach /Applications and /Library. Off: the folders of Glance get theirs from postinstall.
pkgutil --expand build/Glance-component.pkg build/pkg-expanded
sed -i '' 's/overwrite-permissions="true"/overwrite-permissions="false"/' build/pkg-expanded/PackageInfo
grep -q 'overwrite-permissions="false"' build/pkg-expanded/PackageInfo || die "could not switch off overwrite-permissions in the package"
grep -q '<relocate/>' build/pkg-expanded/PackageInfo || die "the package would relocate Glance.app"
pkgutil --flatten build/pkg-expanded build/Glance-component.pkg
cat > build/pkg-requirements.plist <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>os</key><array><string>$minimum</string></array>
<key>arch</key><array><string>arm64</string></array>
</dict></plist>
EOF
sign=()
[ -n "$dry" ] || sign=(--sign "$GLANCE_INSTALLER_IDENTITY" --timestamp)
productbuild --package build/Glance-component.pkg --product build/pkg-requirements.plist \
  --identifier "${label%.daemon}.pkg" --version "$version" ${sign[@]+"${sign[@]}"} "$pkg" >/dev/null

# The check: the package must lay down what install.sh installs, no more and no less, apart
# from Glance.app (install.sh leaves the app where it was built) and the system's own folders.
expected=$({
  printf '%s\n' "$base" "$base/state" "$base/bin" "$logs" "$plist" "$base/bin/glanced" "$base/bin/glance-session"
  (cd "$payload" && find SFace.mlmodelc) | sed "s|^|$base/bin/|"
} | sort)
files=$(pkgutil --payload-files build/Glance-component.pkg | sed 's|^\.||')
actual=$(grep -Ev '^$|^(/Applications|/Applications/Glance\.app(/.*)?|/Library|/Library/Application Support|/Library/LaunchDaemons|/Library/Logs)$' <<<"$files" | sort)
echo "== package payload (pkgutil --payload-files)"
echo "$files"
echo "== what install.sh installs against the payload, Glance.app and system folders left out"
diff <(echo "$expected") <(echo "$actual") || die "the package and install.sh do not install the same files"
echo "identical: $(wc -l <<<"$expected" | tr -d ' ') paths"
echo "== owners and modes in the package (mode uid/gid path)"
# pkgutil writes the bom to /tmp and prints where.
bom=$(pkgutil --bom build/Glance-component.pkg)
modes=$(lsbom -p mugf "$bom" | sed $'s|\t\\./|\t/|' | grep -Ev '/Applications/Glance\.app/|SFace\.mlmodelc/')
rm -f "$bom"
echo "$modes"
want() { grep -qx "$1	$2" <<<"$modes" || die "in the package $2 is not $1"; }
want "40700	0	0" "$base"
want "40700	0	0" "$base/state"
want "40755	0	0" "$base/bin"
want "100755	0	0" "$base/bin/glanced"
want "100755	0	0" "$base/bin/glance-session"
want "40755	0	0" "$logs"
want "100644	0	0" "$plist"
cmp -s tools/launchd.plist "$stage$plist" || die "the LaunchDaemon plist in the package is not tools/launchd.plist"
echo "owners and modes as install.sh sets them"

# The LGPL asks that the libusb source goes out with the binary: publish it beside the package.
src=build/$(basename Vendor/libusb/libusb-*.tar.bz2)
cp Vendor/libusb/libusb-*.tar.bz2 build/ || die "no libusb source tarball in Vendor/libusb (tools/build-libusb.sh keeps it)"
if [ -n "$dry" ]; then
  echo "libusb source: $root/$src"
  echo "dry run: $root/$pkg is unsigned, ad hoc inside, not notarised. Do not install it."
  exit 0
fi

pkgutil --check-signature "$pkg" >/dev/null || die "the package signature does not check"
result=$(xcrun notarytool submit "$pkg" --keychain-profile "$GLANCE_NOTARY_PROFILE" --wait 2>&1) || { echo "$result" >&2; die "notarytool failed"; }
echo "$result"
# notarytool exits 0 on a rejected submission too: the status line decides.
grep -q "status: Accepted" <<<"$result" || die "not accepted. Read why: xcrun notarytool log <id above> --keychain-profile \"$GLANCE_NOTARY_PROFILE\""
xcrun stapler staple "$pkg"
xcrun stapler validate "$pkg"
spctl --assess --type install -vv "$pkg"
echo "sha256: $(shasum -a 256 "$pkg" | awk '{ print $1 }')"
echo "package: $root/$pkg"
echo "publish with it: $root/$src"
