import SwiftUI
import WebKit
@preconcurrency import AVFoundation
import ImageIO
import UniformTypeIdentifiers

// MARK: - Mode 6: arcacon import
//
// arca.live sits behind Cloudflare, so curl can't read the page. A real
// WKWebView can (and shows the check when one appears); the file list is read
// from its DOM, the files themselves come down with plain URLSession.
//
// Safety: each pack is built in a brand-new UUID temp folder and copied into
// the library only after it's done, so a failed import leaves nothing behind
// and nothing is ever overwritten.

@MainActor @Observable
final class ArcaconImporter {
    /// Default (persistent) data store: a passed Cloudflare check sticks.
    @ObservationIgnored let webView = WKWebView()
    private(set) var running = false
    private(set) var status = ""
    private(set) var progress: Double?
    private(set) var results: [String] = []
    /// The arca.live page view is shown only while it's what is running.
    private(set) var usesWeb = false
    @ObservationIgnored private var task: Task<Void, Never>?

    enum ImportError: LocalizedError {
        case notFound, noFiles, allFailed
        var errorDescription: String? {
            switch self {
            case .notFound: return "이모티콘 목록을 찾지 못했습니다. 주소를 확인해 주세요."
            case .noFiles:  return "받을 수 있는 이모티콘 파일이 없습니다."
            case .allFailed: return "파일을 하나도 받지 못했습니다."
            }
        }
    }

    /// Imports each page in turn into `root`; `added` is called per finished pack.
    func start(pages: [URL], root: URL, taken: Set<String>, added: @escaping (String) -> Void) {
        task?.cancel()
        results = []
        running = true
        usesWeb = true
        task = Task {
            var taken = taken.union(Self.folderNames(root))
            for (n, page) in pages.enumerated() {
                let label = pages.count > 1 ? "(\(n + 1)/\(pages.count)) " : ""
                do {
                    let name = try await importPack(page, root: root, taken: taken, label: label)
                    taken.insert(name)
                    added(name)
                } catch is CancellationError {
                    break
                } catch {
                    results.append("\(page.lastPathComponent): \(error.localizedDescription)")
                }
            }
            running = false
            progress = nil
            status = Task.isCancelled ? "취소됨" : "끝났습니다."
        }
    }

    /// Zips are for people without an arca.live account: each pack inside goes
    /// into `root`, the same way a downloaded pack does.
    func importZips(_ zips: [URL], root: URL, taken: Set<String>, added: @escaping (String) -> Void) {
        task?.cancel()
        results = []
        running = true
        usesWeb = false
        progress = nil
        task = Task {
            var taken = taken
            for zip in zips {
                if Task.isCancelled { break }
                status = "\(zip.lastPathComponent) 푸는 중…"
                let t = taken
                do {
                    let packs = try await Task.detached { try Core.importEmoticonZip(zip, into: root, taken: t) }.value
                    for p in packs {
                        taken.insert(p.name)
                        EmoticonStore.shared.merge(p.meta) // before `added` reloads and starts OCR
                        added(p.name)
                        results.append("\(p.name): \(p.count)개 추가")
                    }
                } catch {
                    results.append("\(zip.lastPathComponent): \(error.localizedDescription)")
                }
            }
            running = false
            status = Task.isCancelled ? "취소됨" : "끝났습니다."
        }
    }

    func cancel() {
        task?.cancel()
        webView.stopLoading()
    }

