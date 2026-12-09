// What only the root daemon touches: the Secure Enclave key, OpenDirectory, and the small
// plumbing that carries work onto the one actor.
import CryptoKit
import Foundation
import GlanceCore
import IOKit
import OpenDirectory
import Security

/// Everything that changes state runs as one of these, in arrival order, on the Daemon actor.
typealias Job = @Sendable (isolated Daemon) -> Void

struct Post: Sendable {
  let continuation: AsyncStream<Job>.Continuation
  func callAsFunction(_ job: @escaping Job) { continuation.yield(job) }
}

/// An XPC reply block. Each call site hands it exactly one job, and that job calls it exactly once.
struct Once<T>: @unchecked Sendable {
  let call: (T) -> Void
  init(_ call: @escaping (T) -> Void) { self.call = call }
}

/// Set by the actor, read by the capture thread between frames.
final class Flag: @unchecked Sendable {
  private let lock = NSLock()
  private var value = false
  var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
  func set() { lock.lock(); value = true; lock.unlock() }
}

/// Best effort: Swift may have copied the bytes elsewhere (docs/security-design.md, "Known ceiling").
func zero(_ bytes: inout [UInt8]) {
  if !bytes.isEmpty { bytes.withUnsafeMutableBytes { _ = memset_s($0.baseAddress, $0.count, 0, $0.count) } }
  bytes = []
}

/// The device key. Usable after the first unlock, on this Mac only.
struct EnclaveKey: SealingKey {
  let key: SecureEnclave.P256.KeyAgreement.PrivateKey
  var publicKey: P256.KeyAgreement.PublicKey { key.publicKey }
  func sharedSecret(with peer: P256.KeyAgreement.PublicKey) throws -> SharedSecret {
    try key.sharedSecretFromKeyAgreement(with: peer)
  }

  /// The key behind key.blob. A new key is made only when nothing sits at that path. A blob
  /// that does not load is never replaced: it may be this Mac's with the enclave not ready, and
  /// a new key would orphan everything sealed. nil then, and the daemon asks again each tick.
  /// Known limit: the System keychain fallback the design names is not built; without an enclave
  /// key nothing is sealed and status says secureEnclave false. Build it if this Mac ever says so.
  static func loadOrCreate() -> EnclaveKey? {
    if SafeFile.present(Tuning.keyPath) {
      guard let blob = SafeFile.read(Tuning.keyPath),
            let key = try? SecureEnclave.P256.KeyAgreement.PrivateKey(dataRepresentation: blob) else { return nil }
      return EnclaveKey(key: key)
    }
    guard SecureEnclave.isAvailable,
          let access = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly, .privateKeyUsage, nil),
          let key = try? SecureEnclave.P256.KeyAgreement.PrivateKey(accessControl: access),
          SafeFile.writeNew(Tuning.keyPath, key.dataRepresentation, mode: 0o600) else { return nil }
    return EnclaveKey(key: key)
  }
}

/// Every attach and detach of a Brio, from IOKit, as a job on the actor. What is on the bus
/// when this starts is not an event.
final class CameraEvents {
  private final class Target { let post: Post, detach: Bool; init(_ post: Post, detach: Bool) { self.post = post; self.detach = detach } }
  private let port: IONotificationPortRef
  private var iterators: [io_iterator_t] = []

  /// nil ends the process (Glanced.swift), so a half set-up registration is not cleaned up.
  init?(post: Post) {
    guard let port = IONotificationPortCreate(kIOMainPortDefault) else { return nil }
    self.port = port
    IONotificationPortSetDispatchQueue(port, DispatchQueue(label: "app.glanceunlock.glance.usb"))
    let callback: IOServiceMatchingCallback = { refcon, iterator in
      guard let refcon else { return }
      let target = Unmanaged<Target>.fromOpaque(refcon).takeUnretainedValue()
      let post = target.post, detach = target.detach
      while case let device = IOIteratorNext(iterator), device != 0 {
        IOObjectRelease(device)
        post { $0.cameraEvent(detach: detach) }
      }
    }
    for (kind, detach) in [(kIOFirstMatchNotification, false), (kIOTerminatedNotification, true)] {
      // Never released: the registration lives as long as the process.
      let target = Unmanaged.passRetained(Target(post, detach: detach))
      guard let match = IOServiceMatching("IOUSBHostDevice") as NSMutableDictionary? else { return nil }
      match["idVendor"] = Tuning.brioVendor
      match["idProduct"] = Tuning.brioProduct
      var iterator: io_iterator_t = 0
      guard IOServiceAddMatchingNotification(port, kind, match, callback, target.toOpaque(), &iterator) == KERN_SUCCESS else { return nil }
      // Emptying the iterator arms the notification.
      while case let device = IOIteratorNext(iterator), device != 0 { IOObjectRelease(device) }
      iterators.append(iterator)
    }
  }
}

enum Directory {
  /// True when OpenDirectory accepts the password for this uid. Any error reads as wrong.
  static func verify(uid: UInt32, password: String) -> Bool {
    guard let entry = getpwuid(uid), let name = entry.pointee.pw_name,
          let node = try? ODNode(session: ODSession.default(), type: ODNodeType(kODNodeTypeAuthentication)),
          let record = try? node.record(withRecordType: kODRecordTypeUsers, name: String(cString: name), attributes: nil)
    else { return false }
    return (try? record.verifyPassword(password)) != nil
  }
}
