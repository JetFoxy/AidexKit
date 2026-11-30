import Foundation

/// Shared numeric primitives for the Adaptive V2 estimator.
enum AV2 {
    static let n = 7
    static let level = 0
    static let lagged = 1
    static let velocity = 2
    static let acceleration = 3
    static let logSensitivity = 4
    static let bias = 5
    static let artifact = 6
    static let glucoseIndices = [0, 2, 3]
    static let mgdlPerMmol: Double = 18.0182

    static func clamp<T: Comparable>(_ value: T, _ lower: T, _ upper: T) -> T {
        min(max(value, lower), upper)
    }

    static func multiply(_ a: [Double], _ b: [Double]) -> [Double] {
        var out = [Double](repeating: 0, count: n * n)
        for r in 0 ..< n {
            for c in 0 ..< n {
                var sum = 0.0
                for k in 0 ..< n { sum += a[r * n + k] * b[k * n + c] }
                out[r * n + c] = sum
            }
        }
        return out
    }

    static func transpose(_ m: [Double]) -> [Double] {
        var out = [Double](repeating: 0, count: n * n)
        for r in 0 ..< n { for c in 0 ..< n { out[c * n + r] = m[r * n + c] } }
        return out
    }
}

struct AV2Gaussian {
    var x = [Double](repeating: 0, count: AV2.n)
    var p = [Double](repeating: 0, count: AV2.n * AV2.n)

    mutating func symmetrize() {
        for r in 0 ..< AV2.n {
            for c in 0 ..< r {
                let average = (p[r * AV2.n + c] + p[c * AV2.n + r]) / 2
                p[r * AV2.n + c] = average
                p[c * AV2.n + r] = average
            }
            if !p[r * AV2.n + r].isFinite || p[r * AV2.n + r] < 1E-10 {
                p[r * AV2.n + r] = 1E-10
            }
        }
    }

    mutating func predict(f: [Double], q: [Double], glucoseBlock: [Double], u: [Double]) {
        var next = [Double](repeating: 0, count: AV2.n)
        for r in 0 ..< AV2.n {
            var sum = u[r]
            for c in 0 ..< AV2.n { sum += f[r * AV2.n + c] * x[c] }
            next[r] = sum
        }
        x = next

        let fp = AV2.multiply(p, AV2.transpose(f))
        p = AV2.multiply(f, fp)
        for i in 0 ..< AV2.n where !AV2.glucoseIndices.contains(i) { p[i * AV2.n + i] += q[i] }
        for (r, row) in AV2.glucoseIndices.enumerated() {
            for (c, column) in AV2.glucoseIndices.enumerated() {
                p[row * AV2.n + column] += glucoseBlock[r * 3 + c]
            }
        }
        symmetrize()
    }

    mutating func update(h: [Double], variance: Double, innovation: Double) -> Double {
        var ph = [Double](repeating: 0, count: AV2.n)
        for i in 0 ..< AV2.n {
            var sum = 0.0
            for j in 0 ..< AV2.n { sum += p[i * AV2.n + j] * h[j] }
            ph[i] = sum
        }
        let s = max(variance + zip(h, ph).reduce(0) { $0 + $1.0 * $1.1 }, 1E-9)
        let k = ph.map { $0 / s }
        for i in 0 ..< AV2.n { x[i] += k[i] * innovation }

        var a = [Double](repeating: 0, count: AV2.n * AV2.n)
        for r in 0 ..< AV2.n { for c in 0 ..< AV2.n { a[r * AV2.n + c] = (r == c ? 1.0 : 0.0) - k[r] * h[c] } }
        let ap = AV2.multiply(a, p)
        var next = AV2.multiply(ap, AV2.transpose(a))
        for r in 0 ..< AV2.n { for c in 0 ..< AV2.n { next[r * AV2.n + c] += k[r] * k[c] * variance } }
        p = next
        symmetrize()
        return s
    }

