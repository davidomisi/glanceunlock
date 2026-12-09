// Sealing for secret.bin and templates.bin: a fresh ephemeral P256 key per write, ECDH with the
// device key, HKDF-SHA256, AES-256-GCM, and the file's purpose as associated data so one file
// cannot be swapped for the other.
// File: "GLS1" | ephemeral public key (X9.63, 65 bytes) | AES-GCM combined (nonce, ciphertext, tag).
import CryptoKit
import Foundation

/// The device key. glanced's is in the Secure Enclave; the tests use a software key.
public protocol SealingKey {
  var publicKey: P256.KeyAgreement.PublicKey { get }
  func sharedSecret(with peer: P256.KeyAgreement.PublicKey) throws -> SharedSecret
}

public enum SealPurpose: String, Sendable { case password, templates }

public enum SealError: Error { case malformed }

public enum Sealing {
  private static let magic = Data("GLS1".utf8)
  private static let publicKeyBytes = 65

  private static func key(_ secret: SharedSecret, _ ephemeral: P256.KeyAgreement.PublicKey,
                          _ device: P256.KeyAgreement.PublicKey) -> SymmetricKey {
    secret.hkdfDerivedSymmetricKey(using: SHA256.self, salt: ephemeral.x963Representation + device.x963Representation,
                                   sharedInfo: Data("glance-seal-v1".utf8), outputByteCount: 32)
  }

  public static func seal(_ plain: Data, purpose: SealPurpose, key device: SealingKey) throws -> Data {
    let ephemeral = P256.KeyAgreement.PrivateKey()
    let secret = try ephemeral.sharedSecretFromKeyAgreement(with: device.publicKey)
    let box = try AES.GCM.seal(plain, using: key(secret, ephemeral.publicKey, device.publicKey),
                               authenticating: Data(purpose.rawValue.utf8))
    guard let combined = box.combined else { throw SealError.malformed }
    return magic + ephemeral.publicKey.x963Representation + combined
  }

  public static func open(_ sealed: Data, purpose: SealPurpose, key device: SealingKey) throws -> Data {
    let sealed = Data(sealed)   // indices from 0
    let head = magic.count + publicKeyBytes
    guard sealed.count >= head + 28, sealed.prefix(magic.count) == magic else { throw SealError.malformed }
    let ephemeral = try P256.KeyAgreement.PublicKey(x963Representation: sealed.subdata(in: magic.count..<head))
    let secret = try device.sharedSecret(with: ephemeral)
    let box = try AES.GCM.SealedBox(combined: sealed.subdata(in: head..<sealed.count))
    return try AES.GCM.open(box, using: key(secret, ephemeral, device.publicKey), authenticating: Data(purpose.rawValue.utf8))
  }
}

public enum StoredPassword {
  /// authenticate() just verified `password`. With a face enrolled it is sealed at once and
  /// `commit` (Commit.sealed) makes it the stored one and clears the stale mark: this is how a
  /// changed password is updated. Without a face nothing is written; enrolment seals. False:
  /// the commit failed and nothing changed.
  public static func verified(_ password: Data, faceEnrolled: Bool, key: SealingKey, commit: (Data) -> Bool) -> Bool {
    guard faceEnrolled else { return true }
    guard let sealed = try? Sealing.seal(password, purpose: .password, key: key) else { return false }
    return commit(sealed)
  }
}

/// Face templates as bytes: 128 little-endian floats each, nothing else.
public enum Templates {
  /// An improvement's templates added to the stored set. The first enrollKeptTemplates stored (the
  /// set-up's) always stay; past maxTemplates the oldest of the improvements make room.
  public static func merged(existing: [[Float]], adding: [[Float]]) -> [[Float]] {
    let kept = Array(existing.prefix(Tuning.enrollKeptTemplates))
    return kept + (existing.dropFirst(kept.count) + adding).suffix(Tuning.maxTemplates - kept.count)
  }

  public static func encode(_ templates: [[Float]]) -> Data {
    var data = Data(capacity: templates.count * Tuning.embeddingSize * 4)
    for t in templates { for v in t { withUnsafeBytes(of: v.bitPattern.littleEndian) { data.append(contentsOf: $0) } } }
    return data
  }

  public static func decode(_ data: Data) -> [[Float]]? {
    let one = Tuning.embeddingSize * 4
    guard !data.isEmpty, data.count % one == 0, data.count / one <= Tuning.maxTemplates else { return nil }
    let bytes = [UInt8](data)
    return (0..<bytes.count / one).map { t in
      (0..<Tuning.embeddingSize).map { i in
        let o = t * one + i * 4
        return Float(bitPattern: UInt32(bytes[o]) | UInt32(bytes[o + 1]) << 8 | UInt32(bytes[o + 2]) << 16 | UInt32(bytes[o + 3]) << 24)
      }
    }
  }
}
