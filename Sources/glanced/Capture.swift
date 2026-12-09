// The one thread that holds the camera. A scan or an enrolment claims the IR interface for its
// window and hands it back through ircap_close on every way out. Results go to the actor as jobs.
import CIRCap
import Foundation
import GlanceCore

final class Capture: @unchecked Sendable {
  private let queue = DispatchQueue(label: "app.glanceunlock.glance.capture")
  private let engine: FaceEngine   // used on `queue` only

  init() throws { engine = try FaceEngine(model: URL(fileURLWithPath: Tuning.modelPath)) }

  /// At start: the clean-up path once, in case an earlier run died holding the camera. Without
  /// an enrolled camera there is none to hand back.
  func recover(location: UInt32?, post: Post) {
    queue.async {
      var err: Int32 = 0
      if let location { ircap_close(ircap_open(location, &err)) }
      post { $0.recovered() }
    }
  }

  /// Returns when the camera is closed. Call after ircap_cancel().
  func drain() { queue.sync {} }

  /// Runs the camera for at most `window` seconds and calls `each` with a lit frame and the unlit
  /// frame next to it. `each` returns true to stop. Returns the libusb error, and
  /// whether it came from reading frames after the stream had started (Policy.cameraErrorDisarms).
  /// `location` is the USB port the camera was enrolled on: a Brio anywhere else is not opened.
  private func frames(location: UInt32, window: TimeInterval, cancel: Flag, each: ([UInt8], [UInt8]?) -> Bool) -> (code: Int32, reading: Bool)? {
    var err: Int32 = 0
    guard let camera = ircap_open(location, &err) else { return (err, false) }
    defer { ircap_close(camera) }
    let started = ircap_start(camera)
    guard started == 0 else { return (started, false) }
    var frame = [UInt8](repeating: 0, count: Tuning.frameWidth * Tuning.frameHeight)
    var unlit: [UInt8]?, heldLit: [UInt8]?, heldAt = 0.0   // heldAt: when the held frame was read
    let end = System.mono() + window
    while System.mono() < end, !cancel.isSet {
      var pts: UInt32 = 0, isLit: Int32 = 0
      let got = ircap_read_frame(camera, &frame, &pts, &isLit, 250)
      if got < 0 { return (got, true) }
      if got == 0 { continue }   // the time bound below judges gaps
      let now = System.mono()
      if now - heldAt > Tuning.pairMaxGap { unlit = nil; heldLit = nil }
      // A lit frame is judged only against an unlit frame read right next to it: the one before,
      // or else the one after. Judging a match outlasts a frame, so the frames during it are
      // lost. Nothing read before a judgement is used after it.
      if isLit == 0 {
        guard let l = heldLit else { unlit = frame; heldAt = now; continue }
        heldLit = nil
        if each(l, frame) { break }
      } else if let u = unlit {
        unlit = nil
        if each(frame, u) { break }
      } else {
        heldLit = frame; heldAt = now
        continue
      }
      // What the USB queue collected during the judgement is old, and reading it now would make
      // it look fresh. Read it away so the next pair is two live frames.
      while ircap_read_frame(camera, &frame, &pts, &isLit, 1) > 0 {}
    }
    return nil
  }

  func scan(location: UInt32, templates: [[Float]], cancel: Flag, post: Post) {
    queue.async { [self] in
      var session = ScanSession()
      var best: Float?
      var seen: [String] = []   // one word per judged frame, for the root-only debug log
      let err = frames(location: location, window: Tuning.scanWindow, cancel: cancel) { lit, unlit in
        guard session.beginLit() else { return false }
        let r = engine.evaluate(lit: lit, unlit: unlit, templates: templates)
        seen.append("\(r.verdict)" + (r.lit.map { String(format: ":%.0f/%.0f", $0, r.unlit ?? -1) } ?? "")
          + (r.verdict == .wrongAttention ? (r.face.map { String(format: "@%.2f/%.2f/%.2f", $0.yaw, $0.pitch, $0.roll) } ?? "") : "")
          + (r.face?.eyes.map { String(format: "~%.2f", $0) } ?? ""))
        if let s = r.score { best = max(best ?? s, s) }
        guard session.record(r.verdict) else { return false }
        // The password goes in now; the camera is handed back right after.
        post { [best, seen] in $0.scanMatched(best: best, frames: seen.joined(separator: ",")) }
        return true
      }
      post { [session, best, seen] in $0.scanClosed(session, best: best, frames: seen.joined(separator: ","), cancelled: cancel.isSet, error: err?.code, reading: err?.reading ?? false) }
    }
  }

  /// Feeds EnrolmentRing until it has seen the straight look and `passes` head circles of one
  /// face. Every lit frame sends a preview and the ring's state to the owner.
  func enroll(location: UInt32, passes: Int, anchor: [[Float]], cancel: Flag, post: Post) {
    queue.async { [self] in
      var gate = ScanSession()
      var ring = EnrolmentRing(passes: passes, anchor: anchor)
      var crop = PreviewCrop()
      var pausedUntil = 0.0, finished = false
      let err = frames(location: location, window: Tuning.enrollWindow, cancel: cancel) { lit, unlit in
        guard gate.beginLit() else { return false }
        var hint = ring.hint, face: DetectedFace?
        // After a circle the full ring stays up for a moment; its frames are not judged.
        if System.mono() >= pausedUntil {
          // A scan's liveness with wider pose limits: a turned head still gets an embedding.
          let r = engine.evaluate(lit: lit, unlit: unlit, templates: [], enrolling: true)
          face = r.face
          switch r.verdict {
          case .noFace: hint = .noFace
          case .wrongAttention: hint = .lookAtCamera
          case .noMatch, .match:
            if let f = r.face, f.x1 - f.x0 < Tuning.minFaceWidth { hint = .moveCloser }
            else if let f = r.face, let e = r.embedding {
              let step = ring.feed(yaw: f.yaw, pitch: f.pitch,
                                   scannable: Match.isAttentive(faces: 1, yaw: f.yaw, pitch: f.pitch, roll: f.roll), embedding: e)
              hint = ring.hint
              if step == .passDone { pausedUntil = System.mono() + Tuning.enrollPause }
              finished = step == .finished
            }
          case .unusable, .notLive: break
          }
        }
        // The finishing frame sends nothing: enrollClosed follows and the app shows done.
        if finished { return true }
        let p = crop.next(lit, face: face)
        post { [hint, marks = ring.marks, pass = ring.pass] in
          $0.enrollProgress(preview: p.data, width: p.width, height: p.height, marks: marks, pass: pass, passes: passes, hint: hint)
        }
        return false
      }
      post { [ring, finished] in $0.enrollClosed(templates: finished ? ring.templates : nil, error: err?.code) }
    }
  }
}
