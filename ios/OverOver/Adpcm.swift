import Foundation

/// IMA ADPCM voice codec: 16 kHz mono, 4 bits per sample (64 kbit/s).
/// Keep in step with android/src/ph/overover/core/Adpcm.java, which documents the packet layout.
struct Adpcm {
    static let rate = 16000.0
    static let frame = 640              // samples per packet = 40 ms
    static let packet = 4 + 640 / 2     // bytes

    private static let steps: [Int] = [
        7, 8, 9, 10, 11, 12, 13, 14, 16, 17, 19, 21, 23, 25, 28, 31, 34, 37, 41, 45, 50, 55, 60, 66,
        73, 80, 88, 97, 107, 118, 130, 143, 157, 173, 190, 209, 230, 253, 279, 307, 337, 371, 408,
        449, 494, 544, 598, 658, 724, 796, 876, 963, 1060, 1166, 1282, 1411, 1552, 1707, 1878, 2066,
        2272, 2499, 2749, 3024, 3327, 3660, 4026, 4428, 4871, 5358, 5894, 6484, 7132, 7845, 8630,
        9493, 10442, 11487, 12635, 13899, 15289, 16818, 18500, 20350, 22385, 24623, 27086, 29794, 32767
    ]
    private static let moves: [Int] = [-1, -1, -1, -1, 2, 4, 6, 8]

    private var predictor = 0
    private var index = 0

    init() {}

    /// Encodes exactly `frame` samples.
    mutating func encode(_ pcm: [Int16]) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: Adpcm.packet)
        out[0] = UInt8(truncatingIfNeeded: predictor)
        out[1] = UInt8(truncatingIfNeeded: predictor >> 8)
        out[2] = UInt8(index)
        for i in 0..<Adpcm.frame {
            let step = Adpcm.steps[index]
            var diff = Int(pcm[i]) - predictor
            var code = 0
            if diff < 0 {
                code = 8
                diff = -diff
            }
            if diff >= step { code |= 4; diff -= step }
            if diff >= step >> 1 { code |= 2; diff -= step >> 1 }
            if diff >= step >> 2 { code |= 1 }
            advance(code)
            out[4 + i / 2] |= UInt8(i % 2 == 0 ? code : code << 4)
        }
        return out
    }

    /// Returns nil when the packet is malformed.
    static func decode(_ data: [UInt8]) -> [Int16]? {
        guard data.count == packet, Int(data[2]) < steps.count else { return nil }
        var s = Adpcm()
        s.predictor = Int(Int16(bitPattern: UInt16(data[0]) | UInt16(data[1]) << 8))
        s.index = Int(data[2])
        var pcm = [Int16](repeating: 0, count: frame)
        for i in 0..<frame {
            let b = Int(data[4 + i / 2])
            s.advance(i % 2 == 0 ? b & 15 : b >> 4)
            pcm[i] = Int16(s.predictor)
        }
        return pcm
    }

    private mutating func advance(_ code: Int) {
        let step = Adpcm.steps[index]
        var d = step >> 3
        if code & 4 != 0 { d += step }
        if code & 2 != 0 { d += step >> 1 }
        if code & 1 != 0 { d += step >> 2 }
        predictor += code & 8 != 0 ? -d : d
        predictor = max(-32768, min(32767, predictor))
        index = max(0, min(Adpcm.steps.count - 1, index + Adpcm.moves[code & 7]))
    }
}
