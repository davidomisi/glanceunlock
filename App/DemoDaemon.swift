#if DEBUG
import Foundation
import GlanceCore

/// An in-memory glanced for `--demo <scenario>` and the snapshots. It follows the comments in
/// XPCProtocol.swift (one password, the limiter, authentication per call) instead of saying yes.
/// Scenarios: any GlanceBlock name ("none", "stalePassword", "lidOpen", ...), "fresh" (nothing set
/// up), "notInstalled", "rateLimited", "cameraBusy". The demo login password is "glance".
@MainActor
final class DemoDaemon: Daemon {
  static let password = "glance"

  var onEvent: ((DaemonEvent) -> Void)?
  /// Time between preview frames.
  var frameInterval = Duration.milliseconds(350)
  private var state: GlanceStatus
  private let installed: Bool
  /// The block the scenario shows while a face, a password and the switch are all in place.
  private var scenarioBlock: GlanceBlock
  private var cameraError: GlanceError?
  private var events: [UnlockEvent]
  private var authenticatedUntil = Date.distantPast
  private var wrongTries = 0
  private var scan: Task<Void, Never>?

  init(scenario: String) {
    let block = GlanceBlock(rawValue: scenario) ?? .none
    let fresh = scenario == "fresh"
    let face = !fresh && block != .noFace
    let stored = face && block != .noPassword
    installed = scenario != "notInstalled"
    scenarioBlock = [.disabled, .noFace, .noPassword].contains(block) ? .none : block
    cameraError = scenario == "cameraBusy" ? .cameraBusy : block == .cameraMissing ? .cameraMissing : nil
    let now = Date.now
    state = GlanceStatus(version: "0.1.0-demo", enabled: stored && block != .disabled, faceEnrolled: face,
                         passwordStored: stored, block: block, passwordRequiredAt: block == .notArmed ? nil : now + 40 * 3600,
                         lastUnlock: fresh ? nil : now - 600,
                         authRetryAfter: scenario == "rateLimited" ? now + 300 : nil, secureEnclave: true)
    // The stale-password scenario leads with the refusal, then the usual mix.
    let mix: [(UnlockEvent.Result, Int)] = [(.unlocked, 1840), (.unlocked, 2210), (.noMatch, 10_000), (.unlocked, 1630),
                                            (.noFace, 10_000), (.notLive, 4200), (.unlocked, 1990), (.aborted, 700)]
    let lead = block == .stalePassword ? [(UnlockEvent.Result.stalePassword, 2480)] : []
    events = fresh ? [] : (lead + mix + mix + mix).enumerated().map { index, item in
      UnlockEvent(at: now - Double(index) * 5.3 * 3600 - 600, result: item.0, milliseconds: item.1)
    }
    settle()
  }

  private var authenticated: Bool { authenticatedUntil > .now }

  private func settle() {
    state.block = !state.faceEnrolled ? .noFace : !state.passwordStored ? .noPassword : !state.enabled ? .disabled : scenarioBlock
    onEvent?(.status(state))
  }

  func status() async -> GlanceStatus? { installed ? state : nil }

  func history(limit: Int) async -> [UnlockEvent] {
    Array(events.prefix(min(max(limit, 1), GlanceXPC.maxHistory)))
  }

  func authenticate(password: Data) async -> GlanceError {
    guard installed else { return .internalError }
    guard password.count <= GlanceXPC.maxPasswordBytes else { return .invalidArgument }
    if let until = state.authRetryAfter, until > .now { return .rateLimited }
    guard password == Data(Self.password.utf8) else {
      // 5 tries, then a 5 minute pause.
      wrongTries += 1
      if wrongTries >= 5 {
        wrongTries = 0
        state.authRetryAfter = .now + 300
        onEvent?(.status(state))
      }
      return .wrongPassword
    }
    wrongTries = 0
    state.authRetryAfter = nil
    authenticatedUntil = .now + GlanceXPC.authSeconds
    // The verified password is the one that gets sealed: with a face in place it replaces a stale one.
    if state.faceEnrolled { seal() }
    return .none
  }

  private func seal() {
    state.passwordStored = true
    if scenarioBlock == .stalePassword { scenarioBlock = .none }
    settle()
  }

  func setEnabled(_ enabled: Bool) async -> GlanceError {
    guard installed else { return .internalError }
    if enabled {
      guard authenticated else { return .notAuthenticated }
      guard state.faceEnrolled, state.passwordStored else { return .invalidArgument }
    }
    state.enabled = enabled
    settle()
    return .none
  }

  func beginEnrollment(mode: EnrollmentMode) async -> GlanceError {
    guard installed else { return .internalError }
    guard authenticated else { return .notAuthenticated }
    guard scan == nil else { return .busy }
    if let cameraError { return cameraError }
    let passes = mode == .add ? 1 : Tuning.enrollPasses
    scan = Task { [weak self] in
      // A frame of each hint, the straight look, then each circle a fifth of the ring at a time,
      // with the full ring held up between circles as glanced does.
      var frames: [(marks: UInt64, pass: Int, hint: EnrollmentHint)] =
        [.looking, .noFace, .moveCloser, .lookAtCamera, .holdStill, .holdStill].map { (0, 1, $0) }
      for pass in 1...passes {
        frames += (1...5).map { ((1 << UInt64($0 * 12)) - 1, pass, .turnHead) }
        if pass < passes { frames += Array(repeating: (EnrolmentRing.full, pass, .passDone), count: 4) }
      }
      for (index, frame) in frames.enumerated() {
        guard let self, (try? await Task.sleep(for: self.frameInterval)) != nil else { return }
        self.onEvent?(.progress(preview: Self.preview(frame: index), marks: frame.marks, pass: frame.pass,
                                passes: passes, hint: frame.hint))
      }
      guard let self else { return }
      self.scan = nil
      self.state.faceEnrolled = true
      self.onEvent?(.finished(.none))
      self.seal()
    }
    return .none
  }

  func cancelEnrollment() async {
    scan?.cancel()
    scan = nil
  }

  func removeFace() async -> GlanceError {
    guard installed else { return .internalError }
    state.faceEnrolled = false
    state.enabled = false
    settle()
    return .none
  }

  func wipe() async -> GlanceError {
    guard installed else { return .internalError }
    state.faceEnrolled = false
    state.passwordStored = false
    state.enabled = false
    scenarioBlock = .none
    settle()
    return .none
  }

  /// A drawn stand-in for the infrared preview: a lit head with two eyes in a dark room, drifting a little.
  static func preview(frame: Int, side: Int = 200) -> Preview {
    var pixels = [UInt8](repeating: 0, count: side * side)
    let centre = Double(side) / 2 + 5 * sin(Double(frame) / 2)
    for y in 0..<side {
      for x in 0..<side {
        let dx = (Double(x) - centre) / (Double(side) * 0.2)
        let dy = (Double(y) - Double(side) / 2) / (Double(side) * 0.27)
        let distance = dx * dx + dy * dy
        var value = distance < 1 ? 205 - 95 * distance : 26
        for eye in [-0.42, 0.42] where pow(dx - eye, 2) * 9 + pow(dy + 0.22, 2) * 30 < 0.25 { value = 70 }
        pixels[y * side + x] = UInt8(value)
      }
    }
    return Preview(data: Data(pixels), width: side, height: side)
  }
}
#endif
