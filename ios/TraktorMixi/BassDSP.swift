import Foundation

struct BassStereoFrame {
    let left: Float
    let right: Float
}

private struct Biquad {
    let b0: Float
    let b1: Float
    let b2: Float
    let a1: Float
    let a2: Float
    private var z1: Float = 0
    private var z2: Float = 0

    mutating func process(_ input: Float) -> Float {
        let output = b0 * input + z1
        let nextZ1 = b1 * input - a1 * output + z2
        let nextZ2 = b2 * input - a2 * output
        guard output.isFinite, nextZ1.isFinite, nextZ2.isFinite else {
            z1 = 0
            z2 = 0
            return 0
        }
        z1 = nextZ1
        z2 = nextZ2
        return output
    }

    static func lowPass(sampleRate: Double, frequency: Double, q: Double) -> Biquad {
        make(sampleRate: sampleRate, frequency: frequency, q: q, kind: .lowPass)
    }

    static func highPass(sampleRate: Double, frequency: Double, q: Double) -> Biquad {
        make(sampleRate: sampleRate, frequency: frequency, q: q, kind: .highPass)
    }

    static func lowShelf(sampleRate: Double, frequency: Double, q: Double, gainDB: Double) -> Biquad {
        let omega = 2 * Double.pi * frequency / sampleRate
        let cosine = cos(omega)
        let sine = sin(omega)
        let alpha = sine / (2 * q)
        let a = pow(10, gainDB / 40)
        let rootA = sqrt(a)
        let b0 = a * ((a + 1) - (a - 1) * cosine + 2 * rootA * alpha)
        let b1 = 2 * a * ((a - 1) - (a + 1) * cosine)
        let b2 = a * ((a + 1) - (a - 1) * cosine - 2 * rootA * alpha)
        let a0 = (a + 1) + (a - 1) * cosine + 2 * rootA * alpha
        let a1 = -2 * ((a - 1) + (a + 1) * cosine)
        let a2 = (a + 1) + (a - 1) * cosine - 2 * rootA * alpha
        return normalized(b0, b1, b2, a0, a1, a2)
    }

    static func peaking(sampleRate: Double, frequency: Double, q: Double, gainDB: Double) -> Biquad {
        let omega = 2 * Double.pi * frequency / sampleRate
        let cosine = cos(omega)
        let alpha = sin(omega) / (2 * q)
        let a = pow(10, gainDB / 40)
        return normalized(
            1 + alpha * a,
            -2 * cosine,
            1 - alpha * a,
            1 + alpha / a,
            -2 * cosine,
            1 - alpha / a
        )
    }

    private enum Kind {
        case lowPass
        case highPass
    }

    private static func make(sampleRate: Double, frequency: Double, q: Double, kind: Kind) -> Biquad {
        let omega = 2 * Double.pi * frequency / sampleRate
        let cosine = cos(omega)
        let alpha = sin(omega) / (2 * q)
        switch kind {
        case .lowPass:
            return normalized(
                (1 - cosine) / 2,
                1 - cosine,
                (1 - cosine) / 2,
                1 + alpha,
                -2 * cosine,
                1 - alpha
            )
        case .highPass:
            return normalized(
                (1 + cosine) / 2,
                -(1 + cosine),
                (1 + cosine) / 2,
                1 + alpha,
                -2 * cosine,
                1 - alpha
            )
        }
    }

    private static func normalized(
        _ b0: Double,
        _ b1: Double,
        _ b2: Double,
        _ a0: Double,
        _ a1: Double,
        _ a2: Double
    ) -> Biquad {
        Biquad(
            b0: Float(b0 / a0),
            b1: Float(b1 / a0),
            b2: Float(b2 / a0),
            a1: Float(a1 / a0),
            a2: Float(a2 / a0)
        )
    }
}

final class BassDSP {
    private static let maximumIntensity = 1.0
    private static let limiterKnee: Float = 0.78
    private static let limiterCeiling: Float = 0.89125

    private var sampleRate: Double = 0
    private var channelCount = 0
    private var highPass28: [[Biquad]] = []
    private var highPass120: [[Biquad]] = []
    private var lowPass120: [[Biquad]] = []
    private var lowPass200: [[Biquad]] = []
    private var equalizers: [[Biquad]] = []
    private var compressorEnvelope: Float = 0
    private var compressorAttack: Float = 0
    private var compressorRelease: Float = 0
    private var lastGainReduction: Float = 1

    var gainReduction: Float {
        lastGainReduction
    }

