import ApplicationServices
import Foundation
import Testing
@testable import SelectionAssistant

private func nodeKey(_ node: AXUIElement) -> Int {
    var pid: pid_t = 0
    if AXUIElementGetPid(node, &pid) == .success, pid >= 9100 { return Int(pid) }
    return Int(bitPattern: Unmanaged.passUnretained(node).toOpaque())
}

private final class AXFixture {
    let app = AXUIElementCreateApplication(9101)
    let text = AXUIElementCreateApplication(9102)
    let focus = AXUIElementCreateApplication(9103)
    var attributes: [Int: [String: (AXError, CFTypeRef?)]] = [:]
    var settable: [Int: [String: (AXError, Bool)]] = [:]
    var markerString: (AXError, String?) = (.noValue, nil)
    var hitError: AXError = .success
    var hitNode: AXUIElement?
    var selectedReads = 0

    init() {
        hitNode = text
        set(app, kAXRoleAttribute, value: "AXApplication")
        set(text, kAXRoleAttribute, value: "AXStaticText")
        set(text, kAXSelectedTextAttribute, value: "Hello world")
        set(text, kAXParentAttribute, value: app)
        set(focus, kAXRoleAttribute, value: "AXStaticText")
        set(focus, kAXParentAttribute, value: app)
        // Optional attributes default to genuinely absent, not communication errors.
        for name in [kAXSubroleAttribute, "AXEditable", "AXHighestEditableAncestor", "AXSelectedTextMarkerRange", kAXFocusedUIElementAttribute] {
            set(app, name, error: .noValue)
            set(text, name, error: .noValue)
        }
        set(app, "AXEditable", error: .noValue)
        set(app, "AXHighestEditableAncestor", error: .noValue)
        set(app, kAXSubroleAttribute, error: .noValue)
    }

    func set(_ node: AXUIElement, _ name: String, value: Any? = nil, error: AXError = .success) {
        attributes[nodeKey(node), default: [:]][name] = (error, value as? CFTypeRef)
    }

    func operations() -> AccessibleSelection.AXOperations {
        AccessibleSelection.AXOperations(
            setTimeout: { _, _ in },
            copyAttribute: { [weak self] node, name in
                guard let self else { return (.failure, nil) }
                if name == kAXSelectedTextAttribute { self.selectedReads += 1 }
                return self.attributes[nodeKey(node)]?[name] ?? (.noValue, nil)
            },
            elementAtPosition: { [weak self] _, _, _ in
                guard let self else { return (.failure, nil) }
                return (self.hitError, self.hitNode)
            },
            isSettable: { [weak self] node, name in
                self?.settable[nodeKey(node)]?[name] ?? (.success, false)
            },
            stringForMarker: { [weak self] _, _, _ in self?.markerString ?? (.failure, nil) },
            isEqual: { CFEqual($0, $1) },
            asElement: { CFGetTypeID($0) == AXUIElementGetTypeID() ? ($0 as! AXUIElement) : nil }
        )
    }
}

@Test func accessibleSelectionDistinguishesTextAndNoSelection() {
    let fixture = AXFixture()
    #expect(AccessibleSelection.readResult(pid: 9101, start: .zero, end: .zero, operations: fixture.operations()) == .success("Hello world"))
    fixture.set(fixture.text, kAXSelectedTextAttribute, error: .noValue)
    #expect(AccessibleSelection.readResult(pid: 9101, start: .zero, end: .zero, operations: fixture.operations()) == .success(nil))
}

@Test func axFailureMatrixFailsClosedAndNeverReadsSelectedTextOnPrecheckFailure() {
    let cases: [(String, String, AXError, AccessibleSelectionFailure)] = [
        ("role timeout", kAXRoleAttribute, .cannotComplete, .timeout),
        ("role generic", kAXRoleAttribute, .failure, .queryFailed),
        ("subrole revoked", kAXSubroleAttribute, .apiDisabled, .permissionDenied),
        ("subrole timeout", kAXSubroleAttribute, .cannotComplete, .timeout),
        ("editable timeout", "AXEditable", .cannotComplete, .timeout),
        ("editable revoked", "AXEditable", .apiDisabled, .permissionDenied),
        ("editable ancestor invalid", "AXHighestEditableAncestor", .invalidUIElement, .invalidElement),
        ("parent timeout", kAXParentAttribute, .cannotComplete, .timeout),
        ("subrole unsupported must not hide failure", kAXSubroleAttribute, .notImplemented, .queryFailed),
    ]
    for (label, attribute, error, expected) in cases {
        let fixture = AXFixture()
        fixture.set(fixture.text, attribute, error: error)
        let result = AccessibleSelection.readResult(pid: 9101, start: .zero, end: .zero, operations: fixture.operations())
        #expect(result == .failure(expected), "\(label): got \(result)")
        #expect(fixture.selectedReads == 0, "\(label) read selected text after precheck failure")
    }

    // Hit-test and focused-element failures also fail closed before reading selected text.
    for (error, expected) in [(AXError.cannotComplete, AccessibleSelectionFailure.timeout), (.apiDisabled, .permissionDenied)] {
        let hit = AXFixture()
        hit.hitError = error
        #expect(AccessibleSelection.readResult(pid: 9101, start: .zero, end: .zero, operations: hit.operations()) == .failure(expected))
        #expect(hit.selectedReads == 0)

        let focus = AXFixture()
        focus.set(focus.app, kAXFocusedUIElementAttribute, error: error)
        #expect(AccessibleSelection.readResult(pid: 9101, start: .zero, end: .zero, operations: focus.operations()) == .failure(expected))
        #expect(focus.selectedReads == 0)
    }
}

