import Foundation

/// Realtime audio is PCM16 mono 24 kHz, little-endian.
public let realtimeSampleRate: Double = 24_000

/// Converts float samples (-1...1) to little-endian PCM16. Out-of-range
/// values clip; NaN becomes silence.
public func toPCM16(_ samples: [Float]) -> Data {
    var data = Data(capacity: samples.count * 2)
    for sample in samples {
        let value: Int16
        if sample.isNaN {
            value = 0
        } else if sample >= 1 {
            value = Int16.max
        } else if sample <= -1 {
            value = Int16.min
        } else if sample < 0 {
            value = Int16(sample * 32768)
        } else {
            value = Int16(sample * 32767)
        }
        let bits = UInt16(bitPattern: value)
        data.append(UInt8(truncatingIfNeeded: bits))
        data.append(UInt8(truncatingIfNeeded: bits >> 8))
    }
    return data
}

/// Converts little-endian PCM16 to float samples (-1...1). A trailing odd
/// byte is ignored.
public func fromPCM16(_ data: Data) -> [Float] {
    let bytes = Array(data)
    var samples: [Float] = []
    samples.reserveCapacity(bytes.count / 2)
    var index = 0
    while index + 1 < bytes.count {
        let bits = UInt16(bytes[index]) | (UInt16(bytes[index + 1]) << 8)
        samples.append(Float(Int16(bitPattern: bits)) / 32768)
        index += 2
    }
    return samples
}
