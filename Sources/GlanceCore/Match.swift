// The match decision ("Match" in docs/security-design.md) as pure functions over numbers:
// liveness, attention, threshold, the two-consecutive-frames rule, and the geometry
// that aligns a face to SFace's 112x112 reference. Vision and Core ML live in FaceEngine.swift.
import Foundation

/// Mean luminance of a rectangle of a frame, clipped to the frame. 0 for an empty one.
public func regionMean(_ pixels: [UInt8], x0: Int, y0: Int, x1: Int, y1: Int) -> Float {
  let w = Tuning.frameWidth, h = Tuning.frameHeight
  guard pixels.count == w * h else { return 0 }
  let ax = max(0, x0), ay = max(0, y0), bx = min(w, x1), by = min(h, y1)
  guard bx > ax, by > ay else { return 0 }
  var sum = 0
  pixels.withUnsafeBufferPointer { p in
    for y in ay..<by { for x in ax..<bx { sum += Int(p[y * w + x]) } }
  }
  return Float(sum) / Float((bx - ax) * (by - ay))
}

public func cosine(_ a: [Float], _ b: [Float]) -> Float {
  guard a.count == b.count, !a.isEmpty else { return -1 }
  var dot: Float = 0, na: Float = 0, nb: Float = 0
  for i in 0..<a.count { dot += a[i] * b[i]; na += a[i] * a[i]; nb += b[i] * b[i] }
  let d = (na * nb).squareRoot()
  return d > 0 && d.isFinite && dot.isFinite ? dot / d : -1
}

public func bestScore(_ embedding: [Float], templates: [[Float]]) -> Float {
  templates.map { cosine(embedding, $0) }.max() ?? -1
}

/// What one lit frame showed.
public enum FrameVerdict: Equatable, Sendable {
  case unusable        // no neighbouring frame to compare with, or the frame could not be read
  case noFace
  case wrongAttention  // more than one face, or the one face is not looking at the camera
  case notLive
  case noMatch
  case match
}

public enum Match {
  /// Skin lit by the emitter is much brighter than the same skin in the neighbouring frame, 33 ms
  /// away, that the emitter left dark. A screen emits its own light and reads nearly the same in both.
  public static func isLive(lit: Float, unlit: Float) -> Bool {
    guard lit.isFinite, unlit.isFinite, unlit >= 0 else { return false }
    return unlit < Tuning.livenessMaxUnlit && lit >= Tuning.livenessMinRatio * unlit && lit > 0
  }

  /// Exactly one face in the frame and its pose inside the frontal limits (radians). `enrolling`
  /// widens them, so a head turned for the set-up circle still gets an embedding to check.
  public static func isAttentive(faces: Int, yaw: Double, pitch: Double, roll: Double, enrolling: Bool = false) -> Bool {
    let m = enrolling ? Tuning.enrollPitchMargin : 0
    return faces == 1 && abs(yaw) <= (enrolling ? Tuning.enrollMaxYaw : Tuning.maxYaw)
      && pitch >= Tuning.minPitch - m && pitch <= Tuning.maxPitch + m
      && abs(roll) <= (enrolling ? Tuning.enrollMaxRoll : Tuning.maxRoll)
  }

  /// The face's brightness in a lit frame and in the neighbouring unlit frame, over its box.
  public static func brightness(lit: [UInt8], unlit: [UInt8], x0: Int, y0: Int, x1: Int, y1: Int) -> (lit: Float, unlit: Float) {
    (regionMean(lit, x0: x0, y0: y0, x1: x1, y1: y1), regionMean(unlit, x0: x0, y0: y0, x1: x1, y1: y1))
  }

  public static func matches(score: Float) -> Bool { score.isFinite && score >= Tuning.matchThreshold }

  /// The checks in order, cheapest first. `score` is only asked for when everything else passed.
  public static func verdict(faces: Int, yaw: Double, pitch: Double, roll: Double, lit: Float, unlit: Float,
                             enrolling: Bool = false, score: () -> Float?) -> FrameVerdict {
    if faces == 0 { return .noFace }
    if !isAttentive(faces: faces, yaw: yaw, pitch: pitch, roll: roll, enrolling: enrolling) { return .wrongAttention }
    if !isLive(lit: lit, unlit: unlit) { return .notLive }
    guard let s = score() else { return .unusable }
    return matches(score: s) ? .match : .noMatch
  }
}

/// One scan window. Feed it every lit frame in order.
public struct ScanSession: Sendable {
  private var lit = 0
  private var run = 0
  private var sawNoMatch = false, sawNotLive = false
  public private(set) var sawFace = false
  public private(set) var unlocked = false
  public init() {}

