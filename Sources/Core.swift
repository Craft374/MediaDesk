import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import Vision

/// Pure logic. No SwiftUI, no AppKit — so `build.sh --test` can compile this
/// file alone into a CLI and assert against real temp directories.
///
/// Hard rule for the whole file: nothing here ever deletes, moves, trashes or
/// overwrites. Only `createDirectory` and `copyItem`.
enum Core {

    // MARK: - File helpers

    static func fileSize(_ url: URL) -> Int? {
        (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize
    }

    /// Byte-exact comparison; size mismatch short-circuits without reading.
    static func sameContent(_ a: URL, _ b: URL) -> Bool {
        guard let sa = fileSize(a), let sb = fileSize(b), sa == sb else { return false }
        guard let ha = try? FileHandle(forReadingFrom: a),
              let hb = try? FileHandle(forReadingFrom: b) else { return false }
        defer { try? ha.close(); try? hb.close() }
        while true {
            let ca = (try? ha.read(upToCount: 1 << 20)) ?? nil
            let cb = (try? hb.read(upToCount: 1 << 20)) ?? nil
            if ca != cb { return false }
            if ca?.isEmpty ?? true { return true }
        }
    }

    static func isInside(_ child: URL, _ parent: URL) -> Bool {
        let c = child.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        let p = parent.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        return c.count >= p.count && Array(c.prefix(p.count)) == p
    }

    enum Resolution: Equatable { case skip, copy(URL) }

    /// Decides where a source file lands. Returns `.skip` when a byte-identical
    /// file already sits under the preferred name *or any of its `(n)` variants*.
    /// That "or any variant" is what makes a second run add zero files instead
    /// of piling up `photo (1).jpg`, `photo (2).jpg`, …
    static func resolveDestination(source: URL, preferred: URL) -> Resolution {
        let fm = FileManager.default
        if !fm.fileExists(atPath: preferred.path) { return .copy(preferred) }
        if sameContent(source, preferred) { return .skip }

        let dir = preferred.deletingLastPathComponent()
        let base = preferred.deletingPathExtension().lastPathComponent
        let ext = preferred.pathExtension
        func candidate(_ suffix: String) -> URL {
            dir.appendingPathComponent(ext.isEmpty ? "\(base) (\(suffix))" : "\(base) (\(suffix)).\(ext)")
        }
        for n in 1...9999 {
            let c = candidate("\(n)")
            if !fm.fileExists(atPath: c.path) { return .copy(c) }
            if sameContent(source, c) { return .skip }
        }
        return .copy(candidate(UUID().uuidString))
    }

    /// Every regular file under `root`, with its path relative to `root` and its
    /// byte size. Size rides along because progress is weighted by bytes, not
    /// file count — a folder of 40MB raws and 2KB sidecars is wildly misreported
    /// by "files done / files total".
    /// Hidden files (.DS_Store included) are skipped.
    static func listFiles(_ root: URL) -> [(url: URL, rel: String, size: Int)] {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey]
        guard let e = fm.enumerator(at: root,
                                    includingPropertiesForKeys: keys,
                                    options: [.skipsHiddenFiles, .skipsPackageDescendants])
        else { return [] }
        let rootComponents = root.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        var out: [(url: URL, rel: String, size: Int)] = []
        for case let u as URL in e {
            let v = try? u.resourceValues(forKeys: Set(keys))
            guard v?.isRegularFile == true else { continue }
            let comps = u.standardizedFileURL.resolvingSymlinksInPath().pathComponents
            guard comps.count > rootComponents.count else { continue }
            out.append((u, comps.dropFirst(rootComponents.count).joined(separator: "/"), v?.fileSize ?? 0))
        }
        return out.sorted { $0.rel < $1.rel }
    }

    // MARK: - Mode 1: merge

    struct Report {
        var copied = 0        // new files written (includes `renamed`)
        var renamed = 0       // written under a "(n)" name
        var skipped = 0       // identical file already there
        var failed = 0
        var groups = 0        // organize only
        var errors: [String] = []
        var cancelled = false
    }

    enum CoreError: LocalizedError {
        case destinationInsideSource
        case notADirectory

        var errorDescription: String? {
            switch self {
            case .destinationInsideSource: return "붙여넣을 폴더가 이동할 폴더 안에 있거나 같은 폴더입니다."
            case .notADirectory: return "폴더를 선택해 주세요."
            }
        }
    }

    static func merge(from source: URL, to dest: URL,
                      progress: (Double, String) -> Void = { _, _ in },
                      isCancelled: () -> Bool = { false }) throws -> Report {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: source.path, isDirectory: &isDir), isDir.boolValue,
              fm.fileExists(atPath: dest.path, isDirectory: &isDir), isDir.boolValue
        else { throw CoreError.notADirectory }
        guard !isInside(dest, source) else { throw CoreError.destinationInsideSource }

