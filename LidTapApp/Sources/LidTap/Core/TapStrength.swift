import Foundation

/// A 30 Hz high-pass isolates the short impact from gravity and slow movement.
struct ImpactFilter {
    static let cutoff = 30.0

    private let b0: Double, b1: Double, b2: Double, a1: Double, a2: Double
    private var z1 = SIMD3<Double>.zero, z2 = SIMD3<Double>.zero
    private var primed = false

    init(fc: Double = ImpactFilter.cutoff, fs: Double = TapDetector.fs) {
        let w = 2 * Double.pi * fc / fs
        let alpha = sin(w) / 2.0.squareRoot(), c = cos(w), a0 = 1 + alpha
        b0 = (1 + c) / 2 / a0
        b1 = -(1 + c) / a0
        b2 = b0
        a1 = -2 * c / a0
        a2 = (1 - alpha) / a0
    }

    mutating func callAsFunction(_ x: SIMD3<Double>) -> SIMD3<Double> {
        // Start at steady state: the initial raw sample contains gravity.
        if !primed {
            primed = true
            z1 = -b0 * x
            z2 = b2 * x
        }
        let y = b0 * x + z1
        z1 = b1 * x - a1 * y + z2
        z2 = b2 * x - a2 * y
        return y
    }
}

/// Measures tap strength from gyro twist or the accelerometer impact, whichever is stronger.
/// Different Macs transmit a lid tap differently; 3 milli-g of impact is treated as one unit
/// of twist strength. The learned floor uses the typical strength observed on this machine.
enum TapStrength {
    static let ceiling = 3.5
    static let floor = 1.0
    static let fraction = 2.0 / 3.0
    /// Impact in g equivalent to one unit of twist strength.
    static let impactPerUnit = 0.003

    /// Peak acceleration in the impact band of a resampled tap window.
    static func impact(_ samples: [[Double]]) -> Double {
        var filter = ImpactFilter()
        var best = 0.0
        for (i, row) in samples.enumerated() where row.count >= 3 {
            let value = filter(SIMD3(row[0], row[1], row[2]))
            // Ignore initial settling; a tap has 30 ms of pre-trigger history.
            if i >= 8 { best = max(best, (value * value).sum().squareRoot()) }
        }
        return best
    }

    static func strength(twist: Double, impact: Double) -> Double {
        max(twist, impact / impactPerUnit)
    }

    private static func median(_ strengths: [Double]) -> Double {
        let sorted = strengths.sorted()
        let n = sorted.count
        return n % 2 == 1 ? sorted[n / 2] : (sorted[n / 2 - 1] + sorted[n / 2]) / 2
    }

    /// `strengths`: combined strengths of taps aimed at zones, whether recorded or refused.
    static func learned(from strengths: [Double]) -> Double {
        guard !strengths.isEmpty else { return floor }
        return min(ceiling, max(floor, fraction * median(strengths)))
    }

    /// The weakest zone with at least three examples determines the shared limit.
    static func learned(byZone strengths: [String: [Double]]) -> Double {
        let settled = strengths.values.filter { $0.count >= 3 }
        guard let weakest = settled.map(median).min() else {
            return learned(from: strengths.values.flatMap { $0 })
        }
        return min(ceiling, max(floor, fraction * weakest))
    }
}
