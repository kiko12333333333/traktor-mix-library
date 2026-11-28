import Foundation

@main
private struct BassDSPTests {
    static func main() {
        testBassLift()
        testMidrangeRemainsStable()
        testOutOfPhaseBassIsCentered()
        testOutputStaysBelowSampleCeiling()
        print("BassDSP tests passed")
    }

    private static func testBassLift() {
        let dsp = BassDSP()
        dsp.prepare(sampleRate: 48_000, channelCount: 2)
        var inputEnergy = 0.0
        var outputEnergy = 0.0
        for frame in 0..<48_000 {
            let sample = Float(0.02 * sin(2 * Double.pi * 60 * Double(frame) / 48_000))
            let output = dsp.process(left: sample, right: sample)
            if frame > 2_400 {
                inputEnergy += Double(sample * sample)
                outputEnergy += Double(output.left * output.left)
            }
        }
        let gain = sqrt(outputEnergy / inputEnergy)
        precondition(gain > 1.5, "Max Bass Boost did not lift the 60 Hz test tone")
    }

    private static func testMidrangeRemainsStable() {
        let dsp = BassDSP()
        dsp.prepare(sampleRate: 48_000, channelCount: 2)
        var inputEnergy = 0.0
        var outputEnergy = 0.0
        for frame in 0..<48_000 {
            let sample = Float(0.02 * sin(2 * Double.pi * 1_000 * Double(frame) / 48_000))
            let output = dsp.process(left: sample, right: sample)
            if frame > 2_400 {
                inputEnergy += Double(sample * sample)
                outputEnergy += Double(output.left * output.left)
            }
        }
        let gain = sqrt(outputEnergy / inputEnergy)
        precondition((0.8...1.2).contains(gain), "Bass processing changed 1 kHz more than expected")
    }

    private static func testOutOfPhaseBassIsCentered() {
        let dsp = BassDSP()
        dsp.prepare(sampleRate: 48_000, channelCount: 2)
        var inputEnergy = 0.0
        var outputEnergy = 0.0
        for frame in 0..<48_000 {
            let sample = Float(0.02 * sin(2 * Double.pi * 60 * Double(frame) / 48_000))
            let output = dsp.process(left: sample, right: -sample)
            if frame > 2_400 {
                inputEnergy += Double(sample * sample)
                outputEnergy += Double(output.left * output.left + output.right * output.right) / 2
            }
        }
        let gain = sqrt(outputEnergy / inputEnergy)
        precondition(gain < 0.2, "Out-of-phase low bass was not sufficiently reduced")
    }

    private static func testOutputStaysBelowSampleCeiling() {
        let dsp = BassDSP()
        dsp.prepare(sampleRate: 48_000, channelCount: 2)
        var peak: Float = 0
        for frame in 0..<48_000 {
            let sample = Float(0.98 * sin(2 * Double.pi * 1_000 * Double(frame) / 48_000))
            let output = dsp.process(left: sample, right: sample)
            peak = max(peak, max(abs(output.left), abs(output.right)))
        }
        precondition(peak <= 0.892, "Sample peak exceeded the limiter ceiling")
    }
}
