// The match decision, sealing, the frame parser, the files and the pipe format. The tests on
// captured frames read fixtures/ (gitignored, on the Mac only) and skip without it.
import CIRCap
import CryptoKit
import XCTest
@testable import GlanceCore

/// The device key for tests: the same P256 agreement the Secure Enclave key does, in software.
struct SoftwareKey: SealingKey {
  let key = P256.KeyAgreement.PrivateKey()
  var publicKey: P256.KeyAgreement.PublicKey { key.publicKey }
  func sharedSecret(with peer: P256.KeyAgreement.PublicKey) throws -> SharedSecret { try key.sharedSecretFromKeyAgreement(with: peer) }
}

let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
  .appendingPathComponent("fixtures")

struct Captured { var pixels: [UInt8]; var lit: Bool }

/// Frames as tools/irprobe.c dumps them: cap<n>-lit.raw and cap<n>-unlit.raw, in capture order.
func capturedFrames(_ dir: String) throws -> [Captured] {
  let url = fixtures.appendingPathComponent(dir)
  let names = ((try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []).filter { $0.hasSuffix(".raw") }.sorted()
  let frames = names.compactMap { n in (try? [UInt8](Data(contentsOf: url.appendingPathComponent(n)))).map { Captured(pixels: $0, lit: n.hasSuffix("-lit.raw")) } }
    .filter { $0.pixels.count == Tuning.frameWidth * Tuning.frameHeight }
  if frames.isEmpty { throw XCTSkip("no captured frames in fixtures/\(dir)") }
  return frames
}

final class MatchTests: XCTestCase {
  func testThreshold() {
    XCTAssertFalse(Match.matches(score: 0.599))
    XCTAssertFalse(Match.matches(score: .nan))
    XCTAssertFalse(Match.matches(score: -1))
    XCTAssertTrue(Match.matches(score: 0.60))
  }

  func testCosine() {
    XCTAssertEqual(cosine([1, 0], [0, 1]), 0, accuracy: 1e-6)
    XCTAssertEqual(cosine([1, 2], [2, 4]), 1, accuracy: 1e-6)
    XCTAssertEqual(cosine([1, 2], [1, 2, 3]), -1)             // different sizes never match
    XCTAssertEqual(cosine([0, 0], [0, 0]), -1)                // an all-zero template never matches
    XCTAssertEqual(cosine([.nan, 1], [1, 1]), -1)
    XCTAssertEqual(bestScore([1, 0], templates: []), -1)
    XCTAssertEqual(bestScore([1, 0], templates: [[0, 1], [1, 0]]), 1, accuracy: 1e-6)
  }

  func testLiveness() {
    XCTAssertFalse(Match.isLive(lit: 60, unlit: 30))          // ratio 2: a screen, bright in both frames
    XCTAssertFalse(Match.isLive(lit: 200, unlit: 45))         // ratio fine, but the unlit frame is too bright
    XCTAssertFalse(Match.isLive(lit: 0, unlit: 0))
    XCTAssertFalse(Match.isLive(lit: .nan, unlit: 10))
    XCTAssertTrue(Match.isLive(lit: 50, unlit: 20))           // ratio exactly 2.5
    XCTAssertTrue(Match.isLive(lit: 120, unlit: 18))
  }

  func testAttention() {
    XCTAssertFalse(Match.isAttentive(faces: 2, yaw: 0, pitch: 0, roll: 0))
    XCTAssertFalse(Match.isAttentive(faces: 0, yaw: 0, pitch: 0, roll: 0))
    XCTAssertFalse(Match.isAttentive(faces: 1, yaw: 0.36, pitch: 0, roll: 0))
    XCTAssertFalse(Match.isAttentive(faces: 1, yaw: 0, pitch: -0.36, roll: 0))
    XCTAssertFalse(Match.isAttentive(faces: 1, yaw: 0, pitch: 0.51, roll: 0))
    XCTAssertTrue(Match.isAttentive(faces: 1, yaw: 0.2, pitch: 0.44, roll: 0))   // the owner at the desk, measured
    XCTAssertFalse(Match.isAttentive(faces: 1, yaw: 0, pitch: 0, roll: 0.36))
    XCTAssertTrue(Match.isAttentive(faces: 1, yaw: -0.3, pitch: 0.3, roll: 0.1))
    // Enrolment's wider limits, never a second face or a missing pose.
    XCTAssertTrue(Match.isAttentive(faces: 1, yaw: 0.55, pitch: 0.7, roll: 0.45, enrolling: true))
    XCTAssertFalse(Match.isAttentive(faces: 1, yaw: 0.55, pitch: 0, roll: 0))
    XCTAssertFalse(Match.isAttentive(faces: 1, yaw: 0.61, pitch: 0, roll: 0, enrolling: true))
    XCTAssertFalse(Match.isAttentive(faces: 1, yaw: 0, pitch: -0.61, roll: 0, enrolling: true))
    XCTAssertFalse(Match.isAttentive(faces: 2, yaw: 0, pitch: 0, roll: 0, enrolling: true))
    XCTAssertFalse(Match.isAttentive(faces: 1, yaw: .infinity, pitch: 0, roll: 0, enrolling: true))
  }

  func testVerdictOrderAndThatTheModelOnlyRunsOnAGoodFrame() {
    var asked = 0
    func v(faces: Int = 1, yaw: Double = 0, lit: Float = 100, unlit: Float = 20, score: Float? = 0.9) -> FrameVerdict {
      Match.verdict(faces: faces, yaw: yaw, pitch: 0, roll: 0, lit: lit, unlit: unlit) { asked += 1; return score }
    }
    XCTAssertEqual(v(faces: 0), .noFace)
    XCTAssertEqual(v(faces: 2), .wrongAttention)
    XCTAssertEqual(v(yaw: 1), .wrongAttention)
    XCTAssertEqual(v(lit: 30), .notLive)
    XCTAssertEqual(asked, 0)                                  // a matching score cannot rescue any of those
    XCTAssertEqual(v(score: 0.59), .noMatch)
    XCTAssertEqual(v(score: nil), .unusable)
    XCTAssertEqual(v(), .match)
  }

  func testTwoConsecutiveMatchingFrames() {
    var s = ScanSession()
    XCTAssertFalse(s.record(.match))                          // one frame is not enough
    XCTAssertFalse(s.record(.noMatch))
    XCTAssertFalse(s.record(.match))                          // match, miss, match: not consecutive
    XCTAssertFalse(s.record(.unusable))
    XCTAssertFalse(s.record(.match))
    XCTAssertFalse(s.record(.notLive))
    XCTAssertFalse(s.record(.match))
    XCTAssertFalse(s.unlocked)
    XCTAssertTrue(s.record(.match))
    XCTAssertTrue(s.unlocked)
    XCTAssertFalse(s.failed)
  }

  func testWarmUpFramesAreSkipped() {
    var s = ScanSession()
    for _ in 0..<Tuning.skipLitFrames { XCTAssertFalse(s.beginLit()) }
    XCTAssertTrue(s.beginLit())
  }

  func testFailedScanDefinition() {
    var none = ScanSession()
    _ = none.record(.noFace); _ = none.record(.unusable)
    XCTAssertFalse(none.failed)                               // no face seen: not counted
    XCTAssertEqual(none.result, .noFace)
    var spoof = ScanSession()
    _ = spoof.record(.notLive)
    XCTAssertTrue(spoof.failed)
    XCTAssertEqual(spoof.result, .notLive)
    var stranger = ScanSession()
    _ = stranger.record(.notLive); _ = stranger.record(.noMatch)
    XCTAssertTrue(stranger.failed)
    XCTAssertEqual(stranger.result, .noMatch)
    var away = ScanSession()
    _ = away.record(.wrongAttention)
    XCTAssertTrue(away.failed)
    var one = ScanSession()
    _ = one.record(.match)
    XCTAssertTrue(one.failed)                                 // a single matching frame is still a failed scan
  }

  func testBrightness() {
    let w = Tuning.frameWidth, h = Tuning.frameHeight
    var lit = [UInt8](repeating: 10, count: w * h)
    let unlit = [UInt8](repeating: 10, count: w * h)
    for y in 100..<300 { for x in 100..<200 { lit[y * w + x] = 100 } }
    // Measured over the face box only: the dark surroundings of the lit frame do not count.
    let b = Match.brightness(lit: lit, unlit: unlit, x0: 100, y0: 100, x1: 200, y1: 300)
    XCTAssertEqual(b.lit, 100)
    XCTAssertEqual(b.unlit, 10)
    XCTAssertEqual(regionMean(lit, x0: 150, y0: 250, x1: 250, y1: 400), 35)     // clipped to the frame at row 340: 2500 of 9000 pixels lit
    XCTAssertEqual(regionMean(lit, x0: 700, y0: 0, x1: 800, y1: 10), 0)   // outside the frame
    XCTAssertEqual(regionMean([1, 2, 3], x0: 0, y0: 0, x1: 1, y1: 1), 0)  // not a frame
  }

  func testAlignment() throws {
    // Landmarks that are the reference scaled by 2, turned and moved land back on the reference.
    let moved = Alignment.reference.map { Point(2 * $0.x * 0.8 - 2 * $0.y * 0.6 + 300, 2 * $0.x * 0.6 + 2 * $0.y * 0.8 + 40) }
    let t = try XCTUnwrap(Alignment.fit(moved))
    for (p, r) in zip(moved, Alignment.reference) {
      XCTAssertEqual(t.apply(p).x, r.x, accuracy: 0.01)
      XCTAssertEqual(t.apply(p).y, r.y, accuracy: 0.01)
    }
    XCTAssertNil(Alignment.fit(Array(moved.dropLast())))
    XCTAssertNil(Alignment.fit([Point](repeating: Point(5, 5), count: 5)))   // all on one spot
    XCTAssertEqual(Alignment.warp([1, 2, 3], t).count, 3 * 112 * 112)
  }

  func engine() throws -> FaceEngine {
    let model = fixtures.appendingPathComponent("SFace.mlmodelc")
    guard FileManager.default.fileExists(atPath: model.path) else { throw XCTSkip("no compiled model in fixtures/") }
    return try FaceEngine(model: model)
  }

  /// Every lit frame of a capture with the unlit frame before it, as the scan loop pairs them.
  func evaluate(_ frames: [Captured], _ engine: FaceEngine, templates: [[Float]]) -> [FaceEngine.FrameResult] {
    var session = ScanSession()
    return frames.indices.dropFirst().filter { frames[$0].lit && session.beginLit() }.map {
      engine.evaluate(lit: frames[$0].pixels, unlit: frames[$0 - 1].lit ? nil : frames[$0 - 1].pixels, templates: templates)
    }
  }

  /// The whole path on captured frames: Vision, alignment, SFace, liveness. cap1 is one person
  /// looking at the camera; half of it enrols, the other half must match and unlock.
  func testRecognitionOnCapturedFrames() throws {
    let engine = try engine(), frames = try capturedFrames("cap1")
    let enrol = evaluate(Array(frames.prefix(frames.count / 2)), engine, templates: [])
    XCTAssertTrue(enrol.allSatisfy { $0.verdict == .noMatch })                 // live, attentive, nothing to match yet
    let templates = enrol.compactMap(\.embedding)
    XCTAssertGreaterThanOrEqual(templates.count, 3)
    XCTAssertTrue(templates.allSatisfy { $0.count == Tuning.embeddingSize })

    let scan = evaluate(Array(frames.suffix(from: frames.count / 2)), engine, templates: templates)
    print("captured frames, scores:", scan.map { String(format: "%.2f", $0.score ?? -1) }.joined(separator: " "))
    XCTAssertTrue(scan.allSatisfy { $0.verdict == .match })
    var session = ScanSession()
    XCTAssertEqual(scan.map { session.record($0.verdict) }.firstIndex(of: true), 1)   // unlocks on the second frame

    // The same frames against someone else's template: seen, live, refused.
    let stranger = [(0..<Tuning.embeddingSize).map { Float(($0 * 7919) % 13) - 6 }]
    XCTAssertTrue(evaluate(frames, engine, templates: stranger).allSatisfy { $0.verdict == .noMatch })
    // A screen replaying a matching frame is as bright in the unlit frame: not live.
    let i = try XCTUnwrap(frames.indices.last { $0 > 0 && frames[$0].lit && !frames[$0 - 1].lit })
    XCTAssertEqual(engine.evaluate(lit: frames[i].pixels, unlit: frames[i].pixels, templates: templates).verdict, .notLive)
    XCTAssertEqual(engine.evaluate(lit: frames[i].pixels, unlit: frames[i - 1].pixels, templates: templates).verdict, .match)
    // Without the neighbouring unlit frame there is no liveness, so no verdict.
    XCTAssertEqual(engine.evaluate(lit: frames[i].pixels, unlit: nil, templates: templates).verdict, .unusable)
  }

  /// cap2 is the same face turned away from the camera: no frame may match, whatever it scores.
  func testLookingAwayIsRefusedOnCapturedFrames() throws {
    let engine = try engine()
    let templates = evaluate(try capturedFrames("cap1"), engine, templates: []).compactMap(\.embedding)
    let away = evaluate(try capturedFrames("cap2"), engine, templates: templates)
    print("captured frames, looking away:", away.map { "\($0.verdict)" }.joined(separator: " "))
    XCTAssertTrue(away.contains { $0.verdict == .wrongAttention })
    XCTAssertFalse(away.contains { $0.verdict == .match })
  }
}

final class SealingTests: XCTestCase {
  let key = SoftwareKey()
  let secret = Data("dummy-password-not-real".utf8)

  func testRoundTrip() throws {
    let sealed = try Sealing.seal(secret, purpose: .password, key: key)
    XCTAssertNil(sealed.range(of: secret))
    XCTAssertEqual(try Sealing.open(sealed, purpose: .password, key: key), secret)
    XCTAssertNotEqual(sealed, try Sealing.seal(secret, purpose: .password, key: key))   // a fresh ephemeral key each time
  }

  func testPurposeSwapIsRejected() throws {
    let sealed = try Sealing.seal(secret, purpose: .password, key: key)
    XCTAssertThrowsError(try Sealing.open(sealed, purpose: .templates, key: key))
    let templates = try Sealing.seal(secret, purpose: .templates, key: key)
    XCTAssertThrowsError(try Sealing.open(templates, purpose: .password, key: key))
  }

  func testTamperedTruncatedAndForeignKey() throws {
    let sealed = try Sealing.seal(secret, purpose: .password, key: key)
    for i in [0, 4, 40, 69, 80, sealed.count - 1] {
      var bad = sealed
      bad[i] ^= 1
      XCTAssertThrowsError(try Sealing.open(bad, purpose: .password, key: key), "byte \(i)")
    }
    for n in [0, 3, 69, 96, sealed.count - 1] { XCTAssertThrowsError(try Sealing.open(sealed.prefix(n), purpose: .password, key: key), "\(n) bytes") }
    XCTAssertThrowsError(try Sealing.open(sealed, purpose: .password, key: SoftwareKey()))
    XCTAssertThrowsError(try Sealing.open(Data([9, 9]) + sealed, purpose: .password, key: key))
  }

  func testTemplatesEncoding() throws {
    let t = (0..<3).map { n in (0..<Tuning.embeddingSize).map { Float($0 + n) * 0.25 } }
    XCTAssertEqual(Templates.decode(Templates.encode(t)), t)
    XCTAssertNil(Templates.decode(Data()))
    XCTAssertNil(Templates.decode(Templates.encode(t).dropLast()))
    XCTAssertNil(Templates.decode(Data(count: (Tuning.maxTemplates + 1) * Tuning.embeddingSize * 4)))
  }

  // The two cases of authenticate() succeeding (protocol clarification 1).
  func testVerifiedPasswordIsSealedOnlyWithAFaceEnrolled() throws {
    var config = Config()
    config.policy.passwordStale = true
    var files: [String: Data] = [:]
    func commit(_ fail: Bool) -> (Data) -> Bool {
      { Commit.sealed(&config, templates: nil, password: $0, write: { files[$0] = $1; return !fail }, save: { _ in .durable }) != .failed }
    }
    // No face: the connection is authenticated and nothing is written.
    XCTAssertTrue(StoredPassword.verified(secret, faceEnrolled: false, key: key, commit: commit(false)))
    XCTAssertTrue(files.isEmpty)
    XCTAssertTrue(config.policy.passwordStale)
    // Face enrolled, but the write fails: still stale, nothing in force.
    XCTAssertFalse(StoredPassword.verified(secret, faceEnrolled: true, key: key, commit: commit(true)))
    XCTAssertTrue(config.policy.passwordStale)
    XCTAssertNil(config.files.password)
    // Face enrolled: sealed at once, stale mark gone.
    XCTAssertTrue(StoredPassword.verified(secret, faceEnrolled: true, key: key, commit: commit(false)))
    XCTAssertFalse(config.policy.passwordStale)
    let stored = try XCTUnwrap(files[Tuning.passwordPath(XCTUnwrap(config.files.password))])
    XCTAssertEqual(try Sealing.open(stored, purpose: .password, key: key), secret)
  }

  // Enrolment is one switch: whatever write fails, the previous enrolment stays fully in force.
  func testEnrolmentCommitIsAllOrNothing() throws {
    var disk: [String: Data] = [:]
    var saved: Config?
    var config = Config()
    let first = Enrolled(uid: 501, camera: brio, displays: [displayA, displayB], lid: .closed)
    XCTAssertEqual(Commit.sealed(&config, templates: Data([1]), password: Data([2]), enrolled: first,
                                 write: { disk[$0] = $1; return true }, save: { saved = $0; return .durable }), .durable)
    let before = config
    XCTAssertEqual(saved, before)
    let oldTemplates = Tuning.templatesPath(try XCTUnwrap(before.files.templates))
    let oldPassword = Tuning.passwordPath(try XCTUnwrap(before.files.password))
    config.policy.passwordStale = true
    let stale = config
    let second = Enrolled(uid: 501, camera: CameraID(serial: "NEW", location: 1), displays: [displayA, displayB], lid: .open)
    // The write that fails: the first sealed file, the second, then config.json.
    for failAt in 1...3 {
      var writes = 0
      let ok = Commit.sealed(&config, templates: Data([9]), password: Data([8]), enrolled: second,
                             write: { writes += 1; if writes == failAt { return false }; disk[$0] = $1; return true },
                             save: { _ in failAt == 3 ? .failed : .durable })
      XCTAssertEqual(ok, .failed, "\(failAt)")
      XCTAssertEqual(config, stale, "\(failAt)")                // nothing in memory moved
      XCTAssertEqual(saved, before, "\(failAt)")                // nothing on disk names the new files
      XCTAssertEqual(disk[oldTemplates], Data([1]), "\(failAt)")   // and the old ones were never written over
      XCTAssertEqual(disk[oldPassword], Data([2]), "\(failAt)")
    }
    // config.json was replaced and only the directory sync failed: the file on disk names the
    // new generation, so memory moves to it and the sweep keeps it.
    XCTAssertEqual(Commit.sealed(&config, templates: Data([9]), password: Data([8]), enrolled: second,
                                 write: { disk[$0] = $1; return true }, save: { saved = $0; return .renamed }), .renamed)
    XCTAssertEqual(saved, config)
    let onDisk = try XCTUnwrap(saved)
    let swept = Commit.leftovers(disk.keys.map { ($0 as NSString).lastPathComponent }, files: config.files)
    XCTAssertFalse(swept.contains((Tuning.templatesPath(try XCTUnwrap(onDisk.files.templates)) as NSString).lastPathComponent))
    XCTAssertFalse(swept.contains((Tuning.passwordPath(try XCTUnwrap(onDisk.files.password)) as NSString).lastPathComponent))
    XCTAssertEqual(config.enrolled, second)
    XCTAssertFalse(config.policy.passwordStale)
    XCTAssertEqual(disk[Tuning.templatesPath(try XCTUnwrap(config.files.templates))], Data([9]))
    XCTAssertEqual(disk[Tuning.passwordPath(try XCTUnwrap(config.files.password))], Data([8]))
    XCTAssertNotEqual(config.files.templates, before.files.templates)
    // Everything but the committed generation is a leftover, a temporary file included.
    let names = disk.keys.map { ($0 as NSString).lastPathComponent } + ["config.json", "key.blob", "templates.99.bin.tmp"]
    let kept = Set(names).subtracting(Commit.leftovers(names, files: config.files))
    XCTAssertEqual(kept, ["config.json", "key.blob", "templates.\(config.files.templates!).bin", (Tuning.passwordPath(config.files.password!) as NSString).lastPathComponent])
    XCTAssertEqual(Set(Commit.leftovers(names, files: Generations())).count, names.count - 2)   // a wipe keeps none
  }

  func testWriteNewNeverReplaces() throws {
    let dir = NSTemporaryDirectory() + "glance-test-\(UUID().uuidString)"
    try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let path = dir + "/key.blob"
    XCTAssertFalse(SafeFile.present(path))
    XCTAssertTrue(SafeFile.writeNew(path, Data([1]), mode: 0o600))
    XCTAssertFalse(SafeFile.writeNew(path, Data([2]), mode: 0o600))   // a blob that is there is never written over
    XCTAssertEqual(SafeFile.read(path), Data([1]))
    // Anything at the path counts, also what read() refuses: a dangling symlink.
    let link = dir + "/other.blob"
    symlink(dir + "/nowhere", link)
    XCTAssertNil(SafeFile.read(link))
    XCTAssertTrue(SafeFile.present(link))
    XCTAssertFalse(SafeFile.writeNew(link, Data([3]), mode: 0o600))
    XCTAssertFalse(FileManager.default.fileExists(atPath: dir + "/nowhere"))
    XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir).sorted(), ["key.blob", "other.blob"])   // no temporary file left
  }

  // No root needed: libusb lists the bus. With the Brio attached this also settles that libusb's
  // bus and port path are IOKit's locationID.
  // The location match on fixed inputs: bus 2, hub port 1, device port 4.
  func testLocationMatchIsExact() {
    let ports: [UInt8] = [1, 4]
    XCTAssertEqual(ircap_location_matches(2, ports, 2, 0x0214_0000), 1)
    XCTAssertEqual(ircap_location_matches(2, ports, 2, 0x0213_0000), 0)   // the neighbouring port
    XCTAssertEqual(ircap_location_matches(2, ports, 2, 0x0114_0000), 0)   // the same ports on another bus
    XCTAssertEqual(ircap_location_matches(2, ports, 2, 0x0214_1000), 0)   // one hub further down
    XCTAssertEqual(ircap_location_matches(2, ports, 1, 0x0214_0000), 0)   // the hub itself
    XCTAssertEqual(ircap_location_matches(2, [1, 20], 2, 0x0214_0000), 0) // a port that fits no nibble
    XCTAssertEqual(ircap_location_matches(2, [1, 2, 3, 4, 5, 6], 6, 0x0212_3456), 1)
    XCTAssertEqual(ircap_location_matches(2, [1, 2, 3, 4, 5, 6, 7], 7, 0x0212_3456), 0)   // deeper than a locationID holds
    XCTAssertEqual(ircap_location_matches(2, ports, -4, 0x0200_0000), 0)  // libusb could not tell
    XCTAssertEqual(ircap_location_matches(2, nil, 0, 0x0200_0000), 1)     // a root port device has no ports
  }

  func testCameraIsFoundOnlyAtItsLocation() throws {
    XCTAssertEqual(ircap_count_at(0xfe00_0000), 0)            // no such bus
    let cameras = System.cameras()
    guard !cameras.isEmpty else { throw XCTSkip("no Brio attached") }
    for c in cameras {
      XCTAssertEqual(ircap_count_at(c.id.location), 1, String(c.id.location, radix: 16))
      XCTAssertEqual(ircap_count_at(c.id.location ^ 0x0010_0000), 0)   // the neighbouring port
      XCTAssertEqual(ircap_count_at(c.id.location ^ 0x0100_0000), 0)   // the same port on another bus
    }
  }
}

