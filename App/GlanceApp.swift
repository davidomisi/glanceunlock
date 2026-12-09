import SwiftUI

/// Glance.app: one fixed window over the root daemon, and the Help menu's page in a window of its own.
/// Debug builds also take `--demo <scenario>` (DemoDaemon.swift) and `--snapshot <dir>` (Snapshot.swift).
@main
struct GlanceApp: App {
  @NSApplicationDelegateAdaptor private var delegate: AppDelegate
  @State private var model = Model(daemon: GlanceApp.daemon())

  var body: some Scene {
    Window("Glance", id: "main") {
      MainView()
        .environment(model)
        #if DEBUG
        .task {
          if let directory = GlanceApp.argument("--snapshot") { await Snapshot.run(into: directory, model: model) }
        }
        #endif
    }
    .windowResizability(.contentSize)
    .commands { CommandGroup(replacing: .help) { HelpCommand() } }

    // Opened by the Help menu and by the "?" button in the main window.
    Window(SecurityPage.title, id: SecurityPage.windowID) {
      SecurityPage(secureEnclave: model.status?.secureEnclave)
    }
    .windowResizability(.contentSize)
  }

  static func argument(_ name: String) -> String? {
    let arguments = CommandLine.arguments
    guard let index = arguments.firstIndex(of: name), index + 1 < arguments.count else { return nil }
    return arguments[index + 1]
  }

  @MainActor
  private static func daemon() -> any Daemon {
    #if DEBUG
    if let scenario = argument("--demo") { return DemoDaemon(scenario: scenario) }
    if argument("--snapshot") != nil { return DemoDaemon(scenario: "none") }
    #endif
    return XPCDaemon()
  }
}

private struct HelpCommand: View {
  @Environment(\.openWindow) private var openWindow

  var body: some View {
    Button(SecurityPage.title) { openWindow(id: SecurityPage.windowID) }
  }
}

/// SwiftUI quits on its own only when the app's one scene is a single window; the Help window makes two.
private final class AppDelegate: NSObject, NSApplicationDelegate {
  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}
