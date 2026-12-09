import AppKit
import GlanceCore
import SwiftUI

/// The one window, in the idiom of System Settings' "Touch ID & Password" pane.
struct MainView: View {
  @Environment(Model.self) private var model
  @Environment(\.openWindow) private var openWindow

  var body: some View {
    @Bindable var model = model
    Group {
      if let status = model.status {
        settings(status)
      } else if model.loaded {
        notInstalled
      } else {
        Color.clear.frame(height: 320)
      }
    }
    .frame(width: 520)
    .task { await model.refresh() }
    // Coming back from Terminal after an install, or from the lock screen: read the state again.
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
      Task { await model.refresh() }
    }
    .sheet(item: $model.sheet) { sheet in
      switch sheet {
      case .setup: SetupSheet().interactiveDismissDisabled()
      case .history: HistorySheet()
      }
    }
    .confirmationDialog("Remove your face from Glance?", isPresented: $model.confirmRemove) {
      Button("Remove Face", role: .destructive) { Task { await model.removeFace() } }
    } message: {
      Text("Face unlock switches off until you set up your face again. The stored password stays.")
    }
    .confirmationDialog("Erase all Glance data?", isPresented: $model.confirmErase) {
      Button("Erase", role: .destructive) { Task { await model.erase() } }
    } message: {
      // The system dialog draws its message in its own font; the command gets its own line.
      Text("This deletes the stored password, your face and the key that locks them. The program itself stays installed. To remove it, run in Terminal:\nsudo tools/uninstall.sh")
    }
  }

  private func settings(_ status: GlanceStatus) -> some View {
    VStack(alignment: .leading, spacing: 0) {
      // The header a System Settings pane opens with: its icon, its name, one line on what it does.
      HStack(spacing: 12) {
        Image(nsImage: NSApp.applicationIconImage)
          .resizable()
          .frame(width: 48, height: 48)
          .accessibilityHidden(true)
        VStack(alignment: .leading, spacing: 2) {
          Text("Face Unlock").font(.headline)
          Text("Unlocks this Mac when the Brio sees your face.")
            .font(.subheadline)
            .foregroundStyle(.secondary)
        }
        Spacer(minLength: 0)
      }
      .padding(.vertical, 12)
      .padding(.horizontal, Self.inset)
      .background(.fill.quaternary, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
      // The face and the way to add one, as the pane shows "Finger 1" and "Add Fingerprint".
      HStack(alignment: .top, spacing: 44) {
        if status.faceEnrolled {
          // The last screen of the set-up sheet, small: the full ring round its checkmark.
          FaceTile(name: "Your Face") {
            ZStack {
              MarkRing(count: 30, inner: 12, length: 4, grown: 5, width: 1.5) { _ in true }
              Image(systemName: "checkmark").font(.system(size: 13, weight: .semibold)).foregroundStyle(.green)
            }
            .accessibilityHidden(true)
          }
          Button { model.open(.improve) } label: { FaceTile(name: "Improve Recognition") { AddMark() } }
        } else {
          Button { model.open(.setUp) } label: { FaceTile(name: "Add Face") { AddMark() } }
        }
      }
      .buttonStyle(.plain)
      .frame(maxWidth: .infinity)
      .padding(.vertical, 16)
      box {
        row {
          VStack(alignment: .leading, spacing: 2) {
            Text("Unlock with your face")
            StatusLineView(line: Words.statusLine(status.block))
          }
        } control: {
          Toggle("Unlock with your face", isOn: Binding(get: { status.enabled }, set: { on in Task { await model.setEnabled(on) } }))
            .labelsHidden()
            .toggleStyle(.switch)
            // Off is always allowed. On needs a face and a stored password first.
            .disabled(!status.enabled && !(status.faceEnrolled && status.passwordStored))
        }
      }

      // The daemon seals a password together with a face: before one there is nothing to store,
      // and the one next action is the plus above.
      if status.faceEnrolled {
        heading("Login Password").padding(.top, 24)
        box {
          row {
            Text(!status.passwordStored ? "Not stored yet."
              : status.secureEnclave ? "Kept on this Mac only, locked to its Secure Enclave."
              : "Kept on this Mac only. Its Secure Enclave key is not available right now.")
          } control: {
            // When the stored password is the reason face unlock stopped, this is the fix: prominent.
            if status.block == .stalePassword {
              Button("Update…") { model.open(.storePassword) }.buttonStyle(.borderedProminent)
            } else {
              Button("Update…") { model.open(.storePassword) }
            }
          }
        }
      }

      HStack(alignment: .firstTextBaseline) {
        heading("Recent Unlocks")
        Spacer()
        if !model.recent.isEmpty {
          Button("Show All…") { model.sheet = .history }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .padding(.trailing, Self.inset)
        }
      }
      .padding(.top, 24)
      box {
        if model.recent.isEmpty {
          row {
            Text("No unlocks yet. Lock the Mac with Control-Command-Q and tap a key.").foregroundStyle(.secondary)
          } control: {
            EmptyView()
          }
        } else {
          ForEach(Array(model.recent.prefix(Model.recentCount).enumerated()), id: \.offset) { index, event in
            if index > 0 { Divider() }
            row {
              Text(Words.time(event.at)).monospacedDigit()
            } control: {
              Text(Words.result(event)).foregroundStyle(.secondary)
            }
          }
        }
      }

      HStack(spacing: 16) {
        // System Settings' own buttons, as its "Erase All Content and Settings…" is one.
        if status.faceEnrolled {
          Button("Remove Face…", role: .destructive) { model.confirmRemove = true }
        }
        Button("Erase Glance Data…", role: .destructive) { model.confirmErase = true }
        Spacer()
        HelpLink { openWindow(id: SecurityPage.windowID) }
      }
      .padding(.top, 16)
    }
    .padding(20)
  }

  /// How far a box sets its rows in; headings and captions line up with the row text.
  private static let inset: CGFloat = 16

  private func heading(_ text: String) -> some View {
    Text(text).font(.title3.bold()).padding(.leading, Self.inset)
  }

  /// A group as System Settings draws it: a filled, rounded box. The grouped `Form` of SwiftUI
  /// keeps a smaller radius and an outline that the "Touch ID & Password" pane does not have.
  private func box(@ViewBuilder _ rows: () -> some View) -> some View {
    VStack(spacing: 0, content: rows)
      .padding(.horizontal, Self.inset)
      .background(.fill.quaternary, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
      .padding(.top, 8)
  }

  private func row(@ViewBuilder _ label: () -> some View, @ViewBuilder control: () -> some View) -> some View {
    HStack {
      label()
      Spacer(minLength: 12)
      control()
    }
    .frame(minHeight: 20)
    .padding(.vertical, 12)
  }

  private var notInstalled: some View {
    ContentUnavailableView {
      Label("Glance is not installed", systemImage: "eye.slash")
    } description: {
      Text("In Terminal, from the glance folder, run:")
      Text("sudo tools/install.sh")
        .font(.body.monospaced())
        .foregroundStyle(.primary)
        .textSelection(.enabled)
    }
    .frame(height: 320)
  }
}

/// A mark over its name: the enrolled face, or the round plus that adds to it.
private struct FaceTile<Mark: View>: View {
  let name: String
  @ViewBuilder var mark: Mark

  var body: some View {
    VStack(spacing: 6) {
      mark
        .foregroundStyle(.secondary)
        .frame(height: 36)
      Text(name)
        .font(.subheadline)
        .fontWeight(.regular)
        .foregroundStyle(.primary)
    }
    .contentShape(Rectangle())
  }
}

private struct AddMark: View {
  var body: some View {
    Image(systemName: "plus.circle.fill")
      .font(.largeTitle)
      .symbolRenderingMode(.hierarchical)
  }
}

/// Always exactly one line, so the block keeps its height whatever the daemon reports.
private struct StatusLineView: View {
  let line: Words.StatusLine

  var body: some View {
    HStack(spacing: 4) {
      if line.needsAction {
        // Orange on the mark only: orange text is not legible on the light form.
        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).accessibilityLabel("Needs attention")
      }
      Text(line.text)
    }
    .font(.subheadline)
    .lineLimit(1)
    .foregroundStyle(line.needsAction ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
    .accessibilityElement(children: .combine)
  }
}
