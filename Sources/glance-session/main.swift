// glance-session: root, inside the enrolled user's login session, child of glanced.
// stdout: one HelperSample line per interval (lock state, HID idle time, displays).
// stdin: password entries from glanced ('P', two length bytes, the bytes); each is answered with
// one HelperReply line. Nothing else comes in or goes out: no arguments but the uid, no
// environment, no files. From the first typing prototype; see "Entering the password" in
// docs/security-design.md.
import ApplicationServices
import Carbon.HIToolbox
import Foundation
import GlanceCore

guard CommandLine.arguments.count == 2, let enrolledUID = UInt32(CommandLine.arguments[1]), enrolledUID != 0 else { exit(64) }
signal(SIGPIPE, SIG_IGN)

func emit(_ line: String) {
  let bytes = Array((line + "\n").utf8)
  var off = 0
  while off < bytes.count {
    let n = bytes.withUnsafeBytes { write(1, $0.baseAddress! + off, bytes.count - off) }
    if n <= 0 { if n < 0 && errno == EINTR { continue }; exit(0) }   // glanced is gone
    off += n
  }
}

/// Reads exactly `count` bytes from stdin. False on EOF or error.
func readFull(_ buf: UnsafeMutableRawBufferPointer, _ count: Int) -> Bool {
  var off = 0
  while off < count {
    let n = read(0, buf.baseAddress! + off, count - off)
    if n < 0 && errno == EINTR { continue }
    if n <= 0 { return false }
    off += n
  }
  return true
}

/// The process that owns secure input, verified as loginwindow by its audit token.
struct Target: Equatable { var pid: pid_t, token: Data }

/// The process behind `pid` is still the one `target` was verified as, and still loginwindow.
func stillLoginwindow(_ target: Target) -> Bool {
  System.session()?.secureInputPID == target.pid
    && Posting.sameProcess(target.token, System.verified(target.pid, satisfies: Tuning.loginwindowRequirement))
}

/// Everything that must hold at the instant a key event is posted. No audit token for the
/// secure-input owner means no answer and no event.
func checkLockScreen() -> Result<Target, HelperReply.Outcome> {
  guard let s = System.session(), s.locked else { return .failure(.notLocked) }
  guard s.onConsole, s.uid == enrolledUID else { return .failure(.notConsole) }
  guard IsSecureEventInputEnabled(), let pid = s.secureInputPID else { return .failure(.noSecureInput) }
  guard let token = System.verified(pid, satisfies: Tuning.loginwindowRequirement) else { return .failure(.notLoginwindow) }
  guard System.hidIdle() >= Tuning.hidQuiet else { return .failure(.notQuiet) }
  guard System.userIsActive() else { return .failure(.darkWake) }
  // An unreadable flag (another macOS) blocks nothing: Glance then behaves as before it was read.
  guard System.lockPanelShowing() ?? true else { return .failure(.panelHidden) }
  return .success(Target(pid: pid, token: token))
}

// Events go to loginwindow's pid and nowhere else. Never CGEventPost at the HID tap: that
// delivers to whichever app has focus. The post itself is addressed by pid, not by audit token:
// the whole check runs before each stage (the clear, a chunk, Return) and the token is compared
// again before every single event. What stays open is the instant between that and the post.
/// False: an event was not posted, because it could not be made or the target is no longer
/// the verified loginwindow.
@discardableResult
func key(_ code: CGKeyCode, flags: CGEventFlags = [], to target: Target) -> Bool {
  for down in [true, false] {
    guard let e = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down) else { return false }
    e.flags = flags
    guard stillLoginwindow(target) else { return false }
    e.postToPid(target.pid)
    usleep(30_000)
  }
  return true
}

func type(_ units: UnsafeBufferPointer<UniChar>, to target: Target) -> Bool {
  for down in [true, false] {
    guard let e = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: down) else { return false }
    e.flags = []
    e.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units.baseAddress)
    guard stillLoginwindow(target) else { return false }
    e.postToPid(target.pid)
  }
  return true
}

/// Takes typed password units back out of the field. A lowered panel eats the key that wakes it, so
/// a Delete goes first to raise it (losing it costs nothing), then Cmd-A and Delete once it is up.
/// Still down after hidQuietWait: they are posted anyway, a clear that may be eaten beats none.
/// False: loginwindow no longer holds secure input, so there is no field to clear.
@discardableResult
func clearField(_ target: Target) -> Bool {
  if System.lockPanelShowing() == false {
    guard key(CGKeyCode(kVK_Delete), to: target) else { return false }
    let deadline = System.mono() + Tuning.hidQuietWait
    while System.lockPanelShowing() == false, System.mono() < deadline {
      guard stillLoginwindow(target) else { return false }
      usleep(50_000)
    }
  }
  return key(CGKeyCode(kVK_ANSI_A), flags: .maskCommand, to: target) && key(CGKeyCode(kVK_Delete), to: target)
}

