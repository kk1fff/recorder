import AVFoundation

/// Sums microphone and computer audio onto one timeline of 48 kHz mono samples.
/// Sample indices count from the start of the recording. Missing audio from either
/// source becomes silence, so a stalled source never blocks the other. Access from
/// one queue only.
struct AudioMixer {
    enum Source: Hashable { case microphone, computer }

    static let sampleRate = 48_000
    /// Buffers that overlap or leave a gap smaller than this are treated as contiguous.
    static let jitterTolerance = 960

    var microphoneGain: Float = 1
    var computerGain: Float = 1
    /// Index of the next sample to be produced.
    private(set) var cursor = 0

    private struct Track {
        var base = 0
        var samples: [Float] = []
    }
    private var tracks: [Source: Track] = [:]

    /// Gains for a balance from 0 (microphone only) to 1 (computer audio only).
    /// The centre keeps both sources at full level.
    static func gains(balance: Double) -> (microphone: Float, computer: Float) {
        let value = Float(min(1, max(0, balance.isFinite ? balance : 0.5)))
        return (min(1, 2 * (1 - value)), min(1, 2 * value))
    }

    mutating func push(_ samples: [Float], source: Source, startIndex: Int) {
        var samples = samples
        var index = startIndex
        if index < cursor {
            let late = cursor - index
            guard late < samples.count else { return }
            samples.removeFirst(late)
            index = cursor
        }
        guard !samples.isEmpty else { return }
        var track = tracks[source] ?? Track()
        if track.samples.isEmpty {
            track.base = index
        } else {
            let end = track.base + track.samples.count
            if index > end {
                track.samples.append(contentsOf: repeatElement(0, count: index - end))
            } else if end - index > Self.jitterTolerance {
                let overlap = end - index
                guard overlap < samples.count else { tracks[source] = track; return }
                samples.removeFirst(overlap)
            }
        }
        track.samples.append(contentsOf: samples)
        tracks[source] = track
    }

    /// Produces every sample before `end`. Returns an empty array when nothing is due.
    mutating func drain(upTo end: Int) -> [Float] {
        guard end > cursor else { return [] }
        let count = end - cursor
        var output = [Float](repeating: 0, count: count)
        for (source, var track) in tracks {
            let gain = source == .microphone ? microphoneGain : computerGain
            let start = max(cursor, track.base)
            let stop = min(end, track.base + track.samples.count)
            if start < stop {
                for index in start..<stop { output[index - cursor] += track.samples[index - track.base] * gain }
            }
            if end > track.base {
                let consumed = min(track.samples.count, end - track.base)
                track.samples.removeFirst(consumed)
                track.base += consumed
            }
            tracks[source] = track
        }
        cursor = end
        return output.map(Self.softLimit)
    }

    /// Transparent below 0.9, then rounds peaks off instead of clipping them.
    static func softLimit(_ value: Float) -> Float {
        let magnitude = abs(value)
        guard magnitude > 0.9 else { return value }
        let limited = 0.9 + 0.1 * tanhf((magnitude - 0.9) / 0.1)
        return value < 0 ? -limited : limited
    }

    /// Level in dBFS of a block of samples; `-infinity` when silent.
    static func decibels(_ samples: [Float]) -> Double {
        guard !samples.isEmpty else { return -.infinity }
        let energy = samples.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(samples.count)
        return energy > 0 ? 10 * log10(energy) : -.infinity
    }
}

/// Converts captured audio of any common format to 48 kHz mono Float samples.
final class AudioSampleConverter {
    private static let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(AudioMixer.sampleRate), channels: 1, interleaved: false)!
    private var converter: AVAudioConverter?

    func convert(_ buffer: CMSampleBuffer) -> [Float]? {
        guard let description = CMSampleBufferGetFormatDescription(buffer) else { return nil }
        let frames = AVAudioFrameCount(CMSampleBufferGetNumSamples(buffer))
        guard frames > 0 else { return [] }
        let format = AVAudioFormat(cmAudioFormatDescription: description)
        guard let input = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return nil }
        input.frameLength = frames
        guard CMSampleBufferCopyPCMDataIntoAudioBufferList(buffer, at: 0, frameCount: Int32(frames), into: input.mutableAudioBufferList) == noErr else { return nil }
        return convert(input)
    }

    func convert(_ input: AVAudioPCMBuffer) -> [Float]? {
        if converter == nil || converter?.inputFormat != input.format {
            converter = AVAudioConverter(from: input.format, to: Self.target)
        }
        guard let converter else { return nil }
        let ratio = Self.target.sampleRate / input.format.sampleRate
        let capacity = AVAudioFrameCount(Double(input.frameLength) * ratio) + 64
        guard let output = AVAudioPCMBuffer(pcmFormat: Self.target, frameCapacity: capacity) else { return nil }
        var supplied = false
        var failure: NSError?
        let status = converter.convert(to: output, error: &failure) { _, inputStatus in
            if supplied { inputStatus.pointee = .noDataNow; return nil }
            supplied = true
            inputStatus.pointee = .haveData
            return input
        }
        guard status != .error, failure == nil, let data = output.floatChannelData else { return nil }
        return Array(UnsafeBufferPointer(start: data[0], count: Int(output.frameLength)))
    }
}

enum MixedAudioSampleBuffer {
    /// Wraps mixed samples for the writer. `startIndex` counts from `startTime`.
    static func make(_ samples: [Float], startIndex: Int, startTime: CMTime) -> CMSampleBuffer? {
        guard !samples.isEmpty else { return nil }
        var asbd = AudioStreamBasicDescription(
            mSampleRate: Float64(AudioMixer.sampleRate), mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, mBytesPerPacket: 4,
            mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: 1, mBitsPerChannel: 32, mReserved: 0)
        var format: CMAudioFormatDescription?
        guard CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: &asbd, layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &format) == noErr, let format else { return nil }
        let length = samples.count * MemoryLayout<Float>.size
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: length, blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0, dataLength: length, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == noErr, let block else { return nil }
        let copied = samples.withUnsafeBytes { CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: length) }
        guard copied == noErr else { return nil }
        let pts = CMTimeAdd(startTime, CMTime(value: CMTimeValue(startIndex), timescale: CMTimeScale(AudioMixer.sampleRate)))
        var result: CMSampleBuffer?
        guard CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format, sampleCount: samples.count, presentationTimeStamp: pts, packetDescriptions: nil, sampleBufferOut: &result) == noErr else { return nil }
        return result
    }
}
