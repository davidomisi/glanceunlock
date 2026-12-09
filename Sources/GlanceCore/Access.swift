// Who may call what: the wrong-password limiter, per-connection authentication and enrolment
// ownership, and the client check. Pure; glanced's actor holds one of each.
import Foundation

/// One limiter for the whole daemon, persisted in config.json: 5 tries, then a 5 minute pause.
/// An attempt is counted before the password is verified and cleared on success, so killing the
/// daemon mid-verify does not earn a free try. Within one boot the pause is measured on the
/// monotonic clock, so changing the wall clock neither shortens nor stretches it. Across a
/// reboot only the wall clock survives; `rebase` converts what is left to the new boot once.
public struct Limiter: Codable, Equatable, Sendable {
  public private(set) var attempts = 0
  private var blockedBoot: String?
  private var blockedMono: Double?
  private var blockedWall: Date?
  public init() {}

  /// Seconds until authenticate() may be tried again. 0: go ahead.
  public func retryAfter(boot: String, mono: Double, wall: Date) -> TimeInterval {
    guard let blockedWall else { return 0 }
    let elapsed: TimeInterval
    if blockedBoot == boot, let blockedMono { elapsed = mono - blockedMono }
    else { elapsed = wall.timeIntervalSince(blockedWall) }
    // A clock that ran backwards buys nothing: the full pause is owed again.
    return min(Tuning.limiterPause, max(0, Tuning.limiterPause - max(0, elapsed)))
  }

  /// Call at daemon start: re-anchors a pause from an earlier boot on this boot's monotonic clock.
  public mutating func rebase(boot: String, mono: Double, wall: Date) {
    guard blockedWall != nil, blockedBoot != boot else { return }
    let left = retryAfter(boot: boot, mono: mono, wall: wall)
    blockedBoot = boot
    blockedMono = mono - (Tuning.limiterPause - left)
    blockedWall = wall.addingTimeInterval(-(Tuning.limiterPause - left))
  }

  /// Counts a try. False: rate limited, do not verify.
  public mutating func begin(boot: String, mono: Double, wall: Date) -> Bool {
    if blockedWall != nil {
      guard retryAfter(boot: boot, mono: mono, wall: wall) == 0 else { return false }
      self = Limiter()   // the pause is served: five new tries
    }
    attempts += 1
    if attempts >= Tuning.limiterTries { blockedBoot = boot; blockedMono = mono; blockedWall = wall }
    return true
  }

  public mutating func succeeded() { self = Limiter() }

  /// All tries used and the full pause owed from now: for when the stored count is not known.
  public static func paused(boot: String, mono: Double, wall: Date) -> Limiter {
    var l = Limiter()
    l.attempts = Tuning.limiterTries
    l.blockedBoot = boot; l.blockedMono = mono; l.blockedWall = wall
    return l
  }
}

/// Authentication and enrolment belong to one connection each. Connections are numbered by glanced.
public struct ConnectionRules: Sendable {
  private var authenticatedAt: [Int: Double] = [:]
  public private(set) var enrollmentOwner: Int?
  public init() {}

  public mutating func authenticated(_ connection: Int, mono: Double) { authenticatedAt[connection] = mono }

  /// Checked when a call executes: this connection authenticated less than authSeconds ago.
  public func isAuthenticated(_ connection: Int, mono: Double) -> Bool {
    guard let at = authenticatedAt[connection] else { return false }
    return mono >= at && mono - at < GlanceXPC.authSeconds
  }

  /// The session locked or the console user changed.
  public mutating func endAllAuthentication() { authenticatedAt.removeAll() }

  /// The connection dropped. True: it owned the running enrolment, which must now be cancelled.
  public mutating func dropped(_ connection: Int) -> Bool {
    authenticatedAt[connection] = nil
    return cancelEnrollment(connection)
  }

  public mutating func beginEnrollment(_ connection: Int, mono: Double) -> GlanceError {
    guard isAuthenticated(connection, mono: mono) else { return .notAuthenticated }
    guard enrollmentOwner == nil else { return .busy }
    enrollmentOwner = connection
    return .none
  }

  /// True only for the owner; a no-op for every other connection.
  public mutating func cancelEnrollment(_ connection: Int) -> Bool {
    guard enrollmentOwner == connection else { return false }
    enrollmentOwner = nil
    return true
  }

  public mutating func enrollmentEnded() { enrollmentOwner = nil }
}

public enum ClientCheck {
  /// The code requirement glanced puts on its listener. nil unless the hash is exactly a SHA-1
  /// in hex, so nothing else can be spliced into the requirement text.
  public static func requirement(leafHash: String) -> String? {
    let hex = leafHash.lowercased()
    guard hex.utf8.count == 40, hex.utf8.allSatisfy({ ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66) }) else { return nil }
    return "identifier \"\(GlanceXPC.appIdentifier)\" and certificate leaf = H\"\(hex)\""
  }

  /// The peer must be the enrolled user, or before the first enrolment the console user.
  /// Root is never a client: uid 0 at the console is the login window.
  public static func uidAllowed(peer: UInt32, enrolled: UInt32?, console: UInt32?) -> Bool {
    guard peer != 0, let expected = enrolled ?? console else { return false }
    return peer == expected
  }
}