    private func importPack(_ page: URL, root: URL, taken: Set<String>, label: String) async throws -> String {
        status = "\(label)페이지 여는 중… 보안 확인이 뜨면 아래 화면에서 통과해 주세요."
        progress = nil
        webView.load(URLRequest(url: page))
        let (title, urls) = try await scrape(page)
        let name = Core.uniqueName(Core.packName(title, fallback: "아카콘 \(page.lastPathComponent)"), taken: taken)

        let work = FileManager.default.temporaryDirectory
            .appendingPathComponent("MediaDesk-import/\(UUID().uuidString)")
        let pack = work.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: pack, withIntermediateDirectories: true)
        var failed = 0
        for (i, url) in urls.enumerated() {
            try Task.checkCancellation()
            status = "\(label)\(name) 받는 중 \(i + 1)/\(urls.count)"
            progress = Double(i) / Double(urls.count)
            do { try await Self.fetch(url, index: i + 1, into: pack, scratch: work) } catch is CancellationError {
                throw CancellationError()
            } catch { failed += 1 }
        }
        try Task.checkCancellation() // a cancel mid-download counts as a failed file, not an import
        guard failed < urls.count else { throw ImportError.allFailed }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: pack, to: root.appendingPathComponent(name))
        results.append("\(name): \(urls.count - failed)개 추가" + (failed > 0 ? ", \(failed)개 실패" : ""))
        return name
    }

    /// Polls the page until the emoticon list is there and has stopped growing.
    /// Two minutes: enough to pass a Cloudflare check by hand.
    private func scrape(_ page: URL) async throws -> (String, [URL]) {
        struct Page: Decodable { let title: String; let urls: [String] }
        // Scoped to the wrapper: the bare `.emoticon` also matches ones used in comments.
        let js = """
        JSON.stringify({title: document.title, urls: [...document.querySelectorAll('.emoticons-wrapper .emoticon')]
          .map(e => { const s = e.getAttribute('src') || e.dataset.src; return s ? new URL(s, location.href).href : '' })})
        """
        var last = -1
        for _ in 0..<240 {
            try await Task.sleep(nanoseconds: 500_000_000)
            // The URL check: right after load() the previous pack's page can still be showing.
            guard !webView.isLoading, webView.url?.path == page.path,
                  let json = try? await webView.evaluateJavaScript(js) as? String,
                  let page = try? JSONDecoder().decode(Page.self, from: Data(json.utf8)) else { continue }
            if !page.urls.isEmpty && page.urls.count == last {
                let files = page.urls.compactMap(Core.arcaconFile)
                guard !files.isEmpty else { throw ImportError.noFiles }
                return (page.title, files)
            }
            last = page.urls.count
        }
        throw ImportError.notFound
    }

    private static func folderNames(_ root: URL) -> Set<String> {
        Set(((try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []))
    }

    /// One file → `NNN.<real type>` in `dir`. Videos become GIFs (a pasted mp4
    /// uploads as a video, and the emoticon grid only shows images).
    nonisolated private static func fetch(_ url: URL, index: Int, into dir: URL, scratch: URL) async throws {
        var req = URLRequest(url: url)
        // Same headers as scripts/add-arcacon.sh, the path known to work with their CDN.
        req.setValue("https://arca.live/", forHTTPHeaderField: "Referer")
        req.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        let base = String(format: "%03d", index)
        let ext = url.pathExtension.lowercased()
        if ext == "mp4" || ext == "webm" {
            let video = scratch.appendingPathComponent("\(base).\(ext)")
            try data.write(to: video, options: .withoutOverwriting)
            try await gif(fromVideo: video).write(to: dir.appendingPathComponent("\(base).gif"), options: .withoutOverwriting)
        } else {
            // Name by what the bytes are: arca.live serves WebP under ".png".
            guard let type = CGImageSourceCreateWithData(data as CFData, nil).flatMap(CGImageSourceGetType),
                  let real = UTType(type as String)?.preferredFilenameExtension
            else { throw URLError(.cannotDecodeContentData) }
            try data.write(to: dir.appendingPathComponent("\(base).\(real)"), options: .withoutOverwriting)
        }
    }

    /// Every frame at the video's own rate (capped at 25 fps — GIF delays are in
    /// 1/100 s and viewers slow down anything faster), looping forever.
    nonisolated static func gif(fromVideo url: URL) async throws -> Data {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw Video.VideoError.noVideoTrack
        }
        let fps = try await track.load(.nominalFrameRate)
        let duration = try await asset.load(.duration).seconds
        let step = 1 / min(fps > 0 ? Double(fps) : 15, 25)
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.requestedTimeToleranceBefore = .zero
        gen.requestedTimeToleranceAfter = .zero
        gen.maximumSize = CGSize(width: 320, height: 320)
        var frames: [CGImage] = []
        for t in stride(from: 0.0, to: max(duration, step), by: step) {
            do {
                frames.append(try await gen.image(at: CMTime(seconds: t, preferredTimescale: 600)).image)
            } catch {
                if frames.isEmpty { throw error }
                break // the last frame time can land just past the end
            }
        }
        let out = NSMutableData()
        let g = kCGImagePropertyGIFDictionary
        guard let dest = CGImageDestinationCreateWithData(out, UTType.gif.identifier as CFString, frames.count, nil)
        else { throw Video.VideoError.writerFailed("GIF") }
        CGImageDestinationSetProperties(dest, [g: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)
        for f in frames {
            CGImageDestinationAddImage(dest, f, [g: [kCGImagePropertyGIFDelayTime: step]] as CFDictionary)
        }
        guard CGImageDestinationFinalize(dest) else { throw Video.VideoError.writerFailed("GIF") }
        return out as Data
    }
}

/// Paste one or more arcacon addresses → packs land in the library.
@MainActor
struct ArcaconImportSheet: View {
    let root: URL
    let taken: Set<String>
    let added: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var importer = ArcaconImporter()
    @State private var text = ""

    private var pages: [URL] { Core.arcaconPages(text) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("아카콘 추가").font(.system(size: 15, weight: .semibold))
            Text("아카콘 주소를 붙여 넣으세요. 여러 개면 줄을 바꿔서 넣으면 됩니다.\n아카라이브 계정이 없으면 받은 ZIP 파일로 가져올 수 있습니다.")
                .font(.system(size: 12)).foregroundStyle(.secondary)
            TextField("https://arca.live/e/12345", text: $text, axis: .vertical)
                .lineLimit(3...6)
                .textFieldStyle(.roundedBorder)
                .disabled(importer.running)
            if importer.running || !importer.status.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text(importer.status).font(.system(size: 12)).foregroundStyle(.secondary)
                    if let p = importer.progress { ProgressView(value: p) }
                }
            }
            if importer.running && importer.usesWeb {
                WebViewHost(webView: importer.webView)
                    .frame(height: 300)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color(nsColor: .separatorColor)))
            }
            ForEach(importer.results, id: \.self) { Text($0).font(.system(size: 12)) }
            HStack {
                Button("ZIP 파일로 가져오기…", action: pickZips)
                    .disabled(importer.running)
                Spacer()
                Button(importer.running ? "취소" : "닫기") {
                    importer.cancel()
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                Button("가져오기") {
                    importer.start(pages: pages, root: root, taken: taken, added: added)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(pages.isEmpty || importer.running)
            }
        }
        .padding(20)
        .frame(width: 560)
        .onAppear {
            // Copied an arcacon address before opening? Start with it.
            if let s = NSPasteboard.general.string(forType: .string), !Core.arcaconPages(s).isEmpty { text = s }
        }
        .onDisappear { importer.cancel() }
    }

    private func pickZips() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.zip]
        panel.allowsMultipleSelection = true
        panel.message = "가져올 이모티콘 ZIP 파일을 고르세요."
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        importer.importZips(panel.urls, root: root, taken: taken, added: added)
    }
}

private struct WebViewHost: NSViewRepresentable {
    let webView: WKWebView
    func makeNSView(context: Context) -> WKWebView { webView }
    func updateNSView(_ v: WKWebView, context: Context) {}
}
