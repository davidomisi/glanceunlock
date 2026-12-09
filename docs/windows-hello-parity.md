# Glance against the Windows Hello face requirements

Microsoft publishes what a face sensor and matcher must do to carry Windows Hello:
[biometric requirements](https://learn.microsoft.com/windows-hardware/design/device-experiences/windows-hello-biometric-requirements)
and [face authentication](https://learn.microsoft.com/windows-hardware/design/device-experiences/windows-hello-face-authentication).
This page holds Glance against each line, with the number and the command that produced it. A
line without a measurement is a gap and says so. The site claims only lines marked met.

Last measured 2026-12-03, Brio firmware 3.17.

## Camera

| Microsoft asks | Glance | State | Measured with |
|---|---|---|---|
| IR stream of at least 320x320 | 340x340 | met | `tools/irprobe.sh` |
| 8-bit luminance (L8) or NV12, MJPG | 8-bit luminance | met | `tools/irprobe.sh` |
| 15 illuminated and 15 ambient frames a second | 29.8 fps, the emitter on in every other frame: 14.9 lit, 14.9 unlit | within 1 %: 14.9 of 15 | `tools/irprobe.sh`: 84 frames in 2.8 s, 42 flagged lit, 0 of 23,976 packets in error |
| Stream starts within 500 ms | first complete frame 212 ms after the stream is switched on | met for the stream; opening and claiming the device is not in this number | `tools/irprobe.sh` |
| Illumination state per frame in the metadata | read from the payload header, where the flag agreed with the measured brightness in 84 of 84 frames | met | `tools/irprobe.sh` |

Until 2026-12-03 Glance asked the IR interface for a format index it does not have. The camera
answered with raw 640x480 at 4.25 fps, lit in halves, so about 2 usable frames a second. That was
the slow scan. The interface declares one format (index 4: 340x340, 8 bit, 30 fps), the
only one there is to ask for.

## Matcher

| Microsoft asks | Glance | State | Measured with |
|---|---|---|---|
| False accept rate under 0.001 % (1 in 100,000), over unique comparisons of unique samples, 2,500,000 comparisons for 96 % confidence | SFace at 0.60: 23 false accepts in 16,522,626 comparisons, 0.00014 % | gap. The model passes on visible-light photos; Microsoft asks for the real sensor and lighting, so the infrared number is still owed | `uv run tools/far.py <dir>` |
| True accept rate over 95 % for the enrolled user | not measured | gap | 100 scans across a week after install, from `unlock.log` |
| Recognition within 2 seconds on average | old mode: 3.9 s and 6.0 s. New mode: two matching lit frames are 67 ms of camera time; the rest is Vision and SFace per frame | gap until measured after install | `unlock.log` |
| Works with the head turned up to 15 degrees | accepts yaw to 20 degrees, pitch to 29 one way and 20 the other | gap: the limits allow it, the match rate at 15 degrees is not measured | `Tuning.swift` |
| Anti-spoofing against a photo or a screen | lit against unlit brightness of the face, 33 ms apart: a screen or phone fails | partly: see spoof test below | `MatchTests.testLiveness` |

The 23 false accepts are pairs LFW itself gets wrong (the highest scores 1.000: the same photo
under two names). Left in, they count against Glance. The same run shows the trade at other
thresholds:

| Threshold | False accepts, one photo per person | FAR | Same-person pairs accepted |
|---|---|---|---|
| 0.50 | 61 | 0.00037 % | 97.6 % |
| 0.60 (now) | 23 | 0.00014 % | 86.0 % |
| 0.70 | 15 | 0.00009 % | 47.0 % |

The same-person column is LFW's press photos years apart, far harder than one person at one desk
against five templates, so it is a floor. It does say 0.50 would still pass Microsoft's FAR line
with room and reject the real user less. Glance uses 0.60 (DECISIONS.md).

## Protection of the data

| Windows Hello | Glance | State |
|---|---|---|
| Templates encrypted, never leave the device | Embeddings sealed to a Secure Enclave key, nothing leaves the Mac | met |
| Falls back to PIN after repeated failures | Password after 5 failed scans and at least every 48 hours | met |
| Credential is a TPM-bound asymmetric key; the face only releases it | The face releases the login password, sealed to the Secure Enclave, typed into the lock screen | weaker by design: macOS gives third parties no other way to unlock (DECISIONS.md) |
| Enhanced Sign-in Security: matcher in an isolated VM, authenticated camera path | none: the camera is trusted for its pixels and for which frames it calls lit | not attainable. Windows does not offer it for external cameras either: a Brio on Windows runs without it |

## What Glance cannot say

- "Certified", "Windows Hello certified", "FIDO certified". Windows Hello for Business holds FIDO2
  certification and sits on a FIPS 140 validated TPM. Getting there means a paid lab: FIDO
  Biometric Component Certification or an ISO/IEC 30107-3 presentation attack test (iBeta and
  others). Glance has not done that.
- "As secure as Windows Hello for Business". The credential model is weaker (see above).

What it can say now: Glance reads the Brio's infrared stream in the one mode the camera declares
for it, which meets Microsoft's resolution and format lines and comes within 1 % of the frame-rate
line. The false accept rate and unlock time are gaps until they are measured in infrared.

## Spoof test, still to run

Microsoft's own June 2025 change (a colour check next to IR) and the published bypasses say flat
IR matching falls to a good IR-reflective print. The lit/unlit rule does not stop one: toner
reflects the emitter like skin. Ten tries each, with Glance installed and a locked Mac:

1. Phone showing the enrolled face. 2. Monitor showing it. 3. Inkjet print. 4. Laser print.
5. Laser print of a dumped IR frame of the enrolled face.

Any unlock in 1 to 3 is a bug. An unlock in 4 or 5 is the known ceiling made concrete; the next
step would be a shading check on the lit-minus-unlit image (a face is curved, paper is flat),
which is cheap at 15 pairs a second.

## To close the gaps

1. `tools/irprobe.sh 4 1 0 4 fixtures/cap1` looking at the camera, the same with `fixtures/cap2`
   looking away, then `swift test`: the three captured-frame tests stop skipping.
2. A week of normal use, then read the unlock times and the reject count out of `unlock.log`.
3. Infrared FAR: needs infrared faces of other people. A second person at the desk gives one
   data point, not a rate; a public NIR set (CASIA NIR-VIS 2.0, on request from its authors) gives a rate.
