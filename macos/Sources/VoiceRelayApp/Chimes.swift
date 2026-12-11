import Foundation
import VoiceRelayCore

/// Short synthesized tones that mark the mic opening and closing. Played
/// through the audio engine so they share its echo-cancelled output path.
@MainActor
enum Chimes {
    /// Rising two-note, about 180 ms.
    private static let open = tones([(660, 0.090), (880, 0.090)], gain: 0.30)
    /// Softer, falling two-note, about 150 ms.
    private static let close = tones([(660, 0.075), (494, 0.075)], gain: 0.18)

    static func playOpen(on engine: AudioEngine) { engine.play(open) }
    static func playClose(on engine: AudioEngine) { engine.play(close) }

    /// Sine notes back to back as PCM16 mono 24 kHz, each faded in and out so
    /// there are no clicks.
    private static func tones(_ notes: [(hz: Double, seconds: Double)], gain: Float) -> Data {
        let fade = 0.008
        var samples: [Float] = []
        for note in notes {
            let count = Int(note.seconds * realtimeSampleRate)
            for index in 0..<count {
                let time = Double(index) / realtimeSampleRate
                let envelope = min(1, time / fade, (note.seconds - time) / fade)
                samples.append(gain * Float(envelope * sin(2 * .pi * note.hz * time)))
            }
        }
        return toPCM16(samples)
    }
}

/// The line controller's chimes, played through the shared audio engine.
@MainActor
final class LineChimes: ChimePlayer {
    private let engine: AudioEngine

    init(engine: AudioEngine) { self.engine = engine }

    func playOpen() async { Chimes.playOpen(on: engine) }

    func playClose() async { Chimes.playClose(on: engine) }
}
