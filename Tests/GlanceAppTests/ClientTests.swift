import XCTest
import GlanceCore
@testable import GlanceApp

/// Stands in for glanced on an in-process listener. It runs as the user, so to the real server
/// check it is exactly the per-user impostor the check exists for.
private final class Peer: NSObject, NSXPCListenerDelegate, GlanceDaemonXPC, @unchecked Sendable {
  private let lock = NSLock()
  private var received: [String] = []
  private var client: NSXPCConnection?
  private var held: [(Data) -> Void] = []
  /// status() keeps its reply to itself: a peer that never answers.
  var silent = false
  /// beginEnrollment answers and then sends no frames.
  var quiet = false
  let listener = NSXPCListener.anonymous()

  override init() {
    super.init()
    listener.delegate = self
    listener.resume()
  }

  var calls: [String] { lock.withLock { received } }
  private func note(_ call: String) { lock.withLock { received.append(call) } }

  func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
    connection.exportedInterface = NSXPCInterface(with: GlanceDaemonXPC.self)
    connection.exportedObject = self
    connection.remoteObjectInterface = NSXPCInterface(with: GlanceClientXPC.self)
    lock.withLock { client = connection }
    connection.resume()
    return true
  }

  func status(reply: @escaping (Data) -> Void) {
    note("status")
    if silent { return lock.withLock { held.append(reply) } }
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    reply(try! encoder.encode(GlanceStatus(version: "test", enabled: true, faceEnrolled: true, passwordStored: true,
                                           block: .lidOpen, passwordRequiredAt: Date(timeIntervalSince1970: 1_800_000_000),
                                           lastUnlock: nil, authRetryAfter: nil, secureEnclave: true)))
  }

  func history(limit: Int, reply: @escaping (Data) -> Void) { note("history"); reply(Data("[]".utf8)) }
  func authenticate(password: Data, reply: @escaping (Int) -> Void) {
    note("authenticate")
    reply(password == Data("right".utf8) ? GlanceError.none.rawValue : GlanceError.wrongPassword.rawValue)
  }
  func setEnabled(_ enabled: Bool, reply: @escaping (Int) -> Void) { note("setEnabled"); reply(GlanceError.notAuthenticated.rawValue) }
  func beginEnrollment(mode: Int, reply: @escaping (Int) -> Void) {
    note("beginEnrollment")
    reply(0)
    if quiet { return }
    let client = lock.withLock { self.client }?.remoteObjectProxy as? GlanceClientXPC
    // An oversized frame and one whose length does not match its size are dropped; the third is good.
    client?.enrollmentProgress(preview: Data(count: 400 * 400), width: 400, height: 400, marks: 1, pass: 1, passes: 2, hint: 4)
    client?.enrollmentProgress(preview: Data(count: 10), width: 4, height: 4, marks: 1, pass: 1, passes: 2, hint: 4)
    client?.enrollmentProgress(preview: Data(count: 16), width: 4, height: 4, marks: 3, pass: 1, passes: 2, hint: 5)
    client?.enrollmentFinished(error: 0)
  }
  func cancelEnrollment(reply: @escaping () -> Void) { note("cancelEnrollment"); reply() }
  func removeFace(reply: @escaping (Int) -> Void) { note("removeFace"); reply(0) }
  func wipe(reply: @escaping (Int) -> Void) { note("wipe"); reply(0) }

  /// The daemon goes away.
  func drop() { lock.withLock { client }?.invalidate() }
  /// The replies kept back while `silent`, sent long after the caller stopped waiting.
  func answerLate() { lock.withLock { held }.forEach { $0(Data("{}".utf8)) } }
}

/// A daemon whose authenticate() waits until the test lets it go.
@MainActor
private final class Gated: Daemon {
  var onEvent: ((DaemonEvent) -> Void)?
  var calls: [String] = []
  var statuses = 0
  private var gate: CheckedContinuation<Void, Never>?
  var waiting: Bool { gate != nil }

  func release() { gate?.resume(); gate = nil }
  func status() async -> GlanceStatus? { statuses += 1; return nil }
  func history(limit: Int) async -> [UnlockEvent] { [] }
  func authenticate(password: Data) async -> GlanceError {
    calls.append("authenticate")
    await withCheckedContinuation { gate = $0 }
    return .none
  }
  func setEnabled(_ enabled: Bool) async -> GlanceError { calls.append("setEnabled"); return .none }
  func beginEnrollment(mode: EnrollmentMode) async -> GlanceError { calls.append("beginEnrollment"); return .none }
  func cancelEnrollment() async { calls.append("cancelEnrollment") }
  func removeFace() async -> GlanceError { .none }
  func wipe() async -> GlanceError { .none }
}

@MainActor
private func enter(_ text: String, into model: Model) async {
  var bytes = Data(text.utf8)
  await model.submit(password: &bytes)
  XCTAssertEqual(bytes, Data())
}

@MainActor
final class ClientTests: XCTestCase {
  private func client(for peer: Peer) -> XPCDaemon {
    let endpoint = peer.listener.endpoint
    return XPCDaemon { NSXPCConnection(listenerEndpoint: endpoint) }
  }

