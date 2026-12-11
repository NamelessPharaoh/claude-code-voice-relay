import AVFoundation
import OSLog
import VoiceRelayCore

private let log = Logger(subsystem: "dev.voice-relay.app", category: "audio")

/// Microphone capture and speaker playback on ONE AVAudioEngine with voice
/// processing on, so the system echo canceller can subtract what we play
/// from what the microphone hears. Capture is delivered as PCM16 mono 24 kHz.
@MainActor
final class AudioEngine {
    enum AudioError: Error {
        case inputUnavailable
        case converterUnavailable
    }

    /// How long the engine stays up after the last audio, so streamed speech
    /// with small gaps does not restart voice processing between chunks.
    private static let idleShutdown: Duration = .seconds(2)

    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let playbackFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32, sampleRate: realtimeSampleRate, channels: 1, interleaved: false)!
    private var isConfigured = false
    private var isCapturing = false
    private var pendingBuffers = 0
    /// Bumped by `flushPlayback` so completions of dropped buffers are ignored.
    private var generation = 0
    private var idleTask: Task<Void, Never>?

    // MARK: Capture

    /// Starts the microphone. `onChunk` receives PCM16 mono 24 kHz;
    /// `onBuffer` (optional) receives the raw microphone buffers, for the
    /// on-device speech transcriber. Both are called on the audio thread.
    func startCapture(
        onChunk: @escaping @Sendable (Data) -> Void,
        onBuffer: (@Sendable (AVAudioPCMBuffer) -> Void)? = nil
    ) throws {
        guard !isCapturing else { return }
        try configureIfNeeded()
        let input = engine.inputNode
        let inputFormat = input.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw AudioError.inputUnavailable
        }
        guard
            let target = AVAudioFormat(
                commonFormat: .pcmFormatInt16, sampleRate: realtimeSampleRate, channels: 1, interleaved: true),
            let converter = AVAudioConverter(from: inputFormat, to: target)
        else { throw AudioError.converterUnavailable }

        let pipe = CapturePipe(converter: converter, target: target, onChunk: onChunk, onBuffer: onBuffer)
        input.installTap(onBus: 0, bufferSize: 4096, format: inputFormat) { buffer, _ in
            pipe.process(buffer)
        }
        do {
            try startEngineIfNeeded()
        } catch {
            input.removeTap(onBus: 0)
            throw error
        }
        isCapturing = true
        idleTask?.cancel()
    }

    func stopCapture() {
        guard isCapturing else { return }
        engine.inputNode.removeTap(onBus: 0)
        isCapturing = false
        scheduleIdleShutdown()
    }

    // MARK: Playback

    /// Queues PCM16 mono 24 kHz for playback after anything already queued.
    func play(_ pcm: Data) {
        let samples = fromPCM16(pcm)
        guard
            !samples.isEmpty,
            let buffer = AVAudioPCMBuffer(pcmFormat: playbackFormat, frameCapacity: AVAudioFrameCount(samples.count))
        else { return }
        buffer.frameLength = buffer.frameCapacity
        samples.withUnsafeBufferPointer { source in
            buffer.floatChannelData![0].update(from: source.baseAddress!, count: samples.count)
        }
        do {
            try configureIfNeeded()
            try startEngineIfNeeded()
        } catch {
            log.error("playback unavailable: \(error.localizedDescription, privacy: .public)")
            return
        }
        idleTask?.cancel()
        pendingBuffers += 1
        let token = generation
        player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            Task { @MainActor in self?.bufferFinished(token) }
        }
        if !player.isPlaying { player.play() }
    }

    /// Barge-in: stops playback now and drops everything still queued.
    func flushPlayback() {
        generation += 1
        pendingBuffers = 0
        if engine.isRunning { player.stop() }
        scheduleIdleShutdown()
    }

    // MARK: Engine lifecycle

    private func configureIfNeeded() throws {
        guard !isConfigured else { return }
        let input = engine.inputNode
        // Must be set before the engine starts. Also switches the output
        // side to the voice-processing unit, which is what cancels echo.
        try input.setVoiceProcessingEnabled(true)
        // Keep the user's music audible instead of ducking it hard.
        input.voiceProcessingOtherAudioDuckingConfiguration = AVAudioVoiceProcessingOtherAudioDuckingConfiguration(
            enableAdvancedDucking: false, duckingLevel: .min)
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: playbackFormat)
        isConfigured = true
    }

    private func startEngineIfNeeded() throws {
        guard !engine.isRunning else { return }
        engine.prepare()
        try engine.start()
    }

    private func bufferFinished(_ token: Int) {
        guard token == generation else { return }
        pendingBuffers = max(0, pendingBuffers - 1)
        if pendingBuffers == 0 { scheduleIdleShutdown() }
    }

    /// Stops the engine (and the microphone indicator) a moment after the
    /// last capture or playback ends.
    private func scheduleIdleShutdown() {
        idleTask?.cancel()
        guard !isCapturing, pendingBuffers == 0 else { return }
        idleTask = Task { [weak self] in
            try? await Task.sleep(for: Self.idleShutdown)
            guard !Task.isCancelled, let self, !self.isCapturing, self.pendingBuffers == 0 else { return }
            self.player.stop()
            self.engine.stop()
        }
    }

    #if DEBUG
        /// Manual echo check: records `seconds` from the microphone, then plays
        /// it back. With music on the speakers, the music should not be heard
        /// in the playback. Not wired to any UI yet.
        func recordAndPlayBack(seconds: Double = 3) async throws {
            let recording = LockedPreBuffer()
            try startCapture { recording.append($0) }
            try await Task.sleep(for: .seconds(seconds))
            stopCapture()
            play(recording.drain())
        }
    #endif
}

/// Converts microphone buffers to PCM16 mono 24 kHz. Runs only on the single
/// audio thread that delivers tap callbacks, so it needs no locking.
private final class CapturePipe: @unchecked Sendable {
    private let converter: AVAudioConverter
    private let target: AVAudioFormat
    private let onChunk: @Sendable (Data) -> Void
    private let onBuffer: (@Sendable (AVAudioPCMBuffer) -> Void)?

    init(
        converter: AVAudioConverter, target: AVAudioFormat,
        onChunk: @escaping @Sendable (Data) -> Void,
        onBuffer: (@Sendable (AVAudioPCMBuffer) -> Void)?
    ) {
        self.converter = converter
        self.target = target
        self.onChunk = onChunk
        self.onBuffer = onBuffer
    }

    func process(_ buffer: AVAudioPCMBuffer) {
        onBuffer?(buffer)
        let ratio = target.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 32
        guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return }
        var consumed = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, inputStatus in
            if consumed {
                inputStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            inputStatus.pointee = .haveData
            return buffer
        }
        guard status != .error, output.frameLength > 0, let samples = output.int16ChannelData else {
            if let error { log.error("capture conversion failed: \(error.localizedDescription, privacy: .public)") }
            return
        }
        onChunk(Data(bytes: samples[0], count: Int(output.frameLength) * MemoryLayout<Int16>.size))
    }
}

#if DEBUG
    private final class LockedPreBuffer: @unchecked Sendable {
        private let lock = NSLock()
        private var buffer = PreBuffer()

        func append(_ chunk: Data) {
            lock.withLock { buffer.append(chunk) }
        }

        func drain() -> Data {
            lock.withLock { buffer.drain() }
        }
    }
#endif
