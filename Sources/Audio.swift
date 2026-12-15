import Foundation
@preconcurrency import AVFoundation

// MARK: - Mode 7: audio I/O
//
// `Core` decides the cut list and the AAC format; this file reads levels for
// the waveform / silence finder and encodes the kept ranges into a new .m4a.
// Same safety rule as Video.swift: every run writes into a fresh UUID folder.

enum Audio {

    struct Info {
        var duration: Double
        var channels: Int
        var sampleRate: Double
    }

    struct Output {
        var url: URL
        var bytes: Int
        var duration: Double
        var format: Core.AudioFormat
    }

    static func info(of url: URL) -> Info? {
        guard let f = try? AVAudioFile(forReading: url) else { return nil }
        let fmt = f.fileFormat
        let secs = Double(f.length) / fmt.sampleRate
        guard secs > 0 else { return nil }
        return Info(duration: secs, channels: Int(fmt.channelCount), sampleRate: fmt.sampleRate)
    }

    /// Peak level in dBFS per `window` seconds, all channels. Streams the file
    /// in one-second chunks, so a long file never sits decoded in RAM.
    static func levels(of url: URL, window: Double, isCancelled: () -> Bool = { false }) -> [Float] {
        guard let f = try? AVAudioFile(forReading: url) else { return [] }
        let fmt = f.processingFormat
        let perWindow = max(1, Int(fmt.sampleRate * window))
        guard let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(perWindow * 20))
        else { return [] }
        var out: [Float] = []
        var peak: Float = 0, filled = 0
        while !isCancelled(), (try? f.read(into: buf)) != nil, buf.frameLength > 0,
              let ch = buf.floatChannelData {
            for i in 0..<Int(buf.frameLength) {
                for c in 0..<Int(fmt.channelCount) { peak = max(peak, abs(ch[c][i])) }
                filled += 1
                if filled == perWindow {
                    out.append(20 * log10(max(peak, 1e-6)))
                    peak = 0; filled = 0
                }
            }
        }
        if filled > 0 { out.append(20 * log10(max(peak, 1e-6))) }
        return out
    }

    /// Encodes `ranges` of `source` back to back. While the file overshoots
    /// `targetBytes`, re-encodes one rung lower (`Core.shrinkAudioFormat`).
    static func export(source: URL, ranges: [ClosedRange<Double>], format: Core.AudioFormat,
                       stereo: Bool, targetBytes: Int?,
                       onCorrectivePass: @escaping @Sendable (Int) -> Void = { _ in },
                       progress: @escaping @Sendable (Double) -> Void,
                       isCancelled: @escaping @Sendable () -> Bool) async throws -> Output {
        let asset = AVURLAsset(url: source)
        guard let track = try await asset.loadTracks(withMediaType: .audio).first
        else { throw Video.VideoError.readerFailed("오디오 트랙이 없습니다.") }

        let comp = AVMutableComposition()
        guard let ct = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
        else { throw Video.VideoError.readerFailed("구간 편집") }
        var at = CMTime.zero
        for r in ranges {
            let tr = CMTimeRange(start: CMTime(seconds: r.lowerBound, preferredTimescale: 48_000),
                                 end: CMTime(seconds: r.upperBound, preferredTimescale: 48_000))
            try ct.insertTimeRange(tr, of: track, at: at)
            at = at + tr.duration
        }

        let base = source.deletingPathExtension().lastPathComponent
        var current = format
        var out = try await encodePass(comp, track: ct, format: current, name: base,
                                       progress: progress, isCancelled: isCancelled)
        var pass = 1
        while let target = targetBytes, out.bytes > target, pass < 5, !isCancelled(),
              let next = Core.shrinkAudioFormat(current, measuredBytes: out.bytes,
                                                targetBytes: target, stereo: stereo) {
            pass += 1
            onCorrectivePass(pass)
            current = next
            out = try await encodePass(comp, track: ct, format: current, name: base,
                                       progress: progress, isCancelled: isCancelled)
        }
        if isCancelled() { throw Video.VideoError.cancelled }
        return out
    }

    private static func encodePass(_ comp: AVComposition, track: AVAssetTrack, format: Core.AudioFormat,
                                   name: String,
                                   progress: @escaping @Sendable (Double) -> Void,
                                   isCancelled: @escaping @Sendable () -> Bool) async throws -> Output {
        let total = comp.duration.seconds
        let dst = try Video.workDir().appendingPathComponent("\(name)_edit.m4a")
        let reader = try AVAssetReader(asset: comp)
        let writer = try AVAssetWriter(outputURL: dst, fileType: .m4a)

        // The reader resamples and downmixes, so the writer sees exactly the
        // rate and channel count its AAC settings ask for.
        let rOut = AVAssetReaderAudioMixOutput(audioTracks: [track], audioSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: format.sampleRate,
            AVNumberOfChannelsKey: format.channels,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ])
        guard reader.canAdd(rOut) else { throw Video.VideoError.readerFailed("오디오 출력") }
        reader.add(rOut)
        let wIn = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: format.sampleRate,
            AVNumberOfChannelsKey: format.channels,
            AVEncoderBitRateKey: format.bitrate,
        ])
        wIn.expectsMediaDataInRealTime = false
        guard writer.canAdd(wIn) else { throw Video.VideoError.writerFailed("오디오 입력") }
        writer.add(wIn)

        guard reader.startReading() else {
            throw Video.VideoError.readerFailed(reader.error?.localizedDescription ?? "startReading")
        }
        guard writer.startWriting() else {
            throw Video.VideoError.writerFailed(writer.error?.localizedDescription ?? "startWriting")
        }
        writer.startSession(atSourceTime: .zero)

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            wIn.requestMediaDataWhenReady(on: DispatchQueue(label: "audio.encode")) {
                while wIn.isReadyForMoreMediaData {
                    if isCancelled() {
                        wIn.markAsFinished(); reader.cancelReading(); writer.cancelWriting()
                        return cont.resume(throwing: Video.VideoError.cancelled)
                    }
                    guard reader.status == .reading, let sb = rOut.copyNextSampleBuffer() else {
                        wIn.markAsFinished()
                        if reader.status == .failed {
                            writer.cancelWriting()
                            return cont.resume(throwing: Video.VideoError.readerFailed(
                                reader.error?.localizedDescription ?? "reading"))
                        }
                        writer.finishWriting {
                            if writer.status == .completed { progress(1); cont.resume() }
                            else {
                                cont.resume(throwing: Video.VideoError.writerFailed(
                                    writer.error?.localizedDescription ?? "finishWriting"))
                            }
                        }
                        return
                    }
                    wIn.append(sb)
                    if total > 0 {
                        progress(min(0.98, CMSampleBufferGetPresentationTimeStamp(sb).seconds / total))
                    }
                }
            }
        }

        return Output(url: dst, bytes: Core.fileSize(dst) ?? 0, duration: total, format: format)
    }
}