/// Clears the field, posts the password and Return. `units` is zeroed by the caller.
func enter(_ units: UnsafeBufferPointer<UniChar>) -> HelperReply.Outcome {
  // The scan started on input activity, so wait a moment for the 500 ms of quiet.
  let deadline = System.mono() + Tuning.hidQuietWait
  let target: Target
  while true {
    switch checkLockScreen() {
    case .success(let t): target = t
    // A lowered panel comes back when the owner touches a key or the mouse; nothing is posted
    // to wake it, because a key that wakes it is eaten.
    case .failure(let why) where (why == .notQuiet || why == .panelHidden) && System.mono() < deadline: usleep(50_000); continue
    case .failure(let why): return why
    }
    break
  }
  // checkLockScreen just saw the panel up, so this clear posts at once: nothing the owner types
  // after it is wiped, and no second wait budget starts.
  guard key(CGKeyCode(kVK_ANSI_A), flags: .maskCommand, to: target), key(CGKeyCode(kVK_Delete), to: target) else { return .notLoginwindow }
  var off = 0
  while off < units.count {
    var n = min(Tuning.keyEventUnits, units.count - off)
    // Never split a surrogate pair across two events.
    if off + n < units.count, UTF16.isLeadSurrogate(units[off + n - 1]), n > 1 { n -= 1 }
    switch checkLockScreen() {
    case .success(let t) where t == target: break
    case .success:
      if off > 0 { clearField(target) }
      return .notLoginwindow
    case .failure(let why):
      // Part of the password may sit in the field. Take it out again if loginwindow still owns it.
      if off > 0 { clearField(target) }
      return why
    }
    // A chunk that did not go in whole: take out what did, if loginwindow is still there.
    guard type(UnsafeBufferPointer(rebasing: units[off..<off + n]), to: target) else { clearField(target); return .notLoginwindow }
    off += n
  }
  switch checkLockScreen() {
  case .success(let t) where t == target: break
  case .success:
    clearField(target)
    return .notLoginwindow
  case .failure(let why):
    clearField(target)
    return why
  }
  guard key(CGKeyCode(kVK_Return), to: target) else { clearField(target); return .notLoginwindow }
  return .posted
}

/// Reads one password entry from stdin, enters it, answers. nil when glanced closed the pipe.
func handleEntry() -> HelperReply.Outcome? {
  var head = [UInt8](repeating: 0, count: 3)
  guard head.withUnsafeMutableBytes({ readFull($0, 3) }) else { return nil }
  let count = Int(head[1]) << 8 | Int(head[2])
  guard head[0] == UInt8(ascii: "P"), count > 0, count <= GlanceXPC.maxPasswordBytes else { return nil }
  let bytes = UnsafeMutableRawBufferPointer.allocate(byteCount: count, alignment: 1)
  let units = UnsafeMutableBufferPointer<UniChar>.allocate(capacity: count)   // UTF-16 never needs more units than UTF-8 bytes
  units.initialize(repeating: 0)
  defer {
    memset_s(bytes.baseAddress, count, 0, count)
    memset_s(units.baseAddress, count * MemoryLayout<UniChar>.size, 0, count * MemoryLayout<UniChar>.size)
    bytes.deallocate(); units.deallocate()
  }
  guard readFull(bytes, count) else { return nil }
  var used = 0, valid = true
  var utf8 = UTF8(), it = bytes.makeIterator()
  decode: while true {
    switch utf8.decode(&it) {
    case .scalarValue(let s): UTF16.encode(s) { units[used] = $0; used += 1 }
    case .emptyInput: break decode
    case .error: valid = false; break decode
    }
  }
  let outcome = valid && used > 0 ? enter(UnsafeBufferPointer(rebasing: units[0..<used])) : .badInput
  emit(HelperReply(mono: System.mono(), outcome: outcome).line)
  return outcome
}

// After Return the lock state is sampled finely, so the 2-second attribution window is
// measured to 50 ms and not to a quarter second.
var fastUntil = 0.0
while true {
  // Outside a login session there is nothing to report; glanced starts a new helper later.
  guard let s = System.session() else { exit(1) }
  let now = System.mono()
  emit(HelperSample(mono: now, locked: s.locked, onConsole: s.onConsole, uid: s.uid, idle: System.hidIdle(),
                    displays: System.displays()).line)
  var fd = pollfd(fd: 0, events: Int16(POLLIN), revents: 0)
  let interval = now < fastUntil ? Tuning.sampleIntervalAfterReturn : Tuning.sampleInterval
  if poll(&fd, 1, Int32(interval * 1000)) > 0 {
    guard let outcome = handleEntry() else { exit(0) }
    if outcome == .posted { fastUntil = System.mono() + Tuning.unlockAttribution + 1 }
  }
}
