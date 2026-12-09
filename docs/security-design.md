# Glance: security design

Source of truth for what Glance builds and why. Code that disagrees with this page is a bug, or
this page is updated in the same PR.

## What it does

Glance is for a MacBook that runs closed on two monitors, where Touch ID is out of reach. It unlocks
the locked Mac when the Logitech Brio's infrared camera sees the owner's face. macOS has no supported way
for a third party to approve a screen unlock, and an authorization plugin or a changed
authorization database can lock the owner out on an OS update. So the login password is still entered
into the lock screen, by Glance, and everything else exists to keep that password hard to reach.

Out of scope: login-window unlock after a reboot, sudo or app authorisation by face, more than one
user, a menu bar item, auto-update.

## Pieces and trust

| Piece | Runs as | Lives in | Trust |
|---|---|---|---|
| `glanced` | root LaunchDaemon `app.glanceunlock.glance.daemon` | `/Library/Application Support/Glance/bin/` | Holds every secret and makes every decision |
| `glance-session` | root, inside the owner's login session (`launchctl asuser <uid>`), started and owned by `glanced` | same directory | Reads lock state, enters the password. Talks to `glanced` over inherited pipes only |
| `Glance.app` | the owner | `/Applications` | Untrusted input. Shows state, asks for things. Never holds the stored password, the key or templates |

Everything under `/Library/Application Support/Glance` is `root:wheel`, directories `0700` except
`bin` (`0755`, files `0755`, never writable by anyone but root). At start `glanced` refuses to run
if its own binary, the helper, or the state directory is writable by a non-root user or owned by
anyone but root.

## State on disk

`/Library/Application Support/Glance/state/` (root `0700`, files `0600`):

- `key.blob`: the Secure Enclave key handle (`SecureEnclave.P256.KeyAgreement.PrivateKey.dataRepresentation`),
  access `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`. Useless on any other machine. A key
  is created only when nothing sits at that path. A blob that does not load is never replaced
  (a new key would orphan everything sealed): nothing is sealed or opened and `glanced` tries
  again every second. Only `wipe` removes it.
- `secret.<n>.bin`: the login password, sealed. `templates.<n>.bin`: face embeddings, sealed.
  `<n>` is a generation number. `config.json` names the generation in force for each, and only
  those two files are ever read. A new password or enrolment is written under the next number
  (file and directory synced), then one atomic replace of `config.json` switches to it, then
  the files no longer named are removed, as they are at every start. A failure at any write
  leaves the previous generation fully in force.
  The replace of `config.json` has three outcomes. Not renamed: nothing changed. Renamed and the
  directory synced: durable. Renamed and the directory sync failed: the file on disk names the
  new generation already, so `glanced` runs on it too and never removes it; the older files are
  kept as well, because a power cut could still bring the old `config.json` back. The sync is
  tried again every second and the older files go once it holds.
  Any other save of `config.json` (a counted failure, a setting, removing the face) follows the
  same three outcomes. One that failed is owed: it is written again every second, and until it
  lands no scan starts, so a failure that was counted cannot be lost with the next one.
  Removing the face switches Glance off in memory at once; the templates are deleted only when
  `config.json` durably no longer names them, and only then is the answer "removed". `wipe` is the exception: it deletes the sealed
  files and the key first and whatever becomes of `config.json`, because without the key a
  manifest that still names those files names nothing that can be opened.
  Sealing: fresh ephemeral P256 key per write, ECDH with the enclave key, HKDF-SHA256, AES-256-GCM,
  the file's purpose (`"password"` or `"templates"`) as associated data so one cannot be swapped for the other.
- `config.json`: enabled flag, enrolled uid, Brio serial and USB location, the display identities and the lid state (none, closed or open) recorded at enrolment, the generations in force, counters and timestamps for the rules below, the
  wrong-password limiter. No secrets.
  Only a `config.json` that is not there is a first start. One that exists and cannot be read
  is asked for again every second; one that does not decode stays as it is until `wipe`. In both
  cases no scan starts, `authenticate` answers `internalError`, and nothing is written or
  removed, so neither the password limiter nor the sealed files are lost to a bad read.

No images are ever written. Preview frames exist in memory during an enrolment only.

The state directory is excluded from Time Machine by the installer.

