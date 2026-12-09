// The rules of docs/security-design.md, one guard per test: the refused case first, then the
// allowed one next to it.
import IOKit
import XCTest
@testable import GlanceCore

let boot = "BOOT-A"
let t0 = Date(timeIntervalSince1970: 1_800_000_000)
let displayA = DisplayID(vendor: 1, model: 10, serial: 100)
let displayB = DisplayID(vendor: 1, model: 20, serial: 200)
let brio = CameraID(serial: "TESTSERIAL", location: 0x0024_0000)
let enrolled = Enrolled(uid: 501, camera: brio, displays: [displayA, displayB], lid: .closed)
let atDesk = Desk(lid: .closed, displays: [displayB, displayA], cameras: [CameraSighting(id: brio, entry: 7)])

func armed() -> PolicyState {
  var s = PolicyState()
  s.enabled = true
  s.passwordUnlocked(now: t0, boot: boot)
  return s
}

func block(_ s: PolicyState, face: Bool = true, password: Bool = true, desk: Desk = atDesk, boot b: String = boot,
           now: Date = t0.addingTimeInterval(60), enrolled: Enrolled = enrolled) -> GlanceBlock {
  Policy.block(state: s, faceEnrolled: face, passwordStored: password, enrolled: enrolled, desk: desk, boot: b, now: now)
}

final class PolicyTests: XCTestCase {
  /// A dark wake blocks a scan and an entry; only an explicit false does.
  func testDarkWakeBlocks() {
    XCTAssertFalse(System.userIsActive(property: false))
    XCTAssertFalse(System.userIsActive(property: kCFBooleanFalse))
    XCTAssertTrue(System.userIsActive(property: true))
    XCTAssertTrue(System.userIsActive(property: nil))
    XCTAssertTrue(System.userIsActive(property: "Yes"))
  }

  /// The property exists on this macOS, so the gate is live and not the missing-property fallback.
  func testUserIsActiveIsReadable() throws {
    let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceNameMatching("IOPMrootDomain"))
    try XCTSkipIf(root == 0, "no IOPMrootDomain")
    defer { IOObjectRelease(root) }
    XCTAssertNotNil(IORegistryEntryCreateCFProperty(root, "IOPMUserIsActive" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Bool)
  }

  func testOwnerPathCannotForgeALogLine() {
    XCTAssertEqual(System.printable("/Applications/X.app\n2026-12-07T00:00:00Z unlocked 1 score=0.9\r\t\u{7f}\u{85}\u{9b}\u{2028}\u{2029}"),
                   "/Applications/X.app?2026-12-07T00:00:00Z unlocked 1 score=0.9???????")
    XCTAssertEqual(System.printable("/Applications/Eve OS.app/é"), "/Applications/Eve OS.app/é")
  }

  /// Read from outside the session as glanced reads it: nothing, or "pid" with an optional ":path".
  func testSecureInputOwnerReads() {
    guard let owner = System.secureInputOwner() else { return }
    XCTAssertNotNil(Int32(owner.prefix { $0 != ":" }), owner)
  }

  /// The notify call works. Its value is the Mac's own lock state (test.sh runs over ssh at any
  /// time), and notifyd answers 0 for any name, a dropped one too, so only a locked screen proves
  /// the name: the live lock test.
  func testLockPanelFlagIsReadable() {
    XCTAssertNotNil(System.lockPanelShowing())
  }

  func testPreconditionOne() {
    var s = armed()
    s.enabled = false
    XCTAssertEqual(block(s), .disabled)
    XCTAssertEqual(block(armed(), face: false), .noFace)
    XCTAssertEqual(block(armed(), password: false), .noPassword)
    XCTAssertEqual(block(armed()), .none)
  }

  func testStalePasswordBlocksUntilReentered() {
    var s = armed()
    s.passwordStale = true
    XCTAssertEqual(block(s), .stalePassword)
    s.passwordStale = false
    XCTAssertEqual(block(s), .none)
  }

  func testArmedSurvivesDaemonRestartNotReboot() throws {
    var fresh = PolicyState()
    fresh.enabled = true
    XCTAssertEqual(block(fresh), .notArmed)                     // no password login seen yet
    // A daemon restart reads the state back from config.json in the same boot: still armed.
    var config = Config()
    config.policy = armed()
    let restarted = try Config.decode(config.encoded()).policy
    XCTAssertEqual(block(restarted), .none)
    // A reboot is a new boot session: the same state no longer arms.
    XCTAssertEqual(block(restarted, boot: "BOOT-B"), .notArmed)
    XCTAssertNil(restarted.passwordRequiredAt(boot: "BOOT-B"))
  }

  func testFiveFailuresBlock() {
    var s = armed()
    for _ in 0..<4 { s.scanEnded(sawFace: true, unlockedByHand: false) }
    XCTAssertEqual(block(s), .none)
    s.scanEnded(sawFace: false, unlockedByHand: false)          // a window with no face is not counted
    XCTAssertEqual(block(s), .none)
    s.scanEnded(sawFace: true, unlockedByHand: true)            // the owner typed the password during the scan
    XCTAssertEqual(block(s), .none)
    s.scanEnded(sawFace: true, unlockedByHand: false)
    XCTAssertEqual(block(s), .tooManyFailures)
    s.passwordUnlocked(now: t0, boot: boot)                     // a password unlock resets the count
    XCTAssertEqual(block(s), .none)
  }

  func testGlanceUnlockEndsTheRunOfFailures() {
    var s = armed()
    for _ in 0..<4 { s.scanEnded(sawFace: true, unlockedByHand: false) }
    s.glanceUnlocked(now: t0)
    s.scanEnded(sawFace: true, unlockedByHand: false)
    XCTAssertEqual(s.failures, 1)
  }

