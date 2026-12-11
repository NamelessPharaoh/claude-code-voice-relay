import Foundation

/// Stores named secrets. The app uses the Keychain; tests use the in-memory store.
public protocol KeyStore: Sendable {
    func get(_ name: String) -> String?
    /// Passing `nil` removes the value.
    func set(_ name: String, _ value: String?) throws
}

public final class InMemoryKeyStore: KeyStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: String] = [:]

    public init() {}

    public func get(_ name: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        return values[name]
    }

    public func set(_ name: String, _ value: String?) throws {
        lock.lock(); defer { lock.unlock() }
        values[name] = value
    }
}
