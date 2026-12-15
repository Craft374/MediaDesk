import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

// Run with: ./build.sh --test

let fm = FileManager.default
let root = URL(fileURLWithPath: NSTemporaryDirectory())
    .appendingPathComponent("imgmgr-test-\(UUID().uuidString)")
try fm.createDirectory(at: root, withIntermediateDirectories: true)
defer { try? fm.removeItem(at: root) }

func dir(_ name: String) -> URL {
    let u = root.appendingPathComponent(name)
    try! fm.createDirectory(at: u, withIntermediateDirectories: true)
    return u
}

@discardableResult
func write(_ parent: URL, _ rel: String, _ body: String) -> URL {
    let u = parent.appendingPathComponent(rel)
    try! fm.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
    try! body.data(using: .utf8)!.write(to: u)
    return u
}

func names(_ u: URL) -> [String] { Core.listFiles(u).map(\.rel).sorted() }

func check(_ label: String, _ cond: @autoclosure () -> Bool) {
    guard cond() else { print("FAIL: \(label)"); exit(1) }
    print("  ok  \(label)")
}

// MARK: - Mode 1: merge

do {
    let src = dir("m/src"), dst = dir("m/dst")
    write(src, "same.txt", "AAA")
    write(src, "clash.txt", "SOURCE")
    write(src, "new.txt", "NEW")
    write(src, "nested/deep/photo.jpg", "PHOTO")
    write(dst, "same.txt", "AAA")           // identical -> skip
    write(dst, "clash.txt", "DEST")         // same name, different bytes -> (1)
    write(dst, "keepme.txt", "PRECIOUS")    // must survive untouched

    let r = try Core.merge(from: src, to: dst)
    check("identical file skipped", r.skipped == 1)
    check("clash renamed to '(1)'", fm.fileExists(atPath: dst.appendingPathComponent("clash (1).txt").path))
    check("original dest bytes untouched",
          try! String(contentsOf: dst.appendingPathComponent("clash.txt"), encoding: .utf8) == "DEST")
    check("dest-only file survives", fm.fileExists(atPath: dst.appendingPathComponent("keepme.txt").path))
    check("nested structure preserved",
          fm.fileExists(atPath: dst.appendingPathComponent("nested/deep/photo.jpg").path))
    check("source fully intact after merge",
          names(src) == ["clash.txt", "nested/deep/photo.jpg", "new.txt", "same.txt"])

    // The one that matters: re-running must be a no-op.
    let before = names(dst)
    let r2 = try Core.merge(from: src, to: dst)
    check("second run copies nothing", r2.copied == 0)
    check("second run skips everything", r2.skipped == 4)
    check("second run leaves dest identical", names(dst) == before)

    let r3 = try Core.merge(from: src, to: dst)
    check("third run still a no-op", names(dst) == before && r3.copied == 0)
}

// Progress drives the ETA, so it has to track bytes, not file count: one 100KB
// file among 20 tiny ones must own most of the bar.
do {
    let src = dir("prog/src"), dst = dir("prog/dst")
    write(src, "0-big.bin", String(repeating: "x", count: 100_000))
    for i in 1...20 { write(src, "\(i)-small.bin", "x") }

    check("listFiles reports sizes", Core.listFiles(src).first { $0.rel == "0-big.bin" }?.size == 100_000)

    var seen: [(Double, String)] = []
    let r = try Core.merge(from: src, to: dst, progress: { seen.append(($0, $1)) })
    check("all 21 files copied", r.copied == 21)
    check("progress starts by announcing the scan", seen.first?.1 == Core.scanningLabel)
    check("progress never goes backwards", zip(seen, seen.dropFirst()).allSatisfy { $0.0 <= $1.0 })
    check("progress ends at 100%", seen.last?.0 == 1.0)
    // The big file is copied first (sorted by name), so every later tick is
    // already past 90% — that is the byte weighting doing its job.
    let afterBig = seen.filter { $0.1.hasSuffix("small.bin") }
    check("byte-weighted, not count-weighted", afterBig.allSatisfy { $0.0 > 0.9 })
}

do {
    let src = dir("guard/src")
    let inner = src.appendingPathComponent("inside")
    try fm.createDirectory(at: inner, withIntermediateDirectories: true)
    var threw = false
    do { _ = try Core.merge(from: src, to: inner) } catch { threw = true }
    check("refuses dest inside source", threw)
}

// Cancellation rides on `Task.isCancelled` read from synchronous code inside a
// detached task — verify it actually reaches Core, and that it stops early
// without touching the source.
do {
    let src = dir("cancel/src"), dst = dir("cancel/dst")
    for i in 0..<400 { write(src, "f\(i).bin", String(repeating: "x", count: 20_000)) }
    let job = Task.detached { () -> Core.Report in
        (try? Core.merge(from: src, to: dst, isCancelled: { Task.isCancelled })) ?? Core.Report()
    }
    job.cancel()
    let r = await job.value
    check("cancel stops the copy", r.cancelled && r.copied < 400)
    check("cancel leaves the source intact", Core.listFiles(src).count == 400)
}

