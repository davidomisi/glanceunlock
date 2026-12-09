// Enrolment as Face ID does it: a straight look, then slow head circles whose marks light in the
// direction the head turns. Pure, fed one judged frame at a time by Capture.enroll; Capture
// owns the camera, the pause between circles and the preview.
import Foundation

public struct EnrolmentRing: Sendable {
  public enum Step: Equatable, Sendable { case going, passDone, finished }

  /// Marks around the ring, 6 degrees each; bit i of `marks` is mark i, clockwise from 12 o'clock.
  public static let count = 60
  public static let full: UInt64 = (1 << 60) - 1
  /// Frames of the straight look, and how far apart in pose (radians) they may be.
  static let centreFrames = 3
  static let centreSpread = 0.1
  /// Two samples up to this many marks apart (60 degrees) light the marks between them.
  static let gapMarks = 10

  public let passes: Int
  public private(set) var pass = 1
  public private(set) var marks: UInt64 = 0
  public private(set) var hint = EnrollmentHint.holdStill
  /// The straight look's frames, then at most one per 45-degree octant per circle.
  public private(set) var templates: [[Float]] = []

  private var recent: [(yaw: Double, pitch: Double, embedding: [Float])] = []
  private var baseline: (yaw: Double, pitch: Double)?
  private var reference: [[Float]] = []
  private var lastMark: Int?
  private var octants: UInt8 = 0
  private var passComplete = false

  private let anchor: [[Float]]

  /// `passes`: 1 to 4, the range the app accepts. `anchor`: the templates already enrolled, when
  /// improving; the straight look must match them, so an improvement cannot add another face.
  public init(passes: Int, anchor: [[Float]] = []) {
    self.passes = min(4, max(1, passes))
    self.anchor = anchor
  }

  /// `scannable`: the pose is inside the scan's own limits (Match.isAttentive), so the frame may
  /// become a template. A frame outside them can still light its mark.
  @discardableResult
  public mutating func feed(yaw: Double, pitch: Double, scannable: Bool, embedding: [Float]) -> Step {
    guard let baseline else {
      straightLook(yaw: yaw, pitch: pitch, scannable: scannable, embedding: embedding)
      return .going
    }
    if passComplete {   // the frame after a finished circle starts the next one
      if pass >= passes { return .finished }
      pass += 1; marks = 0; lastMark = nil; octants = 0; hint = .turnHead; passComplete = false
    }
    // The same face throughout: somebody else leaning in cannot finish a set-up.
    guard Match.matches(score: bestScore(embedding, templates: reference)) else { return .going }
    let x = Tuning.ringYawSign * (yaw - baseline.yaw), y = Tuning.ringPitchSign * (pitch - baseline.pitch)
    guard (x * x + y * y).squareRoot() >= Tuning.enrollMinTurn else { return .going }
    var angle = atan2(x, y)   // clockwise from 12 o'clock
    if angle < 0 { angle += 2 * .pi }
    let mark = Int((angle / (2 * .pi) * Double(Self.count)).rounded()) % Self.count
    light(mark)
    let octant = Int(angle / (.pi / 4)) % 8
    if scannable, octants & 1 << octant == 0 { octants |= 1 << octant; templates.append(embedding) }
    // A full ring finishes the circle only with templates from enough directions: marks also light
    // past the scan's limits, and a circle turned too far everywhere would add none.
    guard marks == Self.full, octants.nonzeroBitCount >= Tuning.enrollMinOctants else { return .going }
    passComplete = true
    if pass >= passes { return .finished }
    hint = .passDone
    return .passDone
  }