/// One frame as the Brio sends it: 1 byte per pixel in packets of 28 header and 916 data bytes.
func packets(_ frame: [UInt8], fid: UInt8, lit: Bool = false, data: Int = Int(IR_PSZ - IR_HDR)) -> [[UInt8]] {
  stride(from: 0, to: frame.count, by: data).map { header(fid, lit: lit) + frame[$0..<min($0 + data, frame.count)] }
}

/// The header irprobe printed off the wire (2026-12-03): 1c 0c, PTS and SCR, then Microsoft's
/// illumination metadata 06 00 00 00 10 00 00 00 and its flags, bit 0 set on a lit frame.
func header(_ fid: UInt8, lit: Bool = false) -> [UInt8] {
  var h = [UInt8](repeating: 0, count: Int(IR_HDR))
  h[0] = UInt8(IR_HDR); h[1] = 0x0c | fid; h[12] = 6; h[16] = 0x10; h[20] = lit ? 1 : 0
  return h
}

final class FrameParserTests: XCTestCase {
  var a: OpaquePointer!
  var out = [UInt8](repeating: 0, count: Int(IR_W * IR_H))
  override func setUp() { a = irasm_new() }
  override func tearDown() { irasm_free(a) }

  @discardableResult func feed(_ p: [UInt8], status: Int32 = 0) -> Int32 { irasm_feed(a, p, Int32(p.count), status) }
  func feed(_ ps: [[UInt8]]) { for p in ps { feed(p) } }
  /// The next frame's first packet closes the one before it.
  func close(_ fid: UInt8) -> Int32 { feed(header(fid)) }
  func pattern(_ seed: Int) -> [UInt8] { (0..<Int(IR_W * IR_H)).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ seed) } }

  func testCompleteFrame() {
    let f = pattern(1)
    feed(header(1))                                           // sync on the first FID toggle
    feed(packets(f, fid: 0))
    XCTAssertEqual(irasm_take(a, &out, nil, nil), 0)               // not closed yet
    XCTAssertEqual(close(1), 1)
    XCTAssertEqual(irasm_take(a, &out, nil, nil), 1)
    XCTAssertEqual(out, f)
    XCTAssertEqual(irasm_take(a, &out, nil, nil), 0)               // handed out once
    XCTAssertEqual(irasm_count(a, 0), 1)
  }

  func testLitFlagComesFromTheHeader() {
    var lit: Int32 = -1
    feed(header(1))
    feed(packets(pattern(1), fid: 0, lit: true))
    XCTAssertEqual(close(1), 1)
    XCTAssertEqual(irasm_take(a, &out, nil, &lit), 1)
    XCTAssertEqual(lit, 1)
    feed(packets(pattern(2), fid: 1))
    XCTAssertEqual(close(0), 1)
    XCTAssertEqual(irasm_take(a, &out, nil, &lit), 1)
    XCTAssertEqual(lit, 0)                                    // the flag of this frame, not the one before
  }

  func testErrorBitPoisonsTheFrame() {
    var ps = packets(pattern(1), fid: 0)
    ps[3][1] |= 0x40
    feed(header(1))
    feed(ps)
    XCTAssertEqual(close(1), 0)
    XCTAssertEqual(irasm_take(a, &out, nil, nil), 0)
  }

  func testFrameBeforeSyncIsNotPublished() {
    feed(packets(pattern(1), fid: 0))                         // may have started mid-frame
    XCTAssertEqual(close(1), 0)
    XCTAssertEqual(irasm_take(a, &out, nil, nil), 0)
  }

  func testTruncatedFrame() {
    feed(header(1))
    feed(Array(packets(pattern(1), fid: 0).dropLast()))
    XCTAssertEqual(close(1), 0)
    XCTAssertEqual(irasm_take(a, &out, nil, nil), 0)
    XCTAssertEqual(irasm_count(a, 1), 1)
    feed(packets(pattern(2), fid: 1))                         // the next frame is fine again
    XCTAssertEqual(close(0), 1)
  }

  func testOversizedFrameDoesNotOverflow() {
    feed(header(1))
    let ps = packets(pattern(1), fid: 0)
    feed(ps); feed(ps); feed(ps)                              // three frames of data under one FID
    XCTAssertEqual(close(1), 0)
    XCTAssertEqual(irasm_take(a, &out, nil, nil), 0)
    XCTAssertEqual(irasm_count(a, 1), 1)
  }

  // Every packet is longer than the endpoint allows while the frame adds up exactly, so only
  // the packet size check can refuse it.
  func testPacketOverTheEndpointSizeIsRefused() {
    feed(header(1))
    feed(packets(pattern(1), fid: 0))
    XCTAssertEqual(Int(IR_FRAME_BYTES) % 1156, 0)                             // so no short last packet slips under the limit
    feed(packets(pattern(3), fid: 1, data: 1156))                             // refused whole: not even their FID counts
    XCTAssertEqual(close(1), 0)                                               // and they poison the frame they arrived in
    XCTAssertEqual(irasm_take(a, &out, nil, nil), 0)
    XCTAssertEqual(irasm_count(a, 0), 0)
    XCTAssertEqual(irasm_count(a, 1), 1)
    feed(packets(pattern(2), fid: 1, data: Int(IR_PSZ - IR_HDR)))             // the largest that is allowed
    XCTAssertEqual(close(0), 1)
  }

  func testOversizedAndUndersizedPackets() {
    feed(header(1))
    var ps = packets(pattern(1), fid: 0)
    ps.insert(header(0) + [UInt8](repeating: 1, count: Int(IR_PSZ)), at: 5)   // longer than the endpoint allows
    feed(ps)
    XCTAssertEqual(close(1), 0)
    feed(packets(pattern(2), fid: 1))
    XCTAssertEqual(feed([UInt8](repeating: 0, count: 27)), 0)                 // shorter than a header
    XCTAssertEqual(feed([28]), 0)
    XCTAssertEqual(close(0), 0)                                               // both poison the frame
    XCTAssertEqual(irasm_feed(a, nil, 100, 0), 0)
    XCTAssertEqual(irasm_feed(a, header(0), -5, 0), 0)
    XCTAssertEqual(irasm_count(a, 0), 0)
  }

  func testGarbagePackets() {
    feed(header(1))
    var seed: UInt64 = 42
    func next() -> UInt8 { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return UInt8(truncatingIfNeeded: seed >> 33) }
    for n in 0..<4000 { feed((0..<(n % 500)).map { _ in next() }) }           // no crash, nothing published
    XCTAssertEqual(irasm_take(a, &out, nil, nil), 0)
    XCTAssertEqual(irasm_count(a, 0), 0)
    // A header with the wrong marker bytes in the middle of a frame drops that frame.
    feed(packets(pattern(1), fid: 0)); _ = close(1)
    var bad = header(1); bad[12] = 7
    feed(packets(pattern(2), fid: 1)); feed(bad + [1, 2, 3])
    XCTAssertEqual(close(0), 0)
  }

  func testTransferErrorDropsTheFrame() {
    feed(header(1))
    var ps = packets(pattern(1), fid: 0)
    feed(Array(ps.prefix(10)))
    feed(ps[10], status: 1)                                   // the packet was lost
    ps.remove(at: 10)
    feed(Array(ps.suffix(from: 10)))
    XCTAssertEqual(close(1), 0)
    XCTAssertEqual(irasm_count(a, 3), 1)
  }

  func testOverrunIsCounted() {
    feed(header(1))
    feed(packets(pattern(1), fid: 0)); feed(packets(pattern(2), fid: 1))
    XCTAssertEqual(close(0), 1)
    XCTAssertEqual(irasm_count(a, 2), 1)                      // the first frame was never taken
    XCTAssertEqual(irasm_take(a, &out, nil, nil), 1)
    XCTAssertEqual(out, pattern(2))
  }

  func testCapturedFrames() throws {
    let frames = try capturedFrames("cap1")
    feed(header(1))
    for (i, f) in frames.enumerated() {
      var lit: Int32 = -1
      feed(packets(f.pixels, fid: UInt8(i % 2), lit: f.lit))
      XCTAssertEqual(close(UInt8((i + 1) % 2)), 1, "frame \(i)")
      XCTAssertEqual(irasm_take(a, &out, nil, &lit), 1)
      XCTAssertEqual(out, f.pixels, "frame \(i)")
      XCTAssertEqual(lit == 1, f.lit)
      // close() fed the next frame's header; the data follows under the same FID.
    }
    // The emitter is on in every other frame, and a lit frame is the brighter of its pair.
    XCTAssertTrue(zip(frames, frames.dropFirst()).allSatisfy { $0.lit != $1.lit })
    func mean(_ c: Captured) -> Float { regionMean(c.pixels, x0: 0, y0: 0, x1: Tuning.frameWidth, y1: Tuning.frameHeight) }
    XCTAssertTrue(zip(frames, frames.dropFirst()).allSatisfy { ($0.lit ? mean($0) : mean($1)) > ($0.lit ? mean($1) : mean($0)) })
  }
}