@Test func editableAndSettableAndSelectionFailuresAreNotTreatedAsAbsent() {
    // Focused or intersecting editor is a deliberate skip (.success(nil)), with zero selected-text reads.
    let editorFocus = AXFixture()
    editorFocus.set(editorFocus.app, kAXFocusedUIElementAttribute, value: editorFocus.focus)
    editorFocus.set(editorFocus.focus, kAXRoleAttribute, value: "AXTextField")
    #expect(AccessibleSelection.readResult(pid: 9101, start: .zero, end: .zero, operations: editorFocus.operations()) == .success(nil))
    #expect(editorFocus.selectedReads == 0)

    // Required settable check failure on AXTextArea.
    let writable = AXFixture()
    writable.set(writable.text, kAXRoleAttribute, value: "AXTextArea")
    writable.settable[nodeKey(writable.text)] = [kAXValueAttribute: (.cannotComplete, false)]
    #expect(AccessibleSelection.readResult(pid: 9101, start: .zero, end: .zero, operations: writable.operations()) == .failure(.timeout))
    #expect(writable.selectedReads == 0)

    // Selected text or marker communication failure must abort instead of falling through to other nodes.
    let selectedTimeout = AXFixture()
    selectedTimeout.set(selectedTimeout.text, kAXSelectedTextAttribute, error: .cannotComplete)
    #expect(AccessibleSelection.readResult(pid: 9101, start: .zero, end: .zero, operations: selectedTimeout.operations()) == .failure(.timeout))

    let markerRevoked = AXFixture()
    markerRevoked.set(markerRevoked.text, kAXSelectedTextAttribute, error: .noValue)
    markerRevoked.set(markerRevoked.text, "AXSelectedTextMarkerRange", value: "marker" as CFTypeRef)
    markerRevoked.markerString = (.apiDisabled, nil)
    #expect(AccessibleSelection.readResult(pid: 9101, start: .zero, end: .zero, operations: markerRevoked.operations()) == .failure(.permissionDenied))
}

@Test func genuinelyAbsentOptionalAttributesStillAllowSelection() {
    for absent: AXError in [.noValue, .attributeUnsupported] {
        let fixture = AXFixture()
        for name in [kAXSubroleAttribute, "AXEditable", "AXHighestEditableAncestor", "AXSelectedTextMarkerRange"] {
            fixture.set(fixture.text, name, error: absent)
        }
        fixture.set(fixture.app, kAXFocusedUIElementAttribute, error: absent)
        #expect(AccessibleSelection.readResult(pid: 9101, start: .zero, end: .zero, operations: fixture.operations()) == .success("Hello world"))
    }
}

@Test func cancellationTokenInterruptsAXWalkBeforeReadingText() {
    let fixture = AXFixture()
    let flag = CancellationFlag()
    fixture.set(fixture.text, kAXSubroleAttribute, error: .noValue)
    // Flip cancellation during the subrole lookup, after element prechecks have started.
    let base = fixture.operations()
    var ops = base
    ops.copyAttribute = { node, name in
        if name == kAXSubroleAttribute { flag.stop() }
        return base.copyAttribute(node, name)
    }
    let result = AccessibleSelection.readResult(pid: 9101, start: .zero, end: .zero, operations: ops, shouldContinue: { !flag.isStopped })
    #expect(result == .failure(.cancelled))
    #expect(fixture.selectedReads == 0)
}

private final class CancellationFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false
    var isStopped: Bool { lock.withLock { stopped } }
    func stop() { lock.withLock { stopped = true } }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func increment() { lock.withLock { value += 1 } }
    var count: Int { lock.withLock { value } }
}