  func testFortyEightHours() {
    let s = armed()
    XCTAssertEqual(block(s, now: t0.addingTimeInterval(48 * 3600)), .passwordAge)
    XCTAssertEqual(block(s, now: t0.addingTimeInterval(48 * 3600 - 1)), .none)
    XCTAssertEqual(block(s, now: t0.addingTimeInterval(-10)), .passwordAge)   // clock set back
    XCTAssertEqual(s.passwordRequiredAt(boot: boot), t0.addingTimeInterval(48 * 3600))
    // Glance's own unlock does not restart the 48 hours.
    var g = armed()
    g.glanceUnlocked(now: t0.addingTimeInterval(47 * 3600))
    XCTAssertEqual(block(g, now: t0.addingTimeInterval(48 * 3600)), .passwordAge)
  }

  func testDeskGate() {
    var d = atDesk
    d.lid = .open
    XCTAssertEqual(block(armed(), desk: d), .lidOpen)
    d.lid = .absent                                             // enrolled closed on a Mac that now shows no lid
    XCTAssertEqual(block(armed(), desk: d), .lidOpen)
    d.lid = nil                                                 // a lid that cannot be read is not a closed one
    XCTAssertEqual(block(armed(), desk: d), .lidOpen)
    d = atDesk; d.displays = [displayA]
    XCTAssertEqual(block(armed(), desk: d), .displayMissing)
    d.displays = [displayA, displayA]                           // the same display twice is not both
    XCTAssertEqual(block(armed(), desk: d), .displayMissing)
    d.displays = [displayA, DisplayID(vendor: 1, model: 20, serial: 201)]
    XCTAssertEqual(block(armed(), desk: d), .displayMissing)
    d.displays = [displayA, displayB]                           // either order
    XCTAssertEqual(block(armed(), desk: d), .none)
    d.displays = [displayB, displayA, DisplayID(vendor: 9, model: 9, serial: 9)]
    XCTAssertEqual(block(armed(), desk: d), .none)
  }

  // Enrolment records the desk as it was: only a lid that was closed then has to be closed now,
  // and a desk enrolled without displays needs none.
  func testDeskIsTheOneEnrolled() {
    var e = enrolled
    var d = atDesk
    for lid in [Lid.open, .absent] {
      e.lid = lid
      d.displays = [displayA]                                   // the lid is free, the displays are not
      XCTAssertEqual(block(armed(), desk: d, enrolled: e), .displayMissing)
      d.displays = atDesk.displays
      for now in [Lid.open, .closed, .absent, nil] {
        d.lid = now
        XCTAssertEqual(block(armed(), desk: d, enrolled: e), .none, "\(lid) \(String(describing: now))")
      }
    }
    e.displays = []                                             // a mini with the Brio and no display Glance can name
    d.displays = []
    XCTAssertEqual(block(armed(), desk: d, enrolled: e), .none)
    d.cameras = []
    XCTAssertEqual(block(armed(), desk: d, enrolled: e), .cameraMissing)
    // A lid property that is not a boolean is a failed read, never "no lid": enrolment refuses it.
    XCTAssertNil(Lid(property: "closed"))
    XCTAssertNil(Lid(property: [true]))
    XCTAssertEqual(Lid(property: nil), .absent)
    XCTAssertEqual(Lid(property: true), .closed)
    XCTAssertEqual(Lid(property: false), .open)
    XCTAssertNotNil(System.lid())                               // this Mac's lid reads, whichever it is
  }

  // config.json from before the lid was recorded: that enrolment needed the lid closed and still does.
  func testEnrolmentWithoutALidLoadsAsLidClosed() throws {
    var config = Config()
    config.enrolled = Enrolled(uid: 501, camera: brio, displays: [displayA], lid: .open)
    var json = try XCTUnwrap(JSONSerialization.jsonObject(with: config.encoded()) as? [String: Any])
    var stored = try XCTUnwrap(json["enrolled"] as? [String: Any])
    stored["lid"] = "ajar"                                      // a value this build does not know is no enrolment at all
    json["enrolled"] = stored
    XCTAssertEqual(ConfigLoad(present: true, data: try JSONSerialization.data(withJSONObject: json)), .corrupt)
    stored["lid"] = nil
    json["enrolled"] = stored
    let old = try Config.decode(JSONSerialization.data(withJSONObject: json))
    XCTAssertEqual(old.enrolled?.lid, .closed)
    XCTAssertEqual(old.enrolled?.displays, [displayA])
    XCTAssertEqual(try Config.decode(config.encoded()), config)  // the new format round-trips
  }

  func testCameraSerialAndLocationGate() {
    var d = atDesk
    d.cameras = []
    XCTAssertEqual(block(armed(), desk: d), .cameraMissing)
    d.cameras = [CameraSighting(id: CameraID(serial: "OTHER", location: brio.location), entry: 7)]
    XCTAssertEqual(block(armed(), desk: d), .cameraChanged)
    d.cameras = [CameraSighting(id: CameraID(serial: brio.serial, location: 0x0011_0000), entry: 7)]
    XCTAssertEqual(block(armed(), desk: d), .cameraChanged)
    d.cameras = atDesk.cameras + [CameraSighting(id: CameraID(serial: "OTHER", location: 1), entry: 8)]
    XCTAssertEqual(block(armed(), desk: d), .cameraChanged)     // a second Brio next to the real one
    XCTAssertEqual(block(armed()), .none)
  }

