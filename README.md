# Glance

Glance unlocks a locked Mac when a Logitech Brio infrared camera sees your face. It is for a
MacBook that runs with the lid closed on external displays, where Touch ID is out of reach.

Status: early. This is version 0.1.0, developed on one Mac. What has been measured and what has not
is in [docs/windows-hello-parity.md](docs/windows-hello-parity.md).

## What you need

- A Mac with Apple silicon.
- macOS 26 or later, the version Glance is built for. Glance has only been run on
  macOS 27.2.1, so older versions are untested.
- A Logitech Brio 4K with the infrared sensor (USB vendor `0x046d`, product `0x085e`). No other
  camera works.
- A desk. Setup records the displays that are connected and whether the MacBook lid is closed,
  and Glance scans only when it finds the same displays again, with the lid closed if it was
  closed at setup. It was built and tested with the lid closed and two external displays.
- Unplugging the Brio while the Mac is locked asks for the password once. Plugging it in never does.

## How it works

Glance has three parts. `glanced` is a daemon that runs as root. It reads the camera and compares
faces. The key, the face templates and the stored password stay with it; the password leaves
it only at the moment of unlocking, for the helper to type. `glance-session` is a helper that `glanced` starts inside
your login session. It reads whether the screen is locked and types the password. `Glance.app`
is where you set up your face and switch Glance on or off.

When the Mac is locked and you touch a key or the mouse, `glanced` takes the Brio's infrared
stream for up to 10 seconds. The camera lights its infrared emitter in every other frame. Glance
finds your face with Apple's Vision framework, compares it with the faces you set up using the
SFace model, and checks that the face is much brighter in the lit frame than in the unlit one.
Two matching frames in a row unlock the Mac.

macOS gives other software no way to approve a screen unlock. So Glance unlocks the way you do:
it types your login password into the lock screen. The password is stored sealed with a key in
the Secure Enclave of your Mac and is opened only at that moment.

After 5 failed scans, and at least every 48 hours, Glance stops and waits until you type your
password yourself. After a restart Glance works only once you have logged in with your password.

The full design is in [docs/security-design.md](docs/security-design.md).

## Security: what Glance does and does not give you

Read this before you install it.

- Glance types your login password. The password is on disk, sealed with a Secure Enclave key
  that cannot leave your Mac. A process that already runs as root on your unlocked Mac can ask
  the Secure Enclave to open it.
- The known spoof is a good infrared print of your face. Glance matches a flat infrared image,
  as Windows Hello cameras of this kind do. A screen or a phone showing your face is meant to
  fail, because it gives off its own light and looks the same in lit and unlit frames. That
  has a unit test and no test with real devices yet. A carefully made print that reflects infrared like
  skin can pass. Face ID measures depth and Glance does not, so Glance is weaker than Face ID.
- Glance is not certified by anyone. It has had no independent security audit and no lab test
  against spoofing.
- Glance is weaker than Windows Hello for Business in how it holds the credential. Windows
  Hello releases a key bound to the TPM. Glance releases your password and types it.
- The camera is trusted. A USB device that pretends to be your Brio on the same port and replays
  recorded infrared frames of you defeats the liveness check. Windows Hello with an external
  camera has the same gap.
- The desk check (lid, displays, camera serial number) is a hint about location, not a secret.
- Malware that runs as your user is outside what Glance defends against. It gets no password
  from Glance. It can switch Glance off or delete your face, and then you type your password.

What has been measured, on one camera with firmware 3.17:

| Microsoft's published requirement for a Windows Hello face camera | Glance |
|---|---|
| Infrared stream of at least 320x320 | 340x340 |
| 8-bit luminance | yes |
| 15 lit and 15 unlit frames a second | 14.9 and 14.9 |
| Stream starts within 500 ms | first frame after 212 ms, not counting opening the device |
| Each frame says whether it was lit | yes, correct in 84 of 84 frames |

Glance also keeps the face templates sealed on the Mac and falls back to the password after
repeated failures, as Windows Hello does.

What has not been measured:

- The false accept rate on infrared images. On visible-light photos (Labeled Faces in the Wild)
  the model accepted 23 wrong pairs in 16,522,626, which is 0.00014 %. Microsoft asks for less
  than 0.001 % on the real sensor, and that number does not exist yet.
- How often Glance accepts the right person, and how long an unlock takes.
- The spoof test with printed faces.

The numbers and the commands that produced them are in
[docs/windows-hello-parity.md](docs/windows-hello-parity.md). The known weak points are listed
under "Known ceiling" in [docs/security-design.md](docs/security-design.md).

## Install

There is no signed package yet. Until the first release, build Glance from source as described
below.

## Build from source

You need Xcode 26 or later (Swift 6.2, the macOS 26 SDK and `actool` for the layered icon) and Python 3. Run every step on the Mac itself, in Terminal. Signing
does not work over ssh, because the login keychain is locked to an ssh session.

### 1. A code signing certificate

`glanced` accepts only an app signed by the certificate you build with. A certificate you make
yourself is enough for your own Mac.

1. Open Keychain Access. In the menu choose Keychain Access, Certificate Assistant, Create a
   Certificate.
2. Name: `Glance Dev` (any name works). Identity Type: Self-Signed Root. Certificate Type: Code
   Signing. Click Create.
3. Check that it is listed: `security find-identity -v -p codesigning`

If it is not listed, open the certificate in Keychain Access, open Trust and set Code Signing
to Always Trust.

### 2. The face model

The SFace model is not in this repository. `tools/convert-sface.py` downloads it from OpenCV's
Hugging Face page, checks its SHA-256 and converts it to Core ML.

```sh
mkdir -p ~/glance-models && cd ~/glance-models
python3 -m venv .venv
.venv/bin/pip install coremltools onnx onnx2torch torch onnxruntime numpy
.venv/bin/python /path/to/glance/tools/convert-sface.py
```

The result is `~/glance-models/models/SFace.mlpackage`.

### 3. Build

```sh
cd /path/to/glance
GLANCE_IDENTITY="Glance Dev" GLANCE_MODEL=~/glance-models/models/SFace.mlpackage tools/build.sh
```

This downloads libusb 1.0.27, checks its SHA-256 and builds it. Then it builds and signs
`glanced`, `glance-session` and `build/Glance.app`. macOS may ask whether `codesign` may use
your key.

To run the tests: `tools/build-libusb.sh && swift test`

### 4. Install

```sh
sudo tools/install.sh
open build/Glance.app
```

`install.sh` installs the daemon and starts it. `Glance.app` stays in `build/`. You can copy it
to `/Applications`.

If `glanced` does not start, the reason is in `/Library/Logs/Glance/daemon.log`.

## Uninstall

```sh
sudo tools/uninstall.sh
```

This stops the daemon and removes everything under `/Library` that Glance installed, including
the sealed password, the face templates and the logs. Then move `Glance.app` to the Trash.

Once the signed package is out: if you installed from it and have no checkout, download `tools/uninstall.sh` from this
repository and run it with `sudo bash uninstall.sh`.

## Making a release

`tools/release.sh` builds the signed and notarised installer package. It needs an Apple
Developer ID. The header of the script lists its inputs. `tools/release.sh --dry-run` builds an
unsigned package without one and checks its contents.

## Licence

Copyright (C) 2026 David Omisi. Glance is free software under the GNU General Public License, version 3 or later. See
[LICENSE](LICENSE). It comes with no warranty.

Glance uses the SFace model from OpenCV Zoo (Apache License 2.0) and libusb (LGPL 2.1 or
later). [NOTICE](NOTICE) says where each one sits in a release and where its licence text is.
