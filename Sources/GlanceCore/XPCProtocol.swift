// The whole surface between Glance.app (untrusted, the user's uid) and glanced (root).
// docs/security-design.md, "The app's access (XPC)", says which call needs what.
// Change this file and that table together.
//
// Rules both sides follow:
// - The app connects with NSXPCConnection(machServiceName:options: .privileged). Its first call
//   on every connection is status(), which carries nothing; it sends anything else only after
//   that reply arrived from uid 0 with a matching protocolVersion. The peer's uid is not valid
//   before the first reply (measured on macOS 27.2.1), so it cannot be checked earlier.
//   A per-user agent can register the same name; only the system domain holds the real daemon.
// - glanced handles every call on one actor and checks uid, authentication and its expiry when
//   the call executes, not when it arrives. Every reply block is called exactly once.
// - Adding a case to any enum here bumps protocolVersion: the app cannot decode a value it
//   does not know, and a version mismatch is the one mismatch it reports.
// - JSON uses ISO 8601 dates (JSONEncoder.dateEncodingStrategy = .iso8601).
import Foundation

public enum GlanceXPC {
  public static let machService = "app.glanceunlock.glance.daemon"
  public static let appIdentifier = "app.glanceunlock.glance"
  public static let protocolVersion = 2
  /// Longer input is refused before it reaches OpenDirectory.
  public static let maxPasswordBytes = 1024
  public static let maxHistory = 500
  /// An authenticate() stays good this long, on the connection that made it.
  public static let authSeconds: TimeInterval = 300
}

/// Why a call was refused. Raw values cross XPC as Int.
public enum GlanceError: Int, Codable, Sendable {
  case none = 0
  case notAuthenticated = 1   // needs authenticate() on this connection within authSeconds
  case wrongPassword = 2
  case rateLimited = 3        // too many wrong passwords; authRetryAfter in GlanceStatus
  case cameraMissing = 4
  case cameraBusy = 5
  case notAtDesk = 6          // no longer sent: enrolment records the desk as it is
  case busy = 7               // an enrolment or scan is already running
  case internalError = 8
  case invalidArgument = 9    // out-of-range mode, oversized password
}

/// The one reason face unlock will not run at the next lock. The app turns it into its status line.
public enum GlanceBlock: String, Codable, Sendable {
  case none                 // ready
  case disabled
  case noFace
  case noPassword
  case stalePassword        // the stored password failed once; re-enter it
  case notArmed             // no password login seen since boot
  case tooManyFailures      // 5 scans saw a face and did not unlock
  case passwordAge          // 48 hours since an unlock Glance did not perform
  case cameraChanged        // another Brio, another port, two Brios, or the Brio left the bus while locked
  case lidOpen              // enrolled with the lid closed, and it is not closed now
  case displayMissing
  case cameraMissing
}

/// JSON-encoded reply of status(). No secrets, no biometric data, no scores.
public struct GlanceStatus: Codable, Sendable, Equatable {
  public var protocolVersion: Int
  public var version: String
  public var enabled: Bool
  public var faceEnrolled: Bool
  public var passwordStored: Bool
  public var block: GlanceBlock
  public var passwordRequiredAt: Date?  // when the 48 hours run out; nil when not armed
  public var lastUnlock: Date?
  public var authRetryAfter: Date?      // set while authenticate() is rate limited
  public var secureEnclave: Bool        // false: no enclave key is loaded, so nothing can be sealed or opened

  public init(protocolVersion: Int = GlanceXPC.protocolVersion, version: String, enabled: Bool,
              faceEnrolled: Bool, passwordStored: Bool, block: GlanceBlock,
              passwordRequiredAt: Date?, lastUnlock: Date?, authRetryAfter: Date?, secureEnclave: Bool) {
    self.protocolVersion = protocolVersion; self.version = version; self.enabled = enabled
    self.faceEnrolled = faceEnrolled; self.passwordStored = passwordStored; self.block = block
    self.passwordRequiredAt = passwordRequiredAt; self.lastUnlock = lastUnlock
    self.authRetryAfter = authRetryAfter; self.secureEnclave = secureEnclave
  }
}