  func testCameraDetachWhileLockedDisarms() {
    XCTAssertTrue(Tuning.cameraDetachRule)
    // Locked, and no capture of Glance's own to explain it.
    var events = 0
    XCTAssertTrue(Policy.cameraEventDisarms(detach: true, locked: true, ownCapture: false, events: &events))
    // A session whose state is not known counts as locked.
    XCTAssertTrue(Policy.cameraEventDisarms(detach: true, locked: nil, ownCapture: false, events: &events))
    XCTAssertFalse(Policy.cameraEventDisarms(detach: true, locked: false, ownCapture: false, events: &events))   // unlocked: the owner is plugging things in
    // An attach never disarms, whatever the session.
    for locked in [true, nil, false] {
      XCTAssertFalse(Policy.cameraEventDisarms(detach: false, locked: locked, ownCapture: false, events: &events))
    }
    XCTAssertEqual(events, 0)                                  // only Glance's own capture counts them
    // During Glance's own capture, the way glanced asks: the counter starts at 0 with the
    // capture and takes each event in, attaches too, before the rule is read.
    for locked in [true, nil] {
      // No re-enumeration is Glance's own: the first detach disarms.
      events = 0
      XCTAssertTrue(Policy.cameraEventDisarms(detach: true, locked: locked, ownCapture: true, events: &events, allowed: 0))
      XCTAssertEqual(events, 1)
      // One event is: the first passes, the second disarms, and so does every one after it.
      events = 0
      XCTAssertFalse(Policy.cameraEventDisarms(detach: true, locked: locked, ownCapture: true, events: &events, allowed: 1))
      XCTAssertTrue(Policy.cameraEventDisarms(detach: true, locked: locked, ownCapture: true, events: &events, allowed: 1))
      XCTAssertTrue(Policy.cameraEventDisarms(detach: true, locked: locked, ownCapture: true, events: &events, allowed: 1))
      // The measured capture: one detach and one attach pass, the detach after them disarms.
      events = 0
      XCTAssertFalse(Policy.cameraEventDisarms(detach: true, locked: locked, ownCapture: true, events: &events))
      XCTAssertFalse(Policy.cameraEventDisarms(detach: false, locked: locked, ownCapture: true, events: &events))
      XCTAssertEqual(events, Tuning.cameraEventsPerCapture)
      XCTAssertTrue(Policy.cameraEventDisarms(detach: true, locked: locked, ownCapture: true, events: &events))
    }
    // Unlocked events during a capture are counted too: they use up what the capture is allowed.
    events = 0
    XCTAssertFalse(Policy.cameraEventDisarms(detach: true, locked: false, ownCapture: true, events: &events, allowed: 1))
    XCTAssertTrue(Policy.cameraEventDisarms(detach: true, locked: true, ownCapture: true, events: &events, allowed: 1))
    // A cable pulled mid-scan: the frames stop after the stream started. Its detach would pass
    // as the capture's own, so the read error disarms.
    events = 0
    XCTAssertFalse(Policy.cameraEventDisarms(detach: true, locked: true, ownCapture: true, events: &events))
    XCTAssertTrue(Policy.cameraErrorDisarms(reading: true, code: -1, locked: true))
    XCTAssertTrue(Policy.cameraErrorDisarms(reading: true, code: -4, locked: nil))
    XCTAssertFalse(Policy.cameraErrorDisarms(reading: true, code: -1, locked: false))
    XCTAssertFalse(Policy.cameraErrorDisarms(reading: true, code: -10, locked: true))   // glanced's own ircap_cancel
    // A camera that would not open or start: no Brio, busy, no access.
    for code in [Int32(-4), -6, -3] {
      XCTAssertFalse(Policy.cameraErrorDisarms(reading: false, code: code, locked: true))
      XCTAssertFalse(Policy.cameraErrorDisarms(reading: false, code: code, locked: nil))
    }
    // A glanced that starts under a locked session cannot know what it missed.
    XCTAssertTrue(Policy.startedLockedDisarms())
    // Disarmed stays disarmed until the next password unlock, even with the right camera back.
    var s = armed()
    s.cameraDisarmed = true
    XCTAssertEqual(block(s), .cameraChanged)
    s.glanceUnlocked(now: t0)
    XCTAssertEqual(block(s), .cameraChanged)
    s.passwordUnlocked(now: t0, boot: boot)
    XCTAssertEqual(block(s), .none)
  }

  // The Mac leaves its desk locked and comes back, the way glanced books it: a detach disarms,
  // the redock's attach does not, and only an unlock by hand in between clears the disarm.
  func testLeavingAndReturning() {
    var events = 0
    let back = Desk(lid: .closed, displays: atDesk.displays, cameras: [CameraSighting(id: brio, entry: 99)])   // enumerated anew
    func undockLocked(_ s: inout PolicyState) {
      if Policy.cameraEventDisarms(detach: true, locked: true, ownCapture: false, events: &events) { s.cameraDisarmed = true }
    }
    func redockLocked(_ s: inout PolicyState) {
      // The attach, then a first scan whose camera will not open yet.
      if Policy.cameraEventDisarms(detach: false, locked: true, ownCapture: false, events: &events) { s.cameraDisarmed = true }
      if Policy.cameraErrorDisarms(reading: false, code: -4, locked: true) { s.cameraDisarmed = true }
    }
    // No unlock between: the password once, then the face again.
    var s = armed()
    undockLocked(&s)
    redockLocked(&s)
    XCTAssertEqual(block(s, desk: back), .cameraChanged)
    s.passwordUnlocked(now: t0, boot: boot)
    XCTAssertEqual(block(s, desk: back), .none)
    // Unlocked by hand while away: the redock does not disarm again and the face unlocks.
    s = armed()
    undockLocked(&s)
    XCTAssertEqual(block(s, desk: back), .cameraChanged)
    s.passwordUnlocked(now: t0, boot: boot)
    redockLocked(&s)
    XCTAssertEqual(block(s, desk: back), .none)
    // Another camera on the port after the return is refused whatever happened before.
    var other = back
    other.cameras = [CameraSighting(id: CameraID(serial: "OTHER", location: brio.location), entry: 99)]
    XCTAssertEqual(block(s, desk: other), .cameraChanged)
  }

