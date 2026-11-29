import SwiftUI
import AppKit
import UniformTypeIdentifiers

/// Click an emoticon → it's on the clipboard, ready for Discord / KakaoTalk.
/// Packs live in the repo's `Emoticons/<pack>/`; build.sh copies them into the app.
/// New arca.live packs: scripts/add-arcacon.sh. Any other images: drop a folder in.
@MainActor
struct EmoticonView: View {
    @State private var packs = Bundle.main.url(forResource: "Emoticons", withExtension: nil)
        .map { Core.emoticonPacks(in: $0) } ?? []
    @State private var toast: String?
    @State private var failed = false
    @State private var hovered: URL?
    @AppStorage("emoticonPack") private var selected = ""
    /// Long side in px of what gets pasted; 0 = original. 48 is Discord's big-emoji size.
    @AppStorage("emoticonSize") private var size = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// The remembered pack, or the first one if it was renamed or removed.
    private var current: (name: String, files: [URL])? {
        packs.first { $0.name == selected } ?? packs.first
    }

    var body: some View {
        Group {
            if let pack = current {
                VStack(spacing: 0) {
                    HStack(spacing: 0) {
                        packBar(pack.name)
                        Picker("붙여넣을 크기", selection: $size) {
                            Text("원본").tag(0)
                            ForEach([128, 96, 64, 48], id: \.self) { Text("\($0)").tag($0) }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .fixedSize()
                        .help("붙여넣을 크기 (긴 변, px)")
                        .padding(.trailing, 16)
                    }
                    Divider().opacity(0.55)
                    ScrollView {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 84), spacing: 6)], spacing: 6) {
                            ForEach(pack.files, id: \.self) { cell($0) }
                        }
                        .padding(20)
                    }
                    .id(pack.name) // each pack opens scrolled to the top
                }
            } else {
                Text("이모티콘이 없습니다. Emoticons/<팩 이름>/ 폴더에 이미지를 넣고 다시 빌드하세요.")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .overlay(alignment: .bottom) { toastView }
        .uiAnimation(.snappy(duration: 0.2), value: toast)
        .uiAnimation(value: selected)
    }

    /// One chip per pack, its first image as the icon.
    private func packBar(_ currentName: String) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(packs, id: \.name) { pack in
                    let on = pack.name == currentName
                    Button { selected = pack.name } label: {
                        HStack(spacing: 6) {
                            if let icon = pack.files.first {
                                Image(nsImage: NSImage(byReferencing: icon))
                                    .resizable().scaledToFit().frame(width: 22, height: 22)
                            }
                            Text(pack.name).font(.system(size: 12, weight: .medium)).lineLimit(1)
                            Text("\(pack.files.count)").font(.system(size: 11).monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(Capsule().fill(on ? Color.accentColor.opacity(0.18) : .clear))
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(on ? .isSelected : [])
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 8)
        }
    }

    private func cell(_ url: URL) -> some View {
        Button { copy(url) } label: {
            AnimatedImage(url: url)
                .frame(width: 76, height: 76)
                .padding(4)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(hovered == url ? Color.accentColor.opacity(0.15) : .clear))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { inside in
            if inside { hovered = url } else if hovered == url { hovered = nil }
        }
        .help("눌러서 복사")
        .accessibilityLabel("이모티콘 \(url.deletingPathExtension().lastPathComponent) 복사")
    }

    private func copy(_ original: URL) {
        let url = size > 0 ? (shrunk(original) ?? original) : original
        let item = NSPasteboardItem()
        // File URL: Discord/Kakao attach the file itself, so a GIF stays animated
        // (a bare bitmap would paste as a still PNG). Raw bytes for everything else.
        item.setString(url.absoluteString, forType: .fileURL)
        if let data = try? Data(contentsOf: url), let type = UTType(filenameExtension: url.pathExtension) {
            item.setData(data, forType: NSPasteboard.PasteboardType(type.identifier))
        }
        NSPasteboard.general.clearContents()
        let ok = NSPasteboard.general.writeObjects([item])
        failed = !ok
        flash(ok ? "클립보드에 복사됨" : "클립보드에 복사하지 못했습니다.")
    }

    /// Pasting needs a real file (keeps GIFs animated), so the shrunk copy goes to
    /// a temp folder; already written ones are reused, never overwritten.
    /// shortcut: a pack image replaced under the same name keeps its old shrunk copy until reboot clears tmp.
    private func shrunk(_ url: URL) -> URL? {
        guard let small = Core.shrunkEmoticon(url, maxSide: size),
              let ext = UTType(small.uti)?.preferredFilenameExtension else { return nil }
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MediaDesk-emoticons/\(size)/\(url.deletingLastPathComponent().lastPathComponent)")
        let out = dir.appendingPathComponent(url.deletingPathExtension().lastPathComponent)
            .appendingPathExtension(ext)
        if FileManager.default.fileExists(atPath: out.path) { return out }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return (try? small.data.write(to: out, options: .withoutOverwriting)) != nil ? out : nil
    }

    private func flash(_ message: String) {
        toast = message
        Task {
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            if toast == message { toast = nil }
        }
    }

    @ViewBuilder
    private var toastView: some View {
        if let t = toast {
            Label(t, systemImage: failed ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .font(.system(size: 12, weight: .medium))
                .padding(.horizontal, 14).padding(.vertical, 9)
                .background(Capsule().fill(.regularMaterial))
                .overlay(Capsule().strokeBorder(Color(nsColor: .separatorColor), lineWidth: 1))
                .padding(.bottom, 26)
                .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
        }
    }
}

/// SwiftUI's Image shows only a GIF's first frame; NSImageView plays it.
private struct AnimatedImage: NSViewRepresentable {
    let url: URL

    func makeNSView(context: Context) -> NSImageView {
        let v = PassthroughImageView()
        v.imageScaling = .scaleProportionallyUpOrDown
        v.animates = true
        v.image = NSImage(contentsOf: url)
        // Let the SwiftUI frame decide the size, not the image's pixel size.
        for o in [NSLayoutConstraint.Orientation.horizontal, .vertical] {
            v.setContentHuggingPriority(.defaultLow, for: o)
            v.setContentCompressionResistancePriority(.defaultLow, for: o)
        }
        return v
    }

    func updateNSView(_ v: NSImageView, context: Context) {}
}

private final class PassthroughImageView: NSImageView {
    // Clicks go to the SwiftUI Button around it.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
