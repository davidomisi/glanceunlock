// The rules in "When a scan may start" (docs/security-design.md), as values and pure functions.
// glanced feeds them facts (helper samples, desk readings, clocks); nothing here touches the system.
// Two clocks: `now: Date` for what is persisted across boots (the 48 hours), `mono` (seconds,
// System.mono()) for the short windows.
import Foundation

public struct DisplayID: Codable, Hashable, Sendable {
  public var vendor: UInt32, model: UInt32, serial: UInt32
  public init(vendor: UInt32, model: UInt32, serial: UInt32) { self.vendor = vendor; self.model = model; self.serial = serial }
}

public struct CameraID: Codable, Hashable, Sendable {
  public var serial: String, location: UInt32
  public init(serial: String, location: UInt32) { self.serial = serial; self.location = location }
}

/// A Brio on the bus right now. `entry` is its IORegistry entry ID, new on every enumeration.
public struct CameraSighting: Equatable, Sendable {
  public var id: CameraID, entry: UInt64
  public init(id: CameraID, entry: UInt64) { self.id = id; self.entry = entry }
}

/// The lid: a Mac without one (mini, Studio, iMac), closed, or open.
public enum Lid: String, Codable, Sendable {
  case absent, closed, open

  /// From AppleClamshellState in a property list that was read: no such property is a Mac
  /// without a lid, and anything but a boolean is a failed read (nil), not a missing lid.
  public init?(property: Any?) {
    guard let property else { self = .absent; return }
    guard let closed = property as? Bool else { return nil }
    self = closed ? .closed : .open
  }
}

/// What enrolment recorded: the desk as it was at that moment. `displays` may be empty.
public struct Enrolled: Codable, Equatable, Sendable {
  public var uid: UInt32, camera: CameraID, displays: [DisplayID], lid: Lid
  public init(uid: UInt32, camera: CameraID, displays: [DisplayID], lid: Lid) {
    self.uid = uid; self.camera = camera; self.displays = displays; self.lid = lid
  }

  /// An enrolment written before the lid was recorded could only be made with the lid closed,
  /// and keeps that meaning.
  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    uid = try c.decode(UInt32.self, forKey: .uid)
    camera = try c.decode(CameraID.self, forKey: .camera)
    displays = try c.decode([DisplayID].self, forKey: .displays)
    lid = try c.decodeIfPresent(Lid.self, forKey: .lid) ?? .closed
  }
}

public struct Desk: Equatable, Sendable {
  /// `lid` nil: it could not be read. That is not a closed lid, and nothing to enrol.
  public var lid: Lid?, displays: [DisplayID], cameras: [CameraSighting]
  public init(lid: Lid?, displays: [DisplayID], cameras: [CameraSighting]) {
    self.lid = lid; self.displays = displays; self.cameras = cameras
  }
}

/// The persisted part of the rules.
public struct PolicyState: Codable, Equatable, Sendable {
  public var enabled = false
  public var passwordStale = false
  /// The boot (kern.bootsessionuuid) in which a non-Glance unlock was last seen. Armed only while
  /// it equals the running boot, so a daemon restart keeps the state and a reboot clears it.
  public var armedBoot: String?
  public var cameraDisarmed = false
  public var failures = 0
  public var lastPasswordUnlock: Date?
  public var lastUnlock: Date?          // the last unlock Glance performed
  public init() {}

  /// A locked-to-unlocked transition Glance did not perform: password or Touch ID.
  public mutating func passwordUnlocked(now: Date, boot: String) {
    armedBoot = boot; cameraDisarmed = false; failures = 0
    lastPasswordUnlock = now
  }

  /// Glance's own unlock ends a run of failures and leaves the 48 hours alone.
  public mutating func glanceUnlocked(now: Date) { failures = 0; lastUnlock = now }

  /// A scan that did not end in Glance's unlock. It counts as a failure whenever it saw a face,
  /// however it ended: no match, not live, a refusal, a camera error, a cancel, the window
  /// running out. The one exemption is a locked-to-unlocked transition during the scan that
  /// Glance did not perform: the owner typed the password. No face at all is not counted.
  public mutating func scanEnded(sawFace: Bool, unlockedByHand: Bool) {
    if sawFace && !unlockedByHand { failures += 1 }
  }

