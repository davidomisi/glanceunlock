// What glanced keeps on disk and how it touches files: config.json, the two logs, and file
// operations that never follow a symlink. Also the line format glanced and glance-session speak
// over their pipes.
import Foundation

/// config.json. No secrets.
public struct Config: Codable, Equatable, Sendable {
  public var policy = PolicyState()
  public var enrolled: Enrolled?
  public var limiter = Limiter()
  public var files = Generations()
  public init() {}

  public func encoded() throws -> Data {
    let e = JSONEncoder()
    e.dateEncodingStrategy = .iso8601
    e.outputFormatting = [.prettyPrinted, .sortedKeys]
    return try e.encode(self)
  }

  public static func decode(_ data: Data) throws -> Config {
    let d = JSONDecoder()
    d.dateDecodingStrategy = .iso8601
    return try d.decode(Config.self, from: data)
  }
}

/// What glanced found where config.json belongs. Only a file that is not there is a first
/// start. One that exists and cannot be read is asked for again; one that does not decode is
/// left alone until wipe(). Neither may be replaced by an empty Config: that would hand out new
/// password tries and let the sweep delete the sealed files.
public enum ConfigLoad: Equatable, Sendable {
  case fresh, unreadable, corrupt, loaded(Config)

  /// `present`: something sits at the path. `data`: its content, nil when it could not be read.
  public init(present: Bool, data: Data?) {
    guard let data else { self = present ? .unreadable : .fresh; return }
    self = (try? Config.decode(data)).map { .loaded($0) } ?? .corrupt
  }
}

/// Which sealed files are in force. A new enrolment or password is written under the next
/// number and becomes the one in force when config.json, which holds this, is replaced.
public struct Generations: Codable, Equatable, Sendable {
  public var next = 1
  public var templates: Int?
  public var password: Int?
  public init() {}
}

public enum Commit {
  /// Writes the sealed files under new generation names, then switches config.json to them in
  /// one replace. .failed: `config` is untouched and the previous files are still the ones in
  /// force. Once config.json is replaced the new generation is the one in force, synced
  /// directory or not, so `config` moves with it: what the file on disk names is never a
  /// leftover. `write(path, data)` must be durable when it returns true.
  public static func sealed(_ config: inout Config, templates: Data?, password: Data?, enrolled: Enrolled? = nil,
                            write: (String, Data) -> Bool, save: (Config) -> SafeFile.Replaced) -> SafeFile.Replaced {
    var next = config
    let g = config.files.next
    next.files.next = g + 1
    if let templates {
      guard write(Tuning.templatesPath(g), templates) else { return .failed }
      next.files.templates = g
    }
    if let password {
      guard write(Tuning.passwordPath(g), password) else { return .failed }
      next.files.password = g
      next.policy.passwordStale = false
    }
    if let enrolled { next.enrolled = enrolled }
    let saved = save(next)
    if saved != .failed { config = next }
    return saved
  }

  /// The Config a wipe leaves. A wipe must not hand out five new password tries: the stored
  /// limiter is kept, and when config.json could not be used (`fault`) the count is not known,
  /// so the full pause is owed. The generation counter goes on above the stored one and above
  /// every sealed file name in the state directory (`names`), so a name a manifest
  /// once named is never used again. (What a failed commit wrote was never named: the next commit
  /// may write over it.)
  public static func wiped(_ old: Config, fault: Bool, names: [String], boot: String, mono: Double, wall: Date) -> Config {
    var clean = Config()
    clean.limiter = fault ? .paused(boot: boot, mono: mono, wall: wall) : old.limiter
    let onDisk = names.compactMap { name in
      [Tuning.templatesPrefix, Tuning.passwordPrefix].compactMap { name.hasPrefix($0) ? Int(name.dropFirst($0.count).prefix { $0.isNumber }) : nil }.first
    }.max() ?? 0
    clean.files.next = max(old.files.next, onDisk + 1)
    return clean
  }