// MARK: - Mode 2: organize

do {
    let src = dir("o/src")
    write(src, "IMG_001.ARW", "RAW1")
    write(src, "IMG_001.jpg", "JPG1")        // case-mixed pair must group
    write(src, "IMG_002.JPG", "JPG2")        // lone jpg
    write(src, "IMG_003.arw", "RAW3")        // lone raw
    let dst = Core.cleanFolderURL(for: src)

    let r = try Core.organize(source: src, dest: dst)
    check("_clean is a sibling, not nested", !Core.isInside(dst, src))
    check("clean folder named src_clean", dst.lastPathComponent == "src_clean")
    check("pair keeps raw only, singles copied",
          names(dst) == ["IMG_001.ARW", "IMG_002.JPG", "IMG_003.arw"])
    check("group count", r.groups == 3)
    check("source untouched",
          names(src) == ["IMG_001.ARW", "IMG_001.jpg", "IMG_002.JPG", "IMG_003.arw"])

    let r2 = try Core.organize(source: src, dest: dst)
    check("organize re-run is a no-op", r2.copied == 0 && r2.skipped == 3)
}

// MARK: - Mode 3: resize

/// Photo-like: smooth gradient plus fine grain, so it behaves the way a real
/// camera file does under downscaling.
func makeImage(_ url: URL, _ w: Int, _ h: Int, _ type: UTType, orientation: Int = 1) {
    let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpaceCreateDeviceRGB(),
                        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    let px = ctx.data!.bindMemory(to: UInt8.self, capacity: ctx.bytesPerRow * h)
    var seed: UInt64 = 0x2545F491
    for y in 0..<h {
        for x in 0..<w {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            let grain = Int(truncatingIfNeeded: seed >> 33) % 24
            let o = y * ctx.bytesPerRow + x * 4
            px[o]     = UInt8(clamping: x * 200 / w + grain)
            px[o + 1] = UInt8(clamping: y * 200 / h + grain)
            px[o + 2] = UInt8(clamping: (x + y) * 120 / (w + h) + grain)
        }
    }
    let dest = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil)!
    // The [CFString: Any] annotation matters: without it Swift infers
    // [CFString: Double], orientation arrives as 6.0, and ImageIO drops it.
    var props: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.9]
    if orientation != 1 { props[kCGImagePropertyOrientation] = orientation }
    CGImageDestinationAddImage(dest, ctx.makeImage()!, props as CFDictionary)
    _ = CGImageDestinationFinalize(dest)
}

do {
    let d = dir("r")
    let jpg = d.appendingPathComponent("photo.jpg")
    makeImage(jpg, 1600, 900, .jpeg)

    let m = Core.meta(of: jpg)!
    check("meta reads pixel size", m.width == 1600 && m.height == 900)

    let half = Core.encode(jpg, scale: 0.5)!
    check("50% keeps aspect ratio", half.width == 800 && half.height == 450)
    check("50% is smaller on disk", half.byteSize < m.byteSize)
    check("jpeg stays jpeg", half.uti == UTType.jpeg.identifier)

    let already = Core.fitToBytes(jpg, targetBytes: m.byteSize * 10)!
    check("already under target -> untouched original",
          already.byteSize == m.byteSize && already.width == 1600)

    let shrunk = Core.fitToBytes(jpg, targetBytes: m.byteSize / 4)!
    check("fitToBytes lands under target", shrunk.byteSize <= m.byteSize / 4)
    check("fitToBytes keeps aspect ratio",
          abs(Double(shrunk.width) / Double(shrunk.height) - 1600.0 / 900.0) < 0.02)

    // PNG downscaling is not monotonic in file size (interpolation adds
    // gradients PNG compresses badly). fitToBytes must still never overshoot.
    let png = d.appendingPathComponent("shot.png")
    makeImage(png, 1600, 900, .png)
    let pm = Core.meta(of: png)!
    let pngFit = Core.fitToBytes(png, targetBytes: pm.byteSize / 4)!
    check("png stays png", Core.encode(png, scale: 0.5)!.uti == UTType.png.identifier)
    check("png fit never overshoots target", pngFit.byteSize <= pm.byteSize / 4)

    // A source already compressed harder than our default quality must not
    // come back larger just because we re-encoded it.
    let tight = d.appendingPathComponent("tight.jpg")
    let big = Core.encode(jpg, scale: 1.0, quality: 0.35)!
    try! big.data.write(to: tight)
    for scale in [0.75, 0.5, 0.25] {
        let e = Core.encode(tight, scale: scale)!
        check("jpeg \(Int(scale * 100))% never grows", e.byteSize < Core.meta(of: tight)!.byteSize)
    }

    // The bug behind "리사이즈에 나오는 크기와 실제 파일이 다름": what the UI
    // prints must be what the bytes actually contain, at the exact requested
    // scale — no silent clamping anywhere in the encode path.
    for scale in [1.0, 0.75, 0.5, 0.25] {
        let e = Core.encode(jpg, scale: scale)!
        let real = Core.dimensions(ofImageData: e.data)!
        check("encode \(Int(scale * 100))% reports its real pixels",
              real.0 == e.width && real.1 == e.height)
        check("encode \(Int(scale * 100))% hits the exact target",
              max(e.width, e.height) == Int((Double(max(m.width, m.height)) * scale).rounded()))
    }
    for target in [m.byteSize * 10, m.byteSize / 4] {
        let e = Core.fitToBytes(jpg, targetBytes: target)!
        let real = Core.dimensions(ofImageData: e.data)!
        check("fitToBytes(\(target)) reports its real pixels", real.0 == e.width && real.1 == e.height)
    }

    // A portrait shot off a landscape sensor: EXIF orientation must survive the
    // whole pipeline, and the reported size must stay the viewer-visible one.
    let rot = d.appendingPathComponent("rot.jpg")
    makeImage(rot, 1200, 800, .jpeg, orientation: 6)
    let rm = Core.meta(of: rot)!
    check("orientation applied to meta", rm.width == 800 && rm.height == 1200)
    let rotHalf = Core.encode(rot, scale: 0.5)!
    check("orientation kept through encode", rotHalf.width == 400 && rotHalf.height == 600)
    check("orientation result matches its bytes",
          Core.dimensions(ofImageData: rotHalf.data)! == (400, 600))

    // Clipboard flavour: every result must convert to PNG, whatever it started as.
    check("png flavour matches the result size",
          Core.pngData(rotHalf.data).flatMap(Core.dimensions(ofImageData:))! == (400, 600))
    let passthrough = Core.fitToBytes(rot, targetBytes: rm.byteSize * 10)!
    check("png flavour bakes in orientation for pass-through originals",
          Core.pngData(passthrough.data).flatMap(Core.dimensions(ofImageData:))! == (800, 1200))

    check("raw excluded from resize", !Core.isSupportedImage(d.appendingPathComponent("a.ARW")))
    check("png accepted", Core.isSupportedImage(png))
    check("heic accepted", Core.isSupportedImage(d.appendingPathComponent("a.heic")))
}

