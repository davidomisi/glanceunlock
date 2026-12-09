import CoreGraphics
import Foundation
import GlanceCore

/// One enrolment preview frame: 8-bit greyscale. Lives in memory while it is on screen, never on disk.
struct Preview: Sendable, Equatable {
  var data: Data
  var width: Int
  var height: Int

  var image: CGImage? {
    guard let provider = CGDataProvider(data: data as CFData) else { return nil }
    return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: width,
                   space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                   provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
  }
}

/// What glanced pushes to the app (GlanceClientXPC), already validated.
enum DaemonEvent: Sendable {
  /// marks: bit i is mark i of the ring, clockwise from 12 o'clock. pass of passes: which head circle.
  case progress(preview: Preview, marks: UInt64, pass: Int, passes: Int, hint: EnrollmentHint)
  case finished(GlanceError)
  case status(GlanceStatus)
  /// The connection to the daemon is gone; the next call opens a new one.
  case disconnected
}

/// glanced as the app sees it. XPCDaemon is the real one; DemoDaemon (debug builds) stands in for it.
@MainActor
protocol Daemon: AnyObject {
  var onEvent: ((DaemonEvent) -> Void)? { get set }
  /// nil: nothing answers as root on the service name, or it speaks another protocol version.
  func status() async -> GlanceStatus?
  func history(limit: Int) async -> [UnlockEvent]
  func authenticate(password: Data) async -> GlanceError
  func setEnabled(_ enabled: Bool) async -> GlanceError
  func beginEnrollment(mode: EnrollmentMode) async -> GlanceError
  func cancelEnrollment() async
  func removeFace() async -> GlanceError
  func wipe() async -> GlanceError
}

/// The decisions about what crosses XPC, kept pure for the tests.
enum Wire {
  /// The server check. A per-user agent can register the daemon's service name, so the app talks
  /// only to a peer running as root. The peer uid is real only once a reply has arrived on the
  /// connection: before that a mach connection reads uid_t.max and an endpoint connection reads 0.
  static func mayTalk(peerUID: uid_t, replied: Bool) -> Bool {
    replied && peerUID == 0
  }

  /// At most previewMax a side and exactly width*height bytes, or the frame is dropped.
  static func preview(_ data: Data, width: Int, height: Int) -> Preview? {
    let side = 1...Tuning.previewMax
    guard side.contains(width), side.contains(height), data.count == width * height else { return nil }
    return Preview(data: data, width: width, height: height)
  }

  static func progress(preview: Data, width: Int, height: Int, marks: UInt64, pass: Int, passes: Int, hint: Int) -> DaemonEvent? {
    guard let frame = Wire.preview(preview, width: width, height: height), marks & ~EnrolmentRing.full == 0,
          (1...4).contains(passes), (1...passes).contains(pass), let hint = EnrollmentHint(rawValue: hint) else { return nil }
    return .progress(preview: frame, marks: marks, pass: pass, passes: passes, hint: hint)
  }

  static func decode<T: Decodable>(_ type: T.Type, from data: Data) -> T? {
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    return try? decoder.decode(type, from: data)
  }
}

/// The object glanced calls. XPC delivers on its own queue; nothing here touches app state.
final class ClientReceiver: NSObject, GlanceClientXPC, Sendable {
  private let deliver: @Sendable (DaemonEvent) -> Void

  init(deliver: @escaping @Sendable (DaemonEvent) -> Void) { self.deliver = deliver }

  func enrollmentProgress(preview: Data, width: Int, height: Int, marks: UInt64, pass: Int, passes: Int, hint: Int) {
    if let event = Wire.progress(preview: preview, width: width, height: height, marks: marks, pass: pass, passes: passes, hint: hint) {
      deliver(event)
    }
  }

  func enrollmentFinished(error: Int) {
    deliver(.finished(GlanceError(rawValue: error) ?? .internalError))
  }

  func statusChanged(_ status: Data) {
    if let status = Wire.decode(GlanceStatus.self, from: status) { deliver(.status(status)) }
  }
}

/// One waiting call. The reply, the proxy error, the timeout and the error XPC raises for a
/// dropped connection all end here, and only the first of them resumes the caller.
private final class Waiting<T: Sendable>: @unchecked Sendable {
  private let lock = NSLock()
  private var continuation: CheckedContinuation<T?, Never>?

  init(_ continuation: CheckedContinuation<T?, Never>) { self.continuation = continuation }

  func finish(_ value: T?) {
    let first = lock.withLock {
      defer { continuation = nil }
      return continuation
    }
    first?.resume(returning: value)
  }
}

/// The real client. One connection at a time; a dropped one is replaced on the next call, and
/// with it the server check and the daemon-side authentication start over.
@MainActor
final class XPCDaemon: Daemon {
  var onEvent: ((DaemonEvent) -> Void)?
  private let makeConnection: () -> NSXPCConnection
  private var connection: NSXPCConnection?
  /// Counts connections, so a late callback from an old one is ignored.
  private var generation = 0
  /// A reply has arrived on `connection`, so its peer uid can be believed.
  private var replied = false
  /// How long a call waits for its reply before the peer counts as gone.
  var replyTimeout: TimeInterval = 10
  #if DEBUG
  /// Tests only: an in-process listener answers as the user, never as root.
  var mayTalk: (uid_t, Bool) -> Bool = Wire.mayTalk
  #else
  private let mayTalk = Wire.mayTalk
  #endif