  // The rule switched off: nothing disarms, and serial and location alone decide.
  func testDetachRuleOffNeverDisarms() {
    var events = 0
    for locked in [true, nil, false] {
      for detach in [true, false] {
        XCTAssertFalse(Policy.cameraEventDisarms(detach: detach, locked: locked, ownCapture: false, events: &events, rule: false))
        XCTAssertFalse(Policy.cameraEventDisarms(detach: detach, locked: locked, ownCapture: true, events: &events, allowed: 0, rule: false))
      }
      XCTAssertFalse(Policy.cameraErrorDisarms(reading: true, code: -1, locked: locked, rule: false))
      XCTAssertFalse(Policy.cameraErrorDisarms(reading: false, code: -4, locked: locked, rule: false))
    }
    XCTAssertFalse(Policy.startedLockedDisarms(rule: false))
  }

  func testRulesAreCheckedAgainBeforeThePasswordIsRead() {
    for blocked in [GlanceBlock.disabled, .cameraChanged, .tooManyFailures, .passwordAge, .lidOpen, .cameraMissing] {
      XCTAssertFalse(Policy.mayEnter(block: blocked, locked: true, sampleLocked: true), "\(blocked)")
    }
    XCTAssertFalse(Policy.mayEnter(block: .none, locked: false, sampleLocked: true))
    XCTAssertFalse(Policy.mayEnter(block: .none, locked: true, sampleLocked: false))
    XCTAssertFalse(Policy.mayEnter(block: .none, locked: true, sampleLocked: nil))    // no fresh sample
    XCTAssertFalse(Policy.mayEnter(block: .none, locked: nil, sampleLocked: true))
    XCTAssertTrue(Policy.mayEnter(block: .none, locked: true, sampleLocked: true))
  }

  func testAuthenticationCommitsOnlyAfterSealAndSave() {
    XCTAssertEqual(Policy.afterVerify(faceEnrolled: true, sealed: false, saved: true), .internalError)
    XCTAssertEqual(Policy.afterVerify(faceEnrolled: true, sealed: true, saved: false), .internalError)
    XCTAssertEqual(Policy.afterVerify(faceEnrolled: false, sealed: false, saved: false), .internalError)
    XCTAssertEqual(Policy.afterVerify(faceEnrolled: true, sealed: true, saved: true), .none)
    XCTAssertEqual(Policy.afterVerify(faceEnrolled: false, sealed: false, saved: true), .none)   // nothing to seal yet
  }
}

final class SessionTrackerTests: XCTestCase {
  func testStartingLockedIsReported() {
    var t = SessionTracker()
    XCTAssertEqual(t.sample(locked: true, mono: 0), .startedLocked)   // nothing is known about the time before
    XCTAssertEqual(t.sample(locked: true, mono: 1), .none)
    XCTAssertEqual(t.sample(locked: false, mono: 2), .unlockedByOther)
    XCTAssertEqual(t.sample(locked: true, mono: 3), .locked)          // seen locking: an ordinary lock
  }

  func testUnlockAfterARecalledEntryIsNobodys() {
    var t = SessionTracker()
    _ = t.sample(locked: true, mono: 0)
    t.returnPosted(mono: 10)
    t.entryRecalled(mono: 10.5)
    // The killed helper's Return may have gone in: not Glance's unlock, not a password unlock.
    XCTAssertEqual(t.sample(locked: false, mono: 11), .unlockedUnattributed)
    _ = t.sample(locked: true, mono: 20)
    XCTAssertEqual(t.sample(locked: false, mono: 25), .unlockedByOther)   // the recall does not outlive that unlock
    _ = t.sample(locked: true, mono: 30)
    t.entryRecalled(mono: 31)
    XCTAssertEqual(t.sample(locked: false, mono: 31 + Tuning.recallQuarantine + 0.1), .unlockedByOther)
    // Past the scan window a pending entry is taken back.
    XCTAssertTrue(Policy.entryOverdue(scanStart: 100, mono: 100 + Tuning.scanWindow + 0.1))
    XCTAssertFalse(Policy.entryOverdue(scanStart: 100, mono: 100 + Tuning.scanWindow - 0.1))
  }

  // The helper as glanced holds it: killed and reaped, with whatever it started, in one call.
  func testChildIsKilledAndReapedWithItsGroup() throws {
    let child = try XCTUnwrap(Child.spawn(["/bin/sh", "-c", "/bin/sleep 60 & echo $!; wait"]))
    var buf = [UInt8](repeating: 0, count: 32)
    let n = read(child.output, &buf, buf.count)
    let grandchild = try XCTUnwrap(pid_t(String(decoding: buf[0..<max(n, 0)], as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)))
    XCTAssertEqual(kill(child.pid, 0), 0)
    XCTAssertEqual(kill(grandchild, 0), 0)
    let started = System.mono()
    child.terminate()
    XCTAssertLessThan(System.mono() - started, 2)
    XCTAssertEqual(kill(child.pid, 0), -1)                    // reaped: the pid is gone, not a zombie
    XCTAssertEqual(errno, ESRCH)
    XCTAssertFalse(child.write([1]))                          // nothing goes to a dead helper
    child.terminate()                                         // a second call signals nobody
    var gone = false
    for _ in 0..<40 where !gone { gone = kill(grandchild, 0) == -1; if !gone { usleep(50_000) } }
    XCTAssertTrue(gone)                                       // launchd reaps it a moment later
    close(child.output)
    kill(grandchild, SIGKILL)
  }

