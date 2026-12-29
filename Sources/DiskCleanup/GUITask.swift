import Foundation
import Synchronization
import CoreGraphics
import IOKit
import IOKit.pwr_mgt

/// Each CLI invocation owns one assertion. IOKit counts concurrent owners and
/// drops a dead process's assertions even when Swift cleanup cannot run.
@MainActor struct GUITask {
    enum Failure: String, Error {
        case authRequired = "AUTH_REQUIRED"
        case timeout = "TIMEOUT"
        case cancelled = "CANCELLED"
        case wakeFailed = "DISPLAY_WAKE_FAILED"

        var exitCode: Int32 {
            switch self {
            case .authRequired: return 77
            case .timeout: return 124
            case .cancelled: return 130
            case .wakeFailed: return 69
            }
        }
    }

    let unlocked: () -> Bool
    let asleep: () -> Bool
    let hold: () throws -> () -> Void
    let wake: () throws -> Void
    let now: () -> TimeInterval
    let pause: () -> Void

    func run(timeout: TimeInterval, cancelled: () -> Bool = { false }, stop: () -> Void = {},
             start: () throws -> () -> Int32?) throws -> Int32 {
        let deadline = now() + timeout
        func check() throws {
            guard unlocked() else { throw Failure.authRequired }
            guard !cancelled() else { throw Failure.cancelled }
            guard now() < deadline else { throw Failure.timeout }
        }
        try check()
        let release = try hold()
        defer { release() }
        if asleep() {
            try check()
            try wake()
            let wakeDeadline = now() + 10
            while asleep() {
                try check()
                guard now() < wakeDeadline else { throw Failure.wakeFailed }
                pause()
            }
        }
        try check()
        let status = try start()
        while true {
            if let result = status() {
                // A lock and command completion can arrive in the same polling interval.
                guard unlocked() else { throw Failure.authRequired }
                guard !cancelled() else { throw Failure.cancelled }
                return result
            }
            do { try check() } catch { stop(); throw error }
            pause()
        }
    }
}

enum GUISession {
    case unlocked, locked, unknown

    private enum Flag {
        case yes, no, missing, malformed

        init(_ value: Any?) {
            guard let value else { self = .missing; return }
            guard CFGetTypeID(value as CFTypeRef) == CFBooleanGetTypeID(), let bool = value as? Bool else {
                self = .malformed
                return
            }
            self = bool ? .yes : .no
        }
    }

    static func consoleLock(root: () -> io_registry_entry_t = { IORegistryGetRootEntry(kIOMainPortDefault) },
                            properties: (io_registry_entry_t) -> NSDictionary? = { entry in
                                var snapshot: Unmanaged<CFMutableDictionary>?
                                let result = IORegistryEntryCreateCFProperties(entry, &snapshot, kCFAllocatorDefault, 0)
                                guard result == kIOReturnSuccess else { return nil }
                                return snapshot?.takeRetainedValue() as NSDictionary?
                            }, release: (io_registry_entry_t) -> Void = { IOObjectRelease($0) }) -> Any? {
        // Only a successful snapshot can establish that the lock key is absent.
        let entry = root()
        guard entry != IO_OBJECT_NULL else { return NSNull() }
        defer { release(entry) }
        guard let snapshot = properties(entry) else { return NSNull() }
        return snapshot["IOConsoleLocked"]
    }

    static func read(_ session: [String: Any]? = CGSessionCopyCurrentDictionary() as? [String: Any],
                     io: Any? = consoleLock()) -> Self {
        guard Flag(session?[kCGSessionOnConsoleKey]) == .yes,
              Flag(session?[kCGSessionLoginDoneKey]) == .yes else { return .unknown }
        switch (Flag(session?["CGSSessionScreenIsLocked"]), Flag(io)) {
        case (.yes, _), (_, .yes): return .locked
        case (.no, .no), (.no, .missing), (.missing, .no): return .unlocked
        default: return .unknown
        }
    }
}

// Dedicated CLI process only. Initialize before installing handlers. The signal
// handler performs just a lock-free store; cleanup stays on the main thread.
private let guiCancellation = Atomic<Int32>(0)

@MainActor private final class GUIEvents {
    private let group: GUITaskGroup
    private let center: NotificationCenter
    private var observers: [NSObjectProtocol] = []
    private(set) var denied = false
    var cancellation: Int32 { guiCancellation.load(ordering: .relaxed) }

