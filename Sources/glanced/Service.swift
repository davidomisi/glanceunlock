// The XPC surface. The listener carries the code requirement, so the system checks every peer's
// signature by audit token before a message arrives; the uid is checked on the actor when a call
// executes. Nothing here decides anything: each call becomes one job that replies exactly once.
import Foundation
import GlanceCore

/// The app's end of a connection, for the calls glanced makes. None has a reply.
struct Client: @unchecked Sendable {
  let connection: NSXPCConnection
  var proxy: GlanceClientXPC? { connection.remoteObjectProxyWithErrorHandler { _ in } as? GlanceClientXPC }
}

final class Peer: NSObject, GlanceDaemonXPC, @unchecked Sendable {
  private let id: Int
  private let post: Post
  init(id: Int, post: Post) { self.id = id; self.post = post }

  func status(reply: @escaping (Data) -> Void) {
    let r = Once(reply); post { [id] in r.call($0.status(id)) }
  }
  func history(limit: Int, reply: @escaping (Data) -> Void) {
    let r = Once(reply); post { [id] in r.call($0.history(id, limit: limit)) }
  }
  func authenticate(password: Data, reply: @escaping (Int) -> Void) {
    // Sized before it is copied: an oversized one goes on empty, which authenticate() answers
    // with invalidArgument as it does for one that is too long.
    let r = Once(reply), bytes = password.count <= GlanceXPC.maxPasswordBytes ? [UInt8](password) : []
    post { [id] in r.call($0.authenticate(id, password: bytes).rawValue) }
  }
  func setEnabled(_ enabled: Bool, reply: @escaping (Int) -> Void) {
    let r = Once(reply); post { [id] in r.call($0.setEnabled(id, enabled).rawValue) }
  }
  func beginEnrollment(mode: Int, reply: @escaping (Int) -> Void) {
    let r = Once(reply); post { [id] in r.call($0.beginEnrollment(id, mode: mode).rawValue) }
  }
  func cancelEnrollment(reply: @escaping () -> Void) {
    let r = Once<Void> { reply() }; post { [id] in $0.cancelEnrollment(id); r.call(()) }
  }
  func removeFace(reply: @escaping (Int) -> Void) {
    let r = Once(reply); post { [id] in r.call($0.removeFace(id).rawValue) }
  }
  func wipe(reply: @escaping (Int) -> Void) {
    let r = Once(reply); post { [id] in r.call($0.wipe(id).rawValue) }
  }
}

final class Service: NSObject, NSXPCListenerDelegate, @unchecked Sendable {
  private let post: Post
  private let lock = NSLock()
  private var last = 0
  init(post: Post) { self.post = post }

  func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
    lock.lock(); last += 1; let id = last; lock.unlock()
    connection.exportedInterface = NSXPCInterface(with: GlanceDaemonXPC.self)
    connection.remoteObjectInterface = NSXPCInterface(with: GlanceClientXPC.self)
    connection.exportedObject = Peer(id: id, post: post)
    let client = Client(connection: connection), uid = connection.effectiveUserIdentifier   // from the audit token
    post { $0.connected(id, uid: uid, client: client) }
    connection.invalidationHandler = { [post] in post { $0.dropped(id) } }
    // An interruption ends the connection for glanced, authentication included. Glance.app does
    // the same on its side: it invalidates an interrupted connection and opens a new one.
    connection.interruptionHandler = { [post] in post { $0.dropped(id) } }
    connection.resume()
    return true
  }
}