  func testUnlockAttributionWindow() {
    var t = SessionTracker()
    XCTAssertEqual(t.sample(locked: true, mono: 0), .startedLocked)
    t.returnPosted(mono: 10)
    // Too late to be Glance's, and after Glance's Return never a password login: a slow lock
    // screen must not reset the failures or restart the 48 hours.
    XCTAssertEqual(t.sample(locked: false, mono: 12.1), .unlockedUnattributed)
    XCTAssertEqual(t.sample(locked: true, mono: 20), .locked)
    t.returnPosted(mono: 30)
    XCTAssertEqual(t.sample(locked: false, mono: 31.9), .unlockedByGlance)
    XCTAssertEqual(t.sample(locked: true, mono: 40), .locked)
    XCTAssertEqual(t.sample(locked: false, mono: 50), .unlockedByOther)     // no Return posted in this lock period
    // It stays nobody's however late it comes, and after the stale mark too.
    XCTAssertEqual(t.sample(locked: true, mono: 60), .locked)
    t.returnPosted(mono: 70)
    _ = t.sample(locked: true, mono: 72.5)
    XCTAssertTrue(t.entryFailed(mono: 72.5))
    XCTAssertEqual(t.sample(locked: false, mono: 500), .unlockedUnattributed)
    // Only the first unlock of that lock period: the next lock period starts clean.
    XCTAssertEqual(t.sample(locked: true, mono: 510), .locked)
    XCTAssertEqual(t.sample(locked: false, mono: 520), .unlockedByOther)
  }

  // The funnel glanced's finish() runs: which results count, the by-hand exemption, once per scan.
  func testScanEndIsBookedOnce() {
    var s = armed()
    var scan = ScanRecord()
    XCTAssertFalse(scan.end(.noMatch, policy: &s, now: t0))   // no scan open: nothing to book
    XCTAssertEqual(s.failures, 0)
    for result in [UnlockEvent.Result.noMatch, .notLive, .aborted, .noFace] {
      scan.begin(); scan.sawFace = true
      let before = s.failures
      XCTAssertTrue(scan.end(result, policy: &s, now: t0), result.rawValue)
      XCTAssertEqual(s.failures, before + 1, result.rawValue)                 // it saw a face and did not unlock
      XCTAssertFalse(scan.end(result, policy: &s, now: t0), result.rawValue)  // a second end is not a second failure
      XCTAssertEqual(s.failures, before + 1, result.rawValue)
    }
    XCTAssertFalse(s.passwordStale)
    XCTAssertNil(s.lastUnlock)
    // the owner typed the password during the scan: the one exemption. It does not carry over.
    scan.begin(); scan.sawFace = true; scan.byHand = true
    XCTAssertTrue(scan.end(.aborted, policy: &s, now: t0))
    XCTAssertEqual(s.failures, 4)
    scan.begin()
    XCTAssertTrue(scan.end(.noFace, policy: &s, now: t0))     // no face at all is not counted
    XCTAssertEqual(s.failures, 4)
    // Glance's unlock ends the run and is the only result that is not a failure.
    scan.begin(); scan.sawFace = true
    XCTAssertTrue(scan.end(.unlocked, policy: &s, now: t0))
    XCTAssertEqual(s.failures, 0)
    XCTAssertEqual(s.lastUnlock, t0)
    XCTAssertEqual(s.lastPasswordUnlock, t0)                  // armed() set it; the 48 hours are left alone
    // A stale result marks the stored password and is a failure like the others.
    scan.begin(); scan.sawFace = true
    XCTAssertTrue(scan.end(.stalePassword, policy: &s, now: t0))
    XCTAssertTrue(s.passwordStale)
    XCTAssertEqual(s.failures, 1)
  }

  // Without the key a scan is skipped; only templates that fail with a loaded key switch off.
  func testMissingKeyOnlySkipsTheScan() {
    XCTAssertEqual(Policy.scanStart(keyLoaded: false, templatesOpened: false), .skip)
    XCTAssertEqual(Policy.scanStart(keyLoaded: true, templatesOpened: false), .switchOff)
    XCTAssertEqual(Policy.scanStart(keyLoaded: true, templatesOpened: true), .scan)
  }

  // The login at the login window arms. Three cases: seen logging in, automatic login, and a
  // glanced that starts with the owner already logged in.
  func testLoginAtTheLoginWindowArms() {
    let owner = Console.user(501), window = Console.loginWindow
    XCTAssertFalse(Policy.loginArms(previous: window, user: owner, enrolled: 501, autoLogin: true))       // nobody typed a password
    XCTAssertFalse(Policy.loginArms(previous: owner, user: owner, enrolled: 501, autoLogin: false))       // already logged in at start
    XCTAssertFalse(Policy.loginArms(previous: window, user: .user(502), enrolled: 501, autoLogin: false)) // somebody else
    XCTAssertFalse(Policy.loginArms(previous: .user(502), user: owner, enrolled: 501, autoLogin: false))  // a switch, not the login window
    XCTAssertFalse(Policy.loginArms(previous: owner, user: window, enrolled: 501, autoLogin: false))      // logging out
    XCTAssertFalse(Policy.loginArms(previous: window, user: owner, enrolled: nil, autoLogin: false))      // nobody enrolled
    XCTAssertFalse(Policy.loginArms(previous: window, user: window, enrolled: nil, autoLogin: false))
    XCTAssertTrue(Policy.loginArms(previous: window, user: owner, enrolled: 501, autoLogin: false))
  }