  /// The scan-end funnel's bookkeeping. Glance's unlock ends the run of failures; every other
  /// result goes through scanEnded, and a stale result marks the stored password as well.
  mutating func ended(_ result: UnlockEvent.Result, sawFace: Bool, unlockedByHand: Bool, now: Date) {
    if result == .unlocked { glanceUnlocked(now: now); return }
    if result == .stalePassword { passwordStale = true }
    scanEnded(sawFace: sawFace, unlockedByHand: unlockedByHand)
  }

  public func passwordRequiredAt(boot: String) -> Date? {
    guard armedBoot == boot, let last = lastPasswordUnlock else { return nil }
    return last.addingTimeInterval(Tuning.passwordAge)
  }
}

public enum Policy {
  /// The one rule that blocks a scan, or .none. Order: what the owner has to fix first comes first.
  public static func block(state: PolicyState, faceEnrolled: Bool, passwordStored: Bool, enrolled: Enrolled?,
                           desk: Desk, boot: String, now: Date) -> GlanceBlock {
    if !state.enabled { return .disabled }
    guard faceEnrolled, let enrolled else { return .noFace }
    if !passwordStored { return .noPassword }
    if state.passwordStale { return .stalePassword }
    guard state.armedBoot == boot, let last = state.lastPasswordUnlock else { return .notArmed }
    if state.cameraDisarmed { return .cameraChanged }
    if state.failures >= Tuning.maxFailures { return .tooManyFailures }
    // A clock set back past the last unlock proves nothing about its age: treat it as expired.
    let age = now.timeIntervalSince(last)
    if age < 0 || age >= Tuning.passwordAge { return .passwordAge }
    return deskBlock(desk, enrolled: enrolled)
  }

  /// The desk as enrolled: the lid closed if it was closed then (a Mac without a lid, or one
  /// enrolled with the lid open, has no lid rule), every enrolled display present in any order,
  /// exactly one Brio and it is the enrolled one on the enrolled port.
  public static func deskBlock(_ desk: Desk, enrolled: Enrolled) -> GlanceBlock {
    if enrolled.lid == .closed && desk.lid != .closed { return .lidOpen }
    var present = desk.displays
    for d in enrolled.displays {
      guard let i = present.firstIndex(of: d) else { return .displayMissing }
      present.remove(at: i)
    }
    if desk.cameras.isEmpty { return .cameraMissing }
    // Two Brios: the capture core opens whichever comes first, so neither is trusted.
    if desk.cameras.count != 1 || desk.cameras[0].id != enrolled.camera { return .cameraChanged }
    return .none
  }

  /// A Brio came onto or went off the bus (IOKit notification). True: disarm. Only a detach
  /// disarms, and only while the session is locked; `locked` nil is a session whose state is
  /// unknown and is treated as locked. `ownCapture`: Glance's own capture is running or closed
  /// less than cameraSettle ago; `events` counts the events in that window, attaches too, and
  /// takes this one in. Only `allowed` re-enumerations are Glance's own. `rule` false: nothing
  /// disarms.
  public static func cameraEventDisarms(detach: Bool, locked: Bool?, ownCapture: Bool, events: inout Int,
                                        allowed: Int = Tuning.cameraEventsPerCapture,
                                        rule: Bool = Tuning.cameraDetachRule) -> Bool {
    if ownCapture { events += 1 }
    guard rule, detach, locked != false else { return false }
    return !(ownCapture && events <= allowed)
  }

  /// A scan's camera failed with libusb error `code`. True: disarm. `reading`: the stream had
  /// started and the frames stopped coming, which is what a cable pulled mid-scan looks like,
  /// and its detach would otherwise pass as one of the capture's own. A camera that would not
  /// open or start (still settling after a redock, claimed by someone else) does not disarm:
  /// without a camera nothing unlocks anyway. Nor does glanced's own ircap_cancel at shutdown.
  public static func cameraErrorDisarms(reading: Bool, code: Int32, locked: Bool?,
                                        rule: Bool = Tuning.cameraDetachRule) -> Bool {
    rule && reading && code != -10 && locked != false   // -10: LIBUSB_ERROR_INTERRUPTED
  }

