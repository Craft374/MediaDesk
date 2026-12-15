import Foundation
@preconcurrency import AVFoundation

// MARK: - Mode 5: video I/O
//
// The AVFoundation half of the video feature. `Core` decides the numbers
// (VideoSpec / VideoPlan); this file probes a file into a spec and encodes a
// plan into a new file. Untested like the other view-layer files — the math it
// depends on is all in Core.
//
// Safety: every run writes into a brand-new UUID directory under the temp
// folder, so nothing here ever needs to delete or overwrite. The final
// user-visible write is `Data.write(to:)` on a save-panel URL (App.swift).

enum Video {

    enum VideoError: LocalizedError {
        case noVideoTrack, readerFailed(String), writerFailed(String), cancelled
        var errorDescription: String? {
            switch self {
            case .noVideoTrack:        return "영상 트랙이 없는 파일입니다."
            case .readerFailed(let m): return "읽기 실패: \(m)"
            case .writerFailed(let m): return "인코딩 실패: \(m)"
            case .cancelled:           return "취소됨"
            }
        }
    }

    struct Output {
        var url: URL
        var bytes: Int
        var width: Int
        var height: Int
        var duration: Double
    }

    // MARK: Probe

    static func spec(of url: URL) async -> Core.VideoSpec? {
        let asset = AVURLAsset(url: url)
        guard let duration = try? await asset.load(.duration),
              let vtracks = try? await asset.loadTracks(withMediaType: .video),
              let v = vtracks.first
        else { return nil }

        let sizePref = try? await v.load(.naturalSize, .preferredTransform)
        let natural = sizePref?.0 ?? .zero
        let t = sizePref?.1 ?? .identity
        let transformed = natural.applying(t)
        let w = Int(abs(transformed.width).rounded())
        let h = Int(abs(transformed.height).rounded())

        let fps = Double((try? await v.load(.nominalFrameRate)) ?? 30)
        var vRate = Int(((try? await v.load(.estimatedDataRate)) ?? 0).rounded())

        var isHEVC = false
        if let fmts = try? await v.load(.formatDescriptions), let f = fmts.first {
            let codec = CMFormatDescriptionGetMediaSubType(f)
            isHEVC = codec == kCMVideoCodecType_HEVC || codec == kCMVideoCodecType_HEVCWithAlpha
        }

        let atracks = (try? await asset.loadTracks(withMediaType: .audio)) ?? []
        let hasAudio = !atracks.isEmpty
        var aRate = 0
        if let a = atracks.first {
            aRate = Int(((try? await a.load(.estimatedDataRate)) ?? 128_000).rounded())
        }

        let secs = duration.seconds
        // Some containers report a zero track data rate — back it out of the file.
        if vRate <= 0, secs > 0, let total = Core.fileSize(url) {
            vRate = max(150_000, Int(Double(total) * 8 / secs) - aRate)
        }
        if hasAudio, aRate <= 0 { aRate = 128_000 }

        guard w > 0, h > 0, secs > 0 else { return nil }
        return Core.VideoSpec(duration: secs, width: w, height: h, fps: fps > 0 ? fps : 30,
                              videoBitrate: max(150_000, vRate), audioBitrate: aRate,
                              hasAudio: hasAudio, isHEVC: isHEVC)
    }

    // MARK: Transcode

