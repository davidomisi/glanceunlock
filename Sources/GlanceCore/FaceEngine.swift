// Vision finds the face and its landmarks on an IR frame; SFace (Core ML, CPU) turns the aligned
// face into a 128-d embedding. From the first Core ML prototype: input `image`
// 1x3x112x112 float32 0..255, output `embedding`. Runs without root, so the tests drive it on
// captured frames. Not thread-safe: one engine, one thread.
import CoreGraphics
import CoreML
import Foundation
import Vision

public struct DetectedFace: Sendable {
  /// Bounding box in frame pixels, origin top left.
  public var x0: Int, y0: Int, x1: Int, y1: Int
  /// Radians.
  public var yaw: Double, pitch: Double, roll: Double
  /// Eye on the image's left, eye on its right, nose, mouth corner left, mouth corner right.
  /// nil when Vision gave no landmarks; such a face cannot be aligned.
  public var points: [Point]?
  /// Eye height over eye width in pixels, both eyes averaged; nil without eye landmarks. Logged
  /// only, until a shut-eye limit is measured on the Brio's IR frames.
  public var eyes: Double? = nil
}

public enum FaceError: Error { case image, model }

public final class FaceEngine {
  private let model: MLModel

  /// `model`: the compiled SFace.mlmodelc.
  public init(model url: URL) throws {
    let cfg = MLModelConfiguration()
    cfg.computeUnits = .cpuOnly
    model = try MLModel(contentsOf: url, configuration: cfg)
  }

  public func detect(_ pixels: [UInt8]) throws -> [DetectedFace] {
    let w = Tuning.frameWidth, h = Tuning.frameHeight
    guard pixels.count == w * h, let provider = CGDataProvider(data: Data(pixels) as CFData),
          let image = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: w,
                              space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                              provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    else { throw FaceError.image }
    // Two steps. The rectangles request gives the pose; the landmarks request is then run on
    // those boxes taken as upright. Asked to find faces itself, it read the half-lit 640x480
    // frames of the first capture mode as upside-down faces and returned useless landmarks.
    let handler = VNImageRequestHandler(cgImage: image, options: [:])
    let rectangles = VNDetectFaceRectanglesRequest()
    try handler.perform([rectangles])
    let found = rectangles.results ?? []
    guard !found.isEmpty else { return [] }
    let landmarks = VNDetectFaceLandmarksRequest()
    landmarks.inputFaceObservations = found.map { VNFaceObservation(boundingBox: $0.boundingBox) }
    try handler.perform([landmarks])
    let marked = landmarks.results ?? []
    return found.enumerated().map { i, o in
      let b = o.boundingBox   // normalised, origin bottom left
      // No pose from Vision reads as a pose outside every limit, never as looking straight ahead.
      return DetectedFace(x0: Int(b.minX * CGFloat(w)), y0: Int((1 - b.maxY) * CGFloat(h)),
                          x1: Int(b.maxX * CGFloat(w)), y1: Int((1 - b.minY) * CGFloat(h)),
                          yaw: o.yaw?.doubleValue ?? .infinity, pitch: o.pitch?.doubleValue ?? .infinity,
                          roll: o.roll?.doubleValue ?? .infinity,
                          points: i < marked.count ? marked[i].landmarks.flatMap { Self.fivePoints($0, w: w, h: h) } : nil,
                          eyes: i < marked.count ? marked[i].landmarks.flatMap { Self.openness($0, w: w, h: h) } : nil)
    }
  }

