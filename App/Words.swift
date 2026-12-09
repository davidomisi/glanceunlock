import Foundation
import GlanceCore

/// Every sentence the app derives from daemon state. Pure, so the tests pin the copy.
/// English and a 24-hour clock always.
enum Words {
  struct StatusLine: Equatable {
    var text: String
    /// Only the stale password asks the owner to do something: orange, with a warning mark.
    var needsAction = false
  }

  /// The one line under the switch: what happens at the next lock.
  static func statusLine(_ block: GlanceBlock) -> StatusLine {
    switch block {
    case .none: StatusLine(text: "Ready. Tap a key and look at the camera.")
    case .disabled: StatusLine(text: "Off. The lock screen asks for your password.")
    case .noFace: StatusLine(text: "Add your face above to turn this on.")
    case .noPassword: StatusLine(text: "No login password stored. Update it below.")
    case .stalePassword: StatusLine(text: "Stored password no longer works. Update it below.", needsAction: true)
    case .notArmed: StatusLine(text: "Password needed once: the Mac restarted.")
    case .tooManyFailures: StatusLine(text: "Password needed once: your face was not recognised 5 times.")
    case .passwordAge: StatusLine(text: "Password needed once: 48 hours since you last typed it.")
    case .cameraChanged: StatusLine(text: "The Brio was unplugged while locked: type your password once. Or it is not the enrolled camera and port.")
    case .lidOpen: StatusLine(text: "Not at your desk: the lid is open.")
    case .displayMissing: StatusLine(text: "Not at your desk: a monitor is missing.")
    case .cameraMissing: StatusLine(text: "Not at your desk: the Brio is not connected.")
    }
  }

  /// The history table's result column.
  static func resultName(_ result: UnlockEvent.Result) -> String {
    switch result {
    case .unlocked: "Unlocked"
    // A failed liveness check reads the same as no match: the list does not coach a spoof.
    case .noMatch, .notLive: "Face not recognised"
    case .noFace: "No face seen"
    case .stalePassword: "Stored password refused"
    case .aborted: "Scan stopped"
    }
  }

  /// A row under "Recent unlocks".
  static func result(_ event: UnlockEvent) -> String {
    event.result == .unlocked ? "Unlocked in \(duration(milliseconds: event.milliseconds))" : resultName(event.result)
  }

  static func duration(milliseconds: Int) -> String {
    String(format: "%.1f s", Double(milliseconds) / 1000)
  }

  static func clock(_ date: Date, calendar: Calendar = .current) -> String {
    let parts = calendar.dateComponents([.hour, .minute], from: date)
    return String(format: "%02d:%02d", parts.hour ?? 0, parts.minute ?? 0)
  }

  /// "Today 09:14", "Yesterday 23:59", "28 Nov 07:05", and the year once it is not this one.
  static func time(_ date: Date, now: Date = .now, calendar: Calendar = .current) -> String {
    let day: String
    if calendar.isDate(date, inSameDayAs: now) {
      day = "Today"
    } else if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: yesterday) {
      day = "Yesterday"
    } else {
      let style = Date.FormatStyle(locale: Locale(identifier: "en_GB"), calendar: calendar, timeZone: calendar.timeZone)
        .day().month(.abbreviated)
      day = date.formatted(calendar.isDate(date, equalTo: now, toGranularity: .year) ? style : style.year())
    }
    return "\(day) \(clock(date, calendar: calendar))"
  }

  static func rateLimited(until: Date?, calendar: Calendar = .current) -> String {
    guard let until else { return "Too many attempts. Try again in 5 minutes." }
    return "Too many attempts. Try again at \(clock(until, calendar: calendar))."
  }

  static let wrongPassword = "That password is not correct."

  /// The set-up sheet's title while frames come in. `pass`: which head circle this is.
  static func hint(_ hint: EnrollmentHint, pass: Int = 1) -> String {
    switch hint {
    case .looking, .lookAtCamera: "Look at the camera"
    case .noFace: "No face in view"
    case .moveCloser: "Move a little closer"
    case .holdStill: "Look straight at the camera"
    case .turnHead: pass > 1 ? "Move your head slowly to complete the circle a second time." : "Move your head slowly to complete the circle."
    case .passDone: "First scan complete."
    }
  }

  /// What went wrong, and what to do. Shown where the refused action was asked for.
  static func failure(_ error: GlanceError) -> String {
    switch error {
    case .cameraMissing: "The Brio is not connected. Plug it in and try again."
    case .cameraBusy: "Another app is using the Brio. Close it and try again."
    case .notAtDesk: "Glance could not read your desk. Try again."
    case .busy: "Glance is in the middle of another scan. Try again in a moment."
    case .notAuthenticated: "More than 5 minutes passed. Enter your login password again."
    case .rateLimited: rateLimited(until: nil)
    case .wrongPassword, .invalidArgument: wrongPassword
    case .none, .internalError: "Something went wrong inside Glance. Try again."
    }
  }
}