`/Library/Logs/Glance/` is `root:wheel 0755`, created by the installer, and `glanced` opens its
files with `O_NOFOLLOW`. `unlock.log` (`0644`): time, one of `unlocked`, `failed`, `aborted`,
`stalePassword`, and milliseconds. Whether a face was seen, matched or looked live is not in it:
every user of the Mac can read that file. `debug.log` (`0600`): the exact result plus the best
score, for calibration; `history` reads this one and answers the checked peer only, without the
score. Scores go nowhere a non-root process can read them, because a score per attempt lets
someone tune a spoof. Never the password, a frame or an embedding in either.
At start `glanced` logs nothing at all unless `/Library/Logs/Glance` and `/Library/Logs` are
both owned by root, not symlinks and not writable by group or others; it says so once on
standard error and runs on. Before a line is appended the open file has to be a regular file
owned by root with exactly one hard link, checked on the descriptor before its mode is set or
anything is written; a pipe planted at the path fails the open instead of stalling `glanced`.
A log that has reached 1 MiB (`Tuning.logRotateBytes`) is renamed to `<name>.1`, replacing
the previous one and keeping its mode and owner, and the next line starts a new file.
`history` reads `debug.log` only, so right after a rotation it is short.

## When a scan may start

All of these, checked by `glanced`:

1. Glance is enabled, a face is enrolled, a sealed password exists and is not marked stale.
2. Armed: since this boot, the enrolled user has logged in at the login window, or his session
   has been seen going from locked to unlocked by something other than Glance. The login counts
   when `glanced` sees the console go from the login window to the enrolled user, and it starts
   the 48 hours like any password unlock. The login window has to be seen: the console read
   (`SCDynamicStoreCopyConsoleUser`) answering the name `loginwindow`. A read that fails is
   neither a user nor the login window; it changes nothing, and a login that follows one without
   a login window in between does not arm. It does not count when `autoLoginUser` is set in
   `/Library/Preferences/com.apple.loginwindow` (nobody typed a password), and a `glanced` that
   starts with the owner already logged in saw no login: both wait for an unlock by hand. The
   boot is identified by `kern.bootsessionuuid` (new on every boot, untouched by clock changes),
   so a daemon restart keeps the state and a reboot clears it.
3. Fewer than 5 consecutive failed scans, and less than 48 hours since the last unlock Glance did
   not perform.
4. Desk, as it was at enrolment: every enrolled display present (EDID vendor, model and
   serial, in any order; an enrolment may hold none); the lid closed if it was closed at
   enrolment (a Mac without a lid, or one enrolled with the lid open, has no lid rule; a lid
   that cannot be read is not a closed one); exactly one Brio, with the enrolled serial on the
   enrolled USB location.
   The detach rule (`Tuning.cameraDetachRule`, on): a Brio that leaves the bus while the
   session is locked, or while its state is not known (no fresh helper sample), disarms Glance
   until the next password or Touch ID unlock. Whoever swaps the camera at the lock screen for
   a device that replays recorded frames, or carries the locked Mac off to rebuild the desk
   elsewhere, cannot avoid the real Brio's detach. The one exception is a detach inside Glance's
   own capture window, see Known ceiling. An attach never disarms: a Mac that was
   unlocked by hand while away and comes home locked unlocks by face once it is docked. A Mac
   that is undocked locked and docked again locked, with no unlock between, takes the password
   once. `glanced` registers IOKit first-match and terminated notifications for the Brio
   before it touches the camera. Two things pass:
   - What Glance's own capture causes: while a capture runs and for 3 seconds after it
     closes, `Tuning.cameraEventsPerCapture` events (2, measured 2026-12-01: one
     re-enumeration at the close), attaches counted too.
   - Any detach while the session is known to be unlocked.
   Every other detach disarms; there is no allowance for a connector that settles after a
   redock (none was measured, and a window after an attach is a window to pull the cable in).
   Two more ways to disarm, under the same lock condition. A scan whose frames stop coming
   after the stream started: a cable pulled mid-scan, whose detach would otherwise pass as
   one of the capture's own. A camera that will not open or start does not disarm (a Brio
   still settling after a redock, or claimed by someone else; without a camera nothing
   unlocks anyway), nor does `glanced` cancelling its own capture. And `glanced` starting
   while the first sample says locked, because it cannot know what it missed.
   With the rule switched off nothing disarms and the camera rule is serial and location
   only. (Open fact: whether the Brio re-enumerates when the Mac sleeps and wakes while
   docked. If it does, every wake costs a password and the rule has to be tuned or go off.)
5. The session helper reports the enrolled user's session is locked, for at least 3 seconds.
6. Input activity after that point (HID idle time drops; no key content is read), and at least
   5 seconds since the previous scan window closed.