  /// The sealed files in the state directory that no committed generation names: older
  /// generations and what a failed commit left behind. File names in, file names out.
  public static func leftovers(_ names: [String], files: Generations) -> [String] {
    let keep = [files.templates.map { Tuning.templatesPrefix + "\($0).bin" }, files.password.map { Tuning.passwordPrefix + "\($0).bin" }]
    return names.filter { ($0.hasPrefix(Tuning.templatesPrefix) || $0.hasPrefix(Tuning.passwordPrefix)) && !keep.contains($0) }
  }
}

public enum LogLine {
  /// What unlock.log, readable by anyone, says about a result: whether a face was seen, matched
  /// or looked live is not for every user of this Mac.
  public static func publicResult(_ r: UnlockEvent.Result) -> String {
    switch r {
    case .unlocked, .aborted, .stalePassword: return r.rawValue
    case .noFace, .noMatch, .notLive: return "failed"
    }
  }

  /// unlock.log: time, coarse result, milliseconds. Never a score.
  public static func unlock(_ e: UnlockEvent) -> String {
    "\(e.at.formatted(.iso8601)) \(publicResult(e.result)) \(e.milliseconds)"
  }

  /// debug.log, root only: the exact result plus the best score, for calibration. history()
  /// reads this one, for the owner only.
  public static func debug(_ e: UnlockEvent, bestScore: Float?, note: String = "") -> String {
    let score = bestScore.map { String(format: "%.3f", $0) } ?? "-"
    return "\(e.at.formatted(.iso8601)) \(e.result.rawValue) \(e.milliseconds) score=\(score)" + (note.isEmpty ? "" : " " + note)
  }

  /// A debug.log event line. Daemon notes there start with '#' where the result goes and are skipped.
  public static func parse(_ line: String) -> UnlockEvent? {
    let f = line.split(separator: " ")
    guard f.count >= 4, f[3].hasPrefix("score="), let at = try? Date(String(f[0]), strategy: .iso8601),
          let result = UnlockEvent.Result(rawValue: String(f[1])), let ms = Int(f[2]), ms >= 0 else { return nil }
    return UnlockEvent(at: at, result: result, milliseconds: ms)
  }

  /// The newest `limit` events of a debug.log, newest first.
  public static func history(_ log: Data, limit: Int) -> [UnlockEvent] {
    let n = min(max(limit, 1), GlanceXPC.maxHistory)
    let events = String(decoding: log, as: UTF8.self).split(separator: "\n").compactMap { parse(String($0)) }
    return Array(events.suffix(n).reversed())
  }
}

public enum SafeFile {
  private static func writeAll(_ fd: Int32, _ data: Data) -> Bool {
    data.withUnsafeBytes { raw in
      var off = 0
      while off < raw.count {
        let n = write(fd, raw.baseAddress! + off, raw.count - off)
        if n < 0 { if errno == EINTR { continue }; return false }
        off += n
      }
      return true
    }
  }

  /// Appends one line. The file is opened with O_NOFOLLOW, so a symlink planted at the path is
  /// refused instead of written through. Before anything is changed or written the open file
  /// has to be a regular file that belongs to `owner` (root) and has one name: a hard link to
  /// something else, a pipe or another user's file is refused. O_NONBLOCK: a pipe without a
  /// reader fails instead of stalling glanced. A file that has reached `rotateAt` bytes is
  /// first renamed to <path>.1, over the previous .1, keeping its mode and owner; the line
  /// starts a new file. A rename that fails leaves the line in the old file.
  @discardableResult
  public static func append(_ path: String, line: String, mode: mode_t, owner: uid_t = 0,
                            rotateAt: Int = Tuning.logRotateBytes) -> Bool {
    func opened() -> (fd: Int32, size: Int)? {
      let fd = open(path, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, mode)
      guard fd >= 0 else { return nil }
      var st = stat()
      guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_uid == owner, st.st_nlink == 1 else { close(fd); return nil }
      return (fd, Int(st.st_size))
    }
    guard var (fd, size) = opened() else { return false }
    if size >= rotateAt, rename(path, path + ".1") == 0 {
      close(fd)
      guard let fresh = opened() else { return false }
      (fd, size) = fresh
    }
    defer { close(fd) }
    fchmod(fd, mode)
    return writeAll(fd, Data((line + "\n").utf8))
  }