final class StorageTests: XCTestCase {
  var dir = ""
  let me = getuid()
  override func setUp() {
    dir = NSTemporaryDirectory() + "glance-test-\(UUID().uuidString)"
    mkdir(dir, 0o700)
  }
  override func tearDown() { try? FileManager.default.removeItem(atPath: dir) }

  func testLogsAreNotWrittenThroughASymlink() {
    let target = dir + "/target", link = dir + "/unlock.log"
    XCTAssertTrue(SafeFile.append(target, line: "kept", mode: 0o644, owner: me))
    symlink(target, link)
    XCTAssertFalse(SafeFile.append(link, line: "planted", mode: 0o644, owner: me))
    XCTAssertNil(SafeFile.read(link))
    XCTAssertEqual(SafeFile.read(target), Data("kept\n".utf8))
    XCTAssertTrue(SafeFile.append(target, line: "more", mode: 0o644, owner: me))
    XCTAssertEqual(SafeFile.read(target), Data("kept\nmore\n".utf8))
    XCTAssertEqual(SafeFile.read(target, tail: 5), Data("more\n".utf8))
  }

  // A log with a second name could be any file root can write to: refused.
  func testLogsAreNotWrittenThroughAHardLink() {
    let log = dir + "/unlock.log", other = dir + "/other"
    XCTAssertTrue(SafeFile.append(log, line: "kept", mode: 0o644, owner: me))
    XCTAssertEqual(link(log, other), 0)
    XCTAssertFalse(SafeFile.append(log, line: "planted", mode: 0o644, owner: me))
    XCTAssertEqual(SafeFile.read(other), Data("kept\n".utf8))
    unlink(other)
    XCTAssertTrue(SafeFile.append(log, line: "more", mode: 0o644, owner: me))
    XCTAssertEqual(SafeFile.read(log), Data("kept\nmore\n".utf8))
  }

