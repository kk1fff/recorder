import XCTest
import AVFoundation
@testable import Recorder

final class AudioMixerTests: XCTestCase {
    func testSourcesAreSummedAtTheirTimestamps() {
        var mixer = AudioMixer()
        mixer.push([0.1, 0.1, 0.1, 0.1], source: .microphone, startIndex: 0)
        mixer.push([0.2, 0.2], source: .computer, startIndex: 2)
        XCTAssertEqual(mixer.drain(upTo: 4), [0.1, 0.1, 0.3, 0.3])
        XCTAssertEqual(mixer.cursor, 4)
    }

    func testStalledSourceBecomesSilenceWithoutBlockingTheOther() {
        var mixer = AudioMixer()
        mixer.push([0.5, 0.5], source: .microphone, startIndex: 0)
        XCTAssertEqual(mixer.drain(upTo: 5), [0.5, 0.5, 0, 0, 0])
        mixer.push([0.25], source: .computer, startIndex: 5)
        XCTAssertEqual(mixer.drain(upTo: 6), [0.25])
    }

    func testGapBetweenBuffersIsFilledWithSilence() {
        var mixer = AudioMixer()
        mixer.push([0.5], source: .computer, startIndex: 0)
        mixer.push([0.5], source: .computer, startIndex: 3000)
        let output = mixer.drain(upTo: 3001)
        XCTAssertEqual(output.count, 3001)
        XCTAssertEqual(output[0], 0.5)
        XCTAssertEqual(output[1500], 0)
        XCTAssertEqual(output[3000], 0.5)
    }

    func testSmallJitterStaysContiguousAndLargeOverlapIsDropped() {
        var mixer = AudioMixer()
        mixer.push([Float](repeating: 0.1, count: 1000), source: .microphone, startIndex: 0)
        // Starts 10 samples early: within tolerance, nothing is lost or duplicated into a gap.
        mixer.push([Float](repeating: 0.2, count: 1000), source: .microphone, startIndex: 990)
        XCTAssertEqual(mixer.drain(upTo: 2000).count, 2000)
        var overlapping = AudioMixer()
        overlapping.push([Float](repeating: 0.1, count: 4000), source: .microphone, startIndex: 0)
        overlapping.push([Float](repeating: 0.9, count: 4000), source: .microphone, startIndex: 1000)
        let output = overlapping.drain(upTo: 5000)
        XCTAssertEqual(output[3999], 0.1, accuracy: 0.0001)
        XCTAssertEqual(output[4000], 0.9, accuracy: 0.0001)
        XCTAssertEqual(output[4999], 0.9, accuracy: 0.0001)
    }

    func testAudioBeforeTheRecordingStartsIsDiscarded() {
        var mixer = AudioMixer()
        mixer.push([0.5, 0.5, 0.5, 0.5], source: .microphone, startIndex: -2)
        XCTAssertEqual(mixer.drain(upTo: 3), [0.5, 0.5, 0])
        var early = AudioMixer()
        early.push([0.5, 0.5], source: .microphone, startIndex: -5)
        XCTAssertEqual(early.drain(upTo: 2), [0, 0])
    }

    func testAudioBehindTheCursorIsTrimmed() {
        var mixer = AudioMixer()
        XCTAssertEqual(mixer.drain(upTo: 3), [0, 0, 0])
        mixer.push([0.5, 0.5, 0.5, 0.5], source: .computer, startIndex: 1)
        XCTAssertEqual(mixer.drain(upTo: 5), [0.5, 0.5])
    }

    func testDrainingTwiceNeverRepeatsSamples() {
        var mixer = AudioMixer()
        mixer.push([0.1, 0.2, 0.3, 0.4], source: .microphone, startIndex: 0)
        XCTAssertEqual(mixer.drain(upTo: 2), [0.1, 0.2])
        XCTAssertEqual(mixer.drain(upTo: 2), [])
        XCTAssertEqual(mixer.drain(upTo: 4), [0.3, 0.4])
    }

