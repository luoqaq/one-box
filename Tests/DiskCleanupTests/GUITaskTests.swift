import Testing
import Foundation
import CoreGraphics
@testable import DiskCleanup

@Test func dualLockStateMatrix() {
    let samples: [Any?] = [true, false, nil, 0, "false", NSNull()]
    for (i, cg) in samples.enumerated() {
        for (j, io) in samples.enumerated() {
            var session: [String: Any] = [kCGSessionOnConsoleKey: true, kCGSessionLoginDoneKey: true]
            session["CGSSessionScreenIsLocked"] = cg
            let expected: GUISession
            if i == 0 || j == 0 { expected = .locked }
            else if (i, j) == (1, 1) || (i, j) == (1, 2) || (i, j) == (2, 1) { expected = .unlocked }
            else { expected = .unknown }
            #expect(GUISession.read(session, io: io) == expected, "CG index \(i), IO index \(j)")
        }
    }
}

@Test func requiresActiveLoggedInConsole() {
    #expect(GUISession.read(nil, io: false) == .unknown)
    for key in [kCGSessionOnConsoleKey, kCGSessionLoginDoneKey] {
        for bad: Any? in [nil, 1, "true", false, NSNull()] {
            var session: [String: Any] = [kCGSessionOnConsoleKey: true, kCGSessionLoginDoneKey: true]
            session[key] = bad
            #expect(GUISession.read(session, io: false) == .unknown)
        }
    }
}

@Test func registryRootReleasedExactlyOnce() {
    var events: [String] = []
    for value: Any? in [nil, true, false, "bad"] {
        events.removeAll()
        _ = GUISession.consoleLock(root: { 42 }, properties: { events.append("read \($0)"); return value.map { ["IOConsoleLocked": $0] } ?? [:] },
                                   release: { events.append("release \($0)") })
        #expect(events == ["read 42", "release 42"])
    }
    let missing = GUISession.consoleLock(root: { 0 }, properties: { _ in Issue.record("null read"); return [:] },
                                         release: { _ in Issue.record("null release") })
    let session: [String: Any] = [kCGSessionOnConsoleKey: true, kCGSessionLoginDoneKey: true, "CGSSessionScreenIsLocked": false]
    #expect(GUISession.read(session, io: missing) == .unknown)
    events.removeAll()
    let failed = GUISession.consoleLock(root: { 42 }, properties: { _ in nil }, release: { events.append("release \($0)") })
    #expect(GUISession.read(session, io: failed) == .unknown)
    #expect(events == ["release 42"])
    let absent = GUISession.consoleLock(root: { 42 }, properties: { _ in [:] }, release: { _ in })
    #expect(GUISession.read(session, io: absent) == .unlocked)
}

@Test func stoppedGroupCannotLaunchAfterAuthorization() throws {
    let group = GUITaskGroup()
    let marker = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: marker) }
    var leader: pid_t = 0
    #expect(throws: GUITask.Failure.cancelled) {
        try group.launch(["/usr/bin/touch", marker.path], timeout: 5) {
            leader = group.pgid
            group.stop()
        }
    }
    #expect(leader > 0 && group.pgid == 0)
    if leader > 0 { #expect(kill(-leader, 0) != 0) }
    #expect(!FileManager.default.fileExists(atPath: marker.path))
}

@Test func failedKillFallsBackToGuardPipeWithBoundedReap() throws {
    let group = GUITaskGroup()
    try group.launch(["/bin/sleep", "10"], timeout: 10) {}
    let id = group.pgid
    group.send = { _, _ in errno = EPERM; return -1 }
    let start = Date()
    group.stop()
    #expect(Date().timeIntervalSince(start) < 1)
    #expect(kill(-id, 0) != 0)
}

@MainActor private final class Display {
    var asleep = true
    var locked = false
    var holds = 0
    var wakes = 0
    var stops = 0
    var time = 0.0
    var tick: () -> Void = {}
    lazy var task = GUITask(unlocked: { !self.locked }, asleep: { self.asleep }, hold: {
        self.holds += 1
        return { self.holds -= 1 }
    }, wake: { self.wakes += 1 }, now: { self.time }, pause: {
        self.time += 1
        self.tick()
    })
}