    /// Fresh directory per call — never reused, so nothing is ever deleted.
    private static func workDir() throws -> URL {
        let d = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("imgmgr-video/\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    /// Encodes the whole of `source` to `plan`. While the output overshoots
    /// `targetBytes`, re-encodes with `Core.shrinkVideoPlan` (bitrate, then
    /// height, then fps) — "해당 용량까지 줄이기" has to land under, and
    /// single-pass ABR misses by ~10% (far more when the plan hit its floors).
    static func transcode(source: URL, plan: Core.VideoPlan, targetBytes: Int? = nil,
                          onCorrectivePass: @escaping @Sendable (Int) -> Void = { _ in },
                          progress: @escaping @Sendable (Double) -> Void,
                          isCancelled: @escaping @Sendable () -> Bool) async throws -> Output {
        var current = plan
        var out = try await encodePass(source: source, plan: current,
                                       progress: progress, isCancelled: isCancelled)
        var pass = 1
        while let target = targetBytes, out.bytes > target, pass < 5, !isCancelled(),
              let next = Core.shrinkVideoPlan(current, measuredBytes: out.bytes, targetBytes: target) {
            // Each pass is as slow as the first — the caller resets its progress
            // bar here so it doesn't sit pinned at 100%.
            pass += 1
            onCorrectivePass(pass)
            current = next
            out = try await encodePass(source: source, plan: current,
                                       progress: progress, isCancelled: isCancelled)
        }
        if isCancelled() { throw VideoError.cancelled }
        return out
    }

    /// Passthrough trim — no re-encode, near-instant, keyframe-aligned cut.
    static func passthroughTrim(source: URL, range: CMTimeRange,
                                progress: @escaping @Sendable (Double) -> Void,
                                isCancelled: @escaping @Sendable () -> Bool) async throws -> Output {
        let asset = AVURLAsset(url: source)
        guard let export = AVAssetExportSession(asset: asset,
                                               presetName: AVAssetExportPresetPassthrough)
        else { throw VideoError.writerFailed("내보내기 세션을 만들 수 없습니다.") }
        let dir = try workDir()
        let type = export.supportedFileTypes.first ?? .mp4
        let ext = type == .mp4 ? "mp4" : (type == .mov ? "mov" : "mp4")
        let dst = dir.appendingPathComponent("\(source.deletingPathExtension().lastPathComponent)_trim.\(ext)")
        export.outputURL = dst
        export.outputFileType = type
        export.timeRange = range

        // Passthrough is a remux, not a re-encode — it finishes in a second or
        // two even for large files, so a coarse 0→1 is honest enough.
        progress(0.05)
        await export.export()
        if isCancelled() { throw VideoError.cancelled }
        guard export.status == .completed else {
            throw VideoError.writerFailed(export.error?.localizedDescription ?? "알 수 없는 오류")
        }
        progress(1)
        let bytes = Core.fileSize(dst) ?? 0
        return Output(url: dst, bytes: bytes, width: 0, height: 0, duration: range.duration.seconds)
    }

    // MARK: - One reader → writer pass

    // One AVAssetReader (video decoded to BGRA, audio to PCM) feeding one
    // AVAssetWriter. The VideoToolbox encoder attached to the writer input
    // scales frames to the plan's WxH (AVVideoScalingModeResize + matching
    // aspect), so no manual pixel-buffer resize.
    private static func encodePass(source: URL, plan: Core.VideoPlan,
                                   progress: @escaping @Sendable (Double) -> Void,
                                   isCancelled: @escaping @Sendable () -> Bool) async throws -> Output {
        let asset = AVURLAsset(url: source)
        guard let vTrack = try await asset.loadTracks(withMediaType: .video).first
        else { throw VideoError.noVideoTrack }
        let aTrack = try? await asset.loadTracks(withMediaType: .audio).first
        let srcFps = Double((try? await vTrack.load(.nominalFrameRate)) ?? 0)
        let clip = CMTimeRange(start: .zero, duration: try await asset.load(.duration))
        let clipSeconds = clip.duration.seconds

        let dir = try workDir()
        let dst = dir.appendingPathComponent(
            "\(source.deletingPathExtension().lastPathComponent)_\(plan.width)x\(plan.height).mp4")

        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = clip
        let writer = try AVAssetWriter(outputURL: dst, fileType: .mp4)

        // Video: decode to BGRA, let the encoder scale to the plan's size.
        let vOut = AVAssetReaderTrackOutput(
            track: vTrack,
            outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        vOut.alwaysCopiesSampleData = false
        guard reader.canAdd(vOut) else { throw VideoError.readerFailed("영상 출력") }
        reader.add(vOut)

        var compression: [String: Any] = [
            AVVideoAverageBitRateKey: plan.videoBitrate,
            AVVideoExpectedSourceFrameRateKey: Int(plan.fps.rounded()),
            AVVideoMaxKeyFrameIntervalKey: max(1, Int((plan.fps * 2).rounded())),
        ]
        // H.264 takes an explicit profile/level; HEVC has no AVFoundation-level
        // constant here, so let the encoder pick its own.
        if !plan.useHEVC {
            compression[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel
        }
        let vIn = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: plan.useHEVC ? AVVideoCodecType.hevc : AVVideoCodecType.h264,
            AVVideoWidthKey: plan.width,
            AVVideoHeightKey: plan.height,
            AVVideoScalingModeKey: AVVideoScalingModeResize,
            AVVideoCompressionPropertiesKey: compression,
        ])
        vIn.expectsMediaDataInRealTime = false
        guard writer.canAdd(vIn) else { throw VideoError.writerFailed("영상 입력") }
        writer.add(vIn)

        // Audio: decode to PCM, re-encode AAC at the plan's bitrate.
        var aOut: AVAssetReaderTrackOutput?
        var aIn: AVAssetWriterInput?
        if let aTrack, plan.audioBitrate > 0 {
            let o = AVAssetReaderTrackOutput(track: aTrack, outputSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false,
            ])
            o.alwaysCopiesSampleData = false
            let i = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 44_100,
                AVNumberOfChannelsKey: 2,
                // AAC-LC stereo 44.1k only accepts 64k–320k; anything outside
                // (e.g. a near-silent 2 kbps source track) fails as "Cannot Encode Media".
                AVEncoderBitRateKey: min(320_000, max(64_000, plan.audioBitrate)),
            ])
            i.expectsMediaDataInRealTime = false
            if reader.canAdd(o), writer.canAdd(i) {
                reader.add(o); writer.add(i)
                aOut = o; aIn = i
            }
        }

