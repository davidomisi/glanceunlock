import GlanceCore
import SwiftUI

/// Password, scan, done: three steps in one sheet, laid out the way the iPhone sets up Face ID.
/// "Update…" and switching on use the password step alone, without the circle.
struct SetupSheet: View {
  @Environment(Model.self) private var model
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  /// The typed password. Emptied the moment it is sent; it goes nowhere else.
  @State private var password = ""
  @FocusState private var fieldFocused: Bool

  var body: some View {
    let setup = model.setup
    let detail = detail(setup)
    return VStack(spacing: 0) {
      if setup.scans {
        circle(setup)
        // The title keeps one place on every step: only what is under it changes.
        Spacer().frame(height: 28)
      } else {
        // Storing a password alone: a key where the circle would be.
        Image(systemName: "key.fill")
          .resizable()
          .scaledToFit()
          .frame(width: 44, height: 44)
          .foregroundStyle(.secondary)
          .accessibilityHidden(true)
          .padding(.bottom, 20)
      }
      VStack(spacing: 8) {
        Text(title(setup))
          .font(.title.bold())
          .multilineTextAlignment(.center)
        if !detail.isEmpty {
          Text(detail)
            .font(.title3)
            .lineSpacing(3)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .lineLimit(3)
            .fixedSize(horizontal: false, vertical: true)
        }
        if setup.step == .password {
          passwordField(setup).padding(.top, 12)
        }
      }
      Spacer(minLength: 12)
      buttons(setup)
    }
    .padding(.horizontal, 48)
    .padding(.top, 40)
    .padding(.bottom, 20)
    // One size for every step of a scan: the circle and "Cancel" never move.
    .frame(width: 460, height: setup.scans ? 590 : nil)
  }

  private func title(_ setup: Setup) -> String {
    if setup.step == .password { return setup.title }
    if setup.failure != nil { return "The scan did not finish." }
    return setup.step == .done ? "Your face is set up." : Words.hint(setup.hint, pass: setup.pass)
  }

  private func detail(_ setup: Setup) -> String {
    if setup.step == .password { return setup.prompt }
    if let failure = setup.failure { return Words.failure(failure) }
    if setup.step == .done { return "" }
    if setup.hint == .passDone { return "" }
    if setup.hint == .turnHead { return "Roll your head gently, as if drawing a circle with your nose." }
    return setup.purpose == .improve ? "Sit the way you usually do, with or without glasses." : "Keep your face in the circle."
  }