  /// The console went from `previous` to `user`. True: this is the enrolled user logging in at
  /// a login window that was seen, which takes the password, so it arms Glance and starts the
  /// 48 hours. A read that failed is no login window. With automatic login nobody typed
  /// anything. A glanced that starts with the owner already logged in sees no such change and
  /// waits for a hand unlock.
  public static func loginArms(previous: Console, user: Console, enrolled: UInt32?, autoLogin: Bool) -> Bool {
    previous == .loginWindow && user.uid != nil && user.uid == enrolled && !autoLogin
  }

  /// A scan is due and the rules allow it. Without the key this scan is skipped and the
  /// settings stay as they are: tick() loads it later. Templates that do not open with a loaded
  /// key switch Glance off.
  public enum ScanStart: Equatable, Sendable { case scan, skip, switchOff }
  public static func scanStart(keyLoaded: Bool, templatesOpened: Bool) -> ScanStart {
    !keyLoaded ? .skip : templatesOpened ? .scan : .switchOff
  }

  /// glanced started and the first sample says locked: what happened to the camera at the lock
  /// screen before is not known, a detach included. True: disarm.
  public static func startedLockedDisarms(rule: Bool = Tuning.cameraDetachRule) -> Bool { rule }

  /// The last check before the stored password is read: the rules as they stand this instant,
  /// and a session that both the tracker and the newest fresh sample call locked.
  public static func mayEnter(block: GlanceBlock, locked: Bool?, sampleLocked: Bool?) -> Bool {
    block == .none && locked == true && sampleLocked == true
  }

  /// The password went to the helper and Return is not posted: past the scan window the entry
  /// is recalled.
  public static func entryOverdue(scanStart: Double, mono: Double) -> Bool { mono - scanStart > Tuning.scanWindow }

  /// authenticate() after OpenDirectory accepted the password. The connection becomes
  /// authenticated only on .none: with a face enrolled the password has to be sealed and
  /// committed first, and config.json has to be on disk.
  public static func afterVerify(faceEnrolled: Bool, sealed: Bool, saved: Bool) -> GlanceError {
    (faceEnrolled && !sealed) || !saved ? .internalError : .none
  }
}

/// Who is at the console, from one read of SCDynamicStoreCopyConsoleUser.
public enum Console: Equatable, Sendable {
  case user(UInt32), loginWindow, unavailable

  /// Relied on: at the login window the call answers the name "loginwindow" (Apple QA1133;
  /// to be confirmed on install day). No name is a failed read or nobody at all, and uid 0
  /// under another name is root at the console: neither says a login window was seen.
  public init(name: String?, uid: UInt32) {
    self = name == "loginwindow" ? .loginWindow : name == nil || uid == 0 ? .unavailable : .user(uid)
  }

  public var uid: UInt32? { if case .user(let uid) = self { return uid }; return nil }

  /// The console after the next read: one that failed changes nothing.
  public func after(_ read: Console) -> Console { read == .unavailable ? self : read }
}

/// config.json on disk against the config in memory, from the outcomes of its replaces.
public struct DiskState: Equatable, Sendable {
  public private(set) var unsynced = false   // replaced, its directory not synced: a power cut can bring the old file back
  public private(set) var dirty = false      // a replace failed: the disk is behind memory
  public init() {}

  /// Books one replace. True: it is durable.
  public mutating func book(_ replaced: SafeFile.Replaced) -> Bool {
    dirty = replaced == .failed
    if replaced != .failed { unsynced = replaced == .renamed }
    return replaced == .durable
  }

  /// glanced's tick() writes again while this holds.
  public var pending: Bool { unsynced || dirty }
  /// Sealed files the config in memory no longer names may go only once the disk agrees for good.
  public var maySweep: Bool { !pending }
  /// No scan while the disk is behind: a failure counted now could be lost with the last one.
  public var mayScan: Bool { !dirty }
}