    func prepare(sampleRate: Double, channelCount: Int) {
        guard sampleRate.isFinite, sampleRate > 1_000, (1...2).contains(channelCount) else {
            self.sampleRate = 0
            self.channelCount = 0
            highPass28 = []
            highPass120 = []
            lowPass120 = []
            lowPass200 = []
            equalizers = []
            return
        }
        self.sampleRate = sampleRate
        self.channelCount = channelCount
        let q = 1 / sqrt(2.0)
        let highPass = Biquad.highPass(sampleRate: sampleRate, frequency: 28, q: q)
        let highPassBass = Biquad.highPass(sampleRate: sampleRate, frequency: 120, q: q)
        let lowPass = Biquad.lowPass(sampleRate: sampleRate, frequency: 120, q: q)
        highPass28 = (0..<channelCount).map { _ in [highPass, highPass] }
        highPass120 = (0..<channelCount).map { _ in [highPassBass, highPassBass] }
        lowPass120 = (0..<channelCount).map { _ in [lowPass, lowPass] }
        lowPass200 = [
            [Biquad.lowPass(sampleRate: sampleRate, frequency: 200, q: q)],
            [Biquad.lowPass(sampleRate: sampleRate, frequency: 200, q: q)]
        ]
        equalizers = (0..<channelCount).map { _ in
            [
                Biquad.lowShelf(
                    sampleRate: sampleRate,
                    frequency: 70,
                    q: 0.71,
                    gainDB: 10 * Self.maximumIntensity
                ),
                Biquad.lowShelf(
                    sampleRate: sampleRate,
                    frequency: 180,
                    q: 0.71,
                    gainDB: 4 * Self.maximumIntensity
                ),
                Biquad.peaking(
                    sampleRate: sampleRate,
                    frequency: 85,
                    q: 1.2,
                    gainDB: -4 * Self.maximumIntensity
                ),
                Biquad.peaking(
                    sampleRate: sampleRate,
                    frequency: 320,
                    q: 0.9,
                    gainDB: -3 * Self.maximumIntensity
                )
            ]
        }
        compressorEnvelope = 0
        compressorAttack = Float(exp(-1 / (0.025 * sampleRate)))
        compressorRelease = Float(exp(-1 / (0.180 * sampleRate)))
        lastGainReduction = 1
    }

    func process(left: Float, right: Float) -> BassStereoFrame {
        guard sampleRate > 0, channelCount > 0 else {
            return BassStereoFrame(left: left, right: right)
        }

        let filteredLeft = Self.processCascade(left, filters: &highPass28[0])
        let bassLeft = Self.processCascade(filteredLeft, filters: &lowPass120[0])
        let highLeft = Self.processCascade(filteredLeft, filters: &highPass120[0])
        var highRight = Float.zero
        var bassRight = Float.zero
        if channelCount == 2 {
            let filteredRight = Self.processCascade(right, filters: &highPass28[1])
            bassRight = Self.processCascade(filteredRight, filters: &lowPass120[1])
            highRight = Self.processCascade(filteredRight, filters: &highPass120[1])
        }

        let monoBass = channelCount == 2 ? (bassLeft + bassRight) * 0.5 : bassLeft
        let mixedLeft = Self.processCascade(monoBass + highLeft, filters: &equalizers[0])
        var mixedRight = mixedLeft
        if channelCount == 2 {
            mixedRight = Self.processCascade(monoBass + highRight, filters: &equalizers[1])
        }

        let harmonicBase = Self.processCascade(monoBass, filters: &lowPass200[0])
        let shapedHarmonic = 0.5 * Float(Foundation.tanh(Double(harmonicBase * 2)))
        let harmonicAddition = (shapedHarmonic - harmonicBase) * 0.20
        let leftWithHarmonics = mixedLeft + harmonicAddition
        let rightWithHarmonics = mixedRight + harmonicAddition
        let linkedPeak = max(abs(leftWithHarmonics), abs(rightWithHarmonics))
        let envelopeCoefficient = linkedPeak > compressorEnvelope ? compressorAttack : compressorRelease
        compressorEnvelope = envelopeCoefficient * compressorEnvelope
            + (1 - envelopeCoefficient) * linkedPeak

        let threshold: Float = 0.60
        var compressionGain: Float = 1
        if compressorEnvelope > threshold {
            let compressedEnvelope = threshold * Float(
                Foundation.pow(Double(compressorEnvelope / threshold), 0.25)
            )
            compressionGain = compressedEnvelope / compressorEnvelope
        }
        let compressedLeft = leftWithHarmonics * compressionGain
        let compressedRight = rightWithHarmonics * compressionGain
        let limitedLeft = softLimit(compressedLeft)
        let limitedRight = softLimit(compressedRight)
        let limitedPeak = max(abs(limitedLeft), abs(limitedRight))
        let inputPeak = max(abs(leftWithHarmonics), abs(rightWithHarmonics))
        let totalGain: Float
        if inputPeak > 0 {
            totalGain = limitedPeak / inputPeak
        } else {
            totalGain = 1
        }
        lastGainReduction = min(1, max(0, totalGain))
        return BassStereoFrame(left: limitedLeft, right: limitedRight)
    }

    private static func processCascade(_ input: Float, filters: inout [Biquad]) -> Float {
        var value = input
        for index in filters.indices {
            value = filters[index].process(value)
        }
        return value
    }

    private func softLimit(_ sample: Float) -> Float {
        let magnitude = abs(sample)
        guard magnitude > Self.limiterKnee else { return sample }
        let range = Self.limiterCeiling - Self.limiterKnee
        let limited = Self.limiterKnee + range
            * Float(Foundation.tanh(Double((magnitude - Self.limiterKnee) / range)))
        return sample.sign == .minus ? -limited : limited
    }
}