Then the IR interface is claimed for at most 10 seconds and handed back through one clean-up
path (cancel transfers, alt setting 0, release, re-attach, close), also on SIGTERM, SIGINT and
on any error. The capture core opens the one Brio at the enrolled USB location (libusb bus and
port path against the IOKit location ID) and refuses when none or more than one is there; it
never takes the first device with the right vendor and product. At start `glanced` runs the
same clean-up once on the enrolled location in case an earlier run died holding the camera.
The colour camera is unavailable only during those seconds.

A failed scan is any window in which a face was detected and the Mac was not unlocked: no match,
failed liveness, wrong pose, more than one face, and also a match the helper refused to type, a
camera error, a cancel, a recalled entry, a stale password. Every scan ends in one place in the
code, which counts. The one exemption is a locked-to-unlocked transition during the scan that
Glance did not perform: the owner typed the password. A window with no face at all is not counted.
The `status` reply names the one rule that blocks, so "it never works" is always explained.

An unlock counts as Glance's only when the session goes from locked to unlocked within 2 seconds
after the helper posted Return. Once Glance has posted Return in a lock period, the unlock that
ends that lock period is never booked as a password login: inside the 2 seconds it is Glance's,
after them it belongs to nobody (the failures stay, the 48 hours keep running, nothing is
armed), and a scan still open then ends as a failure. A slow lock screen therefore cannot reset
either limit. The 2 seconds are `Tuning.unlockAttribution`, a starting value not yet measured in the current camera mode. Every
other locked-to-unlocked transition is an unlock by password or Touch ID (Glance cannot tell
which) and resets the failure count and the 48 hours.
Only `CGSSessionScreenIsLocked` going from true to false counts; waking a screen that was not
locked resets nothing.

## Match

The camera sends 340x340 frames at 30 a second with the emitter on in every other one, and says
which in each frame's header. Lit frames are judged. Vision finds the face in two steps: the
face-rectangles request gives the box and the pose, then the landmarks request runs on that box
taken as upright. The landmarks give five points (eye centres, nose, mouth corners); the
face is aligned to 112x112 with the SFace reference points and embedded with SFace
(128-d, Core ML, CPU). A frame matches when its best cosine against the templates is at least the
threshold (0.60 to start, one constant). An unlock needs two consecutive lit frames that match
and pass liveness and attention.

Attention: exactly one face in the frame, and Vision's yaw, pitch and roll inside frontal limits
(constants in `Tuning.swift`, starting values). The owner in view but turned to someone else does not unlock the
Mac for whoever nudges the mouse. Eyes-open is not enforced yet: the eye
opening is logged per frame until it is calibrated.

Liveness: the face region in the lit frame against the same region in the neighbouring unlit
frame, 33 ms away. Skin lit by the emitter is much brighter than the same skin unlit. A
phone or monitor emits its own light and should show nearly the same in both, so it should fail;
the test with real devices is still to run (`docs/windows-hello-parity.md`, "Spoof test"). In the first
capture of this mode the unlit frames read 0 to 1 and the lit ones 32 to 69 in the middle third of the frame;
the numbers on a real face in this mode are still to be recorded here. No frames are skipped at the start
(`skipLitFrames` 0): a frame
taken while the emitter is still dim can only fail this rule or the match. Starting rule: ratio at least 2.5
and unlit mean under 40. Constants.

The capture core treats the camera as hostile input: every length from a descriptor or payload
header is bounds-checked, and the frame parser has tests with truncated, oversized and
garbage packets.

## Entering the password

Two consecutive frames matched. Before `glanced` reads the stored password it evaluates every
rule of "When a scan may start" again on a desk reading taken at that moment (switched on,
armed, not disarmed, failure count, password age, lid, displays, camera), and requires that the
tracker and the newest sample, at most 2 seconds old, both say locked. Then it unseals the
password into a byte buffer and writes it to the helper's pipe. The helper then requires, at
that instant:

- session locked, console user is the enrolled uid;
- secure event input is on, and the process that owns it (`kCGSSessionSecureInputPID`) satisfies
  the code requirement `anchor apple and identifier "com.apple.loginwindow"`, checked by audit
  token. No audit token means no answer and nothing is typed; there is no lookup by pid;
- no keyboard or mouse input in the last 500 ms, so the owner's own typing never mixes with it;
- not a dark wake, and the lock screen panel is up (`com.apple.sessionagent.screenLockUIIsShowing`):
  a lowered panel eats the key that wakes it, which would mangle the password.

