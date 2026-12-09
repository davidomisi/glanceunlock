// The facts the rules run on, read from macOS. None of this needs root, so the tests call it on
// the Mac as it is. glanced uses the clock, boot, lid, cameras and code check; glance-session
// the session state, displays and code check.
import CoreGraphics
import Foundation
import IOKit
import notify
import Security
import SystemConfiguration

public enum System {
  /// Seconds on mach_continuous_time(): one clock for every process, counts through sleep,
  /// untouched by clock adjustments.
  public static func mono() -> Double { Double(mach_continuous_time()) * timebase }
  private static let timebase: Double = {
    var info = mach_timebase_info_data_t()
    mach_timebase_info(&info)
    return Double(info.numer) / Double(info.denom) / 1e9
  }()

  /// kern.bootsessionuuid: new on every boot, untouched by clock changes.
  public static func bootID() -> String? {
    var size = 0
    guard sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0) == 0, size > 1 else { return nil }
    var buf = [CChar](repeating: 0, count: size)
    guard sysctlbyname("kern.bootsessionuuid", &buf, &size, nil, 0) == 0 else { return nil }
    return String(cString: buf)
  }

  /// Who is at the console (Console.init says what each answer of the call is taken for).
  public static func console() -> Console {
    var uid: uid_t = 0
    return Console(name: SCDynamicStoreCopyConsoleUser(nil, &uid, nil) as String?, uid: uid)
  }

  /// The user at the console, or nil: the login window, or a read that failed.
  public static func consoleUID() -> UInt32? { console().uid }

  /// loginwindow logs a user in at boot without a password (autoLoginUser).
  public static func autoLogin() -> Bool {
    let prefs = NSDictionary(contentsOfFile: "/Library/Preferences/com.apple.loginwindow.plist")
    return (prefs?["autoLoginUser"] as? String)?.isEmpty == false
  }

  /// The lid, from AppleClamshellState. nil: the read failed. The whole property list is
  /// asked for, because asking for the one property answers nothing both on a Mac without a
  /// lid and on a failed read.
  public static func lid() -> Lid? {
    let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
    guard root != 0 else { return nil }
    defer { IOObjectRelease(root) }
    var list: Unmanaged<CFMutableDictionary>?
    guard IORegistryEntryCreateCFProperties(root, &list, kCFAllocatorDefault, 0) == KERN_SUCCESS,
          let properties = list?.takeRetainedValue() as? [String: Any] else { return nil }
    return Lid(property: properties["AppleClamshellState"])
  }

  /// Every Brio on the bus with its serial, USB location and registry entry ID.
  public static func cameras() -> [CameraSighting] {
    guard let match = IOServiceMatching("IOUSBHostDevice") as NSMutableDictionary? else { return [] }
    match["idVendor"] = Tuning.brioVendor
    match["idProduct"] = Tuning.brioProduct
    var it: io_iterator_t = 0
    guard IOServiceGetMatchingServices(kIOMainPortDefault, match, &it) == KERN_SUCCESS else { return [] }
    defer { IOObjectRelease(it) }
    var found: [CameraSighting] = []
    while case let dev = IOIteratorNext(it), dev != 0 {
      defer { IOObjectRelease(dev) }
      func property(_ key: String) -> Any? {
        IORegistryEntryCreateCFProperty(dev, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
      }
      var entry: UInt64 = 0
      guard IORegistryEntryGetRegistryEntryID(dev, &entry) == KERN_SUCCESS,
            let location = (property("locationID") as? NSNumber)?.uint32Value else { continue }
      // A Brio that hides its serial still counts as a camera on the bus, with one that matches nothing.
      let serial = property("USB Serial Number") as? String ?? ""
      found.append(CameraSighting(id: CameraID(serial: serial, location: location), entry: entry))
    }
    return found
  }

  /// External displays online, by EDID vendor, model and serial.
  public static func displays() -> [DisplayID] {
    var count: UInt32 = 0
    var ids = [CGDirectDisplayID](repeating: 0, count: 16)
    guard CGGetOnlineDisplayList(16, &ids, &count) == .success else { return [] }
    return ids.prefix(Int(count)).filter { CGDisplayIsBuiltin($0) == 0 }.map {
      DisplayID(vendor: CGDisplayVendorNumber($0), model: CGDisplayModelNumber($0), serial: CGDisplaySerialNumber($0))
    }
  }

  public struct Session: Equatable, Sendable {
    public var locked: Bool, onConsole: Bool, uid: UInt32
    public var secureInputPID: Int32?   // kCGSSessionSecureInputPID, with the k
  }

  /// The calling process's login session. nil outside one. macOS leaves CGSSessionScreenIsLocked
  /// out of the dictionary while the screen is unlocked (measured on 27.2.1), so a missing key
  /// is the unlocked state, not a failed read; a failed read is the nil above.
  public static func session() -> Session? {
    guard let d = CGSessionCopyCurrentDictionary() as? [String: Any] else { return nil }
    let pid = (d["kCGSSessionSecureInputPID"] as? NSNumber)?.int32Value
    return Session(locked: d["CGSSessionScreenIsLocked"] as? Bool ?? false,
                   onConsole: d["kCGSSessionOnConsoleKey"] as? Bool ?? false,
                   uid: (d["kCGSSessionUserIDKey"] as? NSNumber)?.uint32Value ?? 0,
                   secureInputPID: pid.flatMap { $0 > 0 ? $0 : nil })
  }

  /// False only in a dark wake (a timer or notification woke the Mac, the displays stay off):
  /// IOPMrootDomain's IOPMUserIsActive. loginwindow ignores an unlock then. 2026-12-04 a scan in
  /// a dark wake typed the password, Return was dropped and the password was called stale.
  public static func userIsActive() -> Bool {
    let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceNameMatching("IOPMrootDomain"))
    guard root != 0 else { return userIsActive(property: nil) }
    defer { IOObjectRelease(root) }
    return userIsActive(property: IORegistryEntryCreateCFProperty(root, "IOPMUserIsActive" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue())
  }

  /// A missing property (another macOS) blocks nothing: Glance then behaves as before it was read.
  static func userIsActive(property: Any?) -> Bool { (property as? Bool) ?? true }

  /// loginwindow's own flag for the lock screen panel being up: the notify state
  /// com.apple.sessionagent.screenLockUIIsShowing. Escape or a display sleep lowers the panel while
  /// the session stays locked; keys posted then wake it and some are eaten, so a mangled password
  /// goes in and is refused (2026-12-07, called stale). nil when the name cannot be read.
  public static func lockPanelShowing() -> Bool? {
    var token: Int32 = 0
    guard notify_register_check("com.apple.sessionagent.screenLockUIIsShowing", &token) == 0 else { return nil }
    defer { notify_cancel(token) }
    var state: UInt64 = 0
    guard notify_get_state(token, &state) == 0 else { return nil }
    return state != 0
  }

  /// "pid:path" of the process holding secure input in the console session, from the IORegistry
  /// root's IOConsoleUsers (readable from outside the session), control characters as '?'. For the debug log only.
  public static func secureInputOwner() -> String? {
    let root = IORegistryGetRootEntry(kIOMainPortDefault)
    guard root != 0 else { return nil }
    defer { IOObjectRelease(root) }
    guard let users = IORegistryEntryCreateCFProperty(root, "IOConsoleUsers" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? [[String: Any]],
          let pid = users.first(where: { $0["kCGSSessionOnConsoleKey"] as? Bool == true })
            .flatMap({ ($0["kCGSSessionSecureInputPID"] as? NSNumber)?.int32Value }), pid > 0 else { return nil }
    var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
    guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { return "\(pid)" }
    // A path can hold a newline; written as is it would forge a debug.log line.
    return "\(pid):" + printable(String(cString: path))
  }

  /// Control characters (C0, DEL, C1) and Unicode line and paragraph separators as '?', so a
  /// string from outside stays on one log line and sends no terminal escapes.
  public static func printable(_ s: String) -> String {
    String(s.unicodeScalars.map {
      [.control, .lineSeparator, .paragraphSeparator].contains($0.properties.generalCategory) ? "?" : Character($0)
    })
  }

  /// Seconds since the last real keyboard or mouse event. Events Glance posts to a pid do not count.
  public static func hidIdle() -> Double {
    CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: CGEventType(rawValue: ~0)!)
  }

  /// The process's audit token (pid plus pid version), or nil when its task name port is refused
  /// (seen for loginwindow from a non-root caller).
  public static func auditToken(_ pid: Int32) -> Data? {
    var name: mach_port_name_t = 0
    guard task_name_for_pid(mach_task_self_, pid, &name) == KERN_SUCCESS else { return nil }
    defer { mach_port_deallocate(mach_task_self_, name) }
    var token = audit_token_t()
    var size = mach_msg_type_number_t(MemoryLayout<audit_token_t>.size / MemoryLayout<natural_t>.size)
    let kr = withUnsafeMutablePointer(to: &token) {
      $0.withMemoryRebound(to: integer_t.self, capacity: Int(size)) { task_info(name, task_flavor_t(TASK_AUDIT_TOKEN), $0, &size) }
    }
    return kr == KERN_SUCCESS ? withUnsafeBytes(of: token) { Data($0) } : nil
  }

  /// The audit token of the process behind `pid` when that process satisfies the code
  /// requirement, else nil. The code is looked up by the token (pid plus pid version), never by
  /// pid: no token means no answer. Two calls that return the same token saw the same process.
  public static func verified(_ pid: Int32, satisfies requirement: String, token: (Int32) -> Data? = auditToken) -> Data? {
    guard pid > 0, let token = token(pid) else { return nil }
    var code: SecCode?
    var req: SecRequirement?
    guard SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributeAudit: token] as CFDictionary, [], &code) == errSecSuccess,
          let code, SecRequirementCreateWithString(requirement as CFString, [], &req) == errSecSuccess, let req,
          SecCodeCheckValidity(code, [], req) == errSecSuccess else { return nil }
    return token
  }

  public static func process(_ pid: Int32, satisfies requirement: String) -> Bool {
    verified(pid, satisfies: requirement) != nil
  }
}

public enum Posting {
  /// The identity check between two posting stages: the same audit token as when the entry
  /// began, and a token at all. A pid alone, or a new token behind the old pid, is another process.
  public static func sameProcess(_ first: Data, _ now: Data?) -> Bool { now != nil && now == first }
}
