import GlanceCore
import SwiftUI

/// "Show All…": every recorded unlock attempt, newest first.
struct HistorySheet: View {
  @Environment(Model.self) private var model

  private struct Row: Identifiable {
    let id: Int
    let event: UnlockEvent
  }

  private static let tableHeight: CGFloat = 33 + 13 * 24

  var body: some View {
    let rows = model.all.enumerated().map { Row(id: $0.offset, event: $0.element) }
    VStack(spacing: 0) {
      Table(rows) {
        TableColumn("Time") { Text(Words.time($0.event.at)).monospacedDigit() }
        TableColumn("Result") { Text(Words.resultName($0.event.result)) }
        TableColumn("Duration") { Text(Words.duration(milliseconds: $0.event.milliseconds)).monospacedDigit() }
          .width(80)
      }
      .alternatingRowBackgrounds(.disabled)
      // The header and 13 whole rows: no row is cut at the bottom edge.
      .frame(height: Self.tableHeight)
      HStack {
        Spacer()
        Button("Done") { model.sheet = nil }.keyboardShortcut(.defaultAction)
      }
      .padding(20)
    }
    .frame(width: 480)
    .onExitCommand { model.sheet = nil }
    .task { await model.loadAll() }
  }
}

/// "How Glance Protects Your Password", the Help menu's one page, in a window of its own.
/// docs/security-design.md, "The app's access (XPC)" and
/// "Known ceiling", in sentences a non-engineer can check. Change them together.
struct SecurityPage: View {
  static let title = "How Glance Protects Your Password"
  static let windowID = "help"
  let secureEnclave: Bool?   // nil: glanced has not answered, so claim neither

  var body: some View {
    let key = switch secureEnclave {
    case true?: "encrypted with a key held in its Secure Enclave"
    case false?: "encrypted with a key held in its Secure Enclave. That key is not available right now, so Glance cannot unlock"
    case nil: "encrypted"
    }
    VStack(alignment: .leading, spacing: 8) {
      Text("What Glance does").font(.headline)
      Text("""
        When the Brio's infrared camera sees your face, Glance types your login password into the lock screen. \
        The password is stored on this Mac only, \(key). \
        Camera images are never saved. This app never receives the stored password, the key or your face data. \
        After a restart, after 48 hours or after 5 failed scans, you type the password once yourself.
        """)
      Text("What it cannot stop").font(.headline).padding(.top, 8)
      Text("""
        Infrared face matching is in the class of Windows Hello, weaker than Face ID: a carefully made \
        infrared print of your face, held up at your desk, can pass. A program that already runs as root on the \
        unlocked Mac can get the password. A program running under your account gets no password from Glance, \
        but it can switch Glance off or show a fake password window. Type your login password only at the lock \
        screen or in Glance's own window.
        """)
    }
    .fixedSize(horizontal: false, vertical: true)
    .padding(20)
    .frame(width: 420)
  }
}
