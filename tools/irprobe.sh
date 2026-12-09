#!/usr/bin/env bash
# On the Mac: build tools/irprobe.c against the vendored libusb and run it as root.
# Input: irprobe's arguments (format frame [alt] [seconds] [dump-dir]); none means the IR
# interface's declared format, 4 1. Output: irprobe's report on stdout.
# The colour camera is unavailable for the seconds the capture runs. glanced must not be
# scanning at that moment, so run it with the Mac unlocked.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
"$root/tools/build-libusb.sh"
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
cc -O2 -Wall -o "$out/irprobe" "$root/tools/irprobe.c" -I"$root/Vendor/libusb/include/libusb-1.0" \
  "$root/Vendor/libusb/lib/libusb-1.0.a" -framework IOKit -framework CoreFoundation -framework Security -lobjc
[ $# -gt 0 ] || set -- 4 1
sudo "$out/irprobe" "$@"
