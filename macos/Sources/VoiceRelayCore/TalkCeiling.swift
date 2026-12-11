import Foundation

/// The talk ceiling. A talk or latch that runs past `limit` is sent at the operator's next pause
/// (`pauseSeconds` of microphone audio below `silenceDBFS`), and at `backstop` at the latest. A
/// hold ends there. A latch goes on as new turns until `maxLatch` in total. A turn with no speech
/// is never sent: a key up after a send with nothing said since commits nothing, and a latch silent
/// for `forgottenLatch` closes. Pure state: `LineController` feeds it the microphone and its clock.
/// Pauses are measured in audio time; the limits on the clock.
struct TalkCeiling: Sendable {
    /// From here on, the next pause sends the talk.
    static let limit: Duration = .seconds(120)
    /// No pause came: the talk is sent anyway (a hold with nothing said just ends).
    static let backstop: Duration = .seconds(150)
    /// How much quiet audio in a row counts as a pause.
    static let pauseSeconds: Double = 0.6
    /// A chunk quieter than this (RMS, dB below full scale) is silence.
    static let silenceDBFS: Double = -45
    /// A latched turn with no speech for this long was forgotten: the line closes.
    static let forgottenLatch: Duration = .seconds(60)
    /// A latch ends after this long in total, whatever the audio (a loud room never pauses).
    static let maxLatch: Duration = .seconds(600)

    /// The talk is latched: after the send it goes on as a new turn with a new ceiling.
    var latched: Bool
    /// This turn goes on from a send at the ceiling.
    private let continuation: Bool
    /// When this turn began.
    private let start: ContinuousClock.Instant?
    /// When the talk (its first turn) began; `maxLatch` is measured from here.
    let talkStart: ContinuousClock.Instant?
    /// A chunk at or above `silenceDBFS` came in this turn.
    private(set) var heardSpeech = false
    /// Seconds of quiet audio heard in a row past the limit.
    private var quiet: Double = 0

    /// No talk: never due.
    init() {
        start = nil
        talkStart = nil
        latched = false
        continuation = false
    }

    /// A turn that began at `start`, of a talk that began at `talkStart` (this turn by default).
    init(
        startedAt start: ContinuousClock.Instant, talkStart: ContinuousClock.Instant? = nil,
        latched: Bool = false, continuation: Bool = false
    ) {
        self.start = start
        self.talkStart = talkStart ?? start
        self.latched = latched
        self.continuation = continuation
    }

    /// A microphone chunk (PCM16 mono 24 kHz) heard at `now`. True when the talk is past the limit
    /// and the operator spoke and then paused.
    mutating func hear(_ chunk: Data, at now: ContinuousClock.Instant) -> Bool {
        let silent = pcm16LevelDBFS(chunk) < Self.silenceDBFS
        if !silent { heardSpeech = true }
        guard let start, now >= start.advanced(by: Self.limit), heardSpeech else { return false }
        quiet = silent ? quiet + Double(chunk.count / 2) / realtimeSampleRate : 0
        return quiet >= Self.pauseSeconds
    }

    /// The turn reached the backstop.
    func overdue(at now: ContinuousClock.Instant) -> Bool {
        start.map { now >= $0.advanced(by: Self.backstop) } ?? false
    }

    /// A latched turn heard no speech for `forgottenLatch`.
    func forgotten(at now: ContinuousClock.Instant) -> Bool {
        latched && !heardSpeech && start.map { now >= $0.advanced(by: Self.forgottenLatch) } ?? false
    }

    /// The latch ran `maxLatch` in total.
    func expired(at now: ContinuousClock.Instant) -> Bool {
        latched && talkStart.map { now >= $0.advanced(by: Self.maxLatch) } ?? false
    }

    /// The turn goes on from a send and nothing was said since: a key up commits nothing.
    var silentContinuation: Bool { continuation && !heardSpeech }
}

extension LineController {
    /// Call from `tick()`: ends a latch at `maxLatch` (sending what was said), sends a talk at the
    /// backstop, and closes a forgotten latch. A talk with nothing said is never sent.
    func ceilingTick(at now: ContinuousClock.Instant) async {
        guard talking, confirmed else { return }
        if ceiling.expired(at: now) || (ceiling.overdue(at: now) && !ceiling.heardSpeech)
            || ceiling.forgotten(at: now) {
            talksEnded += 1
            // A key up: the turn is sent if something was said; else nothing is, and the line closes.
            await (ceiling.heardSpeech ? talkStopped() : talkCancelled())
        } else if ceiling.overdue(at: now) {
            await sendAtCeiling()
        }
    }

    /// Past the ceiling: a hold is sent and ends as on key up; a latch is sent and goes on as a new
    /// turn, without a barge-in on the reply it asked for.
    func sendAtCeiling() async {
        guard ceiling.latched, connection == .open else {
            talksEnded += 1
            return await talkStopped()
        }
        // Reset first, so a chunk or tick meanwhile does not send again.
        let start = clock.now, talkStart = ceiling.talkStart
        ceiling = TalkCeiling(startedAt: start, talkStart: talkStart, latched: true)
        await audioIO.stopCapture()
        guard talking else { return }  // the tap that ends the latch came meanwhile and sent it
        await endTurn()
        guard talking else { return }
        ceiling = TalkCeiling(startedAt: start, talkStart: talkStart, latched: true, continuation: true)
        turnPending = true
        do { try await audioIO.startCapture(turn: turns.press()) } catch {
            self.error = "Microphone unavailable: \(error.localizedDescription)"
            await talkCancelled()
        }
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
