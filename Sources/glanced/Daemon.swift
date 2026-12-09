// The one actor that owns connections, authentication, enrolment and scans
// (docs/security-design.md). Every method runs as a job from the single queue in Glanced.swift,
// in arrival order, so no call sees half-updated state and a scan and an enrolment never overlap.
// Who may call what is decided here, when the call executes.
import Foundation
import GlanceCore

actor Daemon {
  private struct Connection {
    var uid: UInt32
    var client: Client
    var password: [UInt8]?   // the one authenticate() verified, until the authentication ends
  }
  private enum Activity { case idle, scanning(Flag), enrolling(Flag) }
  private struct Enrolment { var existing: [[Float]], camera: CameraID, displays: [DisplayID], lid: Lid }

  private let boot: String
  private let post: Post
  private let capture: Capture
  private var config: Config
  private var key: EnclaveKey?
  private var rules = ConnectionRules()
  private var tracker = SessionTracker()
  private var connections: [Int: Connection] = [:]
  private var activity = Activity.idle
  private var enrolment: Enrolment?
  private var helper: Helper?
  private var helperGeneration = 0
  private var helperRetryAt = 0.0
  private var sample: HelperSample?        // the newest one from the right session
  private var console: Console             // the last read that answered; .unavailable until one does
  private var scanStart = 0.0
  private var scanBest: Float?
  private var scanFrames = ""   // the scan's judged frames, for the debug log
  private var scan = ScanRecord()          // open from a scan's start until its result is recorded
  private var entering = false             // the password went to the helper; the outcome is open
  /// Glance's own capture, for the detach rule: infinity while the camera is held (and until the
  /// clean-up at start reports back), then the moment the camera has settled after its close.
  private var ownCaptureUntil = Double.infinity
  private var captureEvents = 0            // attach and detach events in this capture window
  /// config.json was there and could not be used (.unreadable, .corrupt). Until that is over
  /// nothing is written or swept, no scan starts and authenticate() is refused.
  private var fault: ConfigLoad?
  private var disk = DiskState()           // config.json behind memory, or not synced: tick() writes again

  /// Decided once, at start: nothing is logged unless the log directory and the one above it
  /// are root's and closed to writing by anyone else (SafeFile.logDirProblem).
  private static let logs: Bool = {
    guard let problem = SafeFile.logDirProblem(Tuning.logDir) else { return true }
    FileHandle.standardError.write(Data("glanced: no logs: \(problem)\n".utf8))
    return false
  }()

  init(boot: String, post: Post, capture: Capture) {
    self.boot = boot; self.post = post; self.capture = capture
    _ = Self.logs
    let (stored, found) = Self.load(boot: boot)
    config = stored; fault = found
    if let fault { Self.note("config.json \(fault): face unlock blocked, nothing written") }
    let key = EnclaveKey.loadOrCreate()
    if key == nil { Self.note("no Secure Enclave key") }
    self.key = key
    console = System.console()
    if fault == nil { Self.sweep(config.files) }
    capture.recover(location: config.enrolled?.camera.location, post: post)
  }

  func run(_ job: Job) { job(self) }

  // MARK: State

  /// Only the generation config.json names is ever read.
  private var templatesPath: String? { config.files.templates.map { Tuning.templatesPath($0) } }
  private var passwordPath: String? { config.files.password.map { Tuning.passwordPath($0) } }
  private var faceEnrolled: Bool { config.enrolled != nil && templatesPath.map { SafeFile.exists($0) } == true }
  private var passwordStored: Bool { passwordPath.map { SafeFile.exists($0) } == true }
  private var idle: Bool { if case .idle = activity { return !entering }; return false }
  private var cameraSettled: Bool { System.mono() >= ownCaptureUntil }
  /// What is known about the lock right now: nil without a fresh sample.
  private var lockedNow: Bool? { fresh == nil ? nil : tracker.locked }

  /// The helper's newest sample, unless it is too old to speak for the session.
  private var fresh: HelperSample? { sample.flatMap { $0.isFresh(at: System.mono()) ? $0 : nil } }

  /// The desk as `sample` and the system show it. The caller reads `fresh` once and passes it,
  /// so what it checks and what is read here come from one sample.
  private func desk(_ sample: HelperSample?) -> Desk {
    Desk(lid: System.lid(), displays: sample?.displays ?? [], cameras: System.cameras())
  }

  private func block(_ desk: Desk) -> GlanceBlock {
    Policy.block(state: config.policy, faceEnrolled: faceEnrolled, passwordStored: passwordStored,
                 enrolled: config.enrolled, desk: desk, boot: boot, now: Date())
  }

  private func statusData() -> Data {
    let retry = config.limiter.retryAfter(boot: boot, mono: System.mono(), wall: Date())
    return Self.json(GlanceStatus(
      version: Tuning.version, enabled: config.policy.enabled, faceEnrolled: faceEnrolled,
      passwordStored: passwordStored, block: block(desk(fresh)),
      passwordRequiredAt: config.policy.passwordRequiredAt(boot: boot), lastUnlock: config.policy.lastUnlock,
      authRetryAfter: retry > 0 ? Date().addingTimeInterval(retry) : nil, secureEnclave: key != nil))
  }

  private static func json<T: Encodable>(_ value: T) -> Data {
    let e = JSONEncoder()
    e.dateEncodingStrategy = .iso8601
    return (try? e.encode(value)) ?? Data()
  }

  /// What is at config.json's place, and the Config to run on: the stored one, or an empty one.
  private static func load(boot: String) -> (Config, ConfigLoad?) {
    let data = SafeFile.read(Tuning.configPath)
    let found = ConfigLoad(present: SafeFile.present(Tuning.configPath), data: data)
    var config = Config()
    if case .loaded(let stored) = found { config = stored }
    config.limiter.rebase(boot: boot, mono: System.mono(), wall: Date())
    switch found {
    case .unreadable, .corrupt: return (config, found)
    case .fresh, .loaded: return (config, nil)
    }
  }

  private static func store(_ config: Config) -> SafeFile.Replaced {
    guard let data = try? config.encoded() else { return .failed }
    return SafeFile.replace(Tuning.configPath, data, mode: 0o600)
  }

  /// Books a replace of config.json. True: it is durable.
  private func landed(_ replaced: SafeFile.Replaced) -> Bool {
    if replaced == .renamed, !disk.unsynced { Self.note("config.json replaced, its directory not synced") }
    return disk.book(replaced)
  }

  private func save() -> Bool { fault == nil && landed(Self.store(config)) }

  /// Commit.sealed on the live config. True: the new generation is the one in force.
  private func commit(templates: Data?, password: Data?, enrolled: Enrolled? = nil) -> Bool {
    let replaced = Commit.sealed(&config, templates: templates, password: password, enrolled: enrolled,
                                 write: Self.writeSealed, save: Self.store)
    if replaced != .failed { _ = landed(replaced) }   // failed: memory did not move either, nothing is behind
    return replaced != .failed
  }

  /// After a commit: the generations out of force go, or what a failed commit wrote. Not while
  /// config.json on disk still names them or a power cut could bring that file back
  /// (DiskState.maySweep); tick() sweeps then. False: something that may go could not be removed.
  @discardableResult
  private func sweepOld() -> Bool { !disk.maySweep || Self.sweep(config.files) }

  private static func writeSealed(_ path: String, _ data: Data) -> Bool { SafeFile.writeAtomic(path, data, mode: 0o600) }

  /// Removes the sealed files no committed generation names. False: one could not be removed.
  @discardableResult
  private static func sweep(_ files: Generations) -> Bool {
    let names = (try? FileManager.default.contentsOfDirectory(atPath: Tuning.stateDir)) ?? []
    var gone = true
    for name in Commit.leftovers(names, files: files) where unlink(Tuning.stateDir + "/" + name) != 0 && errno != ENOENT { gone = false }
    return gone
  }

  /// Persists and tells every connected app. False: config.json could not be written.
  /// The status sent is what glanced acts on now, saved or not: an unsaved change is retried
  /// every second, no scan starts until it lands, and the caller's own reply says it failed.
  @discardableResult
  private func changed() -> Bool {
    let saved = save()
    if !saved { Self.note("config.json not written") }
    let status = statusData()
    for id in connections.keys where allowed(id) { connections[id]?.client.proxy?.statusChanged(status) }
    return saved
  }

  /// debug.log, root only. Never a password, a frame or an embedding.
  private static func note(_ text: String) {
    guard logs else { return }
    SafeFile.append(Tuning.debugLog, line: "\(Date().formatted(.iso8601)) # \(text)", mode: 0o600)
  }

  /// The one way a scan ends, once per scan (ScanRecord.end books it: a failure when it saw a
  /// face and did not unlock). That is on disk before anything else happens, then one line goes
  /// to each log. unlock.log, readable by anyone, gets the coarse result; the exact one and the
  /// score go to the root-only log.
  /// Both logs rotate to <name>.1 at Tuning.logRotateBytes (SafeFile.append).
  /// Known limit: history() reads debug.log only, so right after a rotation it is short. Read the
  /// .1 as well if that ever matters.
  private func finish(_ result: UnlockEvent.Result, note: String = "") {
    guard scan.end(result, policy: &config.policy, now: Date()) else { return }
    changed()
    guard Self.logs else { return }
    let event = UnlockEvent(at: Date(), result: result, milliseconds: max(0, Int((System.mono() - scanStart) * 1000)))
    SafeFile.append(Tuning.unlockLog, line: LogLine.unlock(event), mode: 0o644)
    let frames = scanFrames.isEmpty ? "" : "frames lit/unlit~eyes " + scanFrames
    SafeFile.append(Tuning.debugLog, line: LogLine.debug(event, bestScore: scanBest, note: [note, frames].filter { !$0.isEmpty }.joined(separator: " ")), mode: 0o600)
  }

  // MARK: Connections

  /// The client check's second half: the peer is the enrolled user, or the console user before
  /// the first enrolment. The signature was checked by the listener.
  private func allowed(_ id: Int) -> Bool {
    guard let c = connections[id] else { return false }
    return ClientCheck.uidAllowed(peer: c.uid, enrolled: config.enrolled?.uid, console: System.consoleUID())
  }

  func connected(_ id: Int, uid: UInt32, client: Client) {
    connections[id] = Connection(uid: uid, client: client)
  }

  func dropped(_ id: Int) {
    forget(id)
    if rules.dropped(id) { stopCapture() }
    connections[id] = nil
  }

  private func forget(_ id: Int) {
    if var held = connections[id]?.password {
      connections[id]?.password = nil
      zero(&held)
    }
  }

  /// The session locked or the console user changed.
  private func endAuthentication() {
    rules.endAllAuthentication()
    for id in connections.keys { forget(id) }
  }

  private func stopCapture() {
    switch activity {
    case .scanning(let flag), .enrolling(let flag): flag.set()
    case .idle: break
    }
  }

  /// Ends a running enrolment without writing anything. The capture thread closes the camera
  /// and reports back; until then the daemon stays busy.
  private func stopEnrollment(tell error: GlanceError) {
    guard let owner = rules.enrollmentOwner else { return }
    rules.enrollmentEnded()
    stopCapture()
    connections[owner]?.client.proxy?.enrollmentFinished(error: error.rawValue)
  }

  // MARK: Calls from the app

  /// The app's first call on every connection, before it trusts the peer: answers any checked
  /// peer without authentication. Carries no secret, no biometric data and no score.
  func status(_ id: Int) -> Data { allowed(id) ? statusData() : Data() }

  func history(_ id: Int, limit: Int) -> Data {
    guard allowed(id) else { return Data() }
    return Self.json(LogLine.history(SafeFile.read(Tuning.debugLog) ?? Data(), limit: limit))
  }

  func authenticate(_ id: Int, password: [UInt8]) -> GlanceError {
    var password = password
    defer { zero(&password) }
    guard allowed(id), let uid = connections[id]?.uid else { return .notAuthenticated }
    guard fault == nil else { return .internalError }
    guard !password.isEmpty, password.count <= GlanceXPC.maxPasswordBytes,
          let text = String(bytes: password, encoding: .utf8) else { return .invalidArgument }
    // Authentication ends when the session locks, so it cannot begin while it is locked or unknown.
    guard fresh != nil, tracker.locked == false else { return .internalError }
    // The try is counted and on disk before the password is looked at.
    guard config.limiter.begin(boot: boot, mono: System.mono(), wall: Date()) else { return .rateLimited }
    guard save() else { return .internalError }
    guard Directory.verify(uid: uid, password: text) else { changed(); return .wrongPassword }
    config.limiter.succeeded()
    // With a face enrolled the verified password replaces the stored one at once: this is the
    // app's "Update" for a changed password. Without one, enrolment seals it.
    let face = faceEnrolled
    var sealed = false
    if let key {
      sealed = StoredPassword.verified(Data(password), faceEnrolled: face, key: key) { commit(templates: nil, password: $0) }
    }
    // Sealed and on disk first. Only then is the connection authenticated and the password held.
    let result = Policy.afterVerify(faceEnrolled: face, sealed: sealed, saved: changed())
    forget(id)
    guard result == .none else { return result }
    sweepOld()
    rules.authenticated(id, mono: System.mono())
    connections[id]?.password = password
    return .none
  }

  func setEnabled(_ id: Int, _ enabled: Bool) -> GlanceError {
    guard allowed(id) else { return .notAuthenticated }
    if enabled {
      guard rules.isAuthenticated(id, mono: System.mono()) else { return .notAuthenticated }
      guard faceEnrolled, passwordStored else { return .invalidArgument }
    } else {
      recall("switched off")
      if case .scanning(let flag) = activity { flag.set() }
    }
    config.policy.enabled = enabled
    return changed() ? .none : .internalError
  }

  func beginEnrollment(_ id: Int, mode: Int) -> GlanceError {
    guard allowed(id) else { return .notAuthenticated }
    guard let mode = EnrollmentMode(rawValue: mode) else { return .invalidArgument }
    let now = System.mono()
    guard rules.isAuthenticated(id, mono: now), connections[id]?.password != nil else { return .notAuthenticated }
    guard idle, cameraSettled else { return .busy }
    guard let key else { return .internalError }
    // The desk as it is now is what gets enrolled, any number of displays and any lid. Without
    // a fresh sample the displays are not known, and without a lid reading the lid is not:
    // neither is recorded as "needs none".
    guard let seen = fresh else { return .internalError }
    let desk = desk(seen)
    guard let lid = desk.lid else { return .internalError }
    // Two Brios: neither is enrolled.
    guard desk.cameras.count == 1 else { return .cameraMissing }
    var existing: [[Float]] = []
    if mode == .add {
      guard faceEnrolled, let path = templatesPath, let sealed = SafeFile.read(path),
            let plain = try? Sealing.open(sealed, purpose: .templates, key: key),
            let stored = Templates.decode(plain) else { return .invalidArgument }
      existing = stored
    }
    let refused = rules.beginEnrollment(id, mono: now)
    guard refused == .none else { return refused }
    let flag = Flag()
    activity = .enrolling(flag)
    enrolment = Enrolment(existing: existing, camera: desk.cameras[0].id, displays: desk.displays, lid: lid)
    ownCaptureUntil = .infinity; captureEvents = 0
    capture.enroll(location: desk.cameras[0].id.location, passes: mode == .add ? 1 : Tuning.enrollPasses,
                   anchor: existing, cancel: flag, post: post)
    return .none
  }

  func cancelEnrollment(_ id: Int) {
    if rules.cancelEnrollment(id) { stopCapture() }
  }

  func removeFace(_ id: Int) -> GlanceError {
    guard allowed(id) else { return .notAuthenticated }
    guard fault == nil else { return .internalError }   // nothing is known to be out of force: wipe() is the way out
    recall("face removed")
    stopEnrollment(tell: .internalError)
    stopCapture()
    config.policy.enabled = false
    config.files.templates = nil
    // Off in memory at once. The templates go only when config.json durably no longer names
    // them; until then tick() writes again and sweeps.
    // The answer is "removed" only when that has happened.
    changed()
    return sweepOld() && !disk.pending ? .none : .internalError
  }

  func wipe(_ id: Int) -> GlanceError {
    guard allowed(id) else { return .notAuthenticated }
    recall("wiped")
    stopEnrollment(tell: .internalError)
    stopCapture()
    endAuthentication()
    // The limiter and the generation counter survive (Commit.wiped).
    let names = (try? FileManager.default.contentsOfDirectory(atPath: Tuning.stateDir)) ?? []
    config = Commit.wiped(config, fault: fault != nil, names: names, boot: boot, mono: System.mono(), wall: Date())
    fault = nil
    // Before config.json, and whatever becomes of it: the key goes, so a manifest that still
    // names these files names nothing that can be opened.
    var gone = Self.sweep(config.files)
    if unlink(Tuning.keyPath) != 0 && errno != ENOENT { gone = false }
    key = EnclaveKey.loadOrCreate()
    return changed() && gone ? .none : .internalError
  }

  // MARK: Clock

  /// Once a second.
  func tick() {
    let now = System.mono()
    let seen = console.after(System.console())   // a read that failed changes nothing
    let user = seen.uid
    // A config.json that could not be read is asked for again.
    if fault == .unreadable {
      let (stored, found) = Self.load(boot: boot)
      if found != .unreadable {
        config = stored; fault = found
        Self.note(found == nil ? "config.json read" : "config.json corrupt")
        if found == nil { Self.sweep(config.files); changed() }
      }
    }
    if disk.pending, save() { Self.note("config.json on disk"); Self.sweep(config.files) }
    if seen != console {
      recall("console user changed")
      if Policy.loginArms(previous: console, user: seen, enrolled: config.enrolled?.uid, autoLogin: System.autoLogin()) {
        Self.note("armed by the login")
        config.policy.passwordUnlocked(now: Date(), boot: boot)
      }
      console = seen; endAuthentication(); stopEnrollment(tell: .notAuthenticated)
      changed()
    }
    // The scan window is over and Return has not gone in: the password is taken back.
    if entering, tracker.returnPostedAt == nil, Policy.entryOverdue(scanStart: scanStart, mono: now) {
      recall("window closed")
      changed()
    }
    // A key that did not load is asked for again; it is never replaced (EnclaveKey.loadOrCreate).
    if key == nil, let loaded = EnclaveKey.loadOrCreate() { key = loaded; Self.note("Secure Enclave key loaded"); changed() }
    for id in connections.keys where connections[id]?.password != nil && !rules.isAuthenticated(id, mono: now) { forget(id) }

    // One helper, in the session of the user Glance works for: the enrolled user whoever is at
    // the console (the helper itself reports whether that session is locked), and before the
    // first enrolment the last console user that was read.
    let wanted = config.enrolled?.uid ?? user
    if let running = helper, running.uid != wanted { dropHelper("helper for another user") }
    if helper == nil, let wanted, now >= helperRetryAt {
      helperGeneration += 1
      helper = Helper.spawn(uid: wanted, generation: helperGeneration, post: post)
      if helper == nil { helperRetryAt = now + 2 }
    }
  }

  // MARK: Camera

  /// The clean-up at start handed the camera back.
  func recovered() { ownCaptureUntil = System.mono() + Tuning.cameraSettle }

  /// The detach rule: a Brio came onto or went off the bus (CameraEvents). A detach while the
  /// session is locked, or its state is not known, disarms Glance until the next password
  /// unlock, unless it is one of the re-enumerations Glance's own capture causes. An attach
  /// never disarms.
  func cameraEvent(detach: Bool) {
    let own = !cameraSettled
    if Policy.cameraEventDisarms(detach: detach, locked: lockedNow, ownCapture: own, events: &captureEvents) {
      disarm("camera detached while locked")
    }
    if own { Self.note("camera event \(captureEvents) in Glance's own capture") }   // the number cameraEventsPerCapture is set from
  }

  /// A pending entry is taken back first; nothing is reported before that.
  private func disarm(_ why: String) {
    let pending = entering
    recall(why)
    guard pending || !config.policy.cameraDisarmed else { return }
    if !config.policy.cameraDisarmed { Self.note(why) }
    config.policy.cameraDisarmed = true
    changed()
  }

  // MARK: Helper

  func helperLine(_ generation: Int, _ line: String) {
    guard let helper, helper.generation == generation else { return }
    if let s = HelperSample(line: line) { sampled(s, helper) }
    else if let r = HelperReply(line: line) { replied(r) }
  }

  func helperExited(_ generation: Int) {
    if helper?.generation == generation { dropHelper() }
  }

  /// Kills and reaps the helper; a new one is started by tick(). Lines still on their way from
  /// this one are ignored: the generation moves on. With an entry pending its Return may or may
  /// not have gone in, so the next unlock is attributed to nobody.
  private func dropHelper(_ why: String = "helper gone") {
    helper?.terminate()
    helper = nil
    sample = nil
    helperRetryAt = System.mono() + 2
    guard entering else { return }
    entering = false
    if tracker.locked != false { tracker.entryRecalled(mono: System.mono()) }
    finish(.aborted, note: why)
  }

  /// What allowed the pending entry no longer holds: the helper is dead and reaped before
  /// anything else changes or is answered. At most part of the password sits in loginwindow's
  /// field, without Return. No entry pending: nothing happens.
  private func recall(_ why: String) {
    guard entering else { return }
    dropHelper("recalled: " + why)
    helperRetryAt = 0
  }

  private func sampled(_ s: HelperSample, _ helper: Helper) {
    // Another user's session, or one that is not at the console, says nothing about the lock.
    guard s.uid == helper.uid, s.onConsole else { sample = nil; return }
    sample = s
    switch tracker.sample(locked: s.locked, mono: s.mono) {
    case .locked:
      endAuthentication()
      stopEnrollment(tell: .notAuthenticated)
    case .startedLocked:
      // What happened at the lock screen before glanced started is not known: with the detach
      // rule on that disarms.
      if Policy.startedLockedDisarms() { disarm("started while locked") }
    case .unlockedByGlance:
      entering = false
      finish(.unlocked)
    case .unlockedByOther:
      // The one way a scan that saw a face is not a failure: the owner typed the password.
      scan.byHand = true
      recall("unlocked by hand")
      config.policy.passwordUnlocked(now: Date(), boot: boot)
      if case .scanning(let flag) = activity { flag.set() }
      changed()
    case .unlockedUnattributed:
      // After Glance's Return and outside its window, or right after a recalled entry: Glance's
      // Return or the owner's hand. It proves neither, and a scan still open ends as a failure.
      recall("unlocked outside the window")
      if case .scanning(let flag) = activity { flag.set() }
    case .none: break
    }
    // Return went in two seconds ago and the session is still locked: the stored password is wrong.
    if tracker.entryFailed(mono: s.mono) {
      entering = false
      finish(.stalePassword)
    }
    startScanIfDue(s)
  }

  private func replied(_ r: HelperReply) {
    guard entering else { return }
    if r.outcome == .posted, tracker.locked == true { tracker.returnPosted(mono: r.mono); return }
    // The helper refused at the last moment (the owner typing, no secure input).
    entering = false
    // Which process held secure input, to tell another app's secure field from a check that failed on loginwindow.
    finish(.aborted, note: r.outcome == .notLoginwindow ? "notLoginwindow si=" + (System.secureInputOwner() ?? "none") : r.outcome.rawValue)
  }

  // MARK: Scan

  private func startScanIfDue(_ s: HelperSample) {
    guard fault == nil, disk.mayScan, idle, cameraSettled, s.locked, config.policy.enabled, tracker.mayScan(idle: s.idle, mono: s.mono) else { return }
    // A dark wake resets the input idle time with nobody there and ignores an unlock. The input is
    // not spent: the next sample in a full wake may still scan.
    guard System.userIsActive() else { return }
    guard block(desk(s)) == .none else {
      // This input is spent: the rules are read again on the next one, not four times a second.
      tracker.windowClosed(mono: s.mono)
      return
    }
    var stored: [[Float]]?
    if let key, let path = templatesPath, let sealed = SafeFile.read(path),
       let plain = try? Sealing.open(sealed, purpose: .templates, key: key) { stored = Templates.decode(plain) }
    switch Policy.scanStart(keyLoaded: key != nil, templatesOpened: stored != nil) {
    case .scan: break
    case .skip:
      tracker.windowClosed(mono: s.mono)   // no key yet: this input is spent, the settings stay
      return
    case .switchOff:
      Self.note("templates unreadable: switched off")
      config.policy.enabled = false
      changed()
      return
    }
    guard let templates = stored, let enrolled = config.enrolled else { return }
    let flag = Flag()
    activity = .scanning(flag)
    scanStart = s.mono; scanBest = nil; scanFrames = ""
    scan.begin()
    ownCaptureUntil = .infinity; captureEvents = 0
    capture.scan(location: enrolled.camera.location, templates: templates, cancel: flag, post: post)
  }

  /// Two consecutive frames matched. Before the stored password is read the rules are evaluated
  /// again on a desk reading taken now (switched on, armed, not disarmed, failures, password
  /// age, lid, displays, camera), the tracker and the newest fresh sample both have to say
  /// locked, and the helper and the key have to be there. Then the password goes to the helper,
  /// which checks the lock screen itself before every event it posts.
  func scanMatched(best: Float?, frames: String) {
    guard case .scanning(let flag) = activity, !flag.isSet, scan.open, !entering else { return }
    scanBest = best; scanFrames = frames
    scan.sawFace = true
    let seen = fresh
    guard Policy.mayEnter(block: block(desk(seen)), locked: tracker.locked, sampleLocked: seen?.locked), let helper, let key else {
      finish(.aborted, note: "no longer allowed")
      return
    }
    guard let path = passwordPath, let sealed = SafeFile.read(path),
          let plain = try? Sealing.open(sealed, purpose: .password, key: key) else {
      finish(.stalePassword, note: "stored password unreadable")
      return
    }
    var password = [UInt8](plain)
    defer { zero(&password) }
    if helper.send(password: password) { entering = true } else { finish(.aborted, note: "helper pipe") }
  }

  /// The camera is closed again. With an entry pending the scan stays open: the entry ends it.
  func scanClosed(_ session: ScanSession, best: Float?, frames: String, cancelled: Bool, error: Int32?, reading: Bool) {
    // Frames that stop coming under a locked session (a cable pulled mid-scan) disarm, whatever
    // glanced is doing by now. A camera that would not open or start does not.
    if let error, Policy.cameraErrorDisarms(reading: reading, code: error, locked: lockedNow) { disarm("camera lost during a locked scan") }
    guard case .scanning = activity else { return }
    activity = .idle
    let now = System.mono()
    tracker.windowClosed(mono: now)
    ownCaptureUntil = now + Tuning.cameraSettle
    if session.sawFace { scan.sawFace = true }
    guard !entering, scan.open else { return }
    scanBest = best; scanFrames = frames
    if let error { finish(.aborted, note: "camera error \(error)") }
    else if cancelled { finish(.aborted, note: "cancelled") }
    else { finish(session.result) }
  }

  // MARK: Enrolment

  /// Previews go to the connection that owns the enrolment and to no other.
  func enrollProgress(preview: Data, width: Int, height: Int, marks: UInt64, pass: Int, passes: Int, hint: EnrollmentHint) {
    guard case .enrolling(let flag) = activity, !flag.isSet, let owner = rules.enrollmentOwner else { return }
    connections[owner]?.client.proxy?.enrollmentProgress(preview: preview, width: width, height: height, marks: marks,
                                                         pass: pass, passes: passes, hint: hint.rawValue)
  }

  func enrollClosed(templates: [[Float]]?, error: Int32?) {
    guard case .enrolling = activity else { return }
    activity = .idle
    ownCaptureUntil = System.mono() + Tuning.cameraSettle
    let staged = enrolment
    enrolment = nil
    // No owner: it was cancelled, and whoever cancelled it has been told.
    guard let owner = rules.enrollmentOwner else { return }
    rules.enrollmentEnded()
    let result = finishEnrollment(owner, staged, templates, error)
    connections[owner]?.client.proxy?.enrollmentFinished(error: result.rawValue)
    changed()
  }

  /// Templates and password go to files named after a new generation; one replace of
  /// config.json, which names the generation and what the desk looks like, puts all of it in
  /// force together (Commit.sealed). Until then the old enrolment is the one in force.
  private func finishEnrollment(_ owner: Int, _ staged: Enrolment?, _ templates: [[Float]]?, _ error: Int32?) -> GlanceError {
    if let error { return error == -6 || error == -3 ? .cameraBusy : .cameraMissing }   // LIBUSB_ERROR_BUSY, _ACCESS
    guard let templates, let staged, let key else { return .internalError }             // the window ran out
    // The authentication is checked again now that the write executes.
    guard rules.isAuthenticated(owner, mono: System.mono()), tracker.locked == false,
          let connection = connections[owner], let password = connection.password else { return .notAuthenticated }
    let all = Templates.merged(existing: staged.existing, adding: templates)
    Self.note("enrolled \(templates.count) templates, \(all.count) kept")
    guard let faces = try? Sealing.seal(Templates.encode(all), purpose: .templates, key: key),
          let secret = try? Sealing.seal(Data(password), purpose: .password, key: key) else { return .internalError }
    let enrolled = Enrolled(uid: connection.uid, camera: staged.camera, displays: staged.displays, lid: staged.lid)
    let committed = commit(templates: faces, password: secret, enrolled: enrolled)
    sweepOld()
    return committed ? .none : .internalError
  }
}