  init(makeConnection: @escaping () -> NSXPCConnection = {
    NSXPCConnection(machServiceName: GlanceXPC.machService, options: .privileged)
  }) {
    self.makeConnection = makeConnection
  }

  private func open() -> NSXPCConnection {
    if let connection { return connection }
    generation += 1
    replied = false
    let id = generation
    let connection = makeConnection()
    connection.remoteObjectInterface = NSXPCInterface(with: GlanceDaemonXPC.self)
    connection.exportedInterface = NSXPCInterface(with: GlanceClientXPC.self)
    connection.exportedObject = ClientReceiver { [weak self] event in
      Task { @MainActor in self?.receive(event, from: id) }
    }
    // An interrupted connection would quietly reconnect to whoever holds the name by then, so it
    // is invalidated here, on XPC's queue, before the main actor gets to its bookkeeping.
    // NSXPCConnection is not marked Sendable; invalidate() may be called from any thread.
    nonisolated(unsafe) weak let peer = connection
    let dropped: @Sendable () -> Void = { [weak self] in
      peer?.invalidate()
      Task { @MainActor in self?.close(id) }
    }
    connection.interruptionHandler = dropped
    connection.invalidationHandler = dropped
    connection.resume()
    self.connection = connection
    return connection
  }

  private func close(_ id: Int) {
    guard id == generation, let connection else { return }
    self.connection = nil
    replied = false
    connection.invalidate()
    onEvent?(.disconnected)
  }

  private func trusted(_ id: Int) -> Bool {
    guard id == generation, let connection else { return false }
    return mayTalk(connection.effectiveUserIdentifier, replied)
  }

  private func receive(_ event: DaemonEvent, from id: Int) {
    if trusted(id) { onEvent?(event) }
  }

  /// One exchange. XPC calls the reply or the error handler on its own queue, so they and the
  /// timeout are built outside the main actor. nil: no answer, and the connection is dropped.
  private func exchange<T: Sendable>(_ send: (GlanceDaemonXPC, @escaping @Sendable (T) -> Void) -> Void) async -> T? {
    let connection = open()
    let id = generation
    let timeout = replyTimeout
    let answer: T? = await withCheckedContinuation { continuation in
      let waiting = Waiting(continuation)
      Self.expire(waiting, after: timeout)
      guard let proxy = connection.remoteObjectProxyWithErrorHandler(Self.failed(waiting)) as? GlanceDaemonXPC else {
        waiting.finish(nil)
        return
      }
      send(proxy, Self.answered(waiting))
    }
    if answer == nil { close(id) }
    return answer
  }

  private nonisolated static func answered<T: Sendable>(_ waiting: Waiting<T>) -> @Sendable (T) -> Void {
    { waiting.finish($0) }
  }

  private nonisolated static func failed<T: Sendable>(_ waiting: Waiting<T>) -> @Sendable (Error) -> Void {
    { _ in waiting.finish(nil) }
  }

  private nonisolated static func expire<T: Sendable>(_ waiting: Waiting<T>, after seconds: TimeInterval) {
    DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { waiting.finish(nil) }
  }

  /// The first exchange on a connection. status() carries no argument, so it gives nothing away
  /// to a peer that turns out not to be root, and its reply is what makes the peer uid readable.
  func status() async -> GlanceStatus? {
    _ = open()
    let id = generation
    let data: Data? = await exchange { $0.status(reply: $1) }
    // The reply counts for the connection it arrived on, not for one opened while it was under way.
    guard data != nil, id == generation, connection != nil else { close(id); return nil }
    replied = true
    guard trusted(id), let status = data.flatMap({ Wire.decode(GlanceStatus.self, from: $0) }),
          // Known limit: another protocol version shows as "not installed"; reinstalling is the fix either way.
          status.protocolVersion == GlanceXPC.protocolVersion else { close(id); return nil }
    return status
  }

  /// Every other call: nothing is sent until the server check has passed on this connection.
  private func ask<T: Sendable>(_ send: (GlanceDaemonXPC, @escaping @Sendable (T) -> Void) -> Void) async -> T? {
    if !trusted(generation) {
      guard await status() != nil, trusted(generation) else { return nil }
    }
    return await exchange(send)
  }

  private func code(_ send: (GlanceDaemonXPC, @escaping @Sendable (Int) -> Void) -> Void) async -> GlanceError {
    guard let raw = await ask(send) else { return .internalError }
    return GlanceError(rawValue: raw) ?? .internalError
  }

  func history(limit: Int) async -> [UnlockEvent] {
    let data: Data? = await ask { $0.history(limit: limit, reply: $1) }
    return data.flatMap { Wire.decode([UnlockEvent].self, from: $0) } ?? []
  }

  func authenticate(password: Data) async -> GlanceError {
    await code { $0.authenticate(password: password, reply: $1) }
  }

  func setEnabled(_ enabled: Bool) async -> GlanceError {
    await code { $0.setEnabled(enabled, reply: $1) }
  }

  func beginEnrollment(mode: EnrollmentMode) async -> GlanceError {
    await code { $0.beginEnrollment(mode: mode.rawValue, reply: $1) }
  }

  func cancelEnrollment() async {
    let _: Bool? = await ask { daemon, done in daemon.cancelEnrollment { @Sendable in done(true) } }
  }

  func removeFace() async -> GlanceError {
    await code { $0.removeFace(reply: $1) }
  }

  func wipe() async -> GlanceError {
    await code { $0.wipe(reply: $1) }
  }
}
