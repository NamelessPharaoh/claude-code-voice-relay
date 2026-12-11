import Foundation

/// Holds the most recent audio (PCM16 mono 24 kHz) captured before the
/// socket is ready, so the start of the operator's sentence is not lost.
/// Older audio is dropped once the limit is exceeded.
public struct PreBuffer: Sendable {
    public static let maxSeconds = 10
    /// 2 bytes per sample.
    public let maxBytes = maxSeconds * Int(realtimeSampleRate) * 2

    private var storage = Data()

    public init() {}

    public var count: Int { storage.count }

    public mutating func append(_ chunk: Data) {
        storage.append(chunk)
        let excess = storage.count - maxBytes
        if excess > 0 {
            // Drop whole samples so the stream stays aligned.
            storage = Data(storage.dropFirst(excess + excess % 2))
        }
    }

    /// Returns everything buffered, oldest first, and empties the buffer.
    public mutating func drain() -> Data {
        defer { storage = Data() }
        return storage
    }
}