@MainActor @Test func wakesBeforeOperationAndReleasesLastTask() throws {
    let d = Display()
    d.tick = { if d.wakes == 1 && d.time == 2 { d.asleep = false } }
    let status = try d.task.run(timeout: 10) {
        #expect(!d.asleep && d.holds == 1)
        let inner = try d.task.run(timeout: 10) {
            #expect(d.holds == 2)
            return { 7 }
        }
        #expect(inner == 7 && d.holds == 1)
        return { 42 }
    }
    #expect(status == 42 && d.wakes == 1 && d.holds == 0)
}

@MainActor @Test func refusesLockedAndRechecksAfterWake() {
    let d = Display()
    d.locked = true
    for initial in [true, false] {
        d.locked = initial
        d.tick = { d.locked = true; d.asleep = false }
        #expect(throws: GUITask.Failure.authRequired) {
            try d.task.run(timeout: 10) { Issue.record("started while locked"); return { 0 } }
        }
        #expect(d.holds == 0 && d.wakes == (initial ? 0 : 1))
    }
}

@MainActor @Test func releasesWhenLaunchThrows() {
    enum Launch: Error { case failed }
    let d = Display()
    d.asleep = false
    #expect(throws: Launch.failed) {
        try d.task.run(timeout: 2) { throw Launch.failed }
    }
    #expect(d.holds == 0)
}

@MainActor @Test func noLaunchIfDisplayStaysAsleep() {
    let d = Display()
    #expect(throws: GUITask.Failure.timeout) {
        try d.task.run(timeout: 2) { Issue.record("started before ready"); return { 0 } }
    }
    #expect(d.wakes == 1 && d.holds == 0)
}

@MainActor @Test func lockAtCompletionStillRequiresAuthentication() {
    let d = Display()
    d.asleep = false
    d.tick = { d.locked = true }
    #expect(throws: GUITask.Failure.authRequired) {
        try d.task.run(timeout: 10) { return { d.time > 0 ? 42 : nil } }
    }
    #expect(d.holds == 0)
}

@MainActor @Test func cancellationDuringCompletionProbeRespectsLockPriority() {
    for locked in [false, true] {
        var completed = false
        var cancelled = false
        let task = GUITask(unlocked: {
            if completed { cancelled = true }
            return !completed || !locked
        }, asleep: { false }, hold: { {} }, wake: {}, now: { 0 }, pause: {})
        #expect(throws: locked ? GUITask.Failure.authRequired : .cancelled) {
            try task.run(timeout: 10, cancelled: { cancelled }) {
                return { completed = true; return 42 }
            }
        }
    }
}

@MainActor @Test func completedChildWinsOverLateDeadlineCheck() throws {
    let d = Display()
    d.asleep = false
    let status = try d.task.run(timeout: 1) {
        return { d.time > 0 ? 42 : nil }
    }
    #expect(status == 42 && d.holds == 0)
}

@MainActor @Test func wakeFailureDoesNotLaunch() {
    #expect(GUITask.Failure.wakeFailed.exitCode == 69)
    let d = Display()
    #expect(throws: GUITask.Failure.wakeFailed) {
        try d.task.run(timeout: 30) { Issue.record("started asleep"); return { 0 } }
    }
    #expect(d.wakes == 1 && d.holds == 0)
}

@MainActor @Test func stopsOnCancellationTimeoutOrLock() {
    for reason in [GUITask.Failure.cancelled, .timeout, .authRequired] {
        let d = Display()
        d.asleep = false
        d.tick = { d.locked = reason == .authRequired }
        #expect(throws: reason) {
            try d.task.run(timeout: 2, cancelled: { reason == .cancelled && d.time > 0 }, stop: { d.stops += 1 }) {
                return { nil }
            }
        }
        #expect(d.stops == 1 && d.holds == 0 && d.wakes == 0)
    }
}