  /// The last `tail` bytes of a regular file, never through a symlink. nil when it cannot be read.
  public static func read(_ path: String, tail: Int = 1 << 20) -> Data? {
    let fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else { return nil }
    defer { close(fd) }
    var st = stat()
    guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG else { return nil }
    let size = Int(st.st_size), want = min(size, tail)
    guard lseek(fd, off_t(size - want), SEEK_SET) >= 0 else { return nil }
    var data = Data(count: want)
    let got = data.withUnsafeMutableBytes { raw -> Int in
      var off = 0
      while off < want {
        let n = Darwin.read(fd, raw.baseAddress! + off, want - off)
        if n < 0 { if errno == EINTR { continue }; return -1 }
        if n == 0 { break }
        off += n
      }
      return off
    }
    return got < 0 ? nil : data.prefix(got)
  }

  /// A synced sibling temporary file with the content. nil when it cannot be written.
  private static func staged(_ path: String, _ data: Data, mode: mode_t) -> String? {
    let tmp = path + ".tmp"
    unlink(tmp)
    let fd = open(tmp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode)
    guard fd >= 0 else { return nil }
    let ok = fchmod(fd, mode) == 0 && writeAll(fd, data) && fsync(fd) == 0
    close(fd)
    if !ok { unlink(tmp) }
    return ok ? tmp : nil
  }

  /// Makes a rename or link in the directory of `path` durable.
  private static func syncDirectory(of path: String) -> Bool {
    let fd = open((path as NSString).deletingLastPathComponent, O_RDONLY | O_CLOEXEC)
    guard fd >= 0 else { return false }
    defer { close(fd) }
    return fsync(fd) == 0
  }

  /// How far a replace got. renamed: readers see the new content already, but the directory
  /// sync failed, so a power cut may still bring the old content back.
  public enum Replaced: Equatable, Sendable { case failed, renamed, durable }

  /// Writes a sibling temporary file and renames it over the path: readers see the old content
  /// or the new, never half of either.
  public static func replace(_ path: String, _ data: Data, mode: mode_t) -> Replaced {
    guard let tmp = staged(path, data, mode: mode) else { return .failed }
    guard rename(tmp, path) == 0 else { unlink(tmp); return .failed }
    return syncDirectory(of: path) ? .durable : .renamed
  }

  /// True: the new content is in place and survives a power cut.
  public static func writeAtomic(_ path: String, _ data: Data, mode: mode_t) -> Bool { replace(path, data, mode: mode) == .durable }

  /// Like writeAtomic, but never over anything: false when the path exists in any form.
  public static func writeNew(_ path: String, _ data: Data, mode: mode_t) -> Bool {
    guard let tmp = staged(path, data, mode: mode) else { return false }
    defer { unlink(tmp) }
    return link(tmp, path) == 0 && syncDirectory(of: path)
  }

  /// True when anything at all sits at the path: a file, a symlink, a directory.
  public static func present(_ path: String) -> Bool {
    var st = stat()
    return lstat(path, &st) == 0
  }

  public static func exists(_ path: String) -> Bool {
    var st = stat()
    return lstat(path, &st) == 0 && st.st_mode & S_IFMT == S_IFREG
  }

  /// Why nothing may be logged under `dir`, or nil: the directory and the one it sits in both
  /// have to pass ownershipProblem, or someone other than root could swap the logs out.
  public static func logDirProblem(_ dir: String, owner: uid_t = 0) -> String? {
    ownershipProblem((dir as NSString).deletingLastPathComponent, owner: owner) ?? ownershipProblem(dir, owner: owner)
  }

