import Foundation

/// Ownership of the KOVE media source and its asynchronous UI updates.
/// IDs come from actual video-stream lifecycles, never from frame arrival timers.
final class KoveVideoSourceLease: @unchecked Sendable {
    private let lock = NSLock()
    private var source: UUID?
    private var revision = UUID()

    var currentSource: UUID? { lock.withLock { source } }
    var currentRevision: UUID { lock.withLock { revision } }

    func begin(_ id: UUID) -> UUID {
        lock.lock(); defer { lock.unlock() }
        source = id; revision = UUID()
        return revision
    }
    func end(_ id: UUID) -> UUID? {
        lock.lock(); defer { lock.unlock() }
        guard source == id else { return nil }
        source = nil; revision = UUID()
        return revision
    }
    func invalidate() {
        lock.lock(); defer { lock.unlock() }
        source = nil; revision = UUID()
    }
    func accepts(_ id: UUID?) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return id != nil && source == id
    }
    func isCurrent(_ token: UUID) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return revision == token
    }
}
