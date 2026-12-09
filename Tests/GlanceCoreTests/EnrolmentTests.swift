import Foundation
import XCTest
@testable import GlanceCore

/// The set-up ring (EnrolmentRing): a straight look, then head circles, one face throughout.
final class EnrolmentTests: XCTestCase {
  /// One face: a unit vector with a little noise per frame, so its own frames score about 0.99.
  private func face(_ axis: Int, _ frame: Int = 0) -> [Float] {
    var e = [Float](repeating: 0, count: Tuning.embeddingSize)
    e[axis] = 1
    e[(axis + 1 + frame % 7) % Tuning.embeddingSize] = 0.1
    return e
  }

  /// Feeds a pose given as the direction on the ring: `degrees` clockwise from 12 o'clock, `radius`
  /// radians away from the straight look (which the tests set up at yaw 0, pitch 0).
  @discardableResult
  private func feed(_ ring: inout EnrolmentRing, degrees: Double, radius: Double = 0.2, scannable: Bool = true,
                    face: [Float]) -> EnrolmentRing.Step {
    let a = degrees * .pi / 180
    return ring.feed(yaw: radius * sin(a) * Tuning.ringYawSign, pitch: radius * cos(a) * Tuning.ringPitchSign,
                     scannable: scannable, embedding: face)
  }

  private func centre(_ ring: inout EnrolmentRing, axis: Int = 0) {
    for i in 0..<3 { ring.feed(yaw: 0, pitch: 0, scannable: true, embedding: face(axis, i)) }
  }

  /// One slow circle from 12 o'clock, 3 degrees a frame, up to the first step that is not `.going`.
  /// Returns that step, or nothing.
  @discardableResult
  private func circle(_ ring: inout EnrolmentRing, scannable: Bool = true, axis: Int = 0) -> [EnrolmentRing.Step] {
    for i in 0..<120 {
      let step = feed(&ring, degrees: Double(i) * 3, scannable: scannable, face: face(axis, i))
      if step != .going { return [step] }
    }
    return []
  }

  // Negative cases first.

  /// The bug this replaces: a head that does not move finished set-up in a third of a second.
  func testStillHeadNeverFinishes() {
    var ring = EnrolmentRing(passes: 2)
    for i in 0..<1000 {
      let step = ring.feed(yaw: 0.01 * sin(Double(i)), pitch: 0.01 * cos(Double(i)), scannable: true, embedding: face(0, i))
      XCTAssertEqual(step, .going, "frame \(i)")
    }
    XCTAssertEqual(ring.marks, 0)
    XCTAssertEqual(ring.pass, 1)
    XCTAssertEqual(ring.hint, .turnHead)
    XCTAssertEqual(ring.templates.count, 3)
  }

  /// A head turned less than enrollMinTurn lights nothing either.
  func testSmallTurnLightsNothing() {
    var ring = EnrolmentRing(passes: 2)
    centre(&ring)
    for d in stride(from: 0.0, to: 360, by: 3) { feed(&ring, degrees: d, radius: Tuning.enrollMinTurn * 0.8, face: face(0)) }
    XCTAssertEqual(ring.marks, 0)
  }

  /// Somebody else leaning in lights no mark and gives no template.
  func testOtherFaceNeverCounts() {
    var ring = EnrolmentRing(passes: 2)
    centre(&ring)
    XCTAssertEqual(circle(&ring, axis: 5), [])
    XCTAssertEqual(ring.marks, 0)
    XCTAssertEqual(ring.templates.count, 3)
  }

  /// Two faces taking turns never agree on a straight look, so the circle never starts.
  func testMixedFacesNeverPassTheStraightLook() {
    var ring = EnrolmentRing(passes: 2)
    for i in 0..<100 { ring.feed(yaw: 0, pitch: 0, scannable: true, embedding: face(i % 2 == 0 ? 0 : 5, i)) }
    XCTAssertEqual(ring.hint, .holdStill)
    XCTAssertEqual(ring.templates.count, 0)
  }

  /// A head still moving during the straight look is not a baseline.
  func testMovingHeadIsNoStraightLook() {
    var ring = EnrolmentRing(passes: 2)
    for i in 0..<30 { ring.feed(yaw: i % 2 == 0 ? 0.15 : -0.15, pitch: 0, scannable: true, embedding: face(0, i)) }
    XCTAssertEqual(ring.hint, .holdStill)
  }

  /// A frame outside the scan's limits is not a template, but it does light its mark.
  /// A circle turned too far everywhere lights every mark but gives no template, so it is not done.
  func testTemplatesOnlyInsideScanLimits() {
    var ring = EnrolmentRing(passes: 2)
    centre(&ring)
    XCTAssertEqual(circle(&ring, scannable: false), [])
    XCTAssertEqual(ring.marks, EnrolmentRing.full)
    XCTAssertEqual(ring.templates.count, 3)
    XCTAssertEqual(ring.pass, 1)
    // Going round again inside the limits finishes it.
    XCTAssertEqual(circle(&ring), [.passDone])   // at the fourth direction
    XCTAssertEqual(ring.templates.count, 7)
  }

  /// Templates from fewer than enrollMinOctants directions do not finish a circle; one more does.
  func testCircleNeedsTemplatesFromHalfTheDirections() {
    var ring = EnrolmentRing(passes: 1)
    centre(&ring)
    var i = 0
    for d in stride(from: 0.0, to: 360, by: 3) {   // scannable only in the first 3 octants
      XCTAssertEqual(feed(&ring, degrees: d, scannable: d < 135, face: face(0, i)), .going); i += 1
    }
    XCTAssertEqual(ring.marks, EnrolmentRing.full)
    XCTAssertEqual(ring.templates.count, 6)
    XCTAssertEqual(feed(&ring, degrees: 150, face: face(0, i)), .finished)
    XCTAssertEqual(ring.templates.count, 7)
  }

