import Foundation

/// Cross-thread generation gate shared by the main-actor gesture controller and serial AX worker.
public final class SelectionReadGate: @unchecked Sendable {
    private let lock = NSLock()
    private var generation: UInt64 = 1

    public init() {}

    public func invalidate() { lock.withLock { generation &+= 1 } }
    public var ticket: Int { lock.withLock { Int(truncatingIfNeeded: generation) } }

    public func isCurrent(_ ticket: Int) -> Bool {
        lock.withLock { ticket == Int(truncatingIfNeeded: generation) }
    }

    public func runIfCurrent<T>(_ ticket: Int, work: () -> T) -> T? {
        guard isCurrent(ticket) else { return nil }
        let result = work()
        return isCurrent(ticket) ? result : nil
    }
}
