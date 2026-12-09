// glance-session as a child of glanced: started inside the user's login session with
// `launchctl asuser`, an absolute path, an empty environment and no descriptors but its two
// pipes. Its lines reach the actor as jobs; a password goes down its stdin.
import Foundation
import GlanceCore

struct Helper {
  let uid: UInt32
  let generation: Int
  private let child: Child

  static func spawn(uid: UInt32, generation: Int, post: Post) -> Helper? {
    guard let child = Child.spawn(["/bin/launchctl", "asuser", "\(uid)", Tuning.helperPath, "\(uid)"]) else { return nil }
    Thread.detachNewThread {
      var pending = [UInt8](), chunk = [UInt8](repeating: 0, count: 1024)
      reading: while true {
        let n = read(child.output, &chunk, chunk.count)
        if n < 0 && errno == EINTR { continue }
        if n <= 0 { break }
        pending += chunk[0..<n]
        while let end = pending.firstIndex(of: 0x0a) {
          let line = String(decoding: pending[0..<end], as: UTF8.self)
          pending.removeSubrange(0...end)
          post { $0.helperLine(generation, line) }
        }
        if pending.count > 1024 { break reading }   // not a line the helper writes
      }
      close(child.output)
      child.terminate()
      post { $0.helperExited(generation) }
    }
    return Helper(uid: uid, generation: generation, child: child)
  }

  /// 'P', the length, the bytes: one write.
  func send(password: [UInt8]) -> Bool {
    guard let head = HelperWire.passwordHeader(count: password.count) else { return false }
    var message = head + password
    defer { zero(&message) }
    return child.write(message)
  }

  /// Kills and reaps the helper. When this returns it posts no more key events: at most part of
  /// a password sits in loginwindow's field, without Return.
  func terminate() { child.terminate() }
}
