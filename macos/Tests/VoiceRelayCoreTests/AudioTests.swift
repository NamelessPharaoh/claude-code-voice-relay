import Foundation
import Testing
@testable import VoiceRelayCore

@Test func pcm16RoundTrip() {
    let samples: [Float] = [0, 0.5, -0.5, 0.25, -1.0, 0.999]
    let data = toPCM16(samples)
    #expect(data.count == samples.count * 2)
    let back = fromPCM16(data)
    #expect(back.count == samples.count)
    for (a, b) in zip(samples, back) {
        #expect(abs(a - b) < 1e-3)
    }
}

@Test func pcm16IsLittleEndian() {
    #expect(Array(toPCM16([1.0])) == [0xFF, 0x7F])
    #expect(Array(toPCM16([-1.0])) == [0x00, 0x80])
    #expect(fromPCM16(Data([0x00, 0x40])) == [0.5])
}

@Test func pcm16ClipsOutOfRange() {
    #expect(Array(toPCM16([2.0, -2.0, .infinity, -.infinity])) == [0xFF, 0x7F, 0x00, 0x80, 0xFF, 0x7F, 0x00, 0x80])
    #expect(Array(toPCM16([.nan])) == [0x00, 0x00])
    let back = fromPCM16(toPCM16([5.0, -5.0]))
    #expect(back.allSatisfy { $0 >= -1.0 && $0 <= 1.0 })
}

@Test func pcm16IgnoresTrailingOddByte() {
    #expect(fromPCM16(Data([0x00, 0x40, 0x7F])) == [0.5])
}

@Test func preBufferKeepsOrder() {
    var buffer = PreBuffer()
    buffer.append(Data([1, 2]))
    buffer.append(Data([3, 4]))
    buffer.append(Data([5, 6]))
    #expect(Array(buffer.drain()) == [1, 2, 3, 4, 5, 6])
    #expect(buffer.drain().isEmpty)
}

@Test func preBufferDropsOldestBeyondTenSeconds() {
    var buffer = PreBuffer()
    #expect(PreBuffer.maxSeconds == 10)
    #expect(buffer.maxBytes == 480_000)
    buffer.append(Data(repeating: 1, count: 400_000))
    buffer.append(Data(repeating: 2, count: 200_000))
    let drained = buffer.drain()
    #expect(drained.count == 480_000)
    #expect(drained.prefix(280_000).allSatisfy { $0 == 1 })
    #expect(drained.suffix(200_000).allSatisfy { $0 == 2 })
}

@Test func preBufferSingleChunkLargerThanLimitKeepsNewestTail() {
    var buffer = PreBuffer()
    var big = Data(repeating: 7, count: 100_000)
    big.append(Data(repeating: 9, count: 480_000))
    buffer.append(big)
    let drained = buffer.drain()
    #expect(drained.count == 480_000)
    #expect(drained.allSatisfy { $0 == 9 })
}

// MARK: - Level, for the talk ceiling's pause

@Test func silenceIsBelowTheSilenceLevel() {
    #expect(pcm16LevelDBFS(Data(count: 4800)) == -.infinity)
    #expect(pcm16LevelDBFS(Data()) == -.infinity)
    // Room hiss at about -60 dBFS still counts as silence.
    let hiss = toPCM16((0..<2400).map { $0 % 2 == 0 ? 0.001 : -0.001 })
    #expect(pcm16LevelDBFS(hiss) < TalkCeiling.silenceDBFS)
}

@Test func speechIsAboveTheSilenceLevel() {
    let half = pcm16LevelDBFS(toPCM16([Float](repeating: 0.5, count: 2400)))
    #expect(abs(half - (-6.02)) < 0.05, "a constant half scale is about -6 dBFS: \(half)")
    let sine = toPCM16((0..<2400).map { Float(0.1 * sin(Double($0) * 2 * .pi * 200 / 24_000)) })
    #expect(abs(pcm16LevelDBFS(sine) - (-23)) < 0.1, "a 0.1 sine is about -23 dBFS")
    #expect(pcm16LevelDBFS(sine) > TalkCeiling.silenceDBFS)
}

@Test func ceilingNeedsSpeechBeforeAPause() {
    let start = ContinuousClock.now
    let late = start.advanced(by: .seconds(121))
    var silent = TalkCeiling(startedAt: start)
    let paused = silent.hear(Data(count: 28_800), at: late)
    #expect(!paused, "silence alone is no pause")
    #expect(!silent.heardSpeech, "so the backstop ends it without a send")
    var spoken = TalkCeiling(startedAt: start)
    _ = spoken.hear(toPCM16([Float](repeating: 0.5, count: 2_400)), at: start)
    let spokeThenPaused = spoken.hear(Data(count: 28_800), at: late)
    #expect(spokeThenPaused)
}