When a check fails after part or all of the password went in, the helper takes it out again
while loginwindow still owns secure input: a Delete to raise a lowered panel, then Command-A and
Delete once it is up, or after 3 seconds regardless.

It clears the field (Command-A, Delete), posts the string as one key event and then Return, all
with `CGEventPostToPid` aimed at that loginwindow pid. Nothing is posted at the HID event tap:
an event posted there goes to whichever app has focus, and if the owner finishes a manual unlock in
the gap between the check and the post, the password would land in that app and in every event
tap on the system. An event aimed at loginwindow's pid has nowhere else to go. If the lock
screen truncates one event, the string goes in chunks without delay, each chunk after the same
checks. The helper repeats the whole check, and compares the audit token with the one it started
with, immediately before each stage: the clear, every chunk, Return. The post itself is addressed
by pid, because `CGEventPostToPid` takes nothing else. The token is compared once more before every single
event. What stays open is the instant between that comparison and its post: loginwindow would
have to exit and its pid be reused by another process inside it.

Zeroing, as built: the byte buffers `glanced` unseals into and writes to the pipe are zeroed,
and so are the helper's byte and UTF-16 buffers and the copy an authenticated connection holds.
Not zeroed: the Swift `String` made for the OpenDirectory check, the `Data` values on the way
through sealing and unsealing, and the copies XPC makes in both processes. The password is
never on argv, in the environment, on the clipboard, in a log, or on disk unsealed.

A pending entry can be recalled. From the moment the password is in the helper's pipe until
Return is posted (the helper waits up to 3 seconds for quiet input), anything that takes away
what allowed the entry kills the helper's process group with SIGKILL and reaps it before any
state changes or any reply is sent: switching off, removing the face, a wipe, a change of
console user, a disarm, an unlock by hand, and the scan window running out (10 seconds after the
scan started, checked once a second). A new helper is started on the next tick. A kill between
two chunks leaves at most part of the password in loginwindow's field, without Return; it is
dots in a secure field that the next clear or the owner's own typing replaces. A kill can also land
just after Return went in and before the helper said so. So an unlock within 10 seconds after a
recall is attributed to nobody: it is neither Glance's unlock nor a password unlock, and resets
nothing.

The lock screen takes pid-aimed events: Glance has unlocked the author's Mac this way since
2026-12-01, on macOS 27.2.1. If a later macOS refuses them, Glance cannot type at all; the HID tap
is not a fallback, because of the race above.

The helper is started with an absolute path, an empty environment and no inherited descriptors
except its two pipes, in a process group of its own. A match that the helper then refuses to
type (the owner typing, no secure input) is logged as `aborted` and counts as a failed scan like any
other that saw a face.

Neither a scan nor an entry happens in a dark wake: a wake for a timer or a notification, with the
displays off, which IOPMrootDomain reports as `IOPMUserIsActive` false. Such a wake resets the input
idle time with nobody at the keyboard, and loginwindow ignores an unlock until a user wakes the Mac.
On 2026-12-04 a scan in a dark wake typed the password, loginwindow dropped Return, and the
password was marked stale although it was right. `glanced` skips the scan without spending the
input; the helper refuses with `darkWake` (logged as `aborted`), and that check runs right before
the password is typed, so a scan that began before a dark wake cannot enter it either. This guard
is about reliability, not a security boundary: an entry in a dark wake still needs a matching face
and every lock-screen check above, and only fails to land. So a missing or unreadable property (a
later macOS) blocks nothing and Glance behaves as before it was read; failing closed there would
switch face unlock off for good with nothing to show why. A test on the Mac asserts the property
is readable, so a macOS that drops it fails the suite.

Two seconds later: unlocked means success. Still locked means the stored password is marked stale
and face unlock stays off until the owner re-enters it in the app. No retry, so no account lockout.

## The app's access (XPC)

Mach service `app.glanceunlock.glance.daemon` in the system domain.

Server check, by the app: it connects with `.privileged`, and its first call on every connection
is `status()`, which carries nothing. It sends anything else only after that reply arrived from
effective uid 0 with a matching protocol version. The peer's uid cannot be read before the first
reply (measured on macOS 27.2.1). A per-user agent can register the same service name; without
this the app would hand `authenticate(password)` to it.

Client check, by `glanced`: the peer's code signature satisfies
`identifier "app.glanceunlock.glance" and certificate leaf = H"<hash>"` (the certificate
named by `GLANCE_IDENTITY` at build time, its hash fixed in the binary) and the peer's uid is the enrolled uid (or, before first
enrolment, the console user). By audit token, not pid.

