import CoreGraphics
import Foundation
import GlanceCore
import Observation

/// The set-up sheet's state. One sheet serves four jobs; only the first two scan.
struct Setup {
  enum Purpose { case setUp, improve, storePassword, switchOn }
  enum Step { case password, scan, done }

  var purpose = Purpose.setUp
  var step = Step.password
  var passwordError: String?
  /// Counts wrong passwords; the field shakes once per step.
  var shakes = 0
  var busy = false
  var preview: CGImage?
  /// Bit i lit is mark i of the ring, clockwise from 12 o'clock (EnrolmentRing).
  var marks: UInt64 = 0
  var pass = 1
  var passes = 1
  var hint = EnrollmentHint.looking
  /// Why the scan cannot run (camera missing or busy): the circle shows it with Try Again.
  var failure: GlanceError?

  var scans: Bool { purpose == .setUp || purpose == .improve }
  /// The marks shown green: each lights from the direction the head turned. None while a
  /// failure is up, all once the face is set up.
  var shownMarks: UInt64 { failure != nil ? 0 : step == .done ? EnrolmentRing.full : marks }
  func lit(_ tick: Int) -> Bool { shownMarks >> UInt64(tick) & 1 == 1 }

  /// The bold line over `prompt` on the password step.
  var title: String {
    switch purpose {
    case .setUp: "Set Up Your Face"
    case .improve: "Improve Recognition"
    case .storePassword: "Update Login Password"
    case .switchOn: "Turn On Face Unlock"
    }
  }

  var prompt: String {
    switch purpose {
    case .setUp: "Enter your login password to set up your face."
    case .improve: "Enter your login password to improve recognition."
    case .storePassword: "Enter your login password to store it for face unlock."
    case .switchOn: "Enter your login password to turn on face unlock."
    }
  }
}

/// Everything the window shows. Views read it; the daemon and the snapshot runner write it.
@MainActor
@Observable
final class Model {
  enum Sheet: Identifiable {
    case setup, history
    var id: Self { self }
  }

  /// Rows under "Recent unlocks"; the rest is behind "Show All…".
  static let recentCount = 3
  /// Between a dropped connection and the next try.
  static let reconnectPause = Duration.seconds(2)

  var daemon: any Daemon { didSet { listen() } }
  /// nil after `loaded`: the daemon is not installed.
  var status: GlanceStatus?
  var loaded = false
  var recent: [UnlockEvent] = []
  var all: [UnlockEvent] = []
  var sheet: Sheet?
  var setup = Setup()
  var confirmRemove = false
  var confirmErase = false
  /// One per showing of the set-up sheet. A daemon answer that comes back to another showing,
  /// or to no sheet at all, is dropped.
  @ObservationIgnored private var session = 0
  /// A scan that hears nothing from the daemon for this long is given up. The daemon sends a
  /// hint with every frame, about two a second, so silence means it is stuck.
  @ObservationIgnored var scanSilence: Duration = .seconds(15)
  @ObservationIgnored private var beat = 0
  @ObservationIgnored private var reconnect: Task<Void, Never>?

  init(daemon: any Daemon) {
    self.daemon = daemon
    listen()
  }

  private func listen() {
    daemon.onEvent = { [weak self] in self?.handle($0) }
  }

  func refresh() async {
    status = await daemon.status()
    loaded = true
    recent = status == nil ? [] : await daemon.history(limit: Model.recentCount)
  }

  func loadAll() async {
    all = await daemon.history(limit: GlanceXPC.maxHistory)
  }

  func open(_ purpose: Setup.Purpose) {
    session += 1
    setup = Setup(purpose: purpose)
    sheet = .setup
  }

  private func live(_ id: Int) -> Bool { id == session && sheet == .setup }

  /// Leaves the set-up sheet and drops what it held, the last preview frame included.
  func closeSetup() async {
    // beginScan moves to the scan step before it asks the daemon, so this covers a request still under way.
    let scanning = setup.step == .scan
    session += 1
    sheet = nil
    setup = Setup()
    if scanning { await daemon.cancelEnrollment() }
    await refresh()
  }