  /// Vision names eyes by the person's left and right; SFace's reference goes by image side.
  /// Sorting by x settles it either way.
  private static func fivePoints(_ lm: VNFaceLandmarks2D, w: Int, h: Int) -> [Point]? {
    let size = CGSize(width: w, height: h)
    func pts(_ r: VNFaceLandmarkRegion2D?) -> [Point] {
      (r?.pointsInImage(imageSize: size) ?? []).map { Point(Float($0.x), Float(h) - Float($0.y)) }
    }
    func centre(_ p: [Point]) -> Point? {
      p.isEmpty ? nil : Point(p.map(\.x).reduce(0, +) / Float(p.count), p.map(\.y).reduce(0, +) / Float(p.count))
    }
    let lips = pts(lm.outerLips)
    // Known limit: the nose point is the centre of Vision's nose outline, not a true tip. Pupils
    // and the nose crest were tried on the captured frames and moved no score by more than 0.03.
    guard let a = centre(pts(lm.leftEye)), let b = centre(pts(lm.rightEye)), let nose = centre(pts(lm.nose)),
          let ml = lips.min(by: { $0.x < $1.x }), let mr = lips.max(by: { $0.x < $1.x }) else { return nil }
    return [a.x < b.x ? a : b, a.x < b.x ? b : a, nose, ml, mr]
  }

  private static func openness(_ lm: VNFaceLandmarks2D, w: Int, h: Int) -> Double? {
    let size = CGSize(width: w, height: h)
    let ratios = [lm.leftEye, lm.rightEye].compactMap { eye -> Double? in
      guard let p = eye?.pointsInImage(imageSize: size), p.count >= 4,
            let x0 = p.map(\.x).min(), let x1 = p.map(\.x).max(), let y0 = p.map(\.y).min(), let y1 = p.map(\.y).max(),
            x1 > x0 else { return nil }
      return Double((y1 - y0) / (x1 - x0))
    }
    return ratios.count == 2 ? (ratios[0] + ratios[1]) / 2 : nil
  }

  /// nil when the landmarks are missing or degenerate.
  public func embed(_ pixels: [UInt8], face: DetectedFace) throws -> [Float]? {
    guard let points = face.points, let t = Alignment.fit(points) else { return nil }
    let input = Alignment.warp(pixels, t)
    let array = try MLMultiArray(shape: [1, 3, 112, 112], dataType: .float32)
    input.withUnsafeBufferPointer { src in
      array.dataPointer.assumingMemoryBound(to: Float.self).update(from: src.baseAddress!, count: src.count)
    }
    let out = try model.prediction(from: MLDictionaryFeatureProvider(dictionary: ["image": array]))
    guard let e = out.featureValue(for: "embedding")?.multiArrayValue, e.count == Tuning.embeddingSize else { throw FaceError.model }
    return (0..<e.count).map { e[$0].floatValue }
  }

  public struct FrameResult {
    public var verdict: FrameVerdict
    public var face: DetectedFace?
    public var embedding: [Float]?
    public var score: Float?
    public var lit: Float?, unlit: Float?   // for the root-only debug log, to calibrate liveness
  }

  /// Judges one lit frame against the unlit frame next to it. Scan and enrolment
  /// both go through here, so a template is only ever taken from a live, attentive, single face.
  /// With no templates a good frame reads `.noMatch` and still carries its embedding.
  /// `enrolling` widens the pose limits only (Match.isAttentive); liveness is the same.
  public func evaluate(lit: [UInt8], unlit: [UInt8]?, templates: [[Float]], enrolling: Bool = false) -> FrameResult {
    guard let unlit, let faces = try? detect(lit) else { return FrameResult(verdict: .unusable) }
    var r = FrameResult(verdict: .noFace, face: faces.first)
    guard let face = faces.first else { return r }
    let b = Match.brightness(lit: lit, unlit: unlit, x0: face.x0, y0: face.y0, x1: face.x1, y1: face.y1)
    r.lit = b.lit; r.unlit = b.unlit
    r.verdict = Match.verdict(faces: faces.count, yaw: face.yaw, pitch: face.pitch, roll: face.roll, lit: b.lit, unlit: b.unlit,
                              enrolling: enrolling) {
      r.embedding = (try? embed(lit, face: face)) ?? nil
      r.score = r.embedding.map { bestScore($0, templates: templates) }
      return r.score
    }
    return r
  }
}