    mutating func raiseVariance(along d: [Double], floor: Double) {
        let norm = d.reduce(0) { $0 + $1 * $1 }
        guard norm > 0 else { return }
        var alongP = 0.0
        for i in 0 ..< AV2.n { for j in 0 ..< AV2.n { alongP += d[i] * p[i * AV2.n + j] * d[j] } }
        let scale = floor - alongP / (norm * norm)
        guard scale > 0 else { return }
        for i in 0 ..< AV2.n where d[i] != 0 {
            for j in 0 ..< AV2.n where d[j] != 0 { p[i * AV2.n + j] += scale * d[i] * d[j] }
        }
        symmetrize()
    }
}

struct AV2Mixture {
    let weights: [Double]
    let means: [Double]
    let variances: [Double]

    func mean() -> Double { zip(weights, means).reduce(0) { $0 + $1.0 * $1.1 } }

    func variance() -> Double {
        let m = mean()
        return zip(zip(weights, means), variances).reduce(0) {
            $0 + $1.0.0 * ($1.1 + ($1.0.1 - m) * ($1.0.1 - m))
        }
    }

    func standardDeviation() -> Double { sqrt(max(variance(), 0)) }

    func cdf(_ x: Double) -> Double {
        var total = 0.0
        for i in weights.indices {
            let sd = sqrt(max(variances[i], 1E-8))
            total += weights[i] * normalCdf((x - means[i]) / sd)
        }
        return AV2.clamp(total, 0, 1)
    }

    func quantile(_ probability: Double) -> Double {
        guard !weights.isEmpty else { return .nan }
        if weights.count == 1 {
            return means[0] + sqrt(max(variances[0], 0)) * normalQuantile(probability)
        }
        var low = Double.infinity
        var high = -Double.infinity
        for i in weights.indices {
            let sd = sqrt(max(variances[i], 0))
            low = min(low, means[i] - 8 * sd)
            high = max(high, means[i] + 8 * sd)
        }
        for _ in 0 ..< 44 {
            let middle = (low + high) / 2
            if cdf(middle) < probability { low = middle } else { high = middle }
        }
        return (low + high) / 2
    }

    func median() -> Double { quantile(0.5) }

    private func normalCdf(_ z: Double) -> Double {
        let sign: Double = z < 0 ? -1 : 1
        let t = 1 / (1 + 0.2316419 * abs(z))
        let polynomial = ((((1.330274429 * t - 1.821255978) * t + 1.781477937) * t - 0.356563782) * t + 0.319381530) * t
        let density = exp(-z * z / 2) / sqrt(2 * .pi)
        return AV2.clamp(0.5 * (1 + sign * (1 - 2 * density * polynomial)), 0, 1)
    }

    private func normalQuantile(_ pValue: Double) -> Double {
        let p = AV2.clamp(pValue, 1E-9, 1 - 1E-9)
        if p < 0.02425 { return -quantileTail(-p) }
        if p > 1 - 0.02425 { return quantileTail(1 - p) }
        let q = p - 0.5
        let r = q * q
        let a = -3.969683028665376E+01, b = 2.209460984245205E+02
        let c = -2.759285104469687E+02, d = 1.383577518672690E+02
        let e = -3.066479806614716E+01, f = 2.506628277459239E+00
        return (((((a * r + b) * r + c) * r + d) * r + e) * r + f) * q
            /
            (((
                ((-5.447609879822406E+01 * r + 1.615858368580409E+02) * r - 1.556989798598866E+02) * r +
                    6.680131188771972E+01
            ) * r - 1.328068155288572E+01) * r + 1)
    }

    private func quantileTail(_ p: Double) -> Double {
        let q = sqrt(-2 * log(p))
        let a = -7.784894002430293E-03, b = -3.223964580411365E-01
        let c = -2.400758277161838E+00, d = -2.549732539343734E+00
        let e = 4.374664141464968E+00, f = 2.938163982698783E+00
        let g = 7.784695709041462E-03, h = 3.224671290700398E-01
        let i = 2.445134137142996E+00, j = 3.754408661907416E+00
        return ((((a * q + b) * q + c) * q + d) * q + e) * q + f
            / ((((g * q + h) * q + i) * q + j) * q + 1)
    }
}

enum AV2Modes {
    static let count = 4
    static let steady = 0, dynamic = 1, artifact = 2, drift = 3

    static let initialProbabilities = [0.55, 0.25, 0.10, 0.10]

