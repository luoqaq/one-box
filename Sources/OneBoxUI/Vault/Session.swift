// Shared by both Swift entry points. No session or foreground identifiers leave this check.
import Cocoa
import IOKit
import Security
import SystemConfiguration

enum Flag {
    case yes, no, missing, invalid

    init(_ value: Any?) {
        guard let value else { self = .missing; return }
        guard CFGetTypeID(value as CFTypeRef) == CFBooleanGetTypeID(),
              let boolean = value as? Bool else { self = .invalid; return }
        self = boolean ? .yes : .no
    }

    init(_ session: NSDictionary?, _ key: String) {
        guard let session else { self = .invalid; return }
        self.init(session[key])
    }
}

struct Console: Equatable {
    var uid, effective, owner, dynamic: uid_t
    var audit: SecuritySessionId
    var attributes: SessionAttributeBits
    var pid: pid_t
    var bundle, executable: String
    var regular, active: Bool

    func matches(_ session: NSDictionary) -> Bool {
        func number(_ key: String) -> UInt32? {
            guard let n = session[key] as? NSNumber, CFGetTypeID(n) == CFNumberGetTypeID(),
                  !CFNumberIsFloatType(n) else { return nil }
            return UInt32(exactly: n)
        }
        return Flag(session, "kCGSSessionOnConsoleKey") == .yes &&
            Flag(session, "kCGSessionLoginDoneKey") == .yes &&
            number("kCGSSessionUserIDKey") == uid && number("kCGSSessionAuditIDKey") == audit
    }

    var valid: Bool {
        guard uid > 0, uid != .max, uid == effective, uid == owner, uid == dynamic,
              audit > 0, audit < UInt32.max - 1, attributes.contains(.sessionHasGraphicAccess),
              attributes.isDisjoint(with: [.sessionIsRoot, .sessionIsRemote]),
              pid > 0, regular, active, !bundle.isEmpty, !executable.isEmpty else { return false }
        let front = (bundle + " " + executable).lowercased().replacingOccurrences(of: " ", with: "")
        return !["loginwindow", "screensaver", "lockscreen", "wallpaperagent"].contains(where: front.contains)
    }
}

enum ScreenLock: Equatable {
    case locked, unknown, unlocked(Console, Flag)

    var state: String {
        switch self {
        case .locked: return "locked"
        case .unknown: return "unknown"
        case .unlocked: return "unlocked"
        }
    }

    func verified(with next: ScreenLock) -> ScreenLock {
        if self == .locked || next == .locked { return .locked }
        return self == next ? self : .unknown
    }
}

func lockState(_ cg: NSDictionary?, _ io: Any?, _ users: [Any]?,
               _ local: Console?, _ version: OperatingSystemVersion) -> ScreenLock {
    let key = "CGSSessionScreenIsLocked"
    let current = Flag(cg, key), console = Flag(io)
    let flags = users?.map { Flag($0 as? NSDictionary, key) }
    if current == .yes || console == .yes || flags?.contains(.yes) == true { return .locked }
    guard console == .no, let cg, let users, users.count == 1, let user = users[0] as? NSDictionary,
          let local, local.valid, local.matches(cg), local.matches(user), flags == [current] else { return .unknown }
    // Paired observations on this local Mac only. CGSession.h gives no missing-key guarantee.
    let observed = (version.majorVersion, version.minorVersion, version.patchVersion) == (27, 2, 1)
    guard current == .no || (current == .missing && observed) else { return .unknown }
    return .unlocked(local, current)
}

func localConsole(_ front: NSRunningApplication?) -> Console? {
    var dynamic: uid_t = 0, device = stat()
    var audit: SecuritySessionId = 0, attributes: SessionAttributeBits = []
    guard let front, let bundle = front.bundleIdentifier, let executable = front.executableURL,
          SCDynamicStoreCopyConsoleUser(nil, &dynamic, nil) != nil,
          stat("/dev/console", &device) == 0,
          SessionGetInfo(callerSecuritySession, &audit, &attributes) == errSecSuccess else { return nil }
    return Console(uid: getuid(), effective: geteuid(), owner: device.st_uid, dynamic: dynamic,
                   audit: audit, attributes: attributes, pid: front.processIdentifier,
                   bundle: bundle, executable: executable.lastPathComponent, regular: front.activationPolicy == .regular,
                   active: front.isActive && front.isFinishedLaunching && !front.isHidden && !front.isTerminated)
}

func foregroundWindow(_ pid: pid_t) -> UInt32? {
    guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                    kCGNullWindowID) as? [[String: Any]] else { return nil }
    return windows.first { ($0[kCGWindowOwnerPID as String] as? Int32) == pid &&
        ($0[kCGWindowLayer as String] as? Int) == 0 }?[kCGWindowNumber as String] as? UInt32
}

func readLock(_ front: NSRunningApplication? = NSWorkspace.shared.frontmostApplication) -> ScreenLock {
    let entry = IORegistryGetRootEntry(kIOMainPortDefault)
    defer { if entry != 0 { IOObjectRelease(entry) } }
    func property(_ key: String) -> Any? {
        guard entry != 0 else { return nil }
        return IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }
    return lockState(CGSessionCopyCurrentDictionary() as NSDictionary?, property("IOConsoleLocked"),
                     property("IOConsoleUsers") as? [Any], localConsole(front), ProcessInfo.processInfo.operatingSystemVersion)
}
