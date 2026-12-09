#!/usr/bin/env bash
# On the Mac: put static libusb 1.0.27 in Vendor/libusb (gitignored). Input: none.
# Output: Vendor/libusb/lib/libusb-1.0.a, Vendor/libusb/include/libusb-1.0/libusb.h and the
# source tarball it was built from, Vendor/libusb/libusb-1.0.27.tar.bz2.
# Downloads the release tarball, checks it against the SHA-256 pinned here and builds it. No
# prebuilt library from anywhere else is taken over. Idempotent.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
out="$root/Vendor/libusb"
version=1.0.27
sha256=ffaa41d741a8a3bee244ac8e54a72ea05bf2879663c098c82fc5757853441575

tarball="$out/libusb-$version.tar.bz2"   # kept: a binary release is published with this source (LGPL)
[ -f "$out/lib/libusb-1.0.a" ] && [ -f "$out/include/libusb-1.0/libusb.h" ] \
  && echo "$sha256  $tarball" | shasum -a 256 -c - >/dev/null 2>&1 && exit 0
mkdir -p "$out"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
curl -fsSL -o "$work/libusb.tar.bz2" "https://github.com/libusb/libusb/releases/download/v$version/libusb-$version.tar.bz2"
echo "$sha256  $work/libusb.tar.bz2" | shasum -a 256 -c - >/dev/null || { echo "build-libusb: checksum mismatch" >&2; exit 1; }
tar -xjf "$work/libusb.tar.bz2" -C "$work"
# A deployment target below Package.swift's, so the library runs wherever the rest does. pipe2 is
# in the macOS 27 SDK only: without the override configure picks it up and glanced would need 27.
export MACOSX_DEPLOYMENT_TARGET=14.0
(cd "$work/libusb-$version" && ./configure --prefix="$out" --disable-shared --enable-static ac_cv_func_pipe2=no >/dev/null && make -j4 install >/dev/null)
# After the build: a tarball in place means the library beside it was built from it.
cp "$work/libusb.tar.bz2" "$tarball"
echo "build-libusb: built libusb $version into $out"