  /// The server check as shipped: a peer that is not root gets the empty status request and
  /// nothing else, least of all the password.
  func testNothingIsSentToAPeerThatIsNotRoot() async {
    let peer = Peer()
    let daemon = client(for: peer)
    let status = await daemon.status()
    XCTAssertNil(status)
    let refused = await daemon.authenticate(password: Data("right".utf8))
    XCTAssertEqual(refused, .internalError)
    _ = await daemon.setEnabled(true)
    _ = await daemon.wipe()
    let history = await daemon.history(limit: 5)
    XCTAssertEqual(history, [])
    XCTAssertFalse(peer.calls.isEmpty)
    XCTAssertEqual(Set(peer.calls), ["status"])
  }

  /// The same client with the check answered yes, to drive every call across a real connection:
  /// replies arrive off the main thread, and bad frames stop at the exported object.
  func testCallsAndEventsCrossTheConnection() async {
    let peer = Peer()
    let daemon = client(for: peer)
    daemon.mayTalk = { _, replied in replied }
    var events: [DaemonEvent] = []
    let finished = expectation(description: "enrollmentFinished")
    daemon.onEvent = { event in
      events.append(event)
      if case .finished = event { finished.fulfill() }
    }

    let status = await daemon.status()
    XCTAssertEqual(status?.block, .lidOpen)
    XCTAssertEqual(status?.passwordRequiredAt, Date(timeIntervalSince1970: 1_800_000_000))
    let wrong = await daemon.authenticate(password: Data("wrong".utf8))
    XCTAssertEqual(wrong, .wrongPassword)
    let right = await daemon.authenticate(password: Data("right".utf8))
    XCTAssertEqual(right, GlanceError.none)
    let enabled = await daemon.setEnabled(true)
    XCTAssertEqual(enabled, .notAuthenticated)
    let begun = await daemon.beginEnrollment(mode: .replace)
    XCTAssertEqual(begun, GlanceError.none)
    await fulfillment(of: [finished], timeout: 5)
    await daemon.cancelEnrollment()
    let removed = await daemon.removeFace()
    XCTAssertEqual(removed, GlanceError.none)

    XCTAssertEqual(events.count, 2)
    guard case .progress(let preview, let marks, let pass, let passes, let hint)? = events.first else { return XCTFail("no progress event") }
    XCTAssertEqual(preview.data.count, 16)
    XCTAssertEqual(marks, 3)
    XCTAssertEqual([pass, passes], [1, 2])
    XCTAssertEqual(hint, .turnHead)
    XCTAssertEqual(peer.calls, ["status", "authenticate", "authenticate", "setEnabled", "beginEnrollment", "cancelEnrollment", "removeFace"])
  }

  /// Cancel while the daemon is still checking the password: the answer arrives at a closed
  /// sheet and must not start a scan nobody is watching.
  func testCancelDuringAuthenticateStartsNoEnrolment() async {
    let daemon = Gated()
    let model = Model(daemon: daemon)
    model.open(.setUp)
    let submitting = Task { await enter("typed", into: model) }
    while !daemon.waiting { await Task.yield() }
    await model.closeSetup()
    daemon.release()
    await submitting.value
    XCTAssertEqual(daemon.calls, ["authenticate"])
    XCTAssertNil(model.sheet)
    XCTAssertEqual(model.setup.step, .password)
  }

  /// Between an interruption and the main actor hearing of it, nothing may go out on the old
  /// connection: it could reconnect to whoever holds the service name by then.
  func testAnInterruptedConnectionSendsNothingUntilStatusHasRepliedAgain() async {
    let peer = Peer()
    let endpoint = peer.listener.endpoint
    var made: [NSXPCConnection] = []
    let daemon = XPCDaemon {
      made.append(NSXPCConnection(listenerEndpoint: endpoint))
      return made[made.count - 1]
    }
    daemon.mayTalk = { _, replied in replied }
    let first = await daemon.status()
    XCTAssertNotNil(first)

    made[0].interruptionHandler?()
    let refused = await daemon.authenticate(password: Data("right".utf8))
    XCTAssertEqual(refused, .internalError)
    XCTAssertEqual(peer.calls, ["status"])

    let again = await daemon.authenticate(password: Data("right".utf8))
    XCTAssertEqual(again, GlanceError.none)
    XCTAssertEqual(peer.calls, ["status", "status", "authenticate"])
    XCTAssertEqual(made.count, 2)
  }

  /// A daemon that refuses the app (another signature, or nothing installed) drops every
  /// connection. The main window tries again after a pause: 2026-12-04 an app left running across
  /// a reinstall reconnected about 120 times a second.
  func testARefusedConnectionIsNotRetriedAtOnce() async {
    let peer = Peer()
    let endpoint = peer.listener.endpoint
    var made = 0
    let daemon = XPCDaemon { made += 1; return NSXPCConnection(listenerEndpoint: endpoint) }
    let model = Model(daemon: daemon)
    await model.refresh()
    XCTAssertNil(model.status)
    try? await Task.sleep(for: .milliseconds(500))
    XCTAssertLessThanOrEqual(made, 2)
  }