/// One scan from its start to its single recorded end: the funnel behind glanced's finish().
public struct ScanRecord: Sendable {
  public private(set) var open = false
  public var sawFace = false
  public var byHand = false                        // the session was unlocked by hand during this scan
  public init() {}

  public mutating func begin() { open = true; sawFace = false; byHand = false }

  /// Ends the scan and books it in `policy`, once: false when no scan is open, and then
  /// nothing is counted or logged.
  public mutating func end(_ result: UnlockEvent.Result, policy: inout PolicyState, now: Date) -> Bool {
    guard open else { return false }
    open = false
    policy.ended(result, sawFace: sawFace, unlockedByHand: byHand, now: now)
    return true
  }
}

/// Lock state over time, from the helper's samples. Not persisted.
public struct SessionTracker: Sendable {
  /// startedLocked: the first sample after glanced started says locked, so nothing is known
  /// about what happened at the lock screen before. unlockedUnattributed: an unlock that proves
  /// nothing, because Glance posted Return in this lock period and the window has passed, or
  /// because an entry was recalled; it may be Glance's Return or the owner's hand.
  public enum Event: Equatable, Sendable { case none, locked, startedLocked, unlockedByGlance, unlockedByOther, unlockedUnattributed }

  public private(set) var locked: Bool?            // nil until the first sample
  public private(set) var lockedSince: Double?
  public private(set) var returnPostedAt: Double?
  public private(set) var windowClosedAt: Double?
  public private(set) var recalledAt: Double?
  private var entered = false                      // Glance posted Return in this lock period
  public init() {}

  /// Only CGSSessionScreenIsLocked going from true to false is an unlock. It is Glance's when it
  /// comes within 2 seconds after the helper posted Return. Once Glance has posted Return in a
  /// lock period, the unlock that ends it is never a password login: a slow lock screen must
  /// not reset the failures or restart the 48 hours. That holds after a recall too, for the
  /// whole lock period and not only for recallQuarantine: the next lock period counts again.
  public mutating func sample(locked now: Bool, mono: Double) -> Event {
    let before = locked
    locked = now
    if now {
      if before != true { lockedSince = mono; return before == nil ? .startedLocked : .locked }
      return .none
    }
    lockedSince = nil
    guard before == true else { return .none }
    let posted = returnPostedAt, recalled = recalledAt, entered = entered
    returnPostedAt = nil; recalledAt = nil; self.entered = false
    if let posted, mono - posted <= Tuning.unlockAttribution { return .unlockedByGlance }
    if entered { return .unlockedUnattributed }
    if let recalled, mono - recalled <= Tuning.recallQuarantine { return .unlockedUnattributed }
    return .unlockedByOther
  }

  /// The helper was killed with an entry pending. Its Return may or may not have gone in, so an
  /// unlock in the next recallQuarantine seconds is neither Glance's nor a password unlock.
  public mutating func entryRecalled(mono: Double) { returnPostedAt = nil; recalledAt = mono }

  public mutating func returnPosted(mono: Double) { returnPostedAt = mono; entered = true }
  public mutating func windowClosed(mono: Double) { windowClosedAt = mono }

  /// Return went in more than 2 seconds ago and the session is still locked: the stored password
  /// is wrong. Reports it once.
  public mutating func entryFailed(mono: Double) -> Bool {
    guard locked == true, let posted = returnPostedAt, mono - posted > Tuning.unlockAttribution else { return false }
    returnPostedAt = nil
    return true
  }

  /// Preconditions 5 and 6: locked for 3 seconds, input activity after that point, 5 seconds
  /// since the last window closed. `idle` is the HID idle time; no key content is read.
  /// Each window also needs activity of its own: input that came before the last window closed
  /// has been spent, or one nudge of the mouse would burn all five tries on its own.
  public func mayScan(idle: Double, mono: Double) -> Bool {
    guard locked == true, let since = lockedSince, returnPostedAt == nil else { return false }
    let settled = since + Tuning.lockSettle
    let lastInput = mono - idle
    guard mono >= settled, lastInput > settled else { return false }
    if let closed = windowClosedAt {
      guard mono - closed >= Tuning.scanCooldown, lastInput > closed else { return false }
    }
    return true
  }
}