  // A console read that failed is no login window: it changes nothing and arms nothing.
  func testAFailedConsoleReadNeverArms() {
    XCTAssertEqual(Console(name: "loginwindow", uid: 0), .loginWindow)
    XCTAssertEqual(Console(name: "someone", uid: 501), .user(501))
    XCTAssertEqual(Console(name: nil, uid: 0), .unavailable)
    XCTAssertEqual(Console(name: nil, uid: 501), .unavailable)
    XCTAssertEqual(Console(name: "root", uid: 0), .unavailable)
    XCTAssertNil(Console.unavailable.uid)
    XCTAssertNil(Console.loginWindow.uid)
    // What glanced's tick() does with each read: `console` is the last one that answered.
    func arms(start: Console, reads: [Console]) -> Bool {
      var console = start, armed = false
      for read in reads {
        let seen = console.after(read)
        if seen != console, Policy.loginArms(previous: console, user: seen, enrolled: 501, autoLogin: false) { armed = true }
        console = seen
      }
      return armed
    }
    XCTAssertFalse(arms(start: .user(501), reads: [.unavailable, .user(501)]))   // owner, failed read, owner
    XCTAssertFalse(arms(start: .unavailable, reads: [.user(501)]))               // failed at start, then the owner
    XCTAssertFalse(arms(start: .unavailable, reads: [.unavailable, .user(501)]))
    XCTAssertTrue(arms(start: .loginWindow, reads: [.unavailable, .user(501)]))  // the window was seen; the gap hides nothing
    XCTAssertTrue(arms(start: .unavailable, reads: [.loginWindow, .user(501)]))
  }

  // What the outcomes of config.json's replaces allow: sealed files go only once the disk
  // agrees for good, and no scan starts while a save is owed.
  func testDiskBehindMemoryBlocksSweepAndScan() {
    var d = DiskState()
    XCTAssertTrue(d.maySweep); XCTAssertTrue(d.mayScan); XCTAssertFalse(d.pending)
    XCTAssertFalse(d.book(.failed))                    // the old manifest still names the files
    XCTAssertFalse(d.maySweep); XCTAssertFalse(d.mayScan); XCTAssertTrue(d.pending)
    XCTAssertFalse(d.book(.renamed))                   // a power cut can bring the old manifest back
    XCTAssertFalse(d.maySweep); XCTAssertTrue(d.mayScan); XCTAssertTrue(d.pending)
    XCTAssertFalse(d.book(.failed))                    // the retry failed: both are owed
    XCTAssertTrue(d.unsynced); XCTAssertTrue(d.dirty); XCTAssertFalse(d.maySweep); XCTAssertFalse(d.mayScan)
    XCTAssertTrue(d.book(.durable))
    XCTAssertTrue(d.maySweep); XCTAssertTrue(d.mayScan); XCTAssertFalse(d.pending)
  }

  func testOnlyLockedToUnlockedCounts() {
    var t = SessionTracker()
    XCTAssertEqual(t.sample(locked: false, mono: 0), .none)   // first sample: nothing was seen changing
    XCTAssertEqual(t.sample(locked: false, mono: 1), .none)   // a screen that was not locked resets nothing
    var u = SessionTracker()
    XCTAssertEqual(u.sample(locked: true, mono: 0), .startedLocked)
    XCTAssertEqual(u.sample(locked: false, mono: 1), .unlockedByOther)
  }

  func testStalePasswordPath() {
    var t = SessionTracker()
    _ = t.sample(locked: true, mono: 0)
    XCTAssertFalse(t.entryFailed(mono: 5))                    // nothing was entered
    t.returnPosted(mono: 10)
    _ = t.sample(locked: true, mono: 11.9)
    XCTAssertFalse(t.entryFailed(mono: 11.9))                 // still inside the 2 seconds
    _ = t.sample(locked: true, mono: 12.1)
    XCTAssertTrue(t.entryFailed(mono: 12.1))                  // still locked: the stored password is stale
    XCTAssertFalse(t.entryFailed(mono: 13))                   // reported once, no retry
    XCTAssertEqual(t.sample(locked: false, mono: 14), .unlockedUnattributed)   // after Glance's Return: nobody's
  }

  func testScanNeedsThreeSecondsLockedThenInput() {
    var t = SessionTracker()
    XCTAssertFalse(t.mayScan(idle: 0, mono: 100))             // lock state unknown
    _ = t.sample(locked: false, mono: 100)
    XCTAssertFalse(t.mayScan(idle: 0, mono: 100))             // not locked
    _ = t.sample(locked: true, mono: 100)
    XCTAssertFalse(t.mayScan(idle: 0, mono: 102.9))           // locked for under 3 seconds
    XCTAssertFalse(t.mayScan(idle: 5, mono: 104))             // the last input was the lock itself
    XCTAssertFalse(t.mayScan(idle: 1.5, mono: 104))           // input at 102.5, before the 3 seconds were up
    XCTAssertTrue(t.mayScan(idle: 0.2, mono: 104))
  }

  func testCooldownAndFreshInputPerWindow() {
    var t = SessionTracker()
    _ = t.sample(locked: true, mono: 100)
    t.windowClosed(mono: 110)
    XCTAssertFalse(t.mayScan(idle: 0.1, mono: 114.9))         // under 5 seconds since the window closed
    XCTAssertFalse(t.mayScan(idle: 6, mono: 115.5))           // 5 seconds on, but no input since it closed
    XCTAssertTrue(t.mayScan(idle: 0.1, mono: 115.5))
    t.returnPosted(mono: 116)
    XCTAssertFalse(t.mayScan(idle: 0.1, mono: 130))           // an entry is still being judged
  }
}

