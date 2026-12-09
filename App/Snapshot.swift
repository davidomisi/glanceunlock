#if DEBUG
import AppKit
import GlanceCore

/// `--snapshot <dir>`: puts the real window through the review states on the demo daemon, writes
/// each one as PNG in light and dark, prints the window height per status line, then quits.
/// Drawn from inside the process (cacheDisplay), since a screen capture needs a person at the Mac.
@MainActor
enum Snapshot {
  static func run(into directory: String, model: Model) async {
    try? FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
    let shots: [(name: String, scenario: String, arrange: (Model) -> Void)] = [
      ("main-stale", "stalePassword", { _ in }),
      ("main-ready", "none", { _ in }),
      ("main-longest-line", "tooManyFailures", { _ in }),
      ("main-fresh", "fresh", { _ in }),
      ("not-installed", "notInstalled", { _ in }),
      ("setup-password", "fresh", { $0.open(.setUp) }),
      ("improve-password", "none", { $0.open(.improve) }),
      ("setup-wrong-password", "fresh", { $0.open(.setUp); $0.setup.passwordError = Words.wrongPassword }),
      ("setup-rate-limited", "fresh", { $0.open(.setUp); $0.setup.passwordError = Words.rateLimited(until: .now + 300) }),
      ("store-password", "stalePassword", { $0.open(.storePassword) }),
      ("setup-password-again", "fresh", { $0.open(.setUp); $0.setup.passwordError = Words.failure(.notAuthenticated) }),
      ("setup-scan-waiting", "fresh", { scan($0, hint: .looking); $0.setup.preview = nil }),
      ("setup-centre", "fresh", { scan($0, hint: .holdStill) }),
      // Mid-circle: the marks from 1 to 5 o'clock lit, the way a sweep leaves them.
      ("setup-scan", "fresh", { scan($0, marks: arc(5, 25), hint: .turnHead) }),
      ("setup-pass-done", "fresh", { scan($0, marks: EnrolmentRing.full, hint: .passDone) }),
      ("setup-scan-2", "fresh", { scan($0, marks: arc(50, 22), pass: 2, hint: .turnHead) }),
      ("setup-done", "fresh", { scan($0, marks: EnrolmentRing.full, pass: 2, step: .done) }),
      ("setup-camera-missing", "fresh", { scan($0); $0.setup.failure = .cameraMissing }),
      // What 15 seconds without a frame and a lost daemon both end in.
      ("setup-no-frames", "fresh", { scan($0, marks: arc(5, 25), hint: .turnHead); $0.setup.failure = .internalError }),
      ("improve-scan", "none", { scan($0, marks: arc(30, 20), hint: .turnHead, purpose: .improve) }),
      ("history", "stalePassword", { $0.sheet = .history }),
      ("erase-confirm", "none", { $0.confirmErase = true }),
    ]
    let appearances = [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)]
    for shot in shots {
      for (suffix, appearance) in appearances {
        NSApp.appearance = NSAppearance(named: appearance)
        await show(shot.scenario, on: model)
        shot.arrange(model)
        try? await Task.sleep(for: .seconds(1.2))
        write("\(directory)/\(shot.name)-\(suffix).png", window: window)
      }
    }
    // The security page is opened through the Help menu's own item, so the files show the command works.
    for (suffix, appearance) in appearances {
      NSApp.appearance = NSAppearance(named: appearance)
      let help = NSApp.mainMenu?.items.compactMap(\.submenu).first { $0.indexOfItem(withTitle: SecurityPage.title) >= 0 }
      help?.performActionForItem(at: help?.indexOfItem(withTitle: SecurityPage.title) ?? 0)
      try? await Task.sleep(for: .seconds(1.2))
      write("\(directory)/help-security-\(suffix).png", window: NSApp.windows.first { $0.title == SecurityPage.title })
    }
    // The status block must keep one height whatever the daemon reports.
    let blocks: [GlanceBlock] = [.none, .disabled, .noFace, .noPassword, .stalePassword, .notArmed, .tooManyFailures,
                                 .passwordAge, .cameraChanged, .lidOpen, .displayMissing, .cameraMissing]
    for block in blocks {
      await show(block.rawValue, on: model)
      print("height \(block.rawValue): \(window?.frame.height ?? -1)")
    }
    exit(0)
  }

  private static var window: NSWindow? { NSApp.windows.first { $0.title == "Glance" } }

  private static func show(_ scenario: String, on model: Model) async {
    model.sheet = nil
    model.confirmErase = false
    model.setup = Setup()
    model.daemon = DemoDaemon(scenario: scenario)
    await model.refresh()
    try? await Task.sleep(for: .seconds(0.8))
  }

  private static func scan(_ model: Model, marks: UInt64 = 0, pass: Int = 1, hint: EnrollmentHint = .holdStill,
                           step: Setup.Step = .scan, purpose: Setup.Purpose = .setUp) {
    model.open(purpose)
    model.setup.step = step
    model.setup.preview = DemoDaemon.preview(frame: 3).image
    model.setup.marks = marks
    model.setup.pass = pass
    model.setup.passes = purpose == .improve ? 1 : Tuning.enrollPasses
    model.setup.hint = hint
  }

  /// `length` marks lit from `from`, clockwise, wrapping past 12 o'clock.
  private static func arc(_ from: Int, _ length: Int) -> UInt64 {
    (0..<length).reduce(0) { $0 | 1 << UInt64((from + $1) % EnrolmentRing.count) }
  }

  /// The sheet or dialog when one is up, the window otherwise, each with its frame.
  private static func write(_ path: String, window: NSWindow?) {
    guard let window else { return print("snapshot: no window for \(path)") }
    let target = window.attachedSheet ?? window
    guard let view = target.contentView?.superview ?? target.contentView,
          let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return print("snapshot: nothing to draw for \(path)") }
    if window.attachedSheet != nil {
      // cacheDisplay leaves a system dialog's material out. The plain window colour goes under it,
      // so in these files a dialog's backdrop is a stand-in, not the real material.
      NSGraphicsContext.saveGraphicsState()
      NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
      target.effectiveAppearance.performAsCurrentDrawingAppearance {
        NSColor.windowBackgroundColor.setFill()
        view.bounds.fill()
      }
      NSGraphicsContext.restoreGraphicsState()
    }
    view.cacheDisplay(in: view.bounds, to: bitmap)
    do {
      try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
      print("snapshot: \(path) \(Int(view.bounds.width))x\(Int(view.bounds.height))\(window.attachedSheet == nil ? "" : " (sheet)")")
    } catch {
      print("snapshot: \(path) failed: \(error.localizedDescription)")
    }
  }
}
#endif