  func setEnabled(_ enabled: Bool) async {
    // Switching on needs the password on this connection; switching off needs nothing.
    if await daemon.setEnabled(enabled) == .notAuthenticated, enabled { open(.switchOn) }
    await refresh()
  }

  /// The typed bytes' whole life in the app: the caller's one buffer, this call, the daemon.
  /// They are zeroed the moment the daemon has answered; `proceed` never sees them.
  func submit(password: inout Data) async {
    let id = session
    setup.busy = true
    let error = await daemon.authenticate(password: password)
    password.resetBytes(in: 0..<password.count)  // best effort: XPC holds its own copy until it is sent
    password = Data()
    // Cancelled while the daemon was checking: the answer belongs to a sheet that is gone.
    guard live(id) else { return }
    setup.busy = false
    await proceed(after: error, in: id)
  }

  private func proceed(after error: GlanceError, in id: Int) async {
    switch error {
    case .none:
      setup.passwordError = nil
      switch setup.purpose {
      case .setUp, .improve:
        await beginScan()
      case .storePassword:
        await closeSetup()
      case .switchOn:
        let refused = await daemon.setEnabled(true)
        guard live(id) else { return }
        if refused == .none { await closeSetup() } else { setup.passwordError = Words.failure(refused) }
      }
    case .rateLimited:
      await refresh()
      guard live(id) else { return }
      setup.passwordError = Words.rateLimited(until: status?.authRetryAfter)
    case .wrongPassword, .invalidArgument:
      // The try that trips the limiter is answered "wrong" too; say that the pause has begun.
      await refresh()
      guard live(id) else { return }
      if let until = status?.authRetryAfter, until > .now {
        setup.passwordError = Words.rateLimited(until: until)
      } else {
        setup.passwordError = Words.wrongPassword
      }
      setup.shakes += 1
    default:
      setup.passwordError = Words.failure(error)
    }
  }

  func beginScan() async {
    let id = session
    setup.step = .scan
    setup.failure = nil
    setup.preview = nil
    setup.marks = 0
    setup.pass = 1
    setup.passes = setup.purpose == .improve ? 1 : Tuning.enrollPasses
    setup.hint = .looking
    let error = await daemon.beginEnrollment(mode: setup.purpose == .improve ? .add : .replace)
    guard live(id) else { return }
    if error == .notAuthenticated {
      setup.step = .password
      setup.passwordError = Words.failure(error)
    } else if error != .none {
      setup.failure = error
    } else {
      watchScan()
    }
  }

  /// Restarted by every frame; fires only when none came for `scanSilence`.
  private func watchScan() {
    beat += 1
    let mine = beat, id = session
    Task {
      try? await Task.sleep(for: scanSilence)
      guard mine == beat, live(id), setup.step == .scan, setup.failure == nil else { return }
      setup.failure = .internalError
      await daemon.cancelEnrollment()
    }
  }

  func removeFace() async {
    _ = await daemon.removeFace()
    await refresh()
  }

  func erase() async {
    _ = await daemon.wipe()
    await refresh()
  }

  private func handle(_ event: DaemonEvent) {
    switch event {
    case .status(let status):
      self.status = status
      Task { recent = await daemon.history(limit: Model.recentCount) }
    case .progress(let preview, let marks, let pass, let passes, let hint):
      guard sheet == .setup, setup.step == .scan, setup.failure == nil else { return }
      setup.preview = preview.image
      setup.marks = marks
      setup.pass = pass
      setup.passes = passes
      setup.hint = hint
      watchScan()
    case .finished(let error):
      guard sheet == .setup, setup.step == .scan else { return }
      if error == .none {
        setup.step = .done
      } else {
        setup.failure = error
      }
      Task { await refresh() }
    case .disconnected:
      // The daemon went away mid-scan: say so instead of waiting for frames that will not come.
      guard sheet == .setup, setup.step == .scan, setup.failure == nil else {
        // The main window shows what is true now, not the last answer. After a pause: a daemon
        // that refuses the app drops the next connection too, and that would loop without one.
        // One retry at a time: drops that come in during the pause share it.
        guard reconnect == nil else { return }
        reconnect = Task {
          try? await Task.sleep(for: Model.reconnectPause)
          reconnect = nil
          await refresh()
        }
        return
      }
      setup.failure = .internalError
    }
  }
}