        // Enumerating an SD card is slow enough to look like a hang. Say so
        // before it starts, not after.
        progress(0, scanningLabel)
        let files = listFiles(source)
        return copyAll(files, into: dest, progress: progress, isCancelled: isCancelled)
    }

    // MARK: - Mode 2: organize

    /// Calibration knob: extensions treated as "the raw original to keep".
    static let rawExtensions: Set<String> = [
        "arw", "cr2", "cr3", "nef", "nrw", "raf", "dng", "orf", "rw2", "pef", "srw", "erf", "3fr", "iiq", "srf"
    ]

    static func cleanFolderURL(for source: URL) -> URL {
        source.deletingLastPathComponent()
            .appendingPathComponent(source.lastPathComponent + "_clean")
    }

    /// Top-level only — the plain reading of the request. Groups files by
    /// case-insensitive basename; a group holding a raw keeps only the raw,
    /// otherwise every file in the group is copied as-is.
    static func organize(source: URL, dest: URL,
                         progress: (Double, String) -> Void = { _, _ in },
                         isCancelled: () -> Bool = { false }) throws -> Report {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: source.path, isDirectory: &isDir), isDir.boolValue else {
            throw CoreError.notADirectory
        }
        guard !isInside(dest, source) else { throw CoreError.destinationInsideSource }
        try fm.createDirectory(at: dest, withIntermediateDirectories: true)

        progress(0, scanningLabel)
        let entries = (try? fm.contentsOfDirectory(at: source,
                                                   includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
                                                   options: [.skipsHiddenFiles])) ?? []
        var groups: [String: [URL]] = [:]
        for u in entries where (try? u.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true {
            groups[u.deletingPathExtension().lastPathComponent.lowercased(), default: []].append(u)
        }
        var picked: [(url: URL, rel: String, size: Int)] = []
        for (_, group) in groups {
            let raws = group.filter { rawExtensions.contains($0.pathExtension.lowercased()) }
            for u in (raws.isEmpty ? group : raws) {
                picked.append((u, u.lastPathComponent, fileSize(u) ?? 0))
            }
        }
        picked.sort { $0.rel < $1.rel }

        var report = copyAll(picked, into: dest, progress: progress, isCancelled: isCancelled)
        report.groups = groups.count
        return report
    }

    /// Shown while the folder is being enumerated, before any byte moves.
    static let scanningLabel = "파일 목록 확인 중…"

    private static func copyAll(_ files: [(url: URL, rel: String, size: Int)], into dest: URL,
                                progress: (Double, String) -> Void,
                                isCancelled: () -> Bool) -> Report {
        let fm = FileManager.default
        var report = Report()
        // Weight by bytes so the bar tracks real work (and the ETA derived from
        // it is honest). `max(size, 1)` keeps a folder of empty files moving.
        let totalBytes = Double(max(files.reduce(0) { $0 + max($1.size, 1) }, 1))
        var doneBytes = 0
        var lastReported = -1.0
        for f in files {
            if isCancelled() { report.cancelled = true; break }
            let p = Double(doneBytes) / totalBytes
            if p - lastReported >= 0.002 {     // ~500 updates max, not 200k
                lastReported = p
                progress(p, f.rel)
            }
            doneBytes += max(f.size, 1)
            let target = dest.appendingPathComponent(f.rel)
            do {
                try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                switch resolveDestination(source: f.url, preferred: target) {
                case .skip:
                    report.skipped += 1
                case .copy(let out):
                    try fm.copyItem(at: f.url, to: out)
                    report.copied += 1
                    if out != target { report.renamed += 1 }
                }
            } catch {
                report.failed += 1
                report.errors.append("\(f.rel) — \(error.localizedDescription)")
            }
        }
        progress(1, "")
        return report
    }

    // MARK: - Mode 3: resize

    struct ImageMeta: Equatable {
        var width: Int
        var height: Int
        var byteSize: Int
        var uti: String
    }

    static func isSupportedImage(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        guard !ext.isEmpty, !rawExtensions.contains(ext) else { return false }
        guard let t = UTType(filenameExtension: ext) else { return false }
        return t.conforms(to: .image)
    }

    /// Emoticon packs: each subfolder of each root is a pack of images. Packs and
    /// files are in Finder order ("2" before "10") across all roots; empty packs are left out.
    /// A name already used by an earlier root gets " (1)", " (2)"… so names stay
    /// unique — they key the selection, recents and the hidden list.
    static func emoticonPacks(in roots: [URL]) -> [(name: String, folder: URL, files: [URL])] {
        let fm = FileManager.default
        func children(_ u: URL) -> [URL] {
            ((try? fm.contentsOfDirectory(at: u, includingPropertiesForKeys: [.isDirectoryKey],
                                          options: .skipsHiddenFiles)) ?? [])
                .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        }
        var taken = Set<String>()
        return roots.flatMap(children)
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            .compactMap { dir in
                let files = children(dir).filter(isSupportedImage)
                guard !files.isEmpty else { return nil }
                let name = uniqueName(dir.lastPathComponent, taken: taken)
                taken.insert(name)
                return (name, dir, files)
            }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// `name`, or `name (1)`, `name (2)`… — the first not in `taken`.
    static func uniqueName(_ name: String, taken: Set<String>) -> String {
        guard taken.contains(name) else { return name }
        var n = 1
        while taken.contains("\(name) (\(n))") { n += 1 }
        return "\(name) (\(n))"
    }

    /// Key for recents, use counts and the hidden list. Not the absolute path:
    /// the bundled packs move with the app.
    static func emoticonID(pack: String, file: URL) -> String { "\(pack)/\(file.lastPathComponent)" }

    enum EmoticonSort: String, CaseIterable { case name, date, uses }

    /// Stable sort: `.name` keeps the given (Finder) order, `.date` is newest
    /// first and `.uses` most-used first, ties keeping the given order.
    static func sorted<T>(_ items: [T], by sort: EmoticonSort,
                          date: (T) -> Date, uses: (T) -> Int) -> [T] {
        let indexed = Array(items.enumerated())
        switch sort {
        case .name: return items
        case .date: return indexed.sorted { (date($0.element), -$0.offset) > (date($1.element), -$1.offset) }.map(\.element)
        case .uses: return indexed.sorted { (uses($0.element), -$0.offset) > (uses($1.element), -$1.offset) }.map(\.element)
        }
    }

    static func creationDate(_ url: URL) -> Date {
        (try? url.resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? .distantPast
    }

    /// Most recent first, no duplicates, at most `cap`.
    static func pushRecent(_ list: [String], _ id: String, cap: Int = 48) -> [String] {
        Array(([id] + list.filter { $0 != id }).prefix(cap))
    }

    /// Every word of `query` appears in one of `fields`, ignoring case and
    /// spaces (OCR spaces Korean unevenly). NFC on both sides: file names from
    /// disk come decomposed, typed text composed.
    static func emoticonMatches(_ query: String, _ fields: [String]) -> Bool {
        func norm(_ s: String) -> String { s.precomposedStringWithCanonicalMapping.lowercased() }
        let words = norm(query).split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty else { return true }
        let hay = fields.map { norm($0).filter { !$0.isWhitespace } }
        return words.allSatisfy { w in hay.contains { $0.contains(w) } }
    }

    /// Tags of `ids` with `add` put on (after the ones already there) and
    /// `remove` taken off; an emoticon left with no tags drops out of the map.
    static func editTags(_ all: [String: [String]], ids: Set<String>,
                         add: [String] = [], remove: [String] = []) -> [String: [String]] {
        var out = all
        for id in ids {
            let cur = all[id] ?? []
            let next = (cur + add.filter { !cur.contains($0) }).filter { !remove.contains($0) }
            out[id] = next.isEmpty ? nil : next
        }
        return out
    }

    /// "슬픔, #우울 ,슬픔" → ["슬픔", "우울"]: comma-separated, "#" and spaces
    /// trimmed, composed Hangul, no empties or repeats.
    static func parseTags(_ text: String) -> [String] {
        var seen = Set<String>()
        return text.precomposedStringWithCanonicalMapping.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "#"))) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    /// Text drawn in the image, Korean and English, for searching. Animations
    /// often start blank, so their middle frame is read too.
    static func recognizedText(_ url: URL) -> String {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return "" }
        var seen = Set<String>()
        return Set([0, CGImageSourceGetCount(src) / 2]).sorted()
            .compactMap { CGImageSourceCreateImageAtIndex(src, $0, nil) }
            .flatMap(recognizedLines).filter { seen.insert($0).inserted }.joined(separator: " ")
    }

    /// Drawn on white and at least 512 px first: arca.live emoticons are small
    /// and transparent, and Vision reads transparent as black.
    private static func recognizedLines(_ img: CGImage) -> [String] {
        let k = max(1, 512 / Double(max(img.width, img.height)))
        let w = Int(Double(img.width) * k), h = Int(Double(img.height) * k)
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return [] }
        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.interpolationQuality = .high
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let flat = ctx.makeImage() else { return [] }
        let req = VNRecognizeTextRequest()
        req.recognitionLevel = .accurate
        req.recognitionLanguages = ["ko-KR", "en-US"]
        try? VNImageRequestHandler(cgImage: flat).perform([req])
        return (req.results ?? []).compactMap { $0.topCandidates(1).first?.string }
    }

    // MARK: - Arcacon import (arca.live)

    /// `arca.live/e/<number>` in any form a user might paste → canonical page URL.
    static func arcaconPage(_ raw: String) -> URL? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if !s.contains("://") { s = "https://" + s }
        guard let c = URLComponents(string: s), c.scheme == "https" || c.scheme == "http",
              c.host == "arca.live" || c.host == "www.arca.live" else { return nil }
        let parts = c.path.split(separator: "/")
        guard parts.count == 2, parts[0] == "e", !parts[1].isEmpty, parts[1].allSatisfy(\.isASCII),
              parts[1].allSatisfy(\.isNumber) else { return nil }
        return URL(string: "https://arca.live/e/\(parts[1])")
    }

    /// Every arcacon page in pasted text (one or many, any separator), in order, no repeats.
    static func arcaconPages(_ text: String) -> [URL] {
        var seen = Set<URL>()
        return text.split(whereSeparator: { $0.isWhitespace || $0 == "," })
            .compactMap { arcaconPage(String($0)) }
            .filter { seen.insert($0).inserted }
    }

    static let arcaconFileExtensions: Set<String> = ["png", "jpg", "jpeg", "gif", "webp", "mp4", "webm"]

    /// A file address scraped from the page: only https, only image/video extensions.
    static func arcaconFile(_ raw: String) -> URL? {
        guard let u = URL(string: raw), u.scheme == "https", u.host != nil,
              arcaconFileExtensions.contains(u.pathExtension.lowercased()) else { return nil }
        return u
    }

    /// A title as a folder name that also works on Windows (packs travel as zips):
    /// no `/ \ : * ? " < > |` or control characters, no leading dot, no trailing
    /// dot, not a reserved device name, composed (NFC) Hangul, not empty.
    static func packName(_ title: String, fallback: String) -> String {
        let bad = CharacterSet(charactersIn: "/\\:*?\"<>|").union(.controlCharacters)
        var s = String(String.UnicodeScalarView(title.precomposedStringWithCanonicalMapping.unicodeScalars
            .map { bad.contains($0) ? " " : $0 })).trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasPrefix(".") { s.removeFirst() }
        s = String(s.prefix(80))
        while s.hasSuffix(".") || s.hasSuffix(" ") { s.removeLast() }
        s = s.trimmingCharacters(in: .whitespacesAndNewlines)
        let device = s.split(separator: ".").first.map { $0.trimmingCharacters(in: .whitespaces).uppercased() } ?? ""
        let reserved = ["CON", "PRN", "AUX", "NUL"] + (1...9).flatMap { ["COM\($0)", "LPT\($0)"] }
        return s.isEmpty || reserved.contains(device) ? fallback : s
    }

    // MARK: - Emoticon zips
    //
    // For people without an arca.live account: packs go out as `<pack>/<file>`
    // zips and come back in from any zip of images. ditto ships with macOS.

    enum ZipError: LocalizedError {
        case noImages, ditto(String)
        var errorDescription: String? {
            switch self {
            case .noImages: return "ZIP 안에 이모티콘 이미지가 없습니다."
            case .ditto(let s): return "ZIP을 처리하지 못했습니다. \(s)"
            }
        }
    }

    /// What an unzipped folder holds: every folder with images directly in it is
    /// a pack named after that folder; loose images at the top are one pack named
    /// `rootName`. Only regular files that really are images (no symlinks,
    /// nothing hidden, no `__MACOSX`). Packs by name, files in Finder order.
    static func zipPacks(in dir: URL, rootName: String) -> [(name: String, files: [URL])] {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey]
        guard let e = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: Array(keys),
                                                     options: .skipsHiddenFiles) else { return [] }
        let base = dir.standardizedFileURL.resolvingSymlinksInPath().path
        var groups: [String: [URL]] = [:]
        for case let u as URL in e {
            if u.lastPathComponent == "__MACOSX" { e.skipDescendants(); continue }
            guard let v = try? u.resourceValues(forKeys: keys), v.isRegularFile == true, v.isSymbolicLink != true,
                  isSupportedImage(u), CGImageSourceCreateWithURL(u as CFURL, nil).flatMap(CGImageSourceGetType) != nil
            else { continue }
            groups[u.deletingLastPathComponent().resolvingSymlinksInPath().path, default: []].append(u)
        }
        func finder(_ a: String, _ b: String) -> Bool { a.localizedStandardCompare(b) == .orderedAscending }
        return groups.map { parent, files in
            (parent == base ? rootName : URL(fileURLWithPath: parent).lastPathComponent,
             files.sorted { finder($0.lastPathComponent, $1.lastPathComponent) })
        }
        .sorted { finder($0.name, $1.name) }
    }

    /// Unzips into a fresh temp folder, then copies each pack into `root` under a
    /// name not in `taken` (nor already in `root`). Nothing in `root` is
    /// overwritten; a pack is staged whole before it's copied in.
    /// Memo and tags of one emoticon, as they travel in a zip's `zipMetaFile`
    /// keyed "<pack folder>/<file>".
    struct EmoticonMeta: Codable, Equatable {
        var note: String?
        var tags: [String]?
    }
    static let zipMetaFile = "memo-tags.json"

    /// Also hands back each pack's memo and tags (from the zip's `zipMetaFile`,
    /// if any) keyed by the emoticon's new ID, ready for the store.
    static func importEmoticonZip(_ zip: URL, into root: URL, taken: Set<String>) throws
        -> [(name: String, count: Int, meta: [String: EmoticonMeta])] {
        let fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent("MediaDesk-zip/\(UUID().uuidString)")
        let unpacked = work.appendingPathComponent("in")
        try fm.createDirectory(at: unpacked, withIntermediateDirectories: true)
        try ditto(["-x", "-k", zip.path, unpacked.path])
        // From someone else's zip: unreadable means none, and tags are re-cleaned.
        let meta = ((try? Data(contentsOf: unpacked.appendingPathComponent(zipMetaFile)))
            .flatMap { try? JSONDecoder().decode([String: EmoticonMeta].self, from: $0) } ?? [:])
            .mapValues { EmoticonMeta(note: $0.note, tags: $0.tags.map { parseTags($0.joined(separator: ",")) }) }
        let packs = zipPacks(in: unpacked, rootName: zip.deletingPathExtension().lastPathComponent)
        guard !packs.isEmpty else { throw ZipError.noImages }
        var taken = taken.union((try? fm.contentsOfDirectory(atPath: root.path)) ?? [])
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        var added: [(String, Int, [String: EmoticonMeta])] = []
        for p in packs {
            let base = packName(p.name, fallback: "이모티콘")
            var name = uniqueName(base, taken: taken)
            // `taken` is case-sensitive, the disk isn't: "Foo" must not land on "foo".
            while fm.fileExists(atPath: root.appendingPathComponent(name).path) {
                taken.insert(name)
                name = uniqueName(base, taken: taken)
            }
            let staged = work.appendingPathComponent("out/\(name)")
            try fm.createDirectory(at: staged, withIntermediateDirectories: true)
            for f in p.files { try fm.copyItem(at: f, to: staged.appendingPathComponent(f.lastPathComponent)) }
            try fm.copyItem(at: staged, to: root.appendingPathComponent(name))
            taken.insert(name)
            var m: [String: EmoticonMeta] = [:]
            for f in p.files {
                if let x = meta["\(p.name)/\(f.lastPathComponent)"] { m[emoticonID(pack: name, file: f)] = x }
            }
            added.append((name, p.files.count, m))
        }
        return added
    }

    /// `<pack>/<file>` for each pack into `out`, only the files given (so hidden
    /// ones stay out), plus `zipMetaFile` for files that have a memo or tags.
    /// Writes over `out`: the save panel already asked.
    static func exportEmoticonZip(_ packs: [(name: String, files: [URL])], meta: [URL: EmoticonMeta] = [:],
                                  to out: URL) throws {
        var written: [String: EmoticonMeta] = [:]
        let fm = FileManager.default
        let stage = fm.temporaryDirectory.appendingPathComponent("MediaDesk-zip/\(UUID().uuidString)")
        var used = Set<String>()
        for p in packs where !p.files.isEmpty {
            // Two names can clean up to the same folder ("a:b", "a b", or "A" and "a"); keep them apart.
            let base = packName(p.name, fallback: "이모티콘")
            var name = uniqueName(base, taken: used)
            while fm.fileExists(atPath: stage.appendingPathComponent(name).path) {
                used.insert(name)
                name = uniqueName(base, taken: used)
            }
            used.insert(name)
            let dir = stage.appendingPathComponent(name)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            for f in p.files {
                try fm.copyItem(at: f, to: dir.appendingPathComponent(f.lastPathComponent))
                written["\(name)/\(f.lastPathComponent)"] = meta[f]
            }
        }
        guard fm.fileExists(atPath: stage.path) else { throw ZipError.noImages }
        if !written.isEmpty {
            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            try enc.encode(written).write(to: stage.appendingPathComponent(zipMetaFile), options: .withoutOverwriting)
        }
        // No resource forks / xattrs: a Windows unzip would show them as junk `._` files.
        try ditto(["-c", "-k", "--norsrc", "--noextattr", "--noacl", "--noqtn", stage.path, out.path])
    }

    private static func ditto(_ args: [String]) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        p.arguments = args
        let err = Pipe()
        p.standardError = err
        p.standardOutput = FileHandle.nullDevice
        try p.run()
        let msg = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        guard p.terminationStatus == 0 else {
            throw ZipError.ditto(msg.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    /// The image shrunk so its long side is `maxSide`, every frame of a GIF kept
    /// (with its delays and loop count) so it stays animated. Nil when it is
    /// already that small or can't be read — the caller uses the original.
    static func shrunkEmoticon(_ url: URL, maxSide: Int) -> Encoded? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let type = CGImageSourceGetType(src),
              let size = dimensions((CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]) ?? [:]),
              max(size.0, size.1) > maxSide else { return nil }
        let count = CGImageSourceGetCount(src)
        let out = NSMutableData()
        // PNG, not outputUTI's JPEG, for unwritable types: arca.live WebP emoticons have transparency.
        let writable = (CGImageDestinationCopyTypeIdentifiers() as? [String]) ?? []
        let uti = writable.contains(type as String) ? type as String : UTType.png.identifier
        guard let dest = CGImageDestinationCreateWithData(out, uti as CFString, count, nil) else { return nil }
        let gif = kCGImagePropertyGIFDictionary
        var img: CGImage?
        // Only loop count and delays: the source's canvas size would be wrong now.
        func gifProps(_ p: CFDictionary?, _ keys: [CFString]) -> CFDictionary? {
            guard let d = (p as? [CFString: Any])?[gif] as? [CFString: Any] else { return nil }
            return [gif: d.filter { keys.contains($0.key) }] as CFDictionary
        }
        if let loop = gifProps(CGImageSourceCopyProperties(src, nil), [kCGImagePropertyGIFLoopCount]) {
            CGImageDestinationSetProperties(dest, loop)
        }
        for i in 0..<count {
            guard let frame = CGImageSourceCreateThumbnailAtIndex(src, i, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxSide
            ] as CFDictionary) else { return nil }
            let small = resized(frame, longSide: maxSide)
            img = small
            CGImageDestinationAddImage(dest, small, gifProps(CGImageSourceCopyPropertiesAtIndex(src, i, nil),
                [kCGImagePropertyGIFDelayTime, kCGImagePropertyGIFUnclampedDelayTime]))
        }
        guard let img, CGImageDestinationFinalize(dest) else { return nil }
        return Encoded(data: out as Data, width: img.width, height: img.height, uti: uti)
    }

    /// Pixel size as a viewer will show it — EXIF orientation applied, so a
    /// portrait shot from a 6000×4000 sensor reads 4000×6000.
    private static func dimensions(_ p: [CFString: Any]) -> (Int, Int)? {
        var w = p[kCGImagePropertyPixelWidth] as? Int ?? 0
        var h = p[kCGImagePropertyPixelHeight] as? Int ?? 0
        if let o = p[kCGImagePropertyOrientation] as? Int, o >= 5 { swap(&w, &h) }
        return w > 0 && h > 0 ? (w, h) : nil
    }

    static func dimensions(ofImageData data: Data) -> (Int, Int)? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
        else { return nil }
        return dimensions(p)
    }

    static func meta(of url: URL) -> ImageMeta? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let (w, h) = dimensions(p)
        else { return nil }
        return ImageMeta(width: w, height: h,
                         byteSize: fileSize(url) ?? 0,
                         uti: (CGImageSourceGetType(src) as String?) ?? UTType.jpeg.identifier)
    }

    /// Decodes straight to the requested size — never decodes full-res first.
    static func thumbnail(_ url: URL, maxPixel: Int) -> CGImage? {
        CGImageSourceCreateWithURL(url as CFURL, nil).flatMap { thumbnail($0, maxPixel: maxPixel) }
    }

    /// Same, from bytes already in memory (a pasted screenshot).
    static func thumbnail(data: Data, maxPixel: Int) -> CGImage? {
        CGImageSourceCreateWithData(data as CFData, nil).flatMap { thumbnail($0, maxPixel: maxPixel) }
    }

    private static func thumbnail(_ src: CGImageSource, maxPixel: Int) -> CGImage? {
        CGImageSourceCreateThumbnailAtIndex(src, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, maxPixel)
        ] as CFDictionary)
    }

    /// Keeps the source format when ImageIO can write it, otherwise JPEG.
    static func outputUTI(for uti: String) -> String {
        let writable = (CGImageDestinationCopyTypeIdentifiers() as? [String]) ?? []
        return writable.contains(uti) ? uti : UTType.jpeg.identifier
    }

    struct Encoded {
        var data: Data
        var width: Int
        var height: Int
        var uti: String
        var byteSize: Int { data.count }
    }

    static func isLossy(_ uti: String) -> Bool {
        guard let t = UTType(uti) else { return false }
        return t.conforms(to: .jpeg) || t.conforms(to: .heic) || t.conforms(to: .heif) || t.conforms(to: .webP)
    }

    private static func write(_ image: CGImage, uti: String, quality: Double) -> Encoded? {
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, uti as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        let data = out as Data
        // Read the size back out of the bytes we just wrote, never from the
        // input image. If an encoder ever clamps or resamples, the number the
        // UI shows is still the number in the file.
        let d = dimensions(ofImageData: data) ?? (image.width, image.height)
        return Encoded(data: data, width: d.0, height: d.1, uti: uti)
    }

    /// ImageIO's thumbnail path is a request, not a contract — it can hand back
    /// a smaller image than asked for. Redraw when it does, so "75%" is 75%.
    private static func resized(_ img: CGImage, longSide: Int) -> CGImage {
        let long = max(img.width, img.height)
        guard long != longSide, long > 0 else { return img }
        let s = Double(longSide) / Double(long)
        let w = max(1, Int((Double(img.width) * s).rounded()))
        let h = max(1, Int((Double(img.height) * s).rounded()))
        let space = (img.colorSpace?.model == .rgb ? img.colorSpace : nil)
            ?? CGColorSpace(name: CGColorSpace.sRGB)!
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return img }
        ctx.interpolationQuality = .high
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage() ?? img
    }

    static func encode(_ url: URL, scale: Double, quality: Double = 0.9) -> Encoded? {
        guard let m = meta(of: url) else { return nil }
        let target = max(1, Int((Double(max(m.width, m.height)) * min(max(scale, 0.001), 1)).rounded()))
        guard let raw = thumbnail(url, maxPixel: target) else { return nil }
        let img = resized(raw, longSide: target)
        let uti = outputUTI(for: m.uti)
        guard var best = write(img, uti: uti, quality: quality) else { return nil }

        // Downscaling must never produce a bigger file. A source compressed
        // harder than our default quality comes back larger at the same pixel
        // count, so walk quality down until it doesn't — and no further, so a
        // well-compressed source keeps its quality. Lossy formats only; PNG
        // ignores the quality key.
        guard scale < 1, m.byteSize > 0, isLossy(uti) else { return best }
        var q = quality
        while best.byteSize > m.byteSize, q > 0.3 {
            q -= 0.1
            guard let next = write(img, uti: uti, quality: q) else { break }
            best = next
        }
        return best
    }

    /// Binary-searches scale to land at or under `targetBytes`.
    /// Already small enough → returns the original bytes untouched (scale 1).
    static func fitToBytes(_ url: URL, targetBytes: Int, quality: Double = 0.9,
                           isCancelled: () -> Bool = { false }) -> Encoded? {
        guard let m = meta(of: url) else { return nil }
        if m.byteSize <= targetBytes, let d = try? Data(contentsOf: url) {
            return Encoded(data: d, width: m.width, height: m.height, uti: m.uti)
        }
        if let full = encode(url, scale: 1, quality: quality), full.byteSize <= targetBytes { return full }

        var lo = 0.02, hi = 1.0
        var best: Encoded?
        for _ in 0..<8 {
            if isCancelled() { return best }
            let mid = (lo + hi) / 2
            guard let e = encode(url, scale: mid, quality: quality) else { break }
            if e.byteSize <= targetBytes { best = e; lo = mid } else { hi = mid }
        }
        return best ?? encode(url, scale: 0.02, quality: quality)
    }

    /// A universally readable clipboard flavour. HEIC and WebP are barely
    /// readable by anything when they are the *only* thing on the pasteboard,
    /// which is what made "이미지 복사" silently do nothing for some sources.
    /// Also bakes in EXIF orientation, so a pass-through original can't paste
    /// sideways.
    static func pngData(_ data: Data) -> Data? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let (w, h) = dimensions(p),
              let img = CGImageSourceCreateThumbnailAtIndex(src, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: max(w, h)
              ] as CFDictionary)
        else { return nil }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(dest, img, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }

    // MARK: - Clipboard text → file URL
    //
    // Screenshot tools (clipaste) put a bare path on the pasteboard as text,
    // e.g. "/Users/me/.cache/clipaste/shot-mst4296l.png".

    static func normalizeToFileURL(_ raw: String) -> URL? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.count >= 2, let f = s.first, let l = s.last, (f == "\"" && l == "\"") || (f == "'" && l == "'") {
            s = String(s.dropFirst().dropLast())
        }
        if s.hasPrefix("file://") {
            guard let u = URL(string: s) else { return nil }
            s = u.path                      // URL already percent-decodes
        }
        s = (s as NSString).expandingTildeInPath
        guard s.hasPrefix("/"), FileManager.default.fileExists(atPath: s) else { return nil }
        return URL(fileURLWithPath: s)
    }

    // MARK: - Formatting

    /// Decimal MB, matching what Finder shows.
    static func formatBytes(_ n: Int) -> String {
        let f = ByteCountFormatter()
        f.countStyle = .file
        f.allowedUnits = [.useKB, .useMB, .useGB]
        return f.string(fromByteCount: Int64(n))
    }

    static func formatETA(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "" }
        let s = Int(seconds.rounded())
        if s < 60 { return "약 \(max(s, 1))초 남음" }
        if s < 3600 { return "약 \(s / 60)분 남음" }
        return "약 \(s / 3600)시간 \((s % 3600) / 60)분 남음"
    }

    // MARK: - Mode 4: edit
    //
    // Pure geometry + pixel math ported from the web editor (Craft374/simple_edit,
    // src/lib/editor.ts). Everything below stays on Foundation/CoreGraphics so the
    // `--test` CLI keeps compiling this file alone. All rects/points are in
    // y-down image space (canvas convention) — the one y-flip lives at the
    // CGContext boundary in EditView.

    /// Editing performance ceiling: per-pixel work is bounded to this long side.
    static let maxEditDimension = 4096
    /// A crop box can't be dragged smaller than this on either axis.
    static let minCropSize = 24

    enum CropHandle: String, CaseIterable {
        case move, n, ne, e, se, s, sw, w, nw
    }

    static func normalizedRect(_ a: CGPoint, _ b: CGPoint) -> CGRect {
        CGRect(x: min(a.x, b.x), y: min(a.y, b.y),
               width: abs(b.x - a.x), height: abs(b.y - a.y))
    }

    /// Which part of the crop box a point grabs: one of the 8 handles, `.move`
    /// for the interior, or nil outside. `hitSize` is the handle square's full
    /// side, in image pixels.
    static func cropHandle(at p: CGPoint, rect: CGRect, hitSize: CGFloat) -> CropHandle? {
        let half = hitSize / 2
        let anchors: [(CropHandle, CGPoint)] = [
            (.nw, CGPoint(x: rect.minX, y: rect.minY)),
            (.n,  CGPoint(x: rect.midX, y: rect.minY)),
            (.ne, CGPoint(x: rect.maxX, y: rect.minY)),
            (.e,  CGPoint(x: rect.maxX, y: rect.midY)),
            (.se, CGPoint(x: rect.maxX, y: rect.maxY)),
            (.s,  CGPoint(x: rect.midX, y: rect.maxY)),
            (.sw, CGPoint(x: rect.minX, y: rect.maxY)),
            (.w,  CGPoint(x: rect.minX, y: rect.midY)),
        ]
        for (h, pt) in anchors where abs(p.x - pt.x) <= half && abs(p.y - pt.y) <= half {
            return h
        }
        return rect.contains(p) ? .move : nil
    }

    /// Port of `updateCropRect(..., allowOutside: true)`. Handles may drag the box
    /// past the image edges to *grow* the canvas; only the min size and the
    /// 4096px ceiling constrain it. `handle == nil` draws a fresh box from
    /// `start`→`current`.
    ///
    /// `snap` (image px, 0 = off): a dragged edge landing within this distance of
    /// an image border (0 or `bounds`) sticks exactly to it — so you can hold one
    /// pair of sides flush while stretching the other. `aspect` (width / height,
    /// nil = free): locks the box to that ratio, the dragged axis driving the
    /// other; edge handles grow the other axis from the box centre, corner
    /// handles from the stationary corner.
    static func resizeCrop(handle: CropHandle?, startRect: CGRect,
                           start: CGPoint, current: CGPoint,
                           bounds: CGSize, snap: CGFloat = 0,
                           aspect: CGFloat? = nil) -> CGRect {
        let minW = min(CGFloat(minCropSize), bounds.width)
        let minH = min(CGFloat(minCropSize), bounds.height)
        let maxD = CGFloat(maxEditDimension)
        let dx = current.x - start.x, dy = current.y - start.y
        func stickX(_ v: CGFloat) -> CGFloat {
            abs(v) <= snap ? 0 : (abs(v - bounds.width) <= snap ? bounds.width : v)
        }
        func stickY(_ v: CGFloat) -> CGFloat {
            abs(v) <= snap ? 0 : (abs(v - bounds.height) <= snap ? bounds.height : v)
        }

        guard let handle else {
            let x0 = stickX(min(start.x, current.x)), x1 = stickX(max(start.x, current.x))
            let y0 = stickY(min(start.y, current.y)), y1 = stickY(max(start.y, current.y))
            var w = (x1 - x0).clamped(minW, maxD)
            var h = (y1 - y0).clamped(minH, maxD)
            if let aspect, aspect > 0 { h = (w / aspect).clamped(minH, maxD); w = h * aspect }
            return CGRect(x: current.x >= start.x ? x0 : x1 - w,
                          y: current.y >= start.y ? y0 : y1 - h, width: w, height: h)
        }
        if handle == .move {
            var x = startRect.minX + dx, y = startRect.minY + dy
            x = stickX(x); x = stickX(x + startRect.width) - startRect.width
            y = stickY(y); y = stickY(y + startRect.height) - startRect.height
            return CGRect(x: x, y: y, width: startRect.width, height: startRect.height)
        }
        var left = startRect.minX, top = startRect.minY
        var right = startRect.maxX, bottom = startRect.maxY
        let name = handle.rawValue
        // Snap the raw drag position first, THEN clamp — snapping after the clamp
        // could push an edge back past the min-size / 4096px limit.
        if name.contains("w") { left = stickX(startRect.minX + dx).clamped(right - maxD, right - minW) }
        if name.contains("e") { right = stickX(startRect.maxX + dx).clamped(left + minW, left + maxD) }
        if name.contains("n") { top = stickY(startRect.minY + dy).clamped(bottom - maxD, bottom - minH) }
        if name.contains("s") { bottom = stickY(startRect.maxY + dy).clamped(top + minH, top + maxD) }

        if let aspect, aspect > 0 {
            let horiz = name.contains("e") || name.contains("w")
            let vert = name.contains("n") || name.contains("s")
            if horiz && !vert {
                let cy = (top + bottom) / 2, nh = ((right - left) / aspect).clamped(minH, maxD)
                top = cy - nh / 2; bottom = cy + nh / 2
            } else if vert && !horiz {
                let cx = (left + right) / 2, nw = ((bottom - top) * aspect).clamped(minW, maxD)
                left = cx - nw / 2; right = cx + nw / 2
            } else {
                let nh = ((right - left) / aspect).clamped(minH, maxD)
                if name.contains("n") { top = bottom - nh } else { bottom = top + nh }
            }
        }
        return CGRect(x: left, y: top, width: right - left, height: bottom - top)
    }

    /// History timeline: drop any redo entries after `index`, append `entry`, and
    /// cap to `limit` by dropping the oldest. Returns the new list and cursor.
    static func appendHistory<T>(_ entries: [T], index: Int, _ entry: T,
                                 limit: Int) -> (entries: [T], index: Int) {
        let kept = index >= 0 ? Array(entries.prefix(index + 1)) : []
        let next = Array((kept + [entry]).suffix(max(1, limit)))
        return (next, next.count - 1)
    }

    /// Pixelates a capsule (thick segment `from`→`to`, radius = `brush`/2) in
    /// place: each `block`×`block` cell is flattened to its alpha-weighted mean
    /// colour, but only pixels inside the capsule are written. `source` supplies
    /// the pixels to average (defaults to `pixels`) — pass the composite so a
    /// layer mosaic reads through to what's visible, like the web editor.
    /// Buffers are RGBA8, y-down, `bytesPerRow` bytes per row.
    /// ponytail: O(capsule bbox) on the main actor; fine to Core.maxEditDimension
    /// (4096px). Tile onto a worker if that stops being enough.
    static func mosaicStroke(_ pixels: UnsafeMutableRawPointer,
                             width: Int, height: Int, bytesPerRow: Int,
                             from: CGPoint, to: CGPoint,
                             brush: CGFloat, block: Int,
                             source: UnsafeRawPointer? = nil) {
        let blockSize = max(2, block)
        let radius = brush / 2
        let step = CGFloat(blockSize)
        let left = max(0, Int(((min(from.x, to.x) - radius) / step).rounded(.down)) * blockSize)
        let top = max(0, Int(((min(from.y, to.y) - radius) / step).rounded(.down)) * blockSize)
        let right = min(width, Int(((max(from.x, to.x) + radius) / step).rounded(.up)) * blockSize)
        let bottom = min(height, Int(((max(from.y, to.y) + radius) / step).rounded(.up)) * blockSize)
        guard right > left, bottom > top else { return }

        let dst = pixels.assumingMemoryBound(to: UInt8.self)
        let src = (source ?? UnsafeRawPointer(pixels)).assumingMemoryBound(to: UInt8.self)
        let segX = to.x - from.x, segY = to.y - from.y
        let segLenSq = segX * segX + segY * segY
        let radiusSq = radius * radius

        var blockY = top
        while blockY < bottom {
            var blockX = left
            while blockX < right {
                let bRight = min(blockX + blockSize, right)
                let bBottom = min(blockY + blockSize, bottom)
                var r = 0.0, g = 0.0, b = 0.0, a = 0.0, count = 0.0
                for y in blockY..<bBottom {
                    let row = y * bytesPerRow
                    for x in blockX..<bRight {
                        let i = row + x * 4
                        let pa = Double(src[i + 3])
                        r += Double(src[i]) * pa
                        g += Double(src[i + 1]) * pa
                        b += Double(src[i + 2]) * pa
                        a += pa
                        count += 1
                    }
                }
                let avgR = a != 0 ? (r / a).rounded() : 0
                let avgG = a != 0 ? (g / a).rounded() : 0
                let avgB = a != 0 ? (b / a).rounded() : 0
                let avgA = count != 0 ? (a / count).rounded() : 0
                for y in blockY..<bBottom {
                    let row = y * bytesPerRow
                    for x in blockX..<bRight {
                        let px = CGFloat(x) + 0.5, py = CGFloat(y) + 0.5
                        let progress = segLenSq != 0
                            ? (((px - from.x) * segX + (py - from.y) * segY) / segLenSq).clamped(0, 1)
                            : 0
                        let nx = from.x + segX * progress
                        let ny = from.y + segY * progress
                        if (px - nx) * (px - nx) + (py - ny) * (py - ny) > radiusSq { continue }
                        let i = row + x * 4
                        dst[i]     = UInt8(max(0, min(255, avgR)))
                        dst[i + 1] = UInt8(max(0, min(255, avgG)))
                        dst[i + 2] = UInt8(max(0, min(255, avgB)))
                        dst[i + 3] = UInt8(max(0, min(255, avgA)))
                    }
                }
                blockX += blockSize
            }
            blockY += blockSize
        }
    }

    // MARK: Metadata (native ImageIO, read + write-back)

    struct MetaField: Equatable, Identifiable {
        var key: String       // stable identifier, matches metaFieldSpecs
        var label: String     // Korean display label
        var value: String
        var id: String { key }
    }

    /// The fields that round-trip through ImageIO in both PNG and JPEG output.
    /// ceiling: ImageIO's PNG text chunks are a fixed keyword set, so the
    /// arbitrary keywords the web editor allowed (iTXt) can't be written — this
    /// curated list covers the common ones. `png`/`tiff`/`exif` are the CFString
    /// keys inside each dictionary; nil = not representable in that container.
    static let metaFieldSpecs: [(key: String, label: String,
                                 png: CFString?, tiff: CFString?, exif: CFString?)] = [
        ("Title",            "제목",       kCGImagePropertyPNGTitle,       kCGImagePropertyTIFFImageDescription, nil),
        ("Author",           "작성자",     kCGImagePropertyPNGAuthor,      kCGImagePropertyTIFFArtist,           nil),
        ("Description",      "설명",       kCGImagePropertyPNGDescription, nil,                                  nil),
        ("Copyright",        "저작권",     kCGImagePropertyPNGCopyright,   kCGImagePropertyTIFFCopyright,        nil),
        ("Software",         "소프트웨어",  kCGImagePropertyPNGSoftware,    kCGImagePropertyTIFFSoftware,         nil),
        ("Make",             "제조사",     nil,                            kCGImagePropertyTIFFMake,             nil),
        ("Model",            "모델",       nil,                            kCGImagePropertyTIFFModel,            nil),
        ("DateTime",         "수정 날짜",   nil,                            kCGImagePropertyTIFFDateTime,         nil),
        ("DateTimeOriginal", "촬영 날짜",   nil,                            nil,             kCGImagePropertyExifDateTimeOriginal),
        ("UserComment",      "코멘트",     kCGImagePropertyPNGComment,     nil,             kCGImagePropertyExifUserComment),
    ]

    /// Keys from `metaFieldSpecs` that PNG output can actually store (the editor
    /// only shows these; EXIF-only fields are dropped on save).
    static let pngTextKeys: Set<String> = Set(metaFieldSpecs.filter { $0.png != nil }.map(\.key))

    /// Reads the curated fields from image bytes. Always returns one entry per
    /// spec (empty value when absent) so the editor can show every slot.
    static func readMetadata(_ data: Data) -> [MetaField] {
        let props = CGImageSourceCreateWithData(data as CFData, nil)
            .flatMap { CGImageSourceCopyPropertiesAtIndex($0, 0, nil) as? [CFString: Any] } ?? [:]
        let png  = props[kCGImagePropertyPNGDictionary]  as? [CFString: Any] ?? [:]
        let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
        let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
        return metaFieldSpecs.map { spec in
            let raw = spec.png.flatMap { png[$0] }
                ?? spec.tiff.flatMap { tiff[$0] }
                ?? spec.exif.flatMap { exif[$0] }
            let value: String
            switch raw {
            case let s as String: value = s
            case let n as NSNumber: value = n.stringValue
            default: value = ""
            }
            return MetaField(key: spec.key, label: spec.label, value: value)
        }
    }

    /// Re-encodes `image` as PNG (`wantPNG`) or JPEG carrying exactly the
    /// non-empty `fields` — anything not listed is dropped, which is the point
    /// for screenshots. nil on encoder failure.
    static func encodeWithMetadata(_ image: CGImage, wantPNG: Bool, quality: Double = 0.92,
                                   fields: [MetaField]) -> Data? {
        let uti = (wantPNG ? UTType.png : UTType.jpeg).identifier
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, uti as CFString, 1, nil) else { return nil }

        var png: [CFString: Any] = [:], tiff: [CFString: Any] = [:], exif: [CFString: Any] = [:]
        for field in fields {
            let v = field.value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !v.isEmpty, let spec = metaFieldSpecs.first(where: { $0.key == field.key }) else { continue }
            if wantPNG {
                if let k = spec.png { png[k] = v }
            } else {
                if let k = spec.tiff { tiff[k] = v }
                if let k = spec.exif { exif[k] = v }
            }
        }
        var props: [CFString: Any] = [:]
        if !wantPNG { props[kCGImageDestinationLossyCompressionQuality] = quality }
        if !png.isEmpty  { props[kCGImagePropertyPNGDictionary]  = png }
        if !tiff.isEmpty { props[kCGImagePropertyTIFFDictionary] = tiff }
        if !exif.isEmpty { props[kCGImagePropertyExifDictionary] = exif }

        CGImageDestinationAddImage(dest, image, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }

    /// The edit tab's "용량 줄이기": PNG untouched if it already fits; otherwise
    /// binary-search scale like `fitToBytes`, as JPEG when opaque and as PNG when
    /// any pixel is transparent (JPEG would turn erased areas black).
    static func fitImageToBytes(_ image: CGImage, targetBytes: Int, fields: [MetaField]) -> Encoded? {
        func enc(_ scale: Double, png: Bool) -> Encoded? {
            let long = max(1, Int((Double(max(image.width, image.height)) * scale).rounded()))
            guard let d = encodeWithMetadata(resized(image, longSide: long), wantPNG: png, fields: fields),
                  let (w, h) = dimensions(ofImageData: d) else { return nil }
            return Encoded(data: d, width: w, height: h, uti: (png ? UTType.png : UTType.jpeg).identifier)
        }
        guard let full = enc(1, png: true) else { return nil }
        if full.byteSize <= targetBytes { return full }
        let png = hasTransparency(image)
        if !png, let j = enc(1, png: false), j.byteSize <= targetBytes { return j }

        var lo = 0.02, hi = 1.0
        var best: Encoded?
        for _ in 0..<8 {
            let mid = (lo + hi) / 2
            guard let e = enc(mid, png: png) else { break }
            if e.byteSize <= targetBytes { best = e; lo = mid } else { hi = mid }
        }
        return best ?? enc(0.02, png: png)
    }

    static func hasTransparency(_ image: CGImage) -> Bool {
        if [.none, .noneSkipLast, .noneSkipFirst].contains(image.alphaInfo) { return false }
        let w = image.width, h = image.height
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let p = ctx.data else { return true }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        let px = p.bindMemory(to: UInt8.self, capacity: w * h * 4)
        for i in stride(from: 3, to: w * h * 4, by: 4) where px[i] < 255 { return true }
        return false
    }

    // MARK: - Mode 5: video (planning only)
    //
    // Everything here is plain arithmetic on value types so `build.sh --test`
    // keeps compiling this file alone. AVFoundation lives in `Video.swift`: it
    // probes a file into `VideoSpec`, then encodes whatever `VideoPlan` this
    // solver hands back. No file ever gets deleted or overwritten by any of it.

    static func isSupportedVideo(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        guard !ext.isEmpty, let t = UTType(filenameExtension: ext) else { return false }
        // public.audio is audiovisual content too — mp3/wav belong to the 소리 tab.
        return (t.conforms(to: .movie) || t.conforms(to: .audiovisualContent)) && !t.conforms(to: .audio)
    }

    /// Source facts, filled by the AVFoundation probe. Bitrates are bits/sec.
    struct VideoSpec: Equatable {
        var duration: Double
        var width: Int
        var height: Int
        var fps: Double
        var videoBitrate: Int
        var audioBitrate: Int
        var hasAudio: Bool
        var isHEVC: Bool          // already efficient → the "efficiency" step is a no-op
    }

    /// The five knobs, in the order the request lists them by default.
    enum ReductionStep: String, CaseIterable, Identifiable, Equatable {
        case audioBitrate, efficiency, videoBitrate, resolution, fps
        var id: String { rawValue }
        var title: String {
            switch self {
            case .audioBitrate: return "오디오 비트레이트 낮추기"
            case .efficiency:   return "인코딩 효율 개선 (HEVC)"
            case .videoBitrate: return "영상 비트레이트 낮추기"
            case .resolution:   return "해상도 낮추기"
            case .fps:          return "FPS 낮추기"
            }
        }
    }

    /// A content type = which knob to sacrifice first + how far each may go.
    struct ContentPreset: Identifiable, Equatable {
        var id: String
        var title: String
        var detail: String
        var order: [ReductionStep]
        var minAudioBitrate: Int
        var minVideoBitratePerMP: Int   // bits/sec per megapixel at 30fps
        var minHeight: Int
        var minFps: Double
    }

    static let defaultReductionOrder: [ReductionStep] =
        [.audioBitrate, .efficiency, .videoBitrate, .resolution, .fps]

    static let contentPresets: [ContentPreset] = [
        ContentPreset(id: "general", title: "일반",
                      detail: "균형 있게 줄입니다",
                      order: defaultReductionOrder,
                      minAudioBitrate: 96_000, minVideoBitratePerMP: 2_000_000,
                      minHeight: 360, minFps: 24),
        ContentPreset(id: "music", title: "음악·공연",
                      detail: "오디오 품질을 최대한 지킵니다",
                      order: [.efficiency, .videoBitrate, .resolution, .fps, .audioBitrate],
                      minAudioBitrate: 192_000, minVideoBitratePerMP: 1_600_000,
                      minHeight: 360, minFps: 24),
        ContentPreset(id: "motion", title: "게임·빠른 움직임",
                      detail: "화질과 프레임을 지키고 오디오·해상도부터 줄입니다",
                      order: [.audioBitrate, .efficiency, .resolution, .videoBitrate, .fps],
                      minAudioBitrate: 96_000, minVideoBitratePerMP: 3_500_000,
                      minHeight: 480, minFps: 45),
        ContentPreset(id: "screen", title: "화면 녹화·대화",
                      detail: "해상도를 지키고 프레임·비트레이트부터 줄입니다",
                      order: [.audioBitrate, .fps, .efficiency, .videoBitrate, .resolution],
                      minAudioBitrate: 64_000, minVideoBitratePerMP: 1_200_000,
                      minHeight: 480, minFps: 15),
    ]

    struct VideoPlan: Equatable {
        var width: Int
        var height: Int
        var fps: Double
        var videoBitrate: Int
        var audioBitrate: Int
        var useHEVC: Bool
        var estimatedBytes: Int
        var stepsApplied: [ReductionStep]
        var hitFloor: Bool          // couldn't reach the target within the floors
    }

    /// Container overhead runs a couple percent; bias the estimate up so "land
    /// under the target" stays true after muxing.
    static func estimateVideoBytes(videoBitrate: Int, audioBitrate: Int, duration: Double) -> Int {
        Int((Double(max(videoBitrate, 0) + max(audioBitrate, 0)) * duration / 8) * 1.02)
    }

    private static let heightLadder = [2160, 1440, 1080, 900, 720, 540, 480, 360, 270]
    private static let fpsLadder: [Double] = [60, 50, 48, 30, 24, 20, 15]

    private static func even(_ v: Int) -> Int { max(2, v - (v % 2)) }

    /// Bitrate below which a given frame doesn't survive at all.
    private static func videoFloor(width: Int, height: Int, fps: Double, perMP: Int) -> Int {
        let mp = Double(width * height) / 1_000_000
        return max(150_000, Int(Double(perMP) * mp * (max(fps, 1) / 30)))
    }

    /// Walks `preset.order`, taking each knob only as far as it needs to go to
    /// land at or under `targetBytes`. Stops at the first order that gets there;
    /// `hitFloor` says it ran out of room.
    ///
    /// ponytail: single-pass analytic estimate. The real encoder's ABR lands
    /// within ~10%, so `Video.transcode` re-encodes via `shrinkVideoPlan`
    /// while the measured file overshoots. Good enough; a rate-control search per encode
    /// would cost minutes.
    static func planReduction(spec: VideoSpec, targetBytes: Int,
                              order: [ReductionStep]? = nil,
                              preset: ContentPreset = contentPresets[0]) -> VideoPlan {
        let steps = order ?? preset.order
        var w = spec.width, h = spec.height, fps = spec.fps
        var vb = spec.videoBitrate, ab = spec.hasAudio ? spec.audioBitrate : 0
        var hevc = spec.isHEVC
        var applied: [ReductionStep] = []

        let neededTotal = Int(Double(targetBytes) * 8 / max(spec.duration, 0.001) / 1.02)
        func est() -> Int { estimateVideoBytes(videoBitrate: vb, audioBitrate: ab, duration: spec.duration) }
        func floorVB() -> Int { videoFloor(width: w, height: h, fps: fps, perMP: preset.minVideoBitratePerMP) }
        func clampVB() { vb = max(floorVB(), min(vb, max(neededTotal - ab, 0))) }

        for step in steps where est() > targetBytes {
            switch step {
            case .audioBitrate:
                guard ab > preset.minAudioBitrate else { break }
                let next = max(preset.minAudioBitrate, min(ab, max(neededTotal - vb, 0)))
                if next < ab { ab = next; applied.append(step) }

            case .efficiency:
                guard !hevc else { break }
                hevc = true
                vb = max(Int(Double(vb) * 0.65), min(vb, max(neededTotal - ab, 0)))
                applied.append(step)

            case .videoBitrate:
                let next = clampedVB(current: vb, floor: floorVB(), needed: max(neededTotal - ab, 0))
                if next < vb { vb = next; applied.append(step) }

            case .resolution:
                var changed = false
                for cand in heightLadder where cand < h && cand >= preset.minHeight {
                    h = cand
                    w = even(Int((Double(spec.width) / Double(spec.height) * Double(h)).rounded()))
                    clampVB()
                    changed = true
                    if est() <= targetBytes { break }
                }
                if changed { applied.append(step) }

            case .fps:
                var changed = false
                for cand in fpsLadder where cand < fps && cand >= preset.minFps {
                    fps = cand
                    clampVB()
                    changed = true
                    if est() <= targetBytes { break }
                }
                if changed { applied.append(step) }
            }
        }

        return VideoPlan(width: w, height: h, fps: fps, videoBitrate: vb, audioBitrate: ab,
                         useHEVC: hevc, estimatedBytes: est(), stepsApplied: applied,
                         hitFloor: est() > targetBytes)
    }

    /// The next encode after one measured `measuredBytes` against `targetBytes`.
    /// Bitrate first; once it's below what the frame can carry, step the height
    /// and then the fps down a rung. nil = nothing left to cut. AAC is clamped
    /// to 64–320k by the encoder, so the audio actually written is what counts.
    static func shrinkVideoPlan(_ p: VideoPlan, measuredBytes: Int, targetBytes: Int) -> VideoPlan? {
        guard measuredBytes > targetBytes, measuredBytes > 0 else { return nil }
        let factor = Double(targetBytes) / Double(measuredBytes) * 0.95
        let audioNow = p.audioBitrate > 0 ? min(320_000, max(64_000, p.audioBitrate)) : 0
        let total = Double(p.videoBitrate + audioNow) * factor

        var n = p
        n.audioBitrate = audioNow > 0 ? max(64_000, Int(Double(audioNow) * factor)) : 0
        var changed = n.audioBitrate < audioNow
        let wantVB = max(100_000, Int(total) - n.audioBitrate)
        if wantVB < p.videoBitrate { n.videoBitrate = wantVB; changed = true }
        // A smaller frame at the same bitrate looks better than a starved big one.
        if wantVB < videoFloor(width: n.width, height: n.height, fps: n.fps, perMP: 600_000) {
            if let h = heightLadder.first(where: { $0 < n.height }) {
                n.width = even(Int((Double(n.width) / Double(n.height) * Double(h)).rounded()))
                n.height = h
                changed = true
            } else if let f = fpsLadder.first(where: { $0 < n.fps }) {
                n.fps = f
                changed = true
            }
        }
        guard changed else { return nil }
        n.estimatedBytes = Int(Double(measuredBytes) * Double(n.videoBitrate + n.audioBitrate)
                               / Double(max(p.videoBitrate + audioNow, 1)))
        return n
    }

    private static func clampedVB(current: Int, floor: Int, needed: Int) -> Int {
        max(floor, min(current, needed))
    }

    /// "값 직접 입력" mode: the user set every output number, we just report the
    /// size it implies. Width follows the source aspect from the chosen height.
    static func manualVideoPlan(spec: VideoSpec, height: Int, fps: Double,
                                videoBitrate: Int, audioBitrate: Int, useHEVC: Bool) -> VideoPlan {
        let h = even(max(2, height))
        let w = even(Int((Double(spec.width) / Double(spec.height) * Double(h)).rounded()))
        let ab = spec.hasAudio ? max(0, audioBitrate) : 0
        return VideoPlan(width: w, height: h, fps: max(1, fps),
                         videoBitrate: max(1, videoBitrate), audioBitrate: ab, useHEVC: useHEVC,
                         estimatedBytes: estimateVideoBytes(videoBitrate: videoBitrate,
                                                            audioBitrate: ab, duration: spec.duration),
                         stepsApplied: [], hitFloor: false)
    }

    /// Mode 2 for video: scale the frame, scale the bitrate with the pixel
    /// count, leave fps and audio alone. `scale` is a fraction of each side.
    static func scaleVideoPlan(spec: VideoSpec, width: Int, height: Int) -> VideoPlan {
        let w = even(max(2, width)), h = even(max(2, height))
        let ratio = Double(w * h) / Double(max(spec.width * spec.height, 1))
        let vb = max(150_000, Int(Double(spec.videoBitrate) * ratio))
        let ab = spec.hasAudio ? spec.audioBitrate : 0
        return VideoPlan(width: w, height: h, fps: spec.fps, videoBitrate: vb, audioBitrate: ab,
                         useHEVC: spec.isHEVC,
                         estimatedBytes: estimateVideoBytes(videoBitrate: vb, audioBitrate: ab,
                                                            duration: spec.duration),
                         stepsApplied: [], hitFloor: false)
    }

    /// Mode 3: trim keeps every encode setting, only the duration shrinks.
    static func trimVideoPlan(spec: VideoSpec, start: Double, end: Double) -> VideoPlan {
        let dur = max(0, min(end, spec.duration) - max(0, start))
        let ab = spec.hasAudio ? spec.audioBitrate : 0
        return VideoPlan(width: spec.width, height: spec.height, fps: spec.fps,
                         videoBitrate: spec.videoBitrate, audioBitrate: ab, useHEVC: spec.isHEVC,
                         estimatedBytes: estimateVideoBytes(videoBitrate: spec.videoBitrate,
                                                            audioBitrate: ab, duration: dur),
                         stepsApplied: [], hitFloor: false)
    }

    // MARK: - Mode 7: audio (planning only)
    //
    // Output is always AAC in .m4a: AVFoundation has no MP3 encoder. Audio.swift
    // does the I/O; the numbers and the cut list are decided here.

    static func isSupportedAudio(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        guard !ext.isEmpty, let t = UTType(filenameExtension: ext) else { return false }
        return t.conforms(to: .audio)
    }

    struct AudioFormat: Equatable {
        var sampleRate: Double
        var channels: Int
        var bitrate: Int
        var label: String {
            String(format: "%gkHz · ", sampleRate / 1000)
                + (channels == 1 ? "모노" : "스테레오") + " · \(bitrate / 1000)kbps"
        }
    }

    /// The best AAC-LC format at or under `bitrate`. Each rung's range is what
    /// the macOS encoder accepts for that rate/channel count — outside it the
    /// writer fails with "Cannot Encode Media". The ranges are contiguous, so
    /// a lower request never returns a higher bitrate (except below 8k).
    static func audioFormat(bitrate: Int, stereo: Bool) -> AudioFormat {
        let ladder: [(rate: Double, ch: Int, lo: Int, hi: Int)] =
            (stereo ? [(44_100, 2, 64_000, 256_000)] : [])
            + [(44_100, 1, 32_000, stereo ? 64_000 : 256_000),
               (24_000, 1, 16_000, 32_000), (16_000, 1, 12_000, 16_000), (8_000, 1, 8_000, 12_000)]
        let r = ladder.first { bitrate >= $0.lo } ?? ladder[ladder.count - 1]
        return AudioFormat(sampleRate: r.rate, channels: r.ch, bitrate: min(r.hi, max(r.lo, bitrate)))
    }

    /// Bitrate that lands `duration` seconds under `targetBytes`, leaving ~4%
    /// for the m4a container and AAC priming frames.
    static func audioFormat(targetBytes: Int, duration: Double, stereo: Bool) -> AudioFormat {
        audioFormat(bitrate: Int(Double(targetBytes) * 8 / max(duration, 0.01) * 0.96), stereo: stereo)
    }

    static func estimateAudioBytes(_ f: AudioFormat, duration: Double) -> Int {
        Int(Double(f.bitrate) * duration / 8 * 1.02) + 4_000
    }

    /// Next encode after one measured `measuredBytes`; nil once at the bottom.
    static func shrinkAudioFormat(_ f: AudioFormat, measuredBytes: Int, targetBytes: Int,
                                  stereo: Bool) -> AudioFormat? {
        guard measuredBytes > targetBytes, measuredBytes > 0 else { return nil }
        let next = audioFormat(bitrate: Int(Double(f.bitrate) * Double(targetBytes) / Double(measuredBytes) * 0.95),
                               stereo: stereo)
        return next.bitrate < f.bitrate ? next : nil
    }

    /// The selection kept (crop) or removed (cut out of the middle).
    static func keptRanges(duration: Double, start: Double, end: Double,
                           cutSelection: Bool) -> [ClosedRange<Double>] {
        let s = max(0, min(start, duration)), e = max(s, min(end, duration))
        let ranges = cutSelection ? [0...s, e...duration] : [s...e]
        return ranges.filter { $0.upperBound - $0.lowerBound >= 0.02 }
    }

    /// Runs of `levels` (peak dBFS per `window` seconds) below `threshold`
    /// lasting at least `minLength`, each shrunk by `pad` per side so the
    /// sound around a cut keeps its attack and tail.
    static func silentSpans(levels: [Float], window: Double, threshold: Float,
                            minLength: Double, pad: Double) -> [ClosedRange<Double>] {
        var spans: [ClosedRange<Double>] = []
        var runStart: Int?
        for i in 0...levels.count {
            let quiet = i < levels.count && levels[i] < threshold
            if quiet, runStart == nil { runStart = i }
            if !quiet, let s = runStart {
                runStart = nil
                let a = Double(s) * window + pad, b = Double(i) * window - pad
                if Double(i - s) * window >= minLength, b > a { spans.append(a...b) }
            }
        }
        return spans
    }

    /// `keep` minus every `cut`; slivers under 20 ms are dropped.
    static func subtract(_ keep: [ClosedRange<Double>], _ cuts: [ClosedRange<Double>]) -> [ClosedRange<Double>] {
        var out = keep
        for c in cuts {
            out = out.flatMap { r -> [ClosedRange<Double>] in
                guard c.upperBound > r.lowerBound, c.lowerBound < r.upperBound else { return [r] }
                return [r.lowerBound...max(r.lowerBound, c.lowerBound), min(r.upperBound, c.upperBound)...r.upperBound]
            }
        }
        return out.filter { $0.upperBound - $0.lowerBound >= 0.02 }
    }

    static func formatTimecode(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "0:00.0" }
        let total = Int(seconds * 10)
        let tenths = total % 10, s = (total / 10) % 60, m = total / 600
        return String(format: "%d:%02d.%d", m, s, tenths)
    }
}

private extension Comparable {
    func clamped(_ lo: Self, _ hi: Self) -> Self { min(max(self, lo), hi) }
}
