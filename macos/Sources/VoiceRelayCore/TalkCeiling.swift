import Foundation

/// The talk ceiling. A talk or latch that runs past `limit` is sent at the operator's next pause
/// (`pauseSeconds` of microphone audio below `silenceDBFS`), and at `backstop` at the latest.
/// Nothing is dropped. Pure state: `LineController` feeds it the microphone and its clock, and
/// sends the turn when it says so. Pauses are measured in audio time, so chunk timing does not
/// matter; the limits are measured on the clock from the start of the talk.
struct TalkCeiling: Sendable {
    /// From here on, the next pause sends the talk.
    static let limit: Duration = .seconds(120)
    /// No pause came: the talk is sent anyway.
    static let backstop: Duration = .seconds(150)
    /// How much quiet audio in a row counts as a pause.
    static let pauseSeconds: Double = 0.6
    /// A chunk quieter than this (RMS, dB below full scale) is silence.
    static let silenceDBFS: Double = -45

    /// The talk is latched: after the send it goes on as a new turn with a new ceiling.
    var latched: Bool
    private let start: ContinuousClock.Instant?
    /// Seconds of quiet audio heard in a row past the limit.
    private var quiet: Double = 0

    /// No talk: never due.
    init() {
        start = nil
        latched = false
    }

    init(startedAt start: ContinuousClock.Instant, latched: Bool = false) {
        self.start = start
        self.latched = latched
    }

    /// A microphone chunk (PCM16 mono 24 kHz) heard at `now`. True when the talk is past the limit
    /// and this chunk completes a pause.
    mutating func hear(_ chunk: Data, at now: ContinuousClock.Instant) -> Bool {
        guard let start, now >= start.advanced(by: Self.limit) else { return false }
        if pcm16LevelDBFS(chunk) < Self.silenceDBFS {
            quiet += Double(chunk.count / 2) / realtimeSampleRate
        } else {
            quiet = 0
        }
        return quiet >= Self.pauseSeconds
    }

    /// The talk reached the backstop.
    func overdue(at now: ContinuousClock.Instant) -> Bool {
        start.map { now >= $0.advanced(by: Self.backstop) } ?? false
    }
}

/// The RMS level of little-endian PCM16 audio in dB below full scale (0 is a full-scale square
/// wave). Digital silence, or no samples, is minus infinity.
public func pcm16LevelDBFS(_ pcm: Data) -> Double {
    let samples = fromPCM16(pcm)
    guard !samples.isEmpty else { return -.infinity }
    let power = samples.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(samples.count)
    return power > 0 ? 10 * log10(power) : -.infinity
}