  func testLogsRotateAtTheSizeLimit() {
    let log = dir + "/debug.log", old = log + ".1"
    func mode(_ path: String) -> mode_t { var st = stat(); lstat(path, &st); return st.st_mode & 0o777 }
    // Under the limit nothing moves.
    XCTAssertTrue(SafeFile.append(log, line: "one", mode: 0o600, owner: me, rotateAt: 8))
    XCTAssertTrue(SafeFile.append(log, line: "two", mode: 0o600, owner: me, rotateAt: 8))
    XCTAssertFalse(SafeFile.present(old))
    // At the limit the file becomes .1 and the line starts a new one, both with the log's mode.
    XCTAssertTrue(SafeFile.append(log, line: "three", mode: 0o600, owner: me, rotateAt: 8))
    XCTAssertEqual(SafeFile.read(old), Data("one\ntwo\n".utf8))
    XCTAssertEqual(SafeFile.read(log), Data("three\n".utf8))
    XCTAssertEqual(mode(old), 0o600)
    XCTAssertEqual(mode(log), 0o600)
    // The next rotation replaces the old .1; there is never a .2.
    XCTAssertTrue(SafeFile.append(log, line: "fourfour", mode: 0o600, owner: me, rotateAt: 6))
    XCTAssertEqual(SafeFile.read(old), Data("three\n".utf8))
    XCTAssertEqual(SafeFile.read(log), Data("fourfour\n".utf8))
    XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir).sorted(), ["debug.log", "debug.log.1"])
    // A .1 that cannot be replaced (a directory): the line still lands in the log.
    unlink(old); mkdir(old, 0o700); mkdir(old + "/x", 0o700)
    XCTAssertTrue(SafeFile.append(log, line: "five", mode: 0o600, owner: me, rotateAt: 6))
    XCTAssertEqual(SafeFile.read(log), Data("fourfour\nfive\n".utf8))
  }

  // What the open file has to be before a line goes in: root's (here: the owner asked for), regular, one name.
  func testLogsAreWrittenOnlyToTheOwnersRegularFile() throws {
    let log = dir + "/unlock.log"
    XCTAssertTrue(SafeFile.append(log, line: "kept", mode: 0o600, owner: me))
    // Another owner than the one asked for. The default is root, which the tests do not run as.
    try XCTSkipIf(me == 0, "runs as root")
    XCTAssertFalse(SafeFile.append(log, line: "planted", mode: 0o644))
    XCTAssertFalse(SafeFile.append(log, line: "planted", mode: 0o644, owner: me + 1))
    var st = stat()
    lstat(log, &st)
    XCTAssertEqual(st.st_mode & 0o777, 0o600)                   // refused before the mode was touched
    XCTAssertEqual(SafeFile.read(log), Data("kept\n".utf8))
    // A pipe, with a reader so that the open itself succeeds, and one without.
    let pipe = dir + "/debug.log"
    XCTAssertEqual(mkfifo(pipe, 0o600), 0)
    XCTAssertFalse(SafeFile.append(pipe, line: "planted", mode: 0o600, owner: me))
    let reader = open(pipe, O_RDONLY | O_NONBLOCK)
    defer { close(reader) }
    XCTAssertFalse(SafeFile.append(pipe, line: "planted", mode: 0o600, owner: me))
    var byte: UInt8 = 0
    XCTAssertLessThanOrEqual(Darwin.read(reader, &byte, 1), 0)  // nothing went into the pipe
    XCTAssertTrue(SafeFile.append(log, line: "more", mode: 0o600, owner: me))
    XCTAssertEqual(SafeFile.read(log), Data("kept\nmore\n".utf8))
  }

  // Logs are written only under a directory that, like the one above it, is the owner's and
  // closed to writing by anyone else.
  func testLogDirectoryAndItsParentMustBeClosedToOthers() {
    let parent = dir + "/Logs", logs = parent + "/Glance"
    XCTAssertNotNil(SafeFile.logDirProblem(logs, owner: me))    // not there
    mkdir(parent, 0o755); mkdir(logs, 0o755)
    chmod(parent, 0o775)                                        // the parent, group-writable
    XCTAssertNotNil(SafeFile.logDirProblem(logs, owner: me))
    chmod(parent, 0o755); chmod(logs, 0o757)                    // the directory, writable by others
    XCTAssertNotNil(SafeFile.logDirProblem(logs, owner: me))
    chmod(logs, 0o755)
    XCTAssertNotNil(SafeFile.logDirProblem(logs, owner: me + 1))   // somebody else's
    let link = dir + "/link"
    symlink(parent, link)
    XCTAssertNotNil(SafeFile.logDirProblem(link + "/Glance", owner: me))   // the parent a symlink
    symlink(logs, parent + "/alias")                            // the directory itself a symlink
    XCTAssertNotNil(SafeFile.logDirProblem(parent + "/alias", owner: me))
    XCTAssertNil(SafeFile.logDirProblem(logs, owner: me))
  }

  func testAtomicWriteReplacesASymlinkInsteadOfFollowingIt() {
    let target = dir + "/target", path = dir + "/config.json"
    XCTAssertTrue(SafeFile.writeAtomic(target, Data("old".utf8), mode: 0o600))
    symlink(target, path)
    symlink(target, path + ".tmp")                            // a planted temporary file too
    XCTAssertTrue(SafeFile.writeAtomic(path, Data("new".utf8), mode: 0o600))
    XCTAssertEqual(SafeFile.read(target), Data("old".utf8))
    XCTAssertEqual(SafeFile.read(path), Data("new".utf8))
    XCTAssertTrue(SafeFile.exists(path))
    var st = stat()
    XCTAssertEqual(lstat(path, &st), 0)
    XCTAssertEqual(st.st_mode & 0o777, 0o600)
  }

  func testOwnershipSelfCheck() {
    let me = getuid(), file = dir + "/glanced"
    XCTAssertNotNil(SafeFile.ownershipProblem(file, owner: me))            // missing
    XCTAssertTrue(SafeFile.writeAtomic(file, Data(), mode: 0o755))
    XCTAssertNotNil(SafeFile.ownershipProblem(file, owner: me + 1))        // someone else's
    chmod(file, 0o775)
    XCTAssertNotNil(SafeFile.ownershipProblem(file, owner: me))            // group-writable
    chmod(file, 0o757)
    XCTAssertNotNil(SafeFile.ownershipProblem(file, owner: me))            // world-writable
    chmod(file, 0o755)
    symlink(file, dir + "/link")
    XCTAssertNotNil(SafeFile.ownershipProblem(dir + "/link", owner: me))   // a symlink to a good file
    XCTAssertNotNil(SafeFile.ownershipProblem(file, owner: me, closed: true))   // readable by others
    XCTAssertNil(SafeFile.ownershipProblem(file, owner: me))
    XCTAssertNil(SafeFile.ownershipProblem(dir, owner: me, closed: true))
  }

  func testUnlockLogCarriesNoScore() throws {
    let e = UnlockEvent(at: Date(timeIntervalSince1970: 1_800_000_000), result: .noMatch, milliseconds: 1234)
    // unlock.log is readable by anyone: it does not say whether a face was seen, matched or was live.
    for r in [UnlockEvent.Result.noFace, .noMatch, .notLive] {
      XCTAssertEqual(LogLine.unlock(UnlockEvent(at: e.at, result: r, milliseconds: 1234)), "2027-01-15T08:00:00Z failed 1234")
    }
    for r in [UnlockEvent.Result.unlocked, .aborted, .stalePassword] {
      XCTAssertEqual(LogLine.unlock(UnlockEvent(at: e.at, result: r, milliseconds: 5)), "2027-01-15T08:00:00Z \(r.rawValue) 5")
    }
    XCTAssertFalse(LogLine.unlock(e).contains("score"))
    // The exact result and the score are in the root-only log, which history() reads.
    let debug = LogLine.debug(e, bestScore: 0.412, note: "camera error -4")
    XCTAssertTrue(debug.contains("score=0.412"))
    XCTAssertEqual(LogLine.parse(debug), e)
    XCTAssertNil(LogLine.parse(LogLine.unlock(e)))            // the public line is not history
    XCTAssertNil(LogLine.parse("2027-01-15T08:00:00Z # config.json not written"))   // a daemon note
    XCTAssertNil(LogLine.parse("2027-01-15T08:00:00Z bogus 1 score=-"))
    XCTAssertNil(LogLine.parse("2027-01-15T08:00:00Z noMatch -1 score=-"))
    let json = try JSONEncoder().encode(e)
    XCTAssertFalse(String(decoding: json, as: UTF8.self).contains("score"))
  }

  func testHistoryIsClampedAndNewestFirst() {
    let lines = (0..<600).map { LogLine.debug(UnlockEvent(at: Date(timeIntervalSince1970: 1_800_000_000 + Double($0)), result: .unlocked, milliseconds: $0), bestScore: nil) }
    let log = Data((lines + ["garbage line", ""]).joined(separator: "\n").utf8)
    XCTAssertEqual(LogLine.history(log, limit: 100_000).count, GlanceXPC.maxHistory)
    XCTAssertEqual(LogLine.history(log, limit: -3).count, 1)
    XCTAssertEqual(LogLine.history(log, limit: 2).map(\.milliseconds), [599, 598])
  }

  func testHelperLines() {
    let s = HelperSample(mono: 12.5, locked: true, onConsole: true, uid: 501, idle: 0.25, displays: [displayA, displayB])
    XCTAssertEqual(HelperSample(line: s.line), s)
    let none = HelperSample(mono: 1, locked: false, onConsole: false, uid: 501, idle: 3, displays: [])
    XCTAssertEqual(HelperSample(line: none.line), none)
    for bad in ["", "S", "S 1 2 1 501 0 -", "S nan 1 1 501 0 -", "S 1 1 1 501 -4 -", "S 1 1 1 501 0 1:2", "S 1 1 1 -1 0 -",
                "S 1 1 1 501 0 1:2:3,", "X 1 1 1 501 0 -", "S 1 1 1 501 0 - extra"] {
      XCTAssertNil(HelperSample(line: bad), bad)
    }
    let r = HelperReply(mono: 3, outcome: .posted)
    XCTAssertEqual(HelperReply(line: r.line), r)
    XCTAssertNil(HelperReply(line: "R 3 unlocked"))
    XCTAssertNil(HelperWire.passwordHeader(count: 0))
    XCTAssertNil(HelperWire.passwordHeader(count: 1025))
    XCTAssertEqual(HelperWire.passwordHeader(count: 258), [0x50, 1, 2])
  }

  func testConfigRoundTrip() throws {
    var c = Config()
    c.policy = armed()
    c.enrolled = enrolled
    c.files.next = 4; c.files.templates = 3; c.files.password = 2
    XCTAssertEqual(try Config.decode(c.encoded()), c)
    XCTAssertThrowsError(try Config.decode(Data("{".utf8)))
  }

  // Only a config.json that is not there is a first start. Anything else that cannot be used
  // must not be taken for an empty Config, which would reset the limiter and feed the sweep.
  func testOnlyAMissingConfigIsAFreshStart() throws {
    var c = Config()
    XCTAssertTrue(c.limiter.begin(boot: boot, mono: 1, wall: t0))
    c.files.next = 4; c.files.templates = 3; c.files.password = 2
    let data = try c.encoded()
    XCTAssertEqual(ConfigLoad(present: true, data: nil), .unreadable)          // a read error: asked for again
    XCTAssertEqual(ConfigLoad(present: true, data: data.prefix(data.count / 2)), .corrupt)   // truncated
    XCTAssertEqual(ConfigLoad(present: true, data: Data()), .corrupt)
    XCTAssertEqual(ConfigLoad(present: false, data: nil), .fresh)
    XCTAssertEqual(ConfigLoad(present: true, data: data), .loaded(c))
  }

  func testASampleFromTheFutureIsNotFresh() {
    let s = HelperSample(mono: 100, locked: true, onConsole: true, uid: 501, idle: 0, displays: [])
    XCTAssertFalse(s.isFresh(at: 99.9))                       // stamped ahead of the clock
    XCTAssertFalse(s.isFresh(at: 102))                        // too old
    XCTAssertTrue(s.isFresh(at: 100))
    XCTAssertTrue(s.isFresh(at: 101.9))
  }
}