final class LimiterTests: XCTestCase {
  func testFiveTriesThenFiveMinutes() {
    var l = Limiter()
    for i in 0..<5 { XCTAssertTrue(l.begin(boot: boot, mono: Double(i), wall: t0), "try \(i + 1)") }
    XCTAssertFalse(l.begin(boot: boot, mono: 5, wall: t0))
    XCTAssertEqual(l.retryAfter(boot: boot, mono: 5, wall: t0), 299, accuracy: 0.001)
    XCTAssertFalse(l.begin(boot: boot, mono: 303.9, wall: t0))
    XCTAssertTrue(l.begin(boot: boot, mono: 304, wall: t0))
    XCTAssertEqual(l.attempts, 1)                             // five new tries after the pause
  }

  // A wipe keeps the stored limiter. When config.json could not be used the count is unknown:
  // the full pause is owed, and no sealed file name on disk is handed out again.
  func testWipeNeverHandsOutNewTries() {
    var old = Config()
    old.policy = armed(); old.enrolled = enrolled
    old.files.next = 4; old.files.templates = 3; old.files.password = 2
    for _ in 0..<3 { XCTAssertTrue(old.limiter.begin(boot: boot, mono: 1, wall: t0)) }
    let kept = Commit.wiped(old, fault: false, names: [], boot: boot, mono: 50, wall: t0)
    XCTAssertEqual(kept.limiter, old.limiter)
    XCTAssertEqual(kept.files.next, 4)
    XCTAssertNil(kept.enrolled); XCTAssertNil(kept.files.templates); XCTAssertNil(kept.files.password)
    XCTAssertEqual(kept.policy, PolicyState())
    // The fault case: glanced runs on an empty Config, whose limiter is a fresh one.
    let names = ["config.json", "key.blob", Tuning.templatesPrefix + "7.bin", Tuning.passwordPrefix + "12.bin", Tuning.passwordPrefix + "x.bin"]
    var wiped = Commit.wiped(Config(), fault: true, names: names, boot: boot, mono: 50, wall: t0)
    XCTAssertEqual(wiped.limiter.attempts, Tuning.limiterTries)
    XCTAssertEqual(wiped.limiter.retryAfter(boot: boot, mono: 50, wall: t0), Tuning.limiterPause)
    XCTAssertFalse(wiped.limiter.begin(boot: boot, mono: 50 + Tuning.limiterPause - 1, wall: t0))
    XCTAssertTrue(wiped.limiter.begin(boot: boot, mono: 50 + Tuning.limiterPause, wall: t0))
    XCTAssertEqual(wiped.files.next, 13)                      // above every name on disk
    XCTAssertEqual(Commit.wiped(old, fault: false, names: names, boot: boot, mono: 50, wall: t0).files.next, 13)
  }

  func testSuccessClearsTheCount() {
    var l = Limiter()
    for i in 0..<4 { XCTAssertTrue(l.begin(boot: boot, mono: Double(i), wall: t0)) }
    l.succeeded()
    for i in 0..<5 { XCTAssertTrue(l.begin(boot: boot, mono: Double(i), wall: t0)) }
    XCTAssertFalse(l.begin(boot: boot, mono: 9, wall: t0))
  }

  func testPersistsAcrossDaemonRestart() throws {
    var config = Config()
    for i in 0..<5 { _ = config.limiter.begin(boot: boot, mono: Double(i), wall: t0) }
    var back = try Config.decode(config.encoded())
    XCTAssertEqual(back.limiter, config.limiter)
    XCTAssertFalse(back.limiter.begin(boot: boot, mono: 100, wall: t0.addingTimeInterval(96)))
  }

  func testWallClockChangesDoNotShortenThePause() {
    var l = Limiter()
    for _ in 0..<5 { _ = l.begin(boot: boot, mono: 0, wall: t0) }
    // Same boot, wall clock pushed a day forward: the monotonic clock still says 10 seconds.
    XCTAssertFalse(l.begin(boot: boot, mono: 10, wall: t0.addingTimeInterval(86400)))
    XCTAssertEqual(l.retryAfter(boot: boot, mono: 10, wall: t0.addingTimeInterval(86400)), 290, accuracy: 0.001)
  }

  func testRebootKeepsThePause() {
    var l = Limiter()
    for _ in 0..<5 { _ = l.begin(boot: boot, mono: 1000, wall: t0) }
    // New boot, monotonic clock restarted at 3, wall clock 60 seconds on.
    XCTAssertEqual(l.retryAfter(boot: "BOOT-B", mono: 3, wall: t0.addingTimeInterval(60)), 240, accuracy: 0.001)
    l.rebase(boot: "BOOT-B", mono: 3, wall: t0.addingTimeInterval(60))
    XCTAssertEqual(l.retryAfter(boot: "BOOT-B", mono: 13, wall: t0), 230, accuracy: 0.001)   // wall clock no longer matters
    // Wall clock set back across the reboot: the whole pause is owed, and it does end.
    var m = Limiter()
    for _ in 0..<5 { _ = m.begin(boot: boot, mono: 1000, wall: t0) }
    m.rebase(boot: "BOOT-B", mono: 3, wall: t0.addingTimeInterval(-3600))
    XCTAssertEqual(m.retryAfter(boot: "BOOT-B", mono: 3, wall: t0.addingTimeInterval(-3600)), 300, accuracy: 0.001)
    XCTAssertTrue(m.begin(boot: "BOOT-B", mono: 303, wall: t0.addingTimeInterval(-3300)))
  }
}

final class ConnectionRulesTests: XCTestCase {
  func testAuthenticationExpiresAndIsPerConnection() {
    var r = ConnectionRules()
    XCTAssertFalse(r.isAuthenticated(1, mono: 0))
    r.authenticated(1, mono: 100)
    XCTAssertFalse(r.isAuthenticated(2, mono: 101))           // another connection gains nothing
    XCTAssertTrue(r.isAuthenticated(1, mono: 399.9))
    XCTAssertFalse(r.isAuthenticated(1, mono: 400))           // 5 minutes, checked when the call executes
  }