  private func passwordField(_ setup: Setup) -> some View {
    VStack(spacing: 8) {
      // The lock screen's field: no border, a filled capsule as wide as the button.
      SecureField("Login password", text: $password)
        .textFieldStyle(.plain)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.fill.tertiary, in: Capsule())
        .focused($fieldFocused)
        .modifier(Shake(animatableData: CGFloat(setup.shakes)))
        .animation(reduceMotion ? nil : .linear(duration: 0.4), value: setup.shakes)
        .onAppear { fieldFocused = true }
      // The space is always there, so a refused password does not move the buttons.
      Text(setup.passwordError ?? " ")
        .font(.callout)
        .foregroundStyle(.red)
        .multilineTextAlignment(.center)
        .lineLimit(2, reservesSpace: true)
        .accessibilityHidden(setup.passwordError == nil)
    }
  }

  /// The circle and its marks. Each mark turns green when the head turns its way, and grows
  /// outward from 14 to 20 pt, as Face ID's do.
  private func circle(_ setup: Setup) -> some View {
    let done = setup.step == .done
    return ZStack {
      // The inner end of a mark stays put; lit, the ring is 260 pt across.
      MarkRing(count: EnrolmentRing.count, inner: 110, length: 14, grown: 20, width: 3, lit: setup.lit)
      .animation(reduceMotion ? nil : .easeOut(duration: 0.25), value: setup.shownMarks)
      .accessibilityElement()
      .accessibilityLabel("\(setup.shownMarks.nonzeroBitCount) of \(EnrolmentRing.count), scan \(setup.pass) of \(setup.passes)")

      ZStack {
        if setup.failure != nil {
          Image(systemName: "video.slash")
            .resizable()
            .scaledToFit()
            .fontWeight(.light)
            .frame(width: 104, height: 104)
            .foregroundStyle(.secondary)
            .accessibilityHidden(true)
        } else {
          // Before the first frame: the empty lens, where the picture will be.
          Circle()
            .fill(.fill.tertiary)
            .frame(width: 200, height: 200)
            .accessibilityHidden(true)
            .opacity(setup.preview == nil && !done ? 1 : 0)
          if let preview = setup.preview {
            // The infrared frame, mirrored so moving left moves the picture left.
            Image(preview, scale: 1, label: Text("Camera preview"))
              .resizable()
              .interpolation(.medium)
              .scaledToFill()
              .frame(width: 200, height: 200)
              .scaleEffect(x: -1, y: 1)
              .clipShape(Circle())
              // An infrared frame is mostly black: without an edge it sinks into a dark sheet.
              .overlay(Circle().strokeBorder(.quaternary, lineWidth: 1))
              .opacity(done ? 0 : 1)
          }
          Image(systemName: "checkmark")
            .resizable()
            .scaledToFit()
            .fontWeight(.medium)
            .frame(width: 72, height: 72)
            .foregroundStyle(.green)
            .opacity(done ? 1 : 0)
            .accessibilityHidden(true)
        }
      }
      .animation(reduceMotion ? nil : .easeOut(duration: 0.3), value: done)
    }
    .frame(width: 260, height: 260)
  }

  private func buttons(_ setup: Setup) -> some View {
    // While frames come in there is nothing to press.
    let waiting = setup.step == .scan && setup.failure == nil
    let done = setup.step == .done
    return VStack(spacing: 8) {
      if !waiting {
        Button {
          switch setup.step {
          case .password: send()
          case .scan: Task { await model.beginScan() }
          case .done: close()
          }
        } label: {
          Text(primary(setup)).frame(maxWidth: .infinity)
        }
        // The system's own Liquid Glass capsule, as wide as the field above it.
        .buttonSizing(.flexible)
        .buttonStyle(.glassProminent)
        .buttonBorderShape(.capsule)
        .controlSize(.extraLarge)
        .keyboardShortcut(.defaultAction)
        .disabled(setup.step == .password && (password.isEmpty || setup.busy))
      }

      Button("Cancel", role: .cancel) { close() }
        .buttonStyle(.borderless)
        .controlSize(.large)
        .keyboardShortcut(.cancelAction)
        .disabled(done)
        .opacity(done ? 0 : 1)
    }
  }

  private func primary(_ setup: Setup) -> String {
    switch setup.step {
    case .password: setup.purpose == .setUp ? "Get Started" : "Continue"
    case .scan: "Try Again"
    case .done: "Done"
    }
  }

  private func send() {
    // One buffer, owned by this task; Model.submit zeroes it once the daemon has answered.
    var typed = Data(password.utf8)
    password = ""
    Task { await model.submit(password: &typed) }
  }

  private func close() {
    password = ""
    Task { await model.closeSetup() }
  }
}

/// A ring of short radial marks, clockwise from 12 o'clock. A lit mark is green and grows outward
/// from `length` to `grown`; unlit marks are `.secondary`, so the ring keeps 3:1 against the sheet.
/// The set-up circle and the face in the main window are both one of these.
struct MarkRing: View {
  let count: Int
  let inner: CGFloat
  let length: CGFloat
  let grown: CGFloat
  let width: CGFloat
  let lit: (Int) -> Bool

  var body: some View {
    ZStack {
      ForEach(0..<count, id: \.self) { tick in
        let on = lit(tick), size = on ? grown : length
        Capsule()
          .fill(on ? AnyShapeStyle(.green) : AnyShapeStyle(.secondary))
          .frame(width: width, height: size)
          .offset(y: -(inner + size / 2))
          .rotationEffect(.degrees(Double(tick) * 360 / Double(count)))
      }
    }
    .frame(width: 2 * (inner + grown), height: 2 * (inner + grown))
  }
}

/// The sideways shake of a refused password field, once per wrong try.
private struct Shake: GeometryEffect {
  var animatableData: CGFloat

  func effectValue(size: CGSize) -> ProjectionTransform {
    ProjectionTransform(CGAffineTransform(translationX: 8 * sin(animatableData * .pi * 6), y: 0))
  }
}