  /// Why glanced must not trust this path, or nil: it has to exist, not be a symlink, belong to
  /// `owner` (root) and be writable by nobody else. `closed`: no access at all for anyone else,
  /// as the state directory has to be.
  public static func ownershipProblem(_ path: String, owner: uid_t = 0, closed: Bool = false) -> String? {
    var st = stat()
    guard lstat(path, &st) == 0 else { return "\(path): missing" }
    if st.st_mode & S_IFMT == S_IFLNK { return "\(path): is a symlink" }
    if st.st_uid != owner { return "\(path): owned by uid \(st.st_uid), not \(owner)" }
    if st.st_mode & 0o022 != 0 { return "\(path): writable by group or others" }
    if closed && st.st_mode & 0o077 != 0 { return "\(path): open to group or others" }
    return nil
  }
}

/// glance-session to glanced, one line every sample interval.
public struct HelperSample: Equatable, Sendable {
  public var mono: Double          // the helper's System.mono(), the same clock glanced reads
  public var locked: Bool          // CGSSessionScreenIsLocked
  public var onConsole: Bool
  public var uid: UInt32           // the session's user
  public var idle: Double          // HID idle seconds
  public var displays: [DisplayID] // external displays online

  public init(mono: Double, locked: Bool, onConsole: Bool, uid: UInt32, idle: Double, displays: [DisplayID]) {
    self.mono = mono; self.locked = locked; self.onConsole = onConsole; self.uid = uid; self.idle = idle; self.displays = displays
  }

  /// Too old to speak for the session, or stamped in the future, which the shared clock rules out.
  public func isFresh(at now: Double) -> Bool { now >= mono && now - mono < 2 }

  public var line: String {
    let d = displays.map { "\($0.vendor):\($0.model):\($0.serial)" }.joined(separator: ",")
    return "S \(mono) \(locked ? 1 : 0) \(onConsole ? 1 : 0) \(uid) \(idle) \(d.isEmpty ? "-" : d)"
  }

  public init?(line: String) {
    let f = line.split(separator: " ")
    guard f.count == 7, f[0] == "S", let mono = Double(f[1]), mono.isFinite, let uid = UInt32(f[4]),
          let idle = Double(f[5]), idle.isFinite, idle >= 0,
          f[2] == "0" || f[2] == "1", f[3] == "0" || f[3] == "1" else { return nil }
    var displays: [DisplayID] = []
    if f[6] != "-" {
      for part in f[6].split(separator: ",", omittingEmptySubsequences: false) {
        let n = part.split(separator: ":", omittingEmptySubsequences: false).map { UInt32($0) }
        guard n.count == 3, let v = n[0], let m = n[1], let s = n[2], displays.count < 16 else { return nil }
        displays.append(DisplayID(vendor: v, model: m, serial: s))
      }
    }
    self.init(mono: mono, locked: f[2] == "1", onConsole: f[3] == "1", uid: uid, idle: idle, displays: displays)
  }
}

/// glance-session's answer to a password entry.
public struct HelperReply: Equatable, Sendable {
  public enum Outcome: String, Error, Sendable {
    case posted          // the password and Return went to loginwindow
    case notLocked, notConsole, noSecureInput, notLoginwindow, notQuiet, badInput
    case darkWake        // the Mac is awake for a timer or a notification, the displays off
    case panelHidden     // locked, but the lock screen panel is down (Escape, display sleep)
  }
  public var mono: Double   // when Return was posted, or when the entry was given up
  public var outcome: Outcome
  public init(mono: Double, outcome: Outcome) { self.mono = mono; self.outcome = outcome }

  public var line: String { "R \(mono) \(outcome.rawValue)" }

  public init?(line: String) {
    let f = line.split(separator: " ")
    guard f.count == 3, f[0] == "R", let mono = Double(f[1]), mono.isFinite, let o = Outcome(rawValue: String(f[2])) else { return nil }
    self.init(mono: mono, outcome: o)
  }
}

public enum HelperWire {
  /// glanced to glance-session: 'P', the length as two big-endian bytes, the password bytes.
  public static func passwordHeader(count: Int) -> [UInt8]? {
    guard count > 0, count <= GlanceXPC.maxPasswordBytes else { return nil }
    return [UInt8(ascii: "P"), UInt8(count >> 8), UInt8(count & 0xff)]
  }
}