  /// The last few frames, held still and of one face, are the baseline and the reference.
  private mutating func straightLook(yaw: Double, pitch: Double, scannable: Bool, embedding: [Float]) {
    guard scannable else { return }
    recent.append((yaw, pitch, embedding))
    if recent.count > Self.centreFrames { recent.removeFirst() }
    guard recent.count == Self.centreFrames else { return }
    let n = Double(recent.count)
    let my = recent.map(\.yaw).reduce(0, +) / n, mp = recent.map(\.pitch).reduce(0, +) / n
    guard recent.allSatisfy({ abs($0.yaw - my) <= Self.centreSpread && abs($0.pitch - mp) <= Self.centreSpread }) else { return }
    for i in recent.indices { for j in recent.indices where j > i {
      guard Match.matches(score: cosine(recent[i].embedding, recent[j].embedding)) else { return }
    } }
    guard anchor.isEmpty || recent.allSatisfy({ Match.matches(score: bestScore($0.embedding, templates: anchor)) }) else { return }
    baseline = (my, mp)
    reference = recent.map(\.embedding)
    templates = reference
    recent = []
    hint = .turnHead
  }

  /// Lights `mark`, and the marks between it and the last lit one when they are close: a smooth
  /// sweep fills the ring, a jump across it does not.
  private mutating func light(_ mark: Int) {
    if let last = lastMark {
      let forward = (mark - last + Self.count) % Self.count
      if forward <= Self.gapMarks {
        for i in 0...forward { marks |= 1 << UInt64((last + i) % Self.count) }
      } else if Self.count - forward <= Self.gapMarks {
        for i in 0...(Self.count - forward) { marks |= 1 << UInt64((mark + i) % Self.count) }
      }
    }
    marks |= 1 << UInt64(mark)
    lastMark = mark
  }
}

/// The enrolment preview: a square about previewFaces face widths across, centred on a smoothed
/// face centre and size so it neither jumps nor zooms with each frame, contrast-stretched. Before
/// the first face it is the whole frame; a frame without a face keeps the last crop.
/// In memory only, sent only to the connection that owns the enrolment.
public struct PreviewCrop: Sendable {
  static let smoothing = 0.25
  private var cx = Double(Tuning.frameWidth) / 2, cy = Double(Tuning.frameHeight) / 2
  private var side = Double(min(Tuning.frameWidth, Tuning.frameHeight))
  private var seen = false

  public init() {}

  public mutating func next(_ pixels: [UInt8], face: DetectedFace?) -> (data: Data, width: Int, height: Int) {
    let fw = Tuning.frameWidth, fh = Tuning.frameHeight
    guard pixels.count == fw * fh else { return (Data(), 0, 0) }
    if let face {
      let target = min(Double(Tuning.previewMax), max(Double(Tuning.previewMin), Double(face.x1 - face.x0) * Tuning.previewFaces))
      let x = Double(face.x0 + face.x1) / 2, y = Double(face.y0 + face.y1) / 2
      let k = seen ? Self.smoothing : 1
      cx += k * (x - cx); cy += k * (y - cy); side += k * (target - side)
      seen = true
    }
    let s = min(fw, fh, Tuning.previewMax, max(1, Int(side.rounded())))
    let x0 = min(max(0, Int((cx - Double(s) / 2).rounded())), fw - s)
    let y0 = min(max(0, Int((cy - Double(s) / 2).rounded())), fh - s)
    var out = [UInt8](repeating: 0, count: s * s)
    var histogram = [Int](repeating: 0, count: 256)
    for y in 0..<s { for x in 0..<s {
      let v = pixels[(y0 + y) * fw + x0 + x]
      out[y * s + x] = v; histogram[Int(v)] += 1
    } }
    // 2nd to 98th percentile onto 0...255: an infrared frame is mostly dark.
    func level(_ share: Double) -> Int {
      let wanted = Int(Double(s * s) * share)
      var sum = 0
      for (v, n) in histogram.enumerated() { sum += n; if sum > wanted { return v } }
      return 255
    }
    let lo = level(0.02), hi = level(0.98)
    if hi > lo {
      for i in out.indices { out[i] = UInt8(min(255, max(0, (Int(out[i]) - lo) * 255 / (hi - lo)))) }
    }
    return (Data(out), s, s)
  }
}