The signing key of a build from source sits in the owner's login keychain, so read "signed peer"
as "any process running as the owner". The signature keeps other users and sandboxed apps out; the password is the real gate:

| Call | Needs |
|---|---|
| status, history | signed peer |
| switch off, remove face, wipe | signed peer. The safe direction is always free |
| authenticate (password) | signed peer; verified with OpenDirectory; one persisted limiter for the whole daemon: 5 tries, then a 5 minute pause; at most 1024 bytes are looked at (XPC has already received the message by then, so a signed peer can still make `glanced` allocate a large one; launchd restarts it) |
| switch on, add or replace face, store password | an authenticated connection, valid 5 minutes, this connection only |

`authenticate` is the only way a password enters Glance: the password that was just verified is
the one that gets sealed. With a face enrolled it is sealed at once (a new generation, see
"State on disk") and the stale mark is cleared; that is how a changed password is updated.
Without a face it only authenticates the connection and enrolment seals it. The connection
becomes authenticated, and `glanced` keeps the password for an enrolment, only after the sealed
file and `config.json` are on disk; when either write fails the call answers `internalError`,
the connection is not authenticated and the password is zeroed and dropped. `authenticate` is refused
while the session is locked. `status` is the app's first call on every connection (its server
check needs one reply before the effective uid can be trusted), so it answers any peer that
passes the client check and never carries a secret. Authentication ends when the connection drops, the session locks or
the console user changes, and is checked when a call executes, not when it arrives.

An enrolment asks for a straight look (3 still frames that match each other), then two head
circles (one to improve recognition). Its pose limits are wider than a scan's so a turned head
still gets an embedding, but every counted frame passes liveness, a frame counts only when it matches
the straight look's frames, and templates come only from frames inside the scan's own limits:
the straight look's 3 and one per 45° of each circle, at most 19, 30 kept across improvements.
A still head never finishes. Preview frames are a steady crop around the head, at most 340x340.
An enrolment belongs to the connection that started it. Preview frames go only there, only it
can cancel, a dropped connection cancels it, and templates are staged in memory and written in
one atomic replace at the end. Enrolment also records the Brio serial and location, the display identities and the lid state. Templates and password go to files of a new generation and one replace of
`config.json` puts them, the camera and the displays in force together. 
Enrolment needs exactly one Brio, a fresh sample from the session and a lid reading that
succeeded; it records the desk as that one sample and reading show it: the external displays
present, any number including none, and the lid. A lid read that fails is refused, never
enrolled as "no lid".

What a process running as the owner can do without the password: read status and history, switch
Glance off, delete the face, wipe the secrets. All of it ends in "the owner types the password".
`wipe` leaves logs and binaries alone, so the record of failed attempts survives; removing files
is the `sudo` uninstall script, which deletes without following symlinks.

One actor in `glanced` owns connections, authentication, enrolment and scans, so a scan and an
enrolment never run together and no call sees half-updated state.

## Known ceiling

- A capture whose USB transfers do not come back within a second of the cancel keeps the
  camera claimed: every later scan answers busy until `glanced` is restarted. Not handled.
- Killing the helper waits for it with `waitpid` and no timeout. A child that cannot be killed
  (stuck in the kernel) stalls `glanced`'s one queue until it goes: no scan, no reply to the
  app. Known stall, not handled.
- A `config.json` that does not decode can only be cleared by `wipe`. The limiter's count was
  in the file that could not be read, so that wipe leaves the limiter paused for the full five
  minutes instead of handing out five new tries. No stored uid is known then either: the wipe
  is open to the console user, as before the first enrolment, because it only removes, and the
  client check still applies.
- Flat IR matching, Windows Hello class (`docs/windows-hello-parity.md`), weaker than Face ID. A carefully made IR-reflective
  print of the owner's face, shown at the desk, is the remaining spoof.
- A process that already has root on the unlocked Mac can ask the Secure Enclave to unseal. The
  same process could log the owner's keystrokes today.
- The desk check (displays, lid if enrolled closed, camera serial and port) is a location
  heuristic, not a secret. A Mac enrolled with no displays and no lid rule has the camera
  check and the detach rule only.
- The camera is trusted for its pixels and for which frames it says were lit. A device on the
  enrolled USB port that answers as the Brio can replay a recorded lit and unlit pair. Windows
  Hello with an external camera has the same hole (no Enhanced Sign-in Security).