  /// Call for each lit frame. False: one of the first `skipLitFrames`; skip it.
  public mutating func beginLit() -> Bool {
    lit += 1
    return lit > Tuning.skipLitFrames
  }

  /// True when this frame completes two consecutive matching lit frames: unlock now.
  public mutating func record(_ verdict: FrameVerdict) -> Bool {
    switch verdict {
    case .match: run += 1; sawFace = true
    case .unusable: run = 0
    case .noFace: run = 0
    case .wrongAttention: run = 0; sawFace = true
    case .notLive: run = 0; sawFace = true; sawNotLive = true
    case .noMatch: run = 0; sawFace = true; sawNoMatch = true
    }
    if run >= Tuning.consecutiveMatches { unlocked = true }
    return unlocked
  }

  /// A failed scan: a face was detected and the window did not end in a match.
  public var failed: Bool { sawFace && !unlocked }

  /// How the window reads in the history, when it did not end in an unlock attempt.
  public var result: UnlockEvent.Result {
    if !sawFace { return .noFace }
    return sawNotLive && !sawNoMatch ? .notLive : .noMatch
  }
}

public struct Point: Equatable, Sendable {
  public var x: Float, y: Float
  public init(_ x: Float, _ y: Float) { self.x = x; self.y = y }
}

/// x' = a*x - b*y + tx, y' = b*x + a*y + ty: rotation, uniform scale, translation.
public struct Similarity: Equatable, Sendable {
  public var a: Float, b: Float, tx: Float, ty: Float
  public func apply(_ p: Point) -> Point { Point(a * p.x - b * p.y + tx, b * p.x + a * p.y + ty) }
}

public enum Alignment {
  public static let size = 112
  /// SFace's reference points in the 112x112 crop: the eye on the image's left, the eye on its
  /// right, nose tip, mouth corner left, mouth corner right.
  public static let reference = [Point(38.2946, 51.6963), Point(73.5318, 51.5014), Point(56.0252, 71.7366),
                                 Point(41.5493, 92.3655), Point(70.7299, 92.2041)]

  /// Least-squares similarity that takes the five landmarks onto the reference. nil when the
  /// points are degenerate.
  public static func fit(_ points: [Point]) -> Similarity? {
    guard points.count == reference.count else { return nil }
    let n = Float(points.count)
    let ms = Point(points.map(\.x).reduce(0, +) / n, points.map(\.y).reduce(0, +) / n)
    let md = Point(reference.map(\.x).reduce(0, +) / n, reference.map(\.y).reduce(0, +) / n)
    var dot: Float = 0, cross: Float = 0, norm: Float = 0
    for (s, d) in zip(points, reference) {
      let sx = s.x - ms.x, sy = s.y - ms.y, dx = d.x - md.x, dy = d.y - md.y
      dot += sx * dx + sy * dy; cross += sx * dy - sy * dx; norm += sx * sx + sy * sy
    }
    guard norm > 1e-3, dot.isFinite, cross.isFinite else { return nil }
    let a = dot / norm, b = cross / norm
    guard a * a + b * b > 1e-6 else { return nil }
    return Similarity(a: a, b: b, tx: md.x - (a * ms.x - b * ms.y), ty: md.y - (b * ms.x + a * ms.y))
  }

  /// The aligned face as SFace's input: 3x112x112 floats, 0..255, the grey value in all three
  /// channels. Bilinear; outside the frame is black.
  public static func warp(_ pixels: [UInt8], _ t: Similarity) -> [Float] {
    let w = Tuning.frameWidth, h = Tuning.frameHeight, n = size * size
    var out = [Float](repeating: 0, count: 3 * n)
    guard pixels.count == w * h else { return out }
    let det = t.a * t.a + t.b * t.b
    for v in 0..<size {
      for u in 0..<size {
        let dx = Float(u) - t.tx, dy = Float(v) - t.ty
        let x = (t.a * dx + t.b * dy) / det, y = (-t.b * dx + t.a * dy) / det
        guard x >= 0, y >= 0, x < Float(w - 1), y < Float(h - 1) else { continue }
        let x0 = Int(x), y0 = Int(y), fx = x - Float(x0), fy = y - Float(y0)
        let p = { (xx: Int, yy: Int) in Float(pixels[yy * w + xx]) }
        let value = (p(x0, y0) * (1 - fx) + p(x0 + 1, y0) * fx) * (1 - fy) + (p(x0, y0 + 1) * (1 - fx) + p(x0 + 1, y0 + 1) * fx) * fy
        out[v * size + u] = value; out[n + v * size + u] = value; out[2 * n + v * size + u] = value
      }
    }
    return out
  }
}