/// One line of unlock history (JSON array in history()). No score: a per-attempt score would
/// let someone tune a spoof against it.
public struct UnlockEvent: Codable, Sendable, Equatable {
  public enum Result: String, Codable, Sendable { case unlocked, noFace, noMatch, notLive, stalePassword, aborted }
  public var at: Date
  public var result: Result
  public var milliseconds: Int

  public init(at: Date, result: Result, milliseconds: Int) {
    self.at = at; self.result = result; self.milliseconds = milliseconds
  }
}

public enum EnrollmentMode: Int, Sendable { case replace = 0, add = 1 }

/// What the person should do next during enrolment. Raw values cross XPC.
public enum EnrollmentHint: Int, Sendable {
  case looking = 0, noFace = 1, moveCloser = 2, lookAtCamera = 3, holdStill = 4
  /// Appended so the raw values above stay put.
  case turnHead = 5, passDone = 6
}

/// Exported by glanced.
@objc public protocol GlanceDaemonXPC {
  /// JSON GlanceStatus. Answers any peer that passes the client check, before authentication:
  /// it is the app's handshake.
  func status(reply: @escaping (Data) -> Void)

  /// JSON [UnlockEvent], newest first. limit is clamped to 1...maxHistory.
  func history(limit: Int, reply: @escaping (Data) -> Void)

  /// The only way a password enters Glance. UTF-8, at most maxPasswordBytes. Verified with
  /// OpenDirectory against the enrolled user (before the first enrolment: the console user).
  /// Wrong passwords are counted in one persisted limiter for the whole daemon, across
  /// connections and restarts: 5 tries, then a 5 minute pause. On success this connection is
  /// authenticated for authSeconds and the verified password is the one that gets sealed.
  /// Dropping the connection, locking the session or a console-user change ends it.
  /// When a face is enrolled, success also re-seals this password at once and clears the stale
  /// mark: that is the app's "Update…".
  func authenticate(password: Data, reply: @escaping (_ error: Int) -> Void)

  /// Off needs nothing. On needs an authenticated connection, a face and a stored password.
  func setEnabled(_ enabled: Bool, reply: @escaping (_ error: Int) -> Void)

  /// Needs an authenticated connection. The enrolment belongs to this connection: progress goes
  /// to it alone, only it can cancel, and it is cancelled when the connection drops. Templates
  /// are staged in memory and replace or extend the stored set in one atomic write at the end;
  /// a cancelled or failed enrolment leaves the stored set untouched. Seals the verified
  /// password and records the camera, the displays and the lid in the same write.
  func beginEnrollment(mode: Int, reply: @escaping (_ error: Int) -> Void)

  /// Cancels the caller's own enrolment. A no-op for any other connection.
  func cancelEnrollment(reply: @escaping () -> Void)

  /// Needs nothing. Deletes the templates and switches Glance off.
  func removeFace(reply: @escaping (_ error: Int) -> Void)

  /// Needs nothing. Switches off and destroys the sealed password, the templates and the key.
  /// Logs, binaries and the LaunchDaemon stay: removing those is `sudo tools/uninstall.sh`.
  func wipe(reply: @escaping (_ error: Int) -> Void)
}

/// Exported by the app, called by glanced. None of these has a reply, so the app cannot stall
/// the daemon.
@objc public protocol GlanceClientXPC {
  /// preview: 8-bit greyscale, width*height bytes, at most previewMax a side: the head and
  /// what is around it (PreviewCrop). marks: bit i lit is mark i of EnrolmentRing.count,
  /// clockwise from 12 o'clock. pass of passes: which head circle this is.
  /// Sent only to the authenticated connection that started the enrolment.
  func enrollmentProgress(preview: Data, width: Int, height: Int, marks: UInt64, pass: Int, passes: Int, hint: Int)
  func enrollmentFinished(error: Int)
  /// JSON GlanceStatus.
  func statusChanged(_ status: Data)
}
