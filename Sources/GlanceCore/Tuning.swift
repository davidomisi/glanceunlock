// Every constant the rules in docs/security-design.md name, in one place. The ones marked
// "calibrate" are starting values, to be re-measured in real use; change them here only.
import Foundation

public enum Tuning {
  public static let version = "0.1.0"

  // Match
  public static let matchThreshold: Float = 0.60       // calibrate (DECISIONS.md)
  public static let consecutiveMatches = 2
  /// Lit frames dropped at the start of a capture. Was 2 for the emitter to
  /// settle; a dim frame only fails liveness or the match, so judging them costs no safety.
  public static let skipLitFrames = 0               // calibrate
  public static let livenessMinRatio: Float = 2.5      // calibrate
  public static let livenessMaxUnlit: Float = 40       // calibrate
  public static let maxYaw = 0.35                      // radians, about 20 degrees. calibrate
  /// Measured at the author's desk (2026-12-01): looking at the screen under the Brio reads 0.36 to
  /// 0.44, which failed every frame of a scan at 0.35.
  public static let maxPitch = 0.5                     // about 29 degrees, in the measured direction only
  public static let minPitch = -0.35                   // the other way stays at the old limit
  public static let maxRoll = 0.35                     // calibrate
  public static let embeddingSize = 128

  // Frames
  public static let frameWidth = 340
  public static let frameHeight = 340
  /// A lit and an unlit frame read further apart than this are not neighbours (seconds; frames
  /// arrive 33 ms apart, the emitter on in every other one).
  public static let pairMaxGap: TimeInterval = 0.1   // calibrate

  // When a scan may start
  public static let maxFailures = 5
  public static let passwordAge: TimeInterval = 48 * 3600
  public static let lockSettle: TimeInterval = 3
  public static let scanCooldown: TimeInterval = 5
  public static let scanWindow: TimeInterval = 10
  public static let unlockAttribution: TimeInterval = 2
  /// Glance's own capture window, for the detach rule, ends this long after the camera closed.
  public static let cameraSettle: TimeInterval = 3
  /// How many attach or detach events one capture of Glance's own causes. Measured on the
  /// author's Mac (2026-12-01, six captures): exactly 2 each, at the close. debug.log counts them per capture.
  public static let cameraEventsPerCapture = 2
  /// After an entry is recalled an unlock within this many seconds is attributed to nobody.
  public static let recallQuarantine: TimeInterval = 10
  /// The detach rule. true: a Brio that leaves the bus while the session is locked, or while
  /// its state is not known, disarms Glance until the next password or Touch ID unlock, and so
  /// do a scan whose frames stop coming and a glanced that starts under a locked session. An
  /// attach never disarms. Whoever swaps
  /// the camera at the lock screen, or carries the locked Mac off its desk, cannot avoid the
  /// real Brio's detach. false: nothing disarms and the camera rule is serial and USB location
  /// only (Policy.deskBlock).
  public static let cameraDetachRule = true

  // authenticate()
  public static let limiterTries = 5
  public static let limiterPause: TimeInterval = 300

  // Entering the password
  public static let hidQuiet: TimeInterval = 0.5
  /// How long the helper waits for the 500 ms of quiet and a raised lock panel before it gives the entry up.
  public static let hidQuietWait: TimeInterval = 3
  /// UTF-16 units per key event. The design enters the password as one event; if the first real
  /// unlock shows the lock screen truncating it, lower this (20 is the limit other tools report).
  public static let keyEventUnits = 1024

  // Enrolment: a straight look, then head circles (EnrolmentRing)
  /// Circles for a new face; "Improve Recognition" does one.
  public static let enrollPasses = 2
  /// Frames are not judged for this long after a circle completes, so the full ring is seen.
  public static let enrollPause: TimeInterval = 1.5
  /// How far the head must turn from the straight look to light a mark (radians, about 6 degrees).
  public static let enrollMinTurn = 0.10               // calibrate
  /// Vision's signs on the mirrored preview. Measured: looking down at the screen reads positive
  /// pitch, so "up" is -pitch. Yaw unmeasured: if turning right lights the left side, flip it.
  public static let ringYawSign = 1.0                  // calibrate
  public static let ringPitchSign = -1.0
  /// Pose limits while enrolling only, wider than the scan's so a turned head still gets an
  /// embedding to check against the straight look. Templates come only from frames inside the scan's limits.
  public static let enrollMaxYaw = 0.6
  public static let enrollPitchMargin = 0.25           // beyond minPitch and maxPitch
  public static let enrollMaxRoll = 0.5
  public static let enrollWindow: TimeInterval = 90
  /// 45-degree directions a circle must give a template from (inside the scan's limits) to finish.
  /// Half: looking up past the scan's pitch limit may give none.
  public static let enrollMinOctants = 4
  /// The first set-up's templates (3 + 8 a circle) are kept through every improvement.
  public static let enrollKeptTemplates = 19
  public static let maxTemplates = 30
  public static let minFaceWidth = 60                  // pixels of 340; smaller asks to move closer. calibrate
  /// The preview crop is about this many face widths, at least previewMin pixels a side.
  public static let previewFaces = 2.6
  public static let previewMin = 180
  public static let previewMax = 340                   // the whole frame

  // Helper
  public static let sampleInterval: TimeInterval = 0.25
  public static let sampleIntervalAfterReturn: TimeInterval = 0.05

  // Camera
  public static let brioVendor = 0x046d
  public static let brioProduct = 0x085e

  // Places
  public static let base = "/Library/Application Support/Glance"
  public static let binDir = base + "/bin"
  public static let stateDir = base + "/state"
  public static let logDir = "/Library/Logs/Glance"
  public static let daemonPath = binDir + "/glanced"
  public static let helperPath = binDir + "/glance-session"
  public static let modelPath = binDir + "/SFace.mlmodelc"
  public static let keyPath = stateDir + "/key.blob"
  /// Sealed files carry their generation in the name; config.json says which one is in force.
  public static let passwordPrefix = "secret."
  public static let templatesPrefix = "templates."
  public static func passwordPath(_ generation: Int) -> String { stateDir + "/" + passwordPrefix + "\(generation).bin" }
  public static func templatesPath(_ generation: Int) -> String { stateDir + "/" + templatesPrefix + "\(generation).bin" }
  public static let configPath = stateDir + "/config.json"
  public static let unlockLog = logDir + "/unlock.log"
  public static let debugLog = logDir + "/debug.log"
  /// A log that has reached this size is renamed to <name>.1 before the next line (SafeFile.append).
  /// history() reads at most the last megabyte of debug.log, so nothing it shows is in the .1.
  public static let logRotateBytes = 1 << 20
  /// Info.plist key linked into glanced by tools/build.sh: SHA-1 of the app's signing certificate.
  public static let leafHashKey = "GlanceClientLeafHash"
  public static let daemonIdentifier = "app.glanceunlock.glance.daemon"
  public static let loginwindowRequirement = "anchor apple and identifier \"com.apple.loginwindow\""
}