    static let transitions = [
        [0.975, 0.015, 0.006, 0.004],
        [0.100, 0.880, 0.015, 0.005],
        [0.150, 0.040, 0.800, 0.010],
        [0.080, 0.015, 0.005, 0.900]
    ]

    static let processNoise = [
        [0.0, 3.0E-7, 3.0E-8, 1.0E-1, 1.0E-9, 2.0E-8, 1.0E-6],
        [0.0, 1.2E-3, 3.0E-6, 1.0E-1, 1.0E-9, 2.0E-8, 1.0E-6],
        [0.0, 3.0E-7, 3.0E-8, 1.0E-1, 1.0E-9, 2.0E-8, 2.5E-2],
        [0.0, 5.0E-7, 5.0E-8, 1.0E-1, 2.0E-8, 1.0E-6, 1.0E-6]
    ]

    static func transitionRow(from: Int, dt: Double, artifactPrior _: Double, boost: Double) -> [Double] {
        let alpha = AV2.clamp(dt, 0, 1)
        var row = (0 ..< count)
            .map { to in (to == from ? 1.0 : 0.0) + alpha * (transitions[from][to] - (to == from ? 1.0 : 0.0)) }
        let available = 1 - row[artifact]
        let transferred = min(boost, available * 0.85)
        let scale = (available - transferred) / max(available, 1E-9)
        for to in 0 ..< count where to != artifact { row[to] *= scale }
        row[artifact] += transferred
        return row
    }

    static func glucoseBlock(mode: Int, dt: Double) -> [Double] {
        let q = processNoise[mode]
        let dt2 = dt * dt, dt3 = dt2 * dt, dt4 = dt3 * dt, dt5 = dt4 * dt
        return [
            q[2] * dt3 / 3 + q[3] * dt5 / 20 + q[1] * dt,
            q[2] * dt2 / 2 + q[3] * dt4 / 8,
            q[3] * dt3 / 6,
            q[2] * dt2 / 2 + q[3] * dt4 / 8,
            q[2] * dt + q[3] * dt3 / 3,
            q[3] * dt2 / 2,
            q[3] * dt3 / 6,
            q[3] * dt2 / 2,
            q[3] * dt
        ]
    }

    static func transitionMatrix(dt: Double) -> [Double] {
        var f = [Double](repeating: 0, count: AV2.n * AV2.n)
        let aDecay = exp(-dt / 30)
        f[0] = 1
        f[2] = dt
        f[3] = 0.5 * dt * dt
        let velocity = 2, acceleration = 3
        f[velocity * AV2.n + velocity] = 1
        f[velocity * AV2.n + acceleration] = dt
        f[acceleration * AV2.n + acceleration] = aDecay
        let alpha = 1 - exp(-dt / 1.5)
        let lagged = 1
        f[lagged * AV2.n + lagged] = 1 - alpha
        f[lagged * AV2.n + AV2.level] = alpha
        f[lagged * AV2.n + velocity] = alpha * dt * 0.5
        f[AV2.logSensitivity * AV2.n + AV2.logSensitivity] = exp(-dt / 2880)
        f[AV2.bias * AV2.n + AV2.bias] = exp(-dt / 2160)
        f[AV2.artifact * AV2.n + AV2.artifact] = exp(-dt / 12)
        return f
    }

    static func clampStates(_ x: inout [Double]) {
        x[AV2.logSensitivity] = AV2.clamp(x[AV2.logSensitivity], -0.29, 0.22)
        x[AV2.bias] = AV2.clamp(x[AV2.bias], -2.5, 2.5)
        x[AV2.artifact] = AV2.clamp(x[AV2.artifact], -8, 8)
        x[AV2.level] = AV2.clamp(x[AV2.level], 0.6, 35)
        x[AV2.lagged] = AV2.clamp(x[AV2.lagged], 0.6, 35)
        x[AV2.velocity] = AV2.clamp(x[AV2.velocity], -0.8, 0.8)
        x[AV2.acceleration] = AV2.clamp(x[AV2.acceleration], -0.25, 0.25)
    }

    static func sensitivity(_ x: [Double]) -> Double {
        exp(AV2.clamp(x[AV2.logSensitivity], -0.29, 0.22))
    }
}
