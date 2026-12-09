# Architecture - Glance

> How Glance is put together. Where this page and the code disagree, the code is right. The
> reasoning behind each security choice is in `docs/security-design.md`.

## What it is

Face unlock for the Mac with the Logitech Brio IR camera: a root daemon, a session helper and a native settings app.

## Stack (as actually built)

Swift 6 (SwiftPM core, daemon, session helper), C capture core on static libusb 1.0.27, Core ML (SFace), Vision, CryptoKit Secure Enclave, SwiftUI app as a SwiftPM target bundled by `App/Bundle/bundle.sh`. Apple silicon only. Built for macOS 26 or later (`Package.swift`, `App/Bundle/Info.plist`: the Liquid Glass APIs); run and measured on macOS 27.2.1 only.

## Shape

- **`glanced`** (`Sources/glanced`): root LaunchDaemon. Owns capture, matching, the rules, the sealed
  password and templates, the XPC service. `Glanced.swift` starts it (permission self-check, client
  certificate hash, signals); `Daemon.swift` is the one actor that decides everything, fed by a
  single queue of jobs; `Service.swift` turns XPC calls into jobs that reply exactly once;
  `Helper.swift` spawns and reads `glance-session`; `Capture.swift` is the one thread that holds
  the camera; `Platform.swift` has the Secure Enclave key and the OpenDirectory check.
- **`glance-session`** (`Sources/glance-session`): root helper inside the login session, child of
  `glanced`, pipes only. Reports lock state, HID idle time and displays as one line every 250 ms,
  enters the password it is handed and answers with one line (`Storage.swift` has both formats).
- **Build and install:** `tools/build.sh` (on the Mac: release build, signing, the app certificate's
  SHA-1 linked into `glanced` as `__TEXT,__info_plist`, model compiled) fills `build/payload`;
  `sudo tools/install.sh` copies it to `/Library/Application Support/Glance/bin`, writes the
  LaunchDaemon plist and starts it; `sudo tools/uninstall.sh` removes all of it.
  `tools/release.sh` puts the same files and `Glance.app` into a signed, notarised installer package.
- **`Glance.app`** (`App/`, SwiftPM target `GlanceApp`, bundled by `App/Bundle/bundle.sh`, which `tools/build.sh` calls): SwiftUI settings app, XPC client.
- **`GlanceCore`** (`Sources/GlanceCore`): what is testable without root, camera or lock screen: the
  XPC protocol, the unlock rules, matcher, sealing.
- **`CIRCap`** (`Sources/CIRCap`): C capture core on static libusb, and the frame parser
  (`irframe.c`, no USB, tested from `GlanceCoreTests`).
- **Data:** `/Library/Application Support/Glance/state` (root only), `/Library/Logs/Glance/unlock.log` (coarse results) and `debug.log` (root only, read by `history`).
- **External deps:** libusb 1.0.27 (built from source by `tools/build-libusb.sh`), SFace model
  (OpenCV Zoo, Apache 2.0, converted to Core ML by `tools/convert-sface.py`). Nothing at runtime.

Why each security choice is what it is: `docs/security-design.md`.

## Decisions

Decisions and the options they rejected are in `DECISIONS.md`.

## Testing

The unit tests cover `GlanceCore` and the frame parser. `glanced` needs root, the camera and a
real lock screen, so it is tested by use, on macOS 27.2.1 so far. The facts that are still
unmeasured are the open rows of "Facts this design rests on" in `docs/security-design.md`.