  /// Drops that come in during the pause share one retry, and the retry does come.
  func testDropsDuringThePauseShareOneRetry() async {
    let daemon = Gated()
    let model = Model(daemon: daemon)
    daemon.onEvent?(.disconnected)
    daemon.onEvent?(.disconnected)
    daemon.onEvent?(.disconnected)
    try? await Task.sleep(for: Model.reconnectPause + .milliseconds(400))
    XCTAssertEqual(daemon.statuses, 1)
    XCTAssertTrue(model.loaded)
  }

  /// The daemon dies mid-scan: the sheet says so instead of waiting for frames.
  func testDaemonLossDuringTheScanSurfacesAnError() async {
    let peer = Peer()
    peer.quiet = true
    let daemon = client(for: peer)
    daemon.mayTalk = { _, replied in replied }
    let model = Model(daemon: daemon)
    model.open(.setUp)
    await enter("right", into: model)
    XCTAssertEqual(model.setup.step, .scan)
    XCTAssertNil(model.setup.failure)

    peer.drop()
    for _ in 0..<200 where model.setup.failure == nil { try? await Task.sleep(for: .milliseconds(10)) }
    XCTAssertEqual(model.setup.failure, .internalError)
  }

  /// The scan starts and then nothing arrives, with the connection still up: the sheet gives up.
  func testAScanWithNoFramesGivesUp() async {
    let peer = Peer()
    peer.quiet = true
    let daemon = client(for: peer)
    daemon.mayTalk = { _, replied in replied }
    let model = Model(daemon: daemon)
    model.scanSilence = .milliseconds(200)
    model.open(.setUp)
    await enter("right", into: model)
    XCTAssertEqual(model.setup.step, .scan)

    for _ in 0..<200 where model.setup.failure == nil { try? await Task.sleep(for: .milliseconds(10)) }
    XCTAssertEqual(model.setup.failure, .internalError)
  }

  /// A peer that never answers: the call gives up after the timeout, and the reply that comes
  /// after that (like the error XPC raises when the connection is dropped) resumes nothing twice.
  func testACallWithNoReplyTimesOutAndResumesOnce() async {
    let peer = Peer()
    peer.silent = true
    let daemon = client(for: peer)
    daemon.replyTimeout = 0.2
    let returned = expectation(description: "status returned")
    Task {
      let status = await daemon.status()
      XCTAssertNil(status)
      returned.fulfill()
    }
    await fulfillment(of: [returned], timeout: 3)
    peer.answerLate()
    try? await Task.sleep(for: .milliseconds(200))
    XCTAssertEqual(peer.calls, ["status"])
  }

  /// The try that trips the limiter is told about the pause, not that the password was wrong.
  func testTheFifthWrongAttemptShowsTheRateLimitText() async {
    let model = Model(daemon: DemoDaemon(scenario: "fresh"))
    await model.refresh()
    model.open(.setUp)
    for _ in 1...4 { await enter("guess", into: model) }
    XCTAssertEqual(model.setup.passwordError, Words.wrongPassword)
    await enter("guess", into: model)
    let until = model.status?.authRetryAfter
    XCTAssertNotNil(until)
    XCTAssertEqual(model.setup.passwordError, Words.rateLimited(until: until))
    XCTAssertNotEqual(model.setup.passwordError, Words.wrongPassword)
  }

  /// The fake follows the protocol's rules instead of accepting everything.
  func testDemoDaemonChecksThePasswordAndTheLimiter() async {
    let daemon = DemoDaemon(scenario: "fresh")
    daemon.frameInterval = .milliseconds(1)
    let unauthenticated = await daemon.beginEnrollment(mode: .replace)
    XCTAssertEqual(unauthenticated, .notAuthenticated)
    let oversized = await daemon.authenticate(password: Data(count: GlanceXPC.maxPasswordBytes + 1))
    XCTAssertEqual(oversized, .invalidArgument)

    let finished = expectation(description: "finished")
    daemon.onEvent = { if case .finished(.none) = $0 { finished.fulfill() } }
    let accepted = await daemon.authenticate(password: Data(DemoDaemon.password.utf8))
    XCTAssertEqual(accepted, GlanceError.none)
    let begun = await daemon.beginEnrollment(mode: .replace)
    XCTAssertEqual(begun, GlanceError.none)
    let second = await daemon.beginEnrollment(mode: .add)
    XCTAssertEqual(second, .busy)
    await fulfillment(of: [finished], timeout: 5)
    let enrolled = await daemon.status()
    XCTAssertEqual(enrolled?.faceEnrolled, true)
    XCTAssertEqual(enrolled?.passwordStored, true)
    XCTAssertEqual(enrolled?.block, .disabled)

    for _ in 1...5 {
      let wrong = await daemon.authenticate(password: Data("guess".utf8))
      XCTAssertEqual(wrong, .wrongPassword)
    }
    // Paused: even the right password waits.
    let paused = await daemon.authenticate(password: Data(DemoDaemon.password.utf8))
    XCTAssertEqual(paused, .rateLimited)
    let limited = await daemon.status()
    XCTAssertNotNil(limited?.authRetryAfter)
  }
}