// MARK: - clipaste-style clipboard paths

do {
    let d = dir("c")
    let png = d.appendingPathComponent("shot-mst4296l.png")
    makeImage(png, 40, 40, .png)

    check("bare path", Core.normalizeToFileURL(png.path) == png)
    check("trailing newline", Core.normalizeToFileURL(png.path + "\n") == png)
    check("quoted", Core.normalizeToFileURL("\"\(png.path)\"") == png)
    check("file:// url", Core.normalizeToFileURL("file://" + png.path) == png)
    check("tilde expands", Core.normalizeToFileURL("~") != nil)
    check("nonexistent path rejected", Core.normalizeToFileURL("/nope/nope.png") == nil)
    check("plain text rejected", Core.normalizeToFileURL("hello world") == nil)
}

// MARK: - Mode 4: edit (ported from simple_edit/tests/editor.test.ts)

do {
    // Mosaic averages each 2px block by alpha weight, then writes only inside
    // the capsule. Same fixture and expectation as the web editor's test.
    var px: [UInt8] = [0, 0, 0, 255,  100, 0, 0, 255,  200, 0, 0, 255,  255, 0, 0, 255]
    px.withUnsafeMutableBytes { raw in
        Core.mosaicStroke(raw.baseAddress!, width: 4, height: 1, bytesPerRow: 16,
                          from: CGPoint(x: 0, y: 0.5), to: CGPoint(x: 4, y: 0.5),
                          brush: 4, block: 2)
    }
    check("mosaic block-averages each cell",
          px == [50, 0, 0, 255,  50, 0, 0, 255,  228, 0, 0, 255,  228, 0, 0, 255])

    // A crop handle drags past the image edge and the box grows with it.
    check("crop handle extends past bounds",
          Core.resizeCrop(handle: .se,
                          startRect: CGRect(x: 0, y: 0, width: 100, height: 80),
                          start: CGPoint(x: 100, y: 80), current: CGPoint(x: 140, y: 110),
                          bounds: CGSize(width: 100, height: 80))
            == CGRect(x: 0, y: 0, width: 140, height: 110))

    // snap: a dragged edge just shy of the image border sticks exactly to it, so
    // the opposite pair of sides can stay flush while you stretch the other axis.
    check("crop se handle snaps to the image edge",
          Core.resizeCrop(handle: .se,
                          startRect: CGRect(x: 0, y: 0, width: 100, height: 80),
                          start: CGPoint(x: 100, y: 80), current: CGPoint(x: 97, y: 77),
                          bounds: CGSize(width: 100, height: 80), snap: 5)
            == CGRect(x: 0, y: 0, width: 100, height: 80))

    // snap also applies to a freshly drawn box (no handle) — the path behind
    // "좌우가 정확히 안 맞아 살짝 늘어난다".
    check("fresh crop box snaps both extents",
          Core.resizeCrop(handle: nil,
                          startRect: .zero,
                          start: CGPoint(x: 3, y: 2), current: CGPoint(x: 96, y: 79),
                          bounds: CGSize(width: 100, height: 80), snap: 5)
            == CGRect(x: 0, y: 0, width: 100, height: 80))

    // ⇧ aspect lock: an `e`-handle drag drives width; height follows the ratio,
    // grown symmetrically from the box centre.
    check("crop e handle keeps a locked aspect",
          Core.resizeCrop(handle: .e,
                          startRect: CGRect(x: 0, y: 0, width: 100, height: 80),
                          start: CGPoint(x: 100, y: 40), current: CGPoint(x: 140, y: 40),
                          bounds: CGSize(width: 400, height: 400), aspect: 1)
            == CGRect(x: 0, y: -30, width: 140, height: 140))

    // corner drag under aspect lock: width drives, the stationary corner holds.
    check("crop se handle keeps a locked aspect from the corner",
          Core.resizeCrop(handle: .se,
                          startRect: CGRect(x: 0, y: 0, width: 100, height: 80),
                          start: CGPoint(x: 100, y: 80), current: CGPoint(x: 200, y: 90),
                          bounds: CGSize(width: 400, height: 400), aspect: 2)
            == CGRect(x: 0, y: 0, width: 200, height: 100))

    // Editing from a past point replaces the redo tail.
    let h = Core.appendHistory(["열기", "칠하기", "크롭"], index: 0, "지우기", limit: 30)
    check("history append drops the redo tail", h.entries == ["열기", "지우기"] && h.index == 1)
}

