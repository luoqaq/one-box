import Foundation

/// One lease per bubble. Revocation is permanent even if trust is later restored.
@MainActor
public final class SelectionAccess {
    private let allowed: () -> Bool
    private let revoked: () -> Void
    private var watcher: Task<Void, Never>?
    private var request: Task<String, Error>?
    private var active = true

    public init(allowed: @escaping () -> Bool, revoked: @escaping () -> Void) {
        self.allowed = allowed
        self.revoked = revoked
        watcher = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                guard self?.check() == true else { return }
            }
        }
    }

    public func check() -> Bool {
        guard active else { return false }
        guard allowed() else {
            cancel()
            revoked()
            return false
        }
        return true
    }

    public func cancel() {
        active = false
        watcher?.cancel()
        request?.cancel()
        request = nil
    }

    public func translate(_ operation: @escaping () async throws -> String) async throws -> String {
        try Task.checkCancellation()
        guard check(), request == nil else { throw CancellationError() }
        let task = Task { try await operation() }
        request = task
        defer { request = nil }
        let result = await withTaskCancellationHandler { await task.result } onCancel: { task.cancel() }
        try Task.checkCancellation()
        guard check() else { throw CancellationError() }
        return try result.get()
    }
}