@Test func queuedSelectionReadRechecksCancellationBeforeRunningOrDelivering() {
    // 1. Already cancelled before a queued read gets the serial queue.
    let queue = DispatchQueue(label: "test.selection.gate")
    let blockerEntered = DispatchSemaphore(value: 0), releaseBlocker = DispatchSemaphore(value: 0)
    let finished = DispatchSemaphore(value: 0)
    let gate = SelectionReadGate()
    let workRuns = Counter()
    let box = ResultBox()

    queue.async { blockerEntered.signal(); releaseBlocker.wait() }
    blockerEntered.wait()
    let ticket = gate.ticket
    queue.async {
        box.value = gate.runIfCurrent(ticket) { workRuns.increment(); return "text" }
        finished.signal()
    }
    gate.invalidate()
    releaseBlocker.signal()
    #expect(finished.wait(timeout: .now() + 2) == .success)
    #expect(workRuns.count == 0, "cancelled queued read still queried AX")
    #expect(box.value == nil)

}

@Test func lateAXResultFromOldTicketNeverWinsOverNewerTicket() {
    let gate = SelectionReadGate()
    let queue = DispatchQueue(label: "test.selection.late")
    let releaseOld = DispatchSemaphore(value: 0), oldDone = DispatchSemaphore(value: 0)
    let delivered = Counter()
    let oldTicket = gate.ticket
    queue.async {
        let value = gate.runIfCurrent(oldTicket) { releaseOld.wait(); return "old" }
        if value != nil && gate.isCurrent(oldTicket) { delivered.increment() }
        oldDone.signal()
    }
    gate.invalidate() // new gesture / dismiss
    let newTicket = gate.ticket
    #expect(gate.runIfCurrent(newTicket) { "new" } == "new")
    releaseOld.signal()
    #expect(oldDone.wait(timeout: .now() + 2) == .success)
    #expect(delivered.count == 0)
    #expect(!gate.isCurrent(oldTicket) && gate.isCurrent(newTicket))
}

private final class ResultBox: @unchecked Sendable {
    private let lock = NSLock()
    private var raw: String?
    var value: String? { get { lock.withLock { raw } } set { lock.withLock { raw = newValue } } }
}

@MainActor
@Test func revocationWhileShowingOrTranslatingClosesOnlyThatBubble() async throws {
    for translating in [false, true] {
        var trusted = true, visible = true, interrupted = false
        let access = SelectionAccess(allowed: { trusted }, revoked: { visible = false })
        let other = SelectionAccess(allowed: { true }, revoked: { Issue.record("unrelated request revoked") })
        defer { other.cancel() }
        let job = Task { @MainActor in
            try await access.translate {
                trusted = false
                do { try await Task.sleep(for: .seconds(2)) } catch { interrupted = true }
                return "late result"
            }
        }
        if !translating { job.cancel(); trusted = false }
        for _ in 0..<100 where visible { try await Task.sleep(for: .milliseconds(10)) }
        #expect(!visible)
        trusted = true
        #expect(!access.check())
        let text = try? await job.value
        #expect(text == nil && interrupted == translating)
        let next = try await other.translate { "fresh" }
        #expect(next == "fresh")
    }
}

@MainActor
@Test func revokedBeforeNextPollRejectsTranslationImmediately() async {
    var trusted = true, visible = true
    let access = SelectionAccess(allowed: { trusted }, revoked: { visible = false })
    let output = try? await access.translate { trusted = false; return "late" }
    #expect(output == nil && !visible)
}

@Test func revokedWhileAXIsReturningText() {
    let fixture = AXFixture(), revoked = CancellationFlag()
    var operations = fixture.operations()
    let copy = operations.copyAttribute
    operations.copyAttribute = { node, name in
        let response = copy(node, name)
        if name == kAXSelectedTextAttribute { revoked.stop() }
        return response
    }
    let result = AccessibleSelection.readResult(pid: 9101, start: .zero, end: .zero, operations: operations,
                                                shouldContinue: { !revoked.isStopped })
    #expect(result == .failure(.cancelled))
}

@Test func revokedDuringReadDiscardsTheReturningValue() {
    let gate = SelectionReadGate()
    let old = gate.ticket
    let result = gate.runIfCurrent(old) {
        gate.invalidate()
        return "stale selection"
    }
    #expect(result == nil)
}

@Test func malformedSafetyAttributesBlockText() {
    for (name, value) in [("AXEditable", "unknown" as Any), ("AXEditable", 2 as Any),
                          (kAXSubroleAttribute, 42 as Any), (kAXSubroleAttribute, " " as Any)] {
        let fixture = AXFixture()
        fixture.set(fixture.text, name, value: value)
        let result = AccessibleSelection.readResult(pid: 9101, start: .zero, end: .zero, operations: fixture.operations())
        #expect(result == .failure(.queryFailed))
        #expect(fixture.selectedReads == 0)
    }
}

@Test func nonElementFocusValueFailsClosedInsteadOfTreatingAsAbsent() {
    let fixture = AXFixture()
    fixture.set(fixture.app, kAXFocusedUIElementAttribute, value: "not-an-ax-element" as CFTypeRef)
    #expect(AccessibleSelection.readResult(pid: 9101, start: .zero, end: .zero, operations: fixture.operations()) == .failure(.queryFailed))
    #expect(fixture.selectedReads == 0)
}