// MARK: - Mode 5: video planning (pure — no AVFoundation, no fixtures)

do {
    let hd = Core.VideoSpec(duration: 60, width: 1920, height: 1080, fps: 30,
                            videoBitrate: 8_000_000, audioBitrate: 128_000,
                            hasAudio: true, isHEVC: false)

    check("video isSupported by extension",
          Core.isSupportedVideo(URL(fileURLWithPath: "/x/clip.mp4"))
          && Core.isSupportedVideo(URL(fileURLWithPath: "/x/clip.MOV"))
          && !Core.isSupportedVideo(URL(fileURLWithPath: "/x/photo.jpg")))

    check("estimate scales with bitrate and duration",
          Core.estimateVideoBytes(videoBitrate: 8_000_000, audioBitrate: 0, duration: 60)
          == Int(8_000_000.0 * 60 / 8 * 1.02))

    // Already under target -> nothing touched.
    let roomy = Core.planReduction(spec: hd, targetBytes: 200_000_000)
    check("plan leaves an already-small file alone",
          roomy.width == 1920 && roomy.height == 1080 && roomy.fps == 30
          && roomy.videoBitrate == 8_000_000 && roomy.stepsApplied.isEmpty && !roomy.hitFloor)

    // Real reduction: must land at or under the target.
    let fit20 = Core.planReduction(spec: hd, targetBytes: 20_000_000)
    check("plan lands under the target", fit20.estimatedBytes <= 20_000_000)
    check("plan reports what it changed", !fit20.stepsApplied.isEmpty)
    check("default order hits audio before resolution",
          (fit20.stepsApplied.firstIndex(of: .audioBitrate) ?? 99)
          < (fit20.stepsApplied.firstIndex(of: .resolution) ?? 100))

    // A gentle target should be reachable without dropping resolution or fps.
    let fit40 = Core.planReduction(spec: hd, targetBytes: 40_000_000)
    check("gentle target keeps resolution and fps",
          fit40.width == 1920 && fit40.fps == 30 && fit40.estimatedBytes <= 40_000_000)

    // Motion preset guards fps and resolution: a 60fps game clip squeezed hard
    // must still stay at/above the preset's floors, cutting elsewhere first.
    let game = Core.VideoSpec(duration: 120, width: 2560, height: 1440, fps: 60,
                              videoBitrate: 20_000_000, audioBitrate: 160_000,
                              hasAudio: true, isHEVC: false)
    let motion = Core.contentPresets.first { $0.id == "motion" }!
    let motionFit = Core.planReduction(spec: game, targetBytes: 25_000_000, preset: motion)
    check("motion preset never drops below its fps floor", motionFit.fps >= motion.minFps)
    check("motion preset never drops below its height floor", motionFit.height >= motion.minHeight)
    // Its floors are deliberately aggressive — an impossible-for-it target must
    // surface as hitFloor rather than a trashed clip.
    check("motion preset reports it couldn't reach a too-tight target", motionFit.hitFloor)
    let motionFitEasy = Core.planReduction(spec: game, targetBytes: 60_000_000, preset: motion)
    check("motion preset lands under a target its floors allow",
          motionFitEasy.estimatedBytes <= 60_000_000 && !motionFitEasy.hitFloor
          && motionFitEasy.fps >= motion.minFps && motionFitEasy.height >= motion.minHeight)

    // Music preset touches audio only as a last resort, and not below its floor.
    let concert = Core.VideoSpec(duration: 180, width: 1920, height: 1080, fps: 30,
                                 videoBitrate: 10_000_000, audioBitrate: 320_000,
                                 hasAudio: true, isHEVC: false)
    let music = Core.contentPresets.first { $0.id == "music" }!
    let musicFit = Core.planReduction(spec: concert, targetBytes: 15_000_000, preset: music)
    check("music preset never takes audio below its floor",
          musicFit.audioBitrate >= music.minAudioBitrate)
    check("music preset cuts audio only after everything else",
          !musicFit.stepsApplied.contains(.audioBitrate)
          || musicFit.stepsApplied.last == .audioBitrate)
    let generalFit = Core.planReduction(spec: concert, targetBytes: 15_000_000)
    check("general preset sacrifices audio far sooner than music does",
          generalFit.audioBitrate < musicFit.audioBitrate)

    // Impossible target -> hitFloor, still returns a best-effort plan.
    let impossible = Core.planReduction(spec: hd, targetBytes: 100_000)
    check("impossible target sets hitFloor", impossible.hitFloor)
    check("impossible target still shrank everything it could",
          impossible.width < 1920 && impossible.fps < 30)

    // Custom order: resolution first means the box shrinks before audio is touched.
    let resFirst = Core.planReduction(spec: hd, targetBytes: 20_000_000,
                                      order: [.resolution, .efficiency, .videoBitrate, .fps, .audioBitrate])
    check("custom order drops resolution first",
          resFirst.stepsApplied.first == .resolution && resFirst.estimatedBytes <= 20_000_000)

    // Manual plan: values pass straight through, width follows the aspect.
    let manual = Core.manualVideoPlan(spec: hd, height: 720, fps: 24,
                                      videoBitrate: 2_000_000, audioBitrate: 96_000, useHEVC: true)
    check("manual plan keeps the given numbers",
          manual.height == 720 && manual.width == 1280 && manual.fps == 24
          && manual.videoBitrate == 2_000_000 && manual.useHEVC)

    // Scale plan: half the sides -> quarter the pixels -> bitrate drops with them.
    let scaled = Core.scaleVideoPlan(spec: hd, width: 960, height: 540)
    check("scale plan keeps fps and audio", scaled.fps == 30 && scaled.audioBitrate == 128_000)
    check("scale plan cuts bitrate with pixel count", scaled.videoBitrate < hd.videoBitrate / 3)

    // Trim plan: same encode settings, shorter duration -> proportionally smaller.
    let trimmed = Core.trimVideoPlan(spec: hd, start: 10, end: 40)
    check("trim plan keeps encode settings",
          trimmed.videoBitrate == 8_000_000 && trimmed.width == 1920)
    check("trim plan estimate follows the shorter length",
          trimmed.estimatedBytes == Core.estimateVideoBytes(videoBitrate: 8_000_000,
                                                            audioBitrate: 128_000, duration: 30))

    // A source with no audio: audio knobs are inert.
    let silent = Core.VideoSpec(duration: 30, width: 1280, height: 720, fps: 60,
                                videoBitrate: 6_000_000, audioBitrate: 0,
                                hasAudio: false, isHEVC: false)
    let silentFit = Core.planReduction(spec: silent, targetBytes: 5_000_000)
    check("no-audio source never invents an audio bitrate", silentFit.audioBitrate == 0)
    check("no-audio source still lands under target", silentFit.estimatedBytes <= 5_000_000)

    // Corrective passes after an encode overshoots.
    let p1 = Core.planReduction(spec: hd, targetBytes: 20_000_000)
    let p2 = Core.shrinkVideoPlan(p1, measuredBytes: 24_000_000, targetBytes: 20_000_000)!
    check("overshoot: next pass lowers the bitrate by at least the overshoot",
          p2.videoBitrate + max(64_000, p2.audioBitrate)
            <= Int(Double(p1.videoBitrate + max(64_000, p1.audioBitrate)) * 20 / 24))
    check("no overshoot: no extra pass",
          Core.shrinkVideoPlan(p1, measuredBytes: 19_000_000, targetBytes: 20_000_000) == nil)
    let starved = Core.shrinkVideoPlan(p1, measuredBytes: 100_000_000, targetBytes: 2_000_000)!
    check("starved bitrate: steps the height down, keeps the aspect",
          starved.height < p1.height && abs(Double(starved.width) / Double(starved.height) - 16.0 / 9) < 0.02)
    var tiny = p1
    var guardN = 0
    while let next = Core.shrinkVideoPlan(tiny, measuredBytes: 100_000_000, targetBytes: 1_000), guardN < 50 {
        tiny = next; guardN += 1
    }
    check("shrinking ends: floor bitrate, lowest height and fps, then nil",
          guardN < 50 && tiny.videoBitrate == 100_000 && tiny.height == 270 && tiny.fps == 15
          && tiny.audioBitrate == 64_000)

    // Audio
    check("audio files go to the 소리 tab, not the video tab",
          Core.isSupportedAudio(URL(fileURLWithPath: "/x/a.mp3")) && Core.isSupportedAudio(URL(fileURLWithPath: "/x/a.WAV"))
          && !Core.isSupportedVideo(URL(fileURLWithPath: "/x/a.mp3")) && !Core.isSupportedAudio(URL(fileURLWithPath: "/x/a.mp4")))
    check("audio ladder: stereo high, mono 44.1k, then lower rates, clamped to the rung",
          Core.audioFormat(bitrate: 500_000, stereo: true) == .init(sampleRate: 44_100, channels: 2, bitrate: 256_000)
          && Core.audioFormat(bitrate: 50_000, stereo: true) == .init(sampleRate: 44_100, channels: 1, bitrate: 50_000)
          && Core.audioFormat(bitrate: 20_000, stereo: true) == .init(sampleRate: 24_000, channels: 1, bitrate: 20_000)
          && Core.audioFormat(bitrate: 1_000, stereo: true) == .init(sampleRate: 8_000, channels: 1, bitrate: 8_000)
          && Core.audioFormat(bitrate: 128_000, stereo: false).channels == 1)
    let fit3 = Core.audioFormat(targetBytes: 3_000_000, duration: 180, stereo: true)
    check("audio target: estimate lands under 3 MB for 3 min",
          Core.estimateAudioBytes(fit3, duration: 180) <= 3_000_000 && fit3.bitrate >= 120_000)
    var af = Core.audioFormat(bitrate: 256_000, stereo: true), afN = 0, alwaysDown = true
    while let n = Core.shrinkAudioFormat(af, measuredBytes: 10_000_000, targetBytes: 1, stereo: true), afN < 50 {
        alwaysDown = alwaysDown && n.bitrate < af.bitrate; af = n; afN += 1
    }
    check("audio shrink always goes down, ends at the 8k bottom", alwaysDown && afN < 50 && af.bitrate == 8_000)
    check("kept ranges: crop keeps the selection, cut keeps both sides",
          Core.keptRanges(duration: 10, start: 2, end: 5, cutSelection: false) == [2...5]
          && Core.keptRanges(duration: 10, start: 2, end: 5, cutSelection: true) == [0...2, 5...10]
          && Core.keptRanges(duration: 10, start: 0, end: 5, cutSelection: true) == [5...10])
    let lv: [Float] = [-10, -60, -60, -60, -60, -10, -60, -10]   // 0.1 s windows
    let spans = Core.silentSpans(levels: lv, window: 0.1, threshold: -45, minLength: 0.3, pad: 0.05)
    check("silence: long quiet runs only, padded", spans.count == 1
          && abs(spans[0].lowerBound - 0.15) < 1e-9 && abs(spans[0].upperBound - 0.45) < 1e-9)
    check("subtract splits a range around a cut and drops slivers",
          Core.subtract([0...10], [2...3, 9.99...12]) == [0...2, 3...9.99])

    check("timecode formats mm:ss.t",
          Core.formatTimecode(0) == "0:00.0" && Core.formatTimecode(75.4) == "1:15.4")
}