  /// A second improvement past maxTemplates drops the first improvement, never the set-up.
  func testImprovementsKeepTheSetUp() {
    let setUp = (0..<19).map { face($0) }, first = (19..<30).map { face($0) }, second = (40..<51).map { face($0) }
    let once = Templates.merged(existing: setUp, adding: first)
    XCTAssertEqual(once, setUp + first)
    let twice = Templates.merged(existing: once, adding: second)
    XCTAssertEqual(twice.count, Tuning.maxTemplates)
    XCTAssertEqual(Array(twice.prefix(19)), setUp)
    XCTAssertEqual(Array(twice.suffix(11)), second)
  }

  func testTwoPassesFinish() {
    var ring = EnrolmentRing(passes: 2)
    XCTAssertEqual(ring.hint, .holdStill)
    centre(&ring)
    XCTAssertEqual(ring.hint, .turnHead)
    XCTAssertEqual(circle(&ring), [.passDone])
    XCTAssertEqual(ring.marks, EnrolmentRing.full)
    XCTAssertEqual(ring.hint, .passDone)
    XCTAssertEqual(ring.pass, 1)
    // The next frame empties the ring for the second circle.
    feed(&ring, degrees: 0, face: face(0))
    XCTAssertEqual(ring.pass, 2)
    XCTAssertEqual(ring.hint, .turnHead)
    XCTAssertEqual(ring.marks, 1)
    XCTAssertEqual(circle(&ring), [.finished])
    // 3 from the straight look and one per octant per circle.
    XCTAssertEqual(ring.templates.count, 19)
  }

  /// Improving recognition: somebody else's straight look is refused, the owner's is taken.
  func testImproveIsAnchoredToTheEnrolledFace() {
    let enrolled = (0..<3).map { face(0, $0) }
    var other = EnrolmentRing(passes: 1, anchor: enrolled)
    centre(&other, axis: 5)
    XCTAssertEqual(other.hint, .holdStill)
    XCTAssertEqual(other.templates.count, 0)
    var owner = EnrolmentRing(passes: 1, anchor: enrolled)
    centre(&owner)
    XCTAssertEqual(owner.hint, .turnHead)
  }

  func testPassesAreBounded() {
    XCTAssertEqual(EnrolmentRing(passes: 0).passes, 1)
    XCTAssertEqual(EnrolmentRing(passes: 99).passes, 4)
  }

  func testAddModeIsOnePass() {
    var ring = EnrolmentRing(passes: 1)
    centre(&ring)
    XCTAssertEqual(circle(&ring), [.finished])
    XCTAssertEqual(ring.templates.count, 11)
  }

  /// A smooth sweep fills the marks between two samples up to 60 degrees apart, and a jump does not.
  func testGapFill() {
    var ring = EnrolmentRing(passes: 2)
    centre(&ring)
    feed(&ring, degrees: 0, face: face(0))
    feed(&ring, degrees: 48, face: face(0))
    XCTAssertEqual(ring.marks, (1 << 9) - 1)                      // marks 0 to 8
    feed(&ring, degrees: 180, face: face(0))
    XCTAssertEqual(ring.marks, (1 << 9) - 1 | 1 << 30)            // 30 alone
    feed(&ring, degrees: 150, face: face(0))                      // back the other way
    XCTAssertEqual(ring.marks.nonzeroBitCount, 9 + 6)             // 25 to 30
  }

  /// The marks follow the direction: head up lights 12 o'clock, a quarter turn clockwise 3 o'clock.
  func testDirection() {
    var ring = EnrolmentRing(passes: 2)
    centre(&ring)
    feed(&ring, degrees: 0, face: face(0))
    XCTAssertEqual(ring.marks, 1)
    var other = EnrolmentRing(passes: 2)
    centre(&other)
    feed(&other, degrees: 90, face: face(0))
    XCTAssertEqual(other.marks, 1 << 15)
  }
}

final class PreviewCropTests: XCTestCase {
  private func box(_ x0: Int, _ y0: Int, _ x1: Int, _ y1: Int) -> DetectedFace {
    DetectedFace(x0: x0, y0: y0, x1: x1, y1: y1, yaw: 0, pitch: 0, roll: 0, points: nil)
  }

  func testCropIsSteadyAndZoomedOut() {
    // A dim gradient, so the stretch has something to stretch.
    let frame = (0..<(Tuning.frameWidth * Tuning.frameHeight)).map { UInt8(20 + ($0 % Tuning.frameWidth) / 10) }
    var crop = PreviewCrop()
    let before = crop.next(frame, face: nil)
    XCTAssertEqual(before.width, Tuning.frameWidth)                 // no face yet: the whole frame
    let first = crop.next(frame, face: box(140, 140, 200, 200))     // a face 60 px wide
    XCTAssertEqual(first.width, 180)                                // 2.6 x 60 = 156, at least 180
    XCTAssertEqual(first.data.count, 180 * 180)
    let jumped = crop.next(frame, face: box(140, 140, 260, 260))    // twice as wide in one frame
    XCTAssertLessThan(jumped.width, 220)                            // a quarter of the way, not all of it
    XCTAssertEqual(crop.next(frame, face: nil).width, jumped.width) // no face: the last crop holds
    let bytes = [UInt8](first.data)
    XCTAssertEqual(bytes.min(), 0)
    XCTAssertEqual(bytes.max(), 255)
  }

  func testWrongSizedFrameGivesNothing() {
    var crop = PreviewCrop()
    XCTAssertEqual(crop.next([1, 2, 3], face: nil).width, 0)
  }
}