- Swift and XPC copy buffers; zeroing covers the raw buffers only (see "Entering the password").
- The key events are addressed by pid. The audit-token check runs right before each one, not
  atomically with it.
- The detach rule sees what happens while the session is locked, and nothing else. A device
  that clones the Brio's serial and was put on the enrolled port before the lock (the swap
  made while the Mac was unlocked) replays recorded lit and unlit frames of the owner and
  defeats liveness. It needs recorded IR footage of the owner and the desk while unlocked.
- A Mac that is already away from its desk and was unlocked by hand there has no Brio left to
  detach. Taken in that state, locked, it can be put at a rebuilt desk: the enrolled displays
  (or look-alikes with their EDID), and a device answering with the Brio's serial on the
  enrolled port. The attach does not disarm. What still stands: 48 hours since that unlock,
  five failures, the match and liveness.
- A cable pulled between a match and the capture's close, or in the 3 seconds after it, when
  fewer than `Tuning.cameraEventsPerCapture` events were seen in that capture, passes as the
  capture's own. The match before it was made on the enrolled camera's frames, and measured
  captures use both events, so the allowance is normally spent.
- Any process running as the owner can pass the XPC signature check, and `sudo tools/install.sh`
  installs build output that account can write. Malware running as the owner is outside what Glance
  defends against; it gets no password from Glance, but it could from a fake dialog.
- While a scan runs, a call using the Brio loses video for up to 10 seconds.
- Open eyes are not checked. Attention is head pose only, so a sleeping owner whose face points at the camera can be scanned.
- A scan that sees no face costs nothing, and the logs rotate at 1 MiB. Enough empty scans push older lines out of `debug.log.1`.
- Lit frames that find no unlit partner in time are dropped, not counted as failures. Frames are also lost while one is being judged, and the camera, not the person in front of it, decides which are lit.
- `glanced` accepts the app by the hash of its signing certificate. A release ships both, built together; an app signed with a renewed certificate needs the `glanced` from the same release.

## Facts this design rests on

| Fact | State |
|---|---|
| IR frames as root over libusb, format 4 (340x340, 30 fps) on alt 3 | proven (`tools/irprobe.sh`, 2026-12-03) |
| Vision and SFace on 340x340 frames | proven at the author's desk (match scores 0.69 to 0.96); unlock time in this mode not yet measured |
| Vision finds the face on IR frames | proven (10 of 10) |
| Root helper in the session reads lock state and types into the lock screen, no Accessibility prompt | proven (prototype, macOS 27.2.1) |
| SFace separates the owner from others on IR | same-session 0.84 to 0.98, off-angle 0.61 to 0.73, 3000 visible-light strangers max 0.447. A second real person in IR: still to test |
| Secure Enclave key from a root LaunchDaemon, also while the screen is locked | proven 2026-12-01 (19 decrypts across a lock) |
| Secure-input owner at the lock screen is loginwindow | proven 2026-12-01 (`kCGSSessionSecureInputPID`, with the `k`). Some lock screens since showed another owner; Glance then refuses to type, and the cause is being traced |
| Secure input is off outside the lock screen | false: it was already on before the lock (some app held it). It is no signal on its own; the owner pid is |
| One key event carries the whole password | proven: real unlocks since 2026-12-01 |
| loginwindow accepts `CGEventPostToPid` at the lock screen | proven: real unlocks since 2026-12-01 |
| A per-user agent cannot answer for the service name when the app connects with `.privileged` | open (test agent registering the name) |
| The Brio stays enumerated across display sleep and wake, and across sleep and wake of a docked Mac (the detach rule depends on it) | open |
| A redock does not make the Brio attach, detach and attach again | open: if it does, every locked redock costs a password, also after a hand unlock while away |
| Wrong `authenticate` tries do not count toward an account lockout policy | open (`pwpolicy`) |

Fallbacks if an open fact fails: System keychain item readable by root only instead of the
enclave key (not built: the enclave fact is proven, and without a key `glanced` seals nothing); chunked key events instead of one; serial and location only for the camera rule.
No fallback for `CGEventPostToPid`.

## Reviewed

2026-12-01, before any code: two automated reviews by AI models read this page and the protocol, one
of them as a security review. No human security audit has been done.
Folded in: pid-targeted key events, the server check, counting every face-bearing failure, no
scores outside root, attention, the camera rule, `wipe` in place of an uninstall call, the
daemon-wide limiter, connection-owned enrolment, the helper's clean start. Not taken: a password
for switching off or removing the face (the safe direction stays free).