    func testBalanceChangesGainsAndKeepsCentreAtFullLevel() {
        XCTAssertEqual(AudioMixer.gains(balance: 0.5).microphone, 1)
        XCTAssertEqual(AudioMixer.gains(balance: 0.5).computer, 1)
        XCTAssertEqual(AudioMixer.gains(balance: 0).computer, 0)
        XCTAssertEqual(AudioMixer.gains(balance: 1).microphone, 0)
        XCTAssertEqual(AudioMixer.gains(balance: 0.25).microphone, 1)
        XCTAssertEqual(AudioMixer.gains(balance: 0.25).computer, 0.5)
        XCTAssertEqual(AudioMixer.gains(balance: .nan).computer, 1)
        var mixer = AudioMixer()
        mixer.computerGain = 0.5
        mixer.push([0.4], source: .computer, startIndex: 0)
        XCTAssertEqual(mixer.drain(upTo: 1)[0], 0.2, accuracy: 0.0001)
    }

    func testLoudMixRoundsOffInsteadOfClipping() {
        var mixer = AudioMixer()
        mixer.push([0.9, -0.9, 0.3], source: .microphone, startIndex: 0)
        mixer.push([0.9, -0.9, 0.3], source: .computer, startIndex: 0)
        let output = mixer.drain(upTo: 3)
        XCTAssertLessThanOrEqual(output[0], 1)
        XCTAssertGreaterThan(output[0], 0.9)
        XCTAssertEqual(output[1], -output[0], accuracy: 0.0001)
        XCTAssertEqual(output[2], 0.6, accuracy: 0.0001)
        XCTAssertEqual(AudioMixer.softLimit(0.5), 0.5)
    }

    func testDecibels() {
        XCTAssertEqual(AudioMixer.decibels([]), -.infinity)
        XCTAssertEqual(AudioMixer.decibels([0, 0]), -.infinity)
        XCTAssertEqual(AudioMixer.decibels([1, -1]), 0, accuracy: 0.0001)
        XCTAssertEqual(AudioMixer.decibels([0.1, -0.1]), -20, accuracy: 0.0001)
    }

    func testConverterProducesFortyEightKilohertzMono() throws {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 44_100, channels: 2, interleaved: false)!
        let input = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4410)!
        input.frameLength = 4410
        for channel in 0..<2 { for frame in 0..<4410 { input.floatChannelData![channel][frame] = 0.5 } }
        let converter = AudioSampleConverter()
        var total = 0
        for _ in 0..<10 { total += try XCTUnwrap(converter.convert(input)).count }
        XCTAssertEqual(Double(total), 48_000, accuracy: 200)
        let steady = try XCTUnwrap(converter.convert(input))
        XCTAssertEqual(steady[steady.count / 2], 0.5, accuracy: 0.02)
    }

    func testMixedSampleBufferCarriesTimingAndSamples() throws {
        let start = CMTime(value: 5, timescale: 1)
        let samples: [Float] = [0.25, -0.25, 0.5]
        let buffer = try XCTUnwrap(MixedAudioSampleBuffer.make(samples, startIndex: 48_000, startTime: start))
        XCTAssertEqual(CMSampleBufferGetNumSamples(buffer), 3)
        XCTAssertEqual(CMSampleBufferGetPresentationTimeStamp(buffer).seconds, 6, accuracy: 0.0001)
        XCTAssertNil(MixedAudioSampleBuffer.make([], startIndex: 0, startTime: start))
        let round = try XCTUnwrap(AudioSampleConverter().convert(buffer))
        XCTAssertEqual(round.count, 3)
    }

    func testBufferDeliveredWithinHoldBackIsNotTrimmed() {
        // A 100 ms buffer that starts 250 ms behind "now" is still mixed whole when the cursor holds back 300 ms.
        var mixer = AudioMixer()
        let now = 48_000
        let holdBack = 14_400
        _ = mixer.drain(upTo: now - holdBack)
        let start = now - 12_000
        mixer.push([Float](repeating: 0.5, count: 4800), source: .microphone, startIndex: start)
        let output = mixer.drain(upTo: now + 24_000)
        XCTAssertEqual(output.filter { $0 == 0.5 }.count, 4800)
    }
}