  func testAuthenticationEndsOnLockAndOnDrop() {
    var r = ConnectionRules()
    r.authenticated(1, mono: 0); r.authenticated(2, mono: 0)
    XCTAssertFalse(r.dropped(1))
    XCTAssertFalse(r.isAuthenticated(1, mono: 1))
    XCTAssertTrue(r.isAuthenticated(2, mono: 1))
    r.endAllAuthentication()                                  // session locked or console user changed
    XCTAssertFalse(r.isAuthenticated(2, mono: 1))
  }

  func testEnrollmentBelongsToItsConnection() {
    var r = ConnectionRules()
    XCTAssertEqual(r.beginEnrollment(1, mono: 0), .notAuthenticated)
    r.authenticated(1, mono: 0); r.authenticated(2, mono: 0)
    XCTAssertEqual(r.beginEnrollment(1, mono: 301), .notAuthenticated)   // authentication ran out
    XCTAssertEqual(r.beginEnrollment(1, mono: 1), .none)
    XCTAssertEqual(r.beginEnrollment(2, mono: 1), .busy)
    XCTAssertFalse(r.cancelEnrollment(2))                     // not the owner: a no-op
    XCTAssertEqual(r.enrollmentOwner, 1)
    XCTAssertFalse(r.dropped(2))
    XCTAssertEqual(r.enrollmentOwner, 1)
    XCTAssertTrue(r.dropped(1))                               // the owner's connection dropped: cancelled
    XCTAssertNil(r.enrollmentOwner)
    r.authenticated(2, mono: 2)                               // its drop above ended its authentication
    XCTAssertEqual(r.beginEnrollment(2, mono: 2), .none)
    XCTAssertTrue(r.cancelEnrollment(2))
  }
}

final class ClientCheckTests: XCTestCase {
  let leaf = "0123456789abcdef0123456789abcdef01234567"

  func testRequirementText() {
    XCTAssertEqual(ClientCheck.requirement(leafHash: leaf.uppercased()),
                   "identifier \"app.glanceunlock.glance\" and certificate leaf = H\"\(leaf)\"")
    XCTAssertNil(ClientCheck.requirement(leafHash: ""))
    XCTAssertNil(ClientCheck.requirement(leafHash: String(leaf.dropLast())))
    XCTAssertNil(ClientCheck.requirement(leafHash: String(leaf.dropLast(12)) + "\" or anchor"))   // 40 characters, not hex
    XCTAssertNil(ClientCheck.requirement(leafHash: String(leaf.dropLast()) + "g"))
  }

  func testUidRule() {
    XCTAssertFalse(ClientCheck.uidAllowed(peer: 502, enrolled: 501, console: 502))   // the enrolled user only
    XCTAssertFalse(ClientCheck.uidAllowed(peer: 502, enrolled: nil, console: 501))   // before enrolment: the console user only
    XCTAssertFalse(ClientCheck.uidAllowed(peer: 501, enrolled: nil, console: nil))   // nobody at the console
    XCTAssertFalse(ClientCheck.uidAllowed(peer: 0, enrolled: 0, console: 0))         // root is never a client
    XCTAssertTrue(ClientCheck.uidAllowed(peer: 501, enrolled: 501, console: 502))
    XCTAssertTrue(ClientCheck.uidAllowed(peer: 501, enrolled: nil, console: 501))
  }

  // As far as this goes without a signed build: the real Security check, against real processes.
  func testCodeRequirementAgainstRunningProcesses() throws {
    let me = getpid()
    let client = try XCTUnwrap(ClientCheck.requirement(leafHash: leaf))
    XCTAssertFalse(System.process(me, satisfies: client))                       // this test runner is not the app
    XCTAssertFalse(System.process(me, satisfies: Tuning.loginwindowRequirement))
    XCTAssertFalse(System.process(me, satisfies: "this is not a requirement"))
    XCTAssertFalse(System.process(-1, satisfies: "anchor apple"))
    // The positive case needs loginwindow running as this user: true on the Mac's desktop session.
    let out = Pipe(), p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
    p.arguments = ["-x", "-u", "\(getuid())", "loginwindow"]
    p.standardOutput = out
    try p.run(); p.waitUntilExit()
    let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    guard let pid = Int32(text.split(separator: "\n").first ?? "") else { throw XCTSkip("no loginwindow owned by this user") }
    XCTAssertFalse(System.process(pid, satisfies: client))
    // Not root: the kernel hands out no audit token for loginwindow, so there is no answer at
    // all. The positive case for loginwindow is on the install checklist.
    if System.auditToken(pid) == nil { XCTAssertFalse(System.process(pid, satisfies: Tuning.loginwindowRequirement)) }
    else { XCTAssertTrue(System.process(pid, satisfies: Tuning.loginwindowRequirement)) }
  }

  func testNoAuditTokenMeansNoIdentity() throws {
    // A process that does satisfy its requirement: /bin/sleep is Apple's.
    let child = try XCTUnwrap(Child.spawn(["/bin/sleep", "60"]))
    defer { child.terminate(); close(child.output) }
    let token = try XCTUnwrap(System.verified(child.pid, satisfies: "anchor apple"))
    XCTAssertEqual(System.auditToken(child.pid), token)
    // The same process and requirement, but no token: refused. Never looked up by pid.
    XCTAssertNil(System.verified(child.pid, satisfies: "anchor apple", token: { _ in nil }))
    // Between two posting stages the token has to be there and be the same one.
    XCTAssertFalse(Posting.sameProcess(token, nil))
    XCTAssertFalse(Posting.sameProcess(token, System.auditToken(getpid())))   // another process
    XCTAssertTrue(Posting.sameProcess(token, System.verified(child.pid, satisfies: "anchor apple")))
  }
}
