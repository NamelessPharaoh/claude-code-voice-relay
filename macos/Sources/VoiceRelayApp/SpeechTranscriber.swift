import AVFoundation
import Speech

/// Final operator transcript per talk turn, recognized on-device from the
/// same microphone buffers the audio engine captures (the Realtime socket
/// sends no input transcript). If on-device recognition is not available the
/// app keeps working without a transcript.
final class SpeechTranscriber: @unchecked Sendable {
    private final class Turn: @unchecked Sendable {
        let request = SFSpeechAudioBufferRecognitionRequest()
        var task: SFSpeechRecognitionTask?
        private let lock = NSLock()
        private var latest = ""
        private var delivered = false

        func remember(_ text: String) { lock.withLock { latest = text } }

        /// Calls `deliver` at most once; `text` falls back to the last partial.
        func finish(with text: String?, deliver: (String?) -> Void) {
            let result: String?? = lock.withLock {
                guard !delivered else { return .none }
                delivered = true
                let best = text.flatMap { $0.isEmpty ? nil : $0 } ?? latest
                return .some(best.isEmpty ? nil : best)
            }
            if let result { deliver(result) }
        }

        func cancel() { lock.withLock { delivered = true } }
    }

    private let recognizer: SFSpeechRecognizer?
    private let lock = NSLock()
    private var turn: Turn?

    init(locale: Locale = .current) {
        recognizer = SFSpeechRecognizer(locale: locale) ?? SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
    }

    /// True when speech permission is granted and on-device recognition works.
    var isAvailable: Bool {
        guard let recognizer else { return false }
        return SFSpeechRecognizer.authorizationStatus() == .authorized
            && recognizer.isAvailable && recognizer.supportsOnDeviceRecognition
    }

    /// Asks for speech recognition permission (shows the system prompt once).
    static func requestAuthorization() async -> Bool {
        await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0 == .authorized) }
        }
    }

    /// Starts a talk turn. Returns false (and never calls `onFinal`) when
    /// on-device recognition is unavailable. `onFinal` gets the transcript,
    /// or nil if nothing was recognized; it runs on a background queue.
    @discardableResult
    func begin(onFinal: @escaping @Sendable (String?) -> Void) -> Bool {
        guard isAvailable, let recognizer else { return false }
        cancel()
        let turn = Turn()
        turn.request.requiresOnDeviceRecognition = true
        turn.request.shouldReportPartialResults = true
        turn.task = recognizer.recognitionTask(with: turn.request) { result, error in
            if let result {
                let text = result.bestTranscription.formattedString
                if result.isFinal {
                    turn.finish(with: text, deliver: onFinal)
                    return
                }
                turn.remember(text)
            }
            if error != nil { turn.finish(with: nil, deliver: onFinal) }
        }
        lock.withLock { self.turn = turn }
        return true
    }

    /// Feeds one microphone buffer. Safe to call from the audio thread.
    func append(_ buffer: AVAudioPCMBuffer) {
        let request = lock.withLock { turn?.request }
        request?.append(buffer)
    }

    /// Ends the audio; the final transcript follows through `onFinal`.
    func finish() {
        let current = lock.withLock { () -> Turn? in
            defer { turn = nil }
            return turn
        }
        current?.request.endAudio()
    }

    /// Abandons the turn without a transcript.
    func cancel() {
        let current = lock.withLock { () -> Turn? in
            defer { turn = nil }
            return turn
        }
        current?.cancel()
        current?.request.endAudio()
        current?.task?.cancel()
    }
}