// MARK: - Mode 6: emoticons

do {
    let e = dir("emo")
    write(e, "b/1.png", "x")
    write(e, "a/10.gif", "x")
    write(e, "a/2.png", "x")
    write(e, "a/note.txt", "x")
    write(e, "a/.hidden.png", "x")
    write(e, "empty/readme.txt", "x")
    write(e, "stray.png", "x")
    let packs = Core.emoticonPacks(in: [e])
    check("emoticon packs: folders only, empty ones dropped, sorted",
          packs.map(\.name) == ["a", "b"])
    check("emoticon files: images only, Finder order",
          packs.first?.files.map(\.lastPathComponent) == ["2.png", "10.gif"])
    check("missing emoticon folder is just empty",
          Core.emoticonPacks(in: [e.appendingPathComponent("nope")]).isEmpty)

    let lib = dir("emo-lib")
    write(lib, "a/1.png", "x")
    write(lib, "c/1.png", "x")
    let both = Core.emoticonPacks(in: [e, lib])
    check("emoticon packs from two roots: name order, clashing name gets (1), folders kept apart",
          both.map(\.name) == ["a", "a (1)", "b", "c"] && both[1].folder.path.hasSuffix("emo-lib/a"))
    check("emoticon search: every word, case and spaces ignored, NFD file names match",
          Core.emoticonMatches("귀엽 DA", ["귀 엽다..!", "da"]) && Core.emoticonMatches("", ["x"])
          && Core.emoticonMatches("한", ["\u{1112}\u{1161}\u{11AB}.png"])
          && !Core.emoticonMatches("귀엽 고양", ["귀엽다"]))
    check("emoticon search: a word doesn't match across two fields",
          !Core.emoticonMatches("ab", ["xa", "by"]) && Core.emoticonMatches("#슬", ["#슬픔"]))
    let tagged = Core.editTags(["a": ["슬픔"], "b": ["기쁨", "슬픔"]], ids: ["a", "c"], add: ["우울", "슬픔"])
    check("bulk tags: added once after existing ones, untouched ids kept",
          tagged == ["a": ["슬픔", "우울"], "b": ["기쁨", "슬픔"], "c": ["우울", "슬픔"]])
    check("bulk tags: removing the last tag drops the entry",
          Core.editTags(tagged, ids: ["a", "b"], remove: ["슬픔", "우울"]) == ["b": ["기쁨"], "c": ["우울", "슬픔"]])
    check("tags: comma-separated, # and spaces trimmed, NFC, no repeats",
          Core.parseTags(" 슬픔, #우울 ,,슬픔,\u{1112}\u{1161}\u{11AB} ") == ["슬픔", "우울", "한"])
    check("unique name counts up past taken ones",
          Core.uniqueName("x", taken: ["x", "x (1)"]) == "x (2)" && Core.uniqueName("y", taken: ["x"]) == "y")

    let d0 = Date(timeIntervalSince1970: 0), d1 = Date(timeIntervalSince1970: 100)
    let items = ["a", "b", "c", "d"]
    let dates = ["a": d0, "b": d1, "c": d0, "d": d1], uses = ["c": 5, "a": 1, "d": 1]
    check("sort by name keeps Finder order",
          Core.sorted(items, by: .name, date: { dates[$0]! }, uses: { uses[$0] ?? 0 }) == items)
    check("sort by date: newest first, ties stay in order",
          Core.sorted(items, by: .date, date: { dates[$0]! }, uses: { _ in 0 }) == ["b", "d", "a", "c"])
    check("sort by uses: most first, ties stay in order",
          Core.sorted(items, by: .uses, date: { _ in d0 }, uses: { uses[$0] ?? 0 }) == ["c", "a", "d", "b"])

    check("recents: newest first, no duplicates, capped",
          Core.pushRecent(["a", "b", "c"], "b") == ["b", "a", "c"] && Core.pushRecent(["a", "b"], "c", cap: 2) == ["c", "a"])

    check("arcacon page: forms a user pastes",
          Core.arcaconPage("https://arca.live/e/7670?sort=rank&p=1")?.absoluteString == "https://arca.live/e/7670"
          && Core.arcaconPage(" arca.live/e/54566 ")?.absoluteString == "https://arca.live/e/54566")
    check("arcacon page: other hosts and paths refused",
          Core.arcaconPage("https://evil.com/e/1") == nil && Core.arcaconPage("https://arca.live/b/1") == nil
          && Core.arcaconPage("https://arca.live/e/12a") == nil && Core.arcaconPage("https://arca.live/e/") == nil)
    check("arcacon pages: several pasted at once, repeats dropped",
          Core.arcaconPages("https://arca.live/e/1?p=1\narca.live/e/2, https://arca.live/e/1 junk").map(\.lastPathComponent) == ["1", "2"])
    check("arcacon file: https image/video only",
          Core.arcaconFile("https://ac.arca.live/x/a.png?expires=1") != nil
          && Core.arcaconFile("https://ac.arca.live/x/a.mp4") != nil
          && Core.arcaconFile("http://ac.arca.live/x/a.png") == nil
          && Core.arcaconFile("https://ac.arca.live/x/a.html") == nil
          && Core.arcaconFile("file:///etc/a.png") == nil)
    check("pack name from title: no slash/colon/leading dot, fallback when empty",
          Core.packName(" ../a/b:c ", fallback: "f") == "a b c" && Core.packName(" . ", fallback: "f") == "f")

    // 3-frame 200×100 GIF, 0.2s per frame, loops forever.
    let gifURL = e.appendingPathComponent("anim.gif")
    let gd = CGImageDestinationCreateWithURL(gifURL as CFURL, UTType.gif.identifier as CFString, 3, nil)!
    let g = kCGImagePropertyGIFDictionary
    CGImageDestinationSetProperties(gd, [g: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)
    for shade in [0.2, 0.5, 0.8] {
        let ctx = CGContext(data: nil, width: 200, height: 100, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(gray: shade, alpha: 1); ctx.fill(CGRect(x: 0, y: 0, width: 200, height: 100))
        CGImageDestinationAddImage(gd, ctx.makeImage()!, [g: [kCGImagePropertyGIFDelayTime: 0.2]] as CFDictionary)
    }
    _ = CGImageDestinationFinalize(gd)
    let small = Core.shrunkEmoticon(gifURL, maxSide: 64)
    let ss = small.flatMap { CGImageSourceCreateWithData($0.data as CFData, nil) }
    let delay = ss.flatMap { (CGImageSourceCopyPropertiesAtIndex($0, 1, nil) as? [CFString: Any])?[g] as? [CFString: Any] }?[kCGImagePropertyGIFDelayTime] as? Double
    check("shrunk emoticon: GIF stays GIF, long side 64, aspect kept",
          small?.uti == UTType.gif.identifier && small?.width == 64 && small?.height == 32)
    check("shrunk emoticon: every frame and its delay kept",
          ss.map(CGImageSourceGetCount) == 3 && abs((delay ?? 0) - 0.2) < 0.01)
    check("shrunk emoticon: never upscales", Core.shrunkEmoticon(gifURL, maxSide: 200) == nil)

    // Zips: export → import round trip, with a Korean name.
    check("pack name: Windows-unsafe characters, trailing dots, device names",
          Core.packName("a*b?c<d>|\"e\\f.. ", fallback: "f") == "a b c d   e f"
          && Core.packName("CON", fallback: "f") == "f" && Core.packName("nul.txt", fallback: "f") == "f"
          && Core.packName("\u{1112}\u{1161}\u{11AB}", fallback: "f") == "한")
    let gifBytes = try! Data(contentsOf: gifURL)
    let z = dir("zip-src")
    for rel in ["팩 하나/1.gif", "팩 하나/2.gif", "deep/x/둘/1.gif", "loose.gif", "__MACOSX/팩 하나/._1.gif", "둘/note.txt"] {
        let u = z.appendingPathComponent(rel)
        try! fm.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        try! gifBytes.write(to: u)
    }
    write(z, "팩 하나/fake.png", "not an image")
    try! fm.createSymbolicLink(at: z.appendingPathComponent("팩 하나/link.gif"), withDestinationURL: gifURL)
    let plan = Core.zipPacks(in: z, rootName: "묶음")
    check("zip packs: folder per pack, loose files under the zip's name, junk skipped",
          plan.map(\.name) == ["둘", "묶음", "팩 하나"]
          && plan.map { $0.files.map(\.lastPathComponent) } == [["1.gif"], ["loose.gif"], ["1.gif", "2.gif"]])

    let out = root.appendingPathComponent("packs.zip")
    let memo = Core.EmoticonMeta(note: "메모\n둘째 줄", tags: ["슬픔", "우울"])
    try! Core.exportEmoticonZip([(name: "팩 하나", files: [gifURL]), (name: "빈 팩", files: [])],
                                meta: [gifURL: memo], to: out)
    let lib2 = dir("zip-lib")
    try! fm.createDirectory(at: lib2.appendingPathComponent("팩 하나"), withIntermediateDirectories: true)
    let got = try! Core.importEmoticonZip(out, into: lib2, taken: [])
    check("zip round trip: pack comes back, clashing name gets (1), empty pack left out",
          got.map(\.name) == ["팩 하나 (1)"] && got.first?.count == 1
          && fm.fileExists(atPath: lib2.appendingPathComponent("팩 하나 (1)/anim.gif").path))
    check("zip round trip: memo and tags come back under the renamed pack's ID",
          got.first?.meta == ["팩 하나 (1)/anim.gif": memo])
    let clash = root.appendingPathComponent("clash.zip")
    try! Core.exportEmoticonZip([(name: "a:b", files: [gifURL]), (name: "a b", files: [gifURL]), (name: "Foo", files: [gifURL])], to: clash)
    try! fm.createDirectory(at: lib2.appendingPathComponent("foo"), withIntermediateDirectories: true)
    check("zip names: packs that clean up alike stay apart, a case-only clash with the library gets (1)",
          (try? Core.importEmoticonZip(clash, into: lib2, taken: []))?.map(\.name) == ["a b", "a b (1)", "Foo (1)"])
    check("zip with no images is refused",
          (try? Core.importEmoticonZip(write(root, "bad.zip", "nope"), into: lib2, taken: [])) == nil)
}

// Edit tab "용량 줄이기": opaque → JPEG under target, transparent → PNG under target.
do {
    let d = dir("fit-image")
    let src = d.appendingPathComponent("noise.png")
    makeImage(src, 1200, 800, .png)
    let opaque = Core.thumbnail(src, maxPixel: 1200)!
    check("opaque image has no transparency", !Core.hasTransparency(opaque))
    let fullPNG = Core.fitImageToBytes(opaque, targetBytes: .max, fields: [])!
    check("fits already -> lossless PNG at full size",
          fullPNG.uti == UTType.png.identifier && fullPNG.width == 1200)
    let target = fullPNG.byteSize / 20
    let j = Core.fitImageToBytes(opaque, targetBytes: target, fields: [])!
    check("opaque shrinks to JPEG under target", j.uti == UTType.jpeg.identifier && j.byteSize <= target)

    let ctx = CGContext(data: nil, width: 1200, height: 800, bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.draw(opaque, in: CGRect(x: 0, y: 0, width: 1200, height: 800))
    ctx.clear(CGRect(x: 0, y: 0, width: 40, height: 40))
    let clear = ctx.makeImage()!
    check("erased corner counts as transparency", Core.hasTransparency(clear))
    let p = Core.fitImageToBytes(clear, targetBytes: target, fields: [])!
    check("transparent shrinks as PNG under target", p.uti == UTType.png.identifier && p.byteSize <= target)
    check("shrunk keeps aspect ratio", abs(Double(p.width) / Double(p.height) - 1.5) < 0.02)
}

print("\nall tests passed")