    init(group: GUITaskGroup, center: NotificationCenter) {
        self.center = center
        self.group = group
        for name in ["com.apple.screenIsLocked", "com.apple.sessionDidResignActive"] {
            let token = center.addObserver(forName: .init(name), object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.denied = true
                    self?.group.stop()
                }
            }
            observers.append(token)
        }
        guiCancellation.store(0, ordering: .relaxed)
        signal(SIGCHLD, SIG_DFL) // waitpid must own child status even if the caller ignored SIGCHLD.
        for sig in [SIGINT, SIGTERM, SIGHUP] {
            signal(sig) { guiCancellation.store($0, ordering: .relaxed) }
        }
    }

    deinit {
        for token in observers { center.removeObserver(token) }
    }
}

extension KeepAwakeController {
    static func holdDisplay(timeout: Double) throws -> () -> Void {
        var id: IOPMAssertionID = 0
        let result = IOPMAssertionCreateWithDescription(kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
            "OneBox GUI task" as CFString, nil, nil, nil, timeout + 1, kIOPMAssertionTimeoutActionRelease as CFString, &id)
        guard result == kIOReturnSuccess else { throw NSError(domain: "OneBox.KeepAwake", code: Int(result)) }
        return { IOPMAssertionRelease(id) }
    }

    /// One invocation per dedicated CLI process. main.swift exits immediately afterwards.
    public func runGUITask(_ arguments: [String]) -> Int32 {
        runGUITask(arguments, session: { GUISession.read() })
    }

    func runGUITask(_ arguments: [String], center: NotificationCenter = DistributedNotificationCenter.default(),
                    session: @escaping () -> GUISession) -> Int32 {
        var args = arguments[...]
        var timeout = 900.0
        if args.first == "--timeout", args.count >= 2 {
            timeout = Double(args.dropFirst().first!) ?? 0
            args = args.dropFirst(2)
        }
        guard (1...86400).contains(timeout), args.first == "--", let executable = args.dropFirst().first,
              !executable.isEmpty, !executable.contains("=") else {
            fputs("Usage: OneBox --gui-task [--timeout seconds] -- command [args...]\n", stderr)
            return 64
        }
        let group = GUITaskGroup()
        let events = GUIEvents(group: group, center: center)
        defer { group.stop() }
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        func unlocked() -> Bool {
            // The probe can synchronously deliver a lock notification.
            let state = session()
            return state == .unlocked && !events.denied
        }
        var activity: IOPMAssertionID = 0
        defer { if activity != 0 { IOPMAssertionRelease(activity) } }
        let task = GUITask(unlocked: unlocked, asleep: { CGDisplayIsAsleep(CGMainDisplayID()) != 0 }, hold: {
            try Self.holdDisplay(timeout: timeout)
        }, wake: {
            guard IOPMAssertionDeclareUserActivity("OneBox GUI task" as CFString, kIOPMUserActiveLocal, &activity) == kIOReturnSuccess else {
                throw GUITask.Failure.wakeFailed
            }
        }, now: { ProcessInfo.processInfo.systemUptime }, pause: {
            _ = RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.02))
        })
        do {
            return try task.run(timeout: timeout, cancelled: { events.cancellation != 0 }, stop: {
                let sig = events.cancellation
                group.stop(signal: sig == 0 ? SIGKILL : sig)
            }) {
                let remaining = deadline - ProcessInfo.processInfo.systemUptime
                guard remaining > 0 else { throw GUITask.Failure.timeout }
                try group.launch(Array(args.dropFirst()), timeout: remaining) {
                    guard unlocked() else { throw GUITask.Failure.authRequired }
                    guard events.cancellation == 0 else { throw GUITask.Failure.cancelled }
                    guard ProcessInfo.processInfo.systemUptime < deadline else { throw GUITask.Failure.timeout }
                }
                return {
                    guard let status = group.status() else { return nil }
                    group.stop()
                    return status
                }
            }
        } catch let failure as GUITask.Failure {
            fputs(failure.rawValue + "\n", stderr)
            return failure.exitCode
        } catch {
            fputs("GUI_TASK_FAILED \(error)\n", stderr)
            return 1
        }
    }
}
