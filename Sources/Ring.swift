import Foundation

let kRate = 48_000.0
let kClipSeconds = 30.0

/// Stereo history addressed by absolute time (host seconds * 48 kHz), so gaps
/// in delivery become silence and the mic lines up with the system audio.
final class Ring {
    private let cap = Int64(kRate * (kClipSeconds + 5))
    private var left: [Float], right: [Float]
    private var start: Int64?
    private var end: Int64 = 0
    private var loudAt: Int64?
    private let lock = NSLock()

    init() {
        left = [Float](repeating: 0, count: Int(cap))
        right = left
    }

    func write(_ l: UnsafePointer<Float>, _ r: UnsafePointer<Float>, count: Int, at time: Int64) {
        lock.lock(); defer { lock.unlock() }
        if start == nil { start = time; end = time }
        // Ignore normal jitter; a real gap is filled with silence.
        if time - end > Int64(kRate / 10) {
            for p in max(end, time - cap)..<time {
                let i = Int(p % cap); left[i] = 0; right[i] = 0
            }
            end = time
        }
        for n in 0..<count {
            let i = Int(end % cap)
            left[i] = l[n]; right[i] = r[n]
            if abs(l[n]) > 0.0005 || abs(r[n]) > 0.0005 { loudAt = end }
            end += 1
        }
    }

    /// Adds [from, to) into the output; anything not held is left as is.
    func mix(from: Int64, to: Int64, intoL: inout [Float], intoR: inout [Float]) {
        lock.lock(); defer { lock.unlock() }
        guard let start else { return }
        let lo = max(from, start, end - cap), hi = min(to, end)
        guard lo < hi else { return }
        for p in lo..<hi {
            let i = Int(p % cap), o = Int(p - from)
            intoL[o] += left[i]; intoR[o] += right[i]
        }
    }

    var firstSample: Int64? { lock.lock(); defer { lock.unlock() }; return start }
    var lastLoud: Int64? { lock.lock(); defer { lock.unlock() }; return loudAt }
    func clear() {
        lock.lock(); defer { lock.unlock() }
        start = nil; loudAt = nil; end = 0
        for i in left.indices { left[i] = 0; right[i] = 0 }
    }
}