        guard reader.startReading() else {
            throw VideoError.readerFailed(reader.error?.localizedDescription ?? "startReading")
        }
        guard writer.startWriting() else {
            throw VideoError.writerFailed(writer.error?.localizedDescription ?? "startWriting")
        }
        writer.startSession(atSourceTime: clip.start)

        let startPTS = clip.start.seconds
        // Only thin frames when the plan's fps is genuinely below the source's.
        // Otherwise 0 — so a variable-frame-rate source (screen recordings) isn't
        // silently decimated whenever two frames land closer than nominal.
        let minFrameGap = (plan.fps > 0 && srcFps > plan.fps + 0.5) ? 1.0 / plan.fps - 0.001 : 0

        // Both inputs are pulled concurrently via requestMediaDataWhenReady —
        // draining one track to completion before the other stalls a shared
        // reader (and would buffer the whole audio track in RAM).
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let group = DispatchGroup()
            let lock = NSLock()
            var failure: Error?
            func fail(_ e: Error) { lock.lock(); if failure == nil { failure = e }; lock.unlock() }

            group.enter()
            var lastEmitted = -Double.greatestFiniteMagnitude
            vIn.requestMediaDataWhenReady(on: DispatchQueue(label: "video.encode.v")) {
                while vIn.isReadyForMoreMediaData {
                    if isCancelled() { fail(VideoError.cancelled); vIn.markAsFinished(); group.leave(); return }
                    guard reader.status == .reading, let sb = vOut.copyNextSampleBuffer() else {
                        vIn.markAsFinished(); group.leave(); return
                    }
                    let pts = CMSampleBufferGetPresentationTimeStamp(sb).seconds
                    if pts - lastEmitted < minFrameGap { continue }   // fps drop
                    lastEmitted = pts
                    vIn.append(sb)
                    if clipSeconds > 0 {
                        progress(min(0.95, (pts - startPTS) / clipSeconds * 0.95))
                    }
                }
            }

            if let aOut, let aIn {
                group.enter()
                aIn.requestMediaDataWhenReady(on: DispatchQueue(label: "video.encode.a")) {
                    while aIn.isReadyForMoreMediaData {
                        if isCancelled() { fail(VideoError.cancelled); aIn.markAsFinished(); group.leave(); return }
                        guard reader.status == .reading, let sb = aOut.copyNextSampleBuffer() else {
                            aIn.markAsFinished(); group.leave(); return
                        }
                        aIn.append(sb)
                    }
                }
            }

            group.notify(queue: DispatchQueue(label: "video.encode.done")) {
                if let failure {
                    reader.cancelReading(); writer.cancelWriting()
                    cont.resume(throwing: failure); return
                }
                if reader.status == .failed {
                    writer.cancelWriting()
                    cont.resume(throwing: VideoError.readerFailed(
                        reader.error?.localizedDescription ?? "reading")); return
                }
                writer.finishWriting {
                    if writer.status == .completed {
                        progress(1)
                        cont.resume()
                    } else {
                        cont.resume(throwing: VideoError.writerFailed(
                            writer.error?.localizedDescription ?? "finishWriting"))
                    }
                }
            }
        }

        let bytes = Core.fileSize(dst) ?? 0
        return Output(url: dst, bytes: bytes, width: plan.width, height: plan.height,
                      duration: clipSeconds)
    }
}
