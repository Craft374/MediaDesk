import SwiftUI
import AppKit
import UniformTypeIdentifiers

/// Click an emoticon → it's on the clipboard, ready for Discord / KakaoTalk.
/// Packs come from the repo's `Emoticons/<pack>/` (build.sh copies it into the
/// app) and from the library folder that "+ 아카콘 추가" fills.
/// "삭제" only hides — nothing here deletes a file (build.sh --test enforces it).
@MainActor
struct EmoticonView: View {
    typealias Pack = (name: String, folder: URL, files: [URL])
    struct Item: Identifiable {
        let pack: String
        let url: URL
        var id: String { Core.emoticonID(pack: pack, file: url) }
    }

    static let libraryRoot = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("MediaDesk/Emoticons")
    private static let recentTab = "\u{1}recent"

    @State private var packs: [Pack] = []
    @State private var dates: [URL: Date] = [:]
    @State private var byID: [String: Item] = [:]
    @State private var store = EmoticonStore()
    @State private var toast: String?
    @State private var failed = false
    @State private var hovered: String?
    @State private var importing = false
    /// Recents and use counts as of the last tab/sort change. Re-sorting on every
    /// click would move the emoticon under the cursor, so the grid sorts by this.
    @State private var frozen = (recent: [String](), uses: [String: Int]())
    @AppStorage("emoticonPack") private var selected = ""
    /// Long side in px of what gets pasted; 0 = original. 48 is Discord's big-emoji size.
    @AppStorage("emoticonSize") private var size = 0
    @AppStorage("emoticonSort") private var sort = Core.EmoticonSort.name
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var showingRecent: Bool { selected == Self.recentTab }

    private var visiblePacks: [Pack] {
        Core.sorted(packs.filter { !store.hiddenPacks.contains($0.name) }, by: sort,
                    date: { dates[$0.folder] ?? .distantPast },
                    uses: { p in p.files.reduce(0) { $0 + (frozen.uses[Core.emoticonID(pack: p.name, file: $1)] ?? 0) } })
    }

    /// The remembered pack, or the first one if it was renamed or deleted.
    private var currentPack: Pack? {
        let v = visiblePacks
        return v.first { $0.name == selected } ?? v.first
    }

    /// Date order is for packs only: files in a pack are written one after another,
    /// so by date they'd just come out reversed.
    private func items(_ pack: Pack) -> [Item] {
        Core.sorted(pack.files.map { Item(pack: pack.name, url: $0) }.filter { !store.hidden.contains($0.id) },
                    by: sort == .date ? .name : sort, date: { dates[$0.url] ?? .distantPast }, uses: { frozen.uses[$0.id] ?? 0 })
    }

    /// Newest first as of `frozen`; ones since removed, deleted or gone are left out.
    private var recentItems: [Item] {
        let current = Set(store.recent)
        return frozen.recent.filter(current.contains).compactMap { byID[$0] }
            .filter { !store.hidden.contains($0.id) && !store.hiddenPacks.contains($0.pack) }
    }

    private func freeze() { frozen = (store.recent, store.uses) }

    private func reload() {
        let roots = [Bundle.main.url(forResource: "Emoticons", withExtension: nil), Self.libraryRoot]
        packs = Core.emoticonPacks(in: roots.compactMap { $0 })
        // Dates read once here, not per redraw (hover alone redraws the grid).
        var d: [URL: Date] = [:]
        var ids: [String: Item] = [:]
        for p in packs {
            d[p.folder] = Core.creationDate(p.folder)
            for f in p.files {
                d[f] = Core.creationDate(f)
                let item = Item(pack: p.name, url: f)
                ids[item.id] = item
            }
        }
        dates = d
        byID = ids
        freeze()
    }

    var body: some View {
        VStack(spacing: 0) {
            topBar
            Divider().opacity(0.55)
            grid
        }
        .overlay(alignment: .bottom) { toastView }
        .uiAnimation(.snappy(duration: 0.2), value: toast)
        .uiAnimation(value: selected)
        .onAppear(perform: reload)
        .onChange(of: selected) { freeze() }
        .onChange(of: sort) { freeze() }
        .sheet(isPresented: $importing) {
            ArcaconImportSheet(root: Self.libraryRoot, taken: Set(packs.map(\.name))) { name in
                reload()
                selected = name
            }
        }
    }

    // MARK: Top bar

    private var topBar: some View {
        HStack(spacing: 10) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    chip(on: showingRecent, title: "최근", count: recentItems.count) {
                        Image(systemName: "clock").frame(width: 22, height: 22)
                    } action: { selected = Self.recentTab }
                    ForEach(visiblePacks, id: \.name) { packChip($0) }
                }
                .padding(.leading, 16).padding(.vertical, 8)
            }
            Picker("붙여넣을 크기", selection: $size) {
                Text("원본").tag(0)
                ForEach([128, 96, 64, 48], id: \.self) { Text("\($0)").tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .help("붙여넣을 크기 (긴 변, px)")
            optionsMenu
            Button { importing = true } label: {
                Image(systemName: "plus").font(.system(size: 13, weight: .semibold))
            }
            .buttonStyle(.borderless)
            .help("아카콘 추가")
            .accessibilityLabel("아카콘 추가")
        }
        .padding(.trailing, 16)
    }

    private func chip<Icon: View>(on: Bool, title: String, count: Int,
                                  @ViewBuilder icon: () -> Icon, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                icon()
                Text(title).font(.system(size: 12, weight: .medium)).lineLimit(1)
                Text("\(count)").font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(Capsule().fill(on ? Color.accentColor.opacity(0.18) : .clear))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    /// One chip per pack, its first image as the icon. Right-click to manage it.
    private func packChip(_ pack: Pack) -> some View {
        let ids = pack.files.map { Core.emoticonID(pack: pack.name, file: $0) }
        let hiddenCount = ids.filter(store.hidden.contains).count
        return chip(on: !showingRecent && pack.name == currentPack?.name, title: pack.name,
                    count: ids.count - hiddenCount) {
            if let icon = pack.files.first {
                Image(nsImage: NSImage(byReferencing: icon))
                    .resizable().scaledToFit().frame(width: 22, height: 22)
            }
        } action: { selected = pack.name }
        .contextMenu {
            if hiddenCount > 0 {
                Button("삭제한 이모티콘 되돌리기 (\(hiddenCount)개)") { store.hidden.subtract(ids) }
            }
            Button("Finder에서 보기") { NSWorkspace.shared.activateFileViewerSelecting([pack.folder]) }
            Divider()
            Button("팩 삭제", role: .destructive) {
                store.hiddenPacks.insert(pack.name)
                flash("\(pack.name) 팩을 삭제했습니다")
            }
        }
    }

    private var optionsMenu: some View {
        Menu {
            Picker("정렬", selection: $sort) {
                Text("이름순").tag(Core.EmoticonSort.name)
                Text("추가한 날짜순").tag(Core.EmoticonSort.date)
                Text("많이 쓴 순").tag(Core.EmoticonSort.uses)
            }
            .pickerStyle(.inline)
            Divider()
            let hiddenPacks = packs.filter { store.hiddenPacks.contains($0.name) }
            if !hiddenPacks.isEmpty {
                Menu("삭제한 팩 되돌리기") {
                    ForEach(hiddenPacks, id: \.name) { p in
                        Button(p.name) { store.hiddenPacks.remove(p.name) }
                    }
                }
            }
            Button("최근 기록 지우기") { store.recent = [] }
                .disabled(store.recent.isEmpty)
            Button("이모티콘 폴더 열기") {
                try? FileManager.default.createDirectory(at: Self.libraryRoot, withIntermediateDirectories: true)
                NSWorkspace.shared.open(Self.libraryRoot)
            }
            Button("새로고침", action: reload)
        } label: {
            Image(systemName: "line.3.horizontal.decrease.circle")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("정렬 · 관리")
        .accessibilityLabel("정렬 및 관리")
    }

    // MARK: Grid

    @ViewBuilder
    private var grid: some View {
        let shown = showingRecent ? recentItems : (currentPack.map(items) ?? [])
        if shown.isEmpty {
            Text(emptyMessage)
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 84), spacing: 6)], spacing: 6) {
                    ForEach(shown) { cell($0) }
                }
                .padding(20)
            }
            .id(showingRecent ? Self.recentTab : currentPack?.name) // each pack opens scrolled to the top
        }
    }

    private var emptyMessage: String {
        if showingRecent { return "최근에 쓴 이모티콘이 없습니다." }
        if packs.isEmpty {
            return "이모티콘이 없습니다.\n오른쪽 위 + 로 아카콘을 추가하거나, 메뉴의 ‘이모티콘 폴더 열기’에 이미지 폴더를 넣으세요."
        }
        if currentPack == nil { return "모든 팩을 삭제했습니다. 오른쪽 위 메뉴에서 되돌릴 수 있습니다." }
        return "이 팩의 이모티콘을 모두 삭제했습니다. 팩을 우클릭해 되돌릴 수 있습니다."
    }

    private func cell(_ item: Item) -> some View {
        Button { copy(item) } label: {
            AnimatedImage(url: item.url)
                .frame(width: 76, height: 76)
                .padding(4)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(hovered == item.id ? Color.accentColor.opacity(0.15) : .clear))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { inside in
            if inside { hovered = item.id } else if hovered == item.id { hovered = nil }
        }
        .contextMenu {
            Button("복사") { copy(item) }
            if showingRecent {
                Button("최근 목록에서 빼기") { store.recent.removeAll { $0 == item.id } }
            }
            Divider()
            Button("삭제", role: .destructive) {
                store.hidden.insert(item.id)
                flash("삭제했습니다")
            }
        }
        .help("눌러서 복사 · 우클릭으로 삭제")
        .accessibilityLabel("이모티콘 \(item.url.deletingPathExtension().lastPathComponent) 복사")
    }

    // MARK: Copy

    private func copy(_ item: Item) {
        let url = size > 0 ? (shrunk(item) ?? item.url) : item.url
        let pb = NSPasteboardItem()
        // File URL: Discord/Kakao attach the file itself, so a GIF stays animated
        // (a bare bitmap would paste as a still PNG). Raw bytes for everything else.
        pb.setString(url.absoluteString, forType: .fileURL)
        if let data = try? Data(contentsOf: url), let type = UTType(filenameExtension: url.pathExtension) {
            pb.setData(data, forType: NSPasteboard.PasteboardType(type.identifier))
        }
        NSPasteboard.general.clearContents()
        let ok = NSPasteboard.general.writeObjects([pb])
        failed = !ok
        flash(ok ? "클립보드에 복사됨" : "클립보드에 복사하지 못했습니다.")
        guard ok else { return }
        store.recent = Core.pushRecent(store.recent, item.id)
        store.uses[item.id, default: 0] += 1
    }

    /// Pasting needs a real file (keeps GIFs animated), so the shrunk copy goes to
    /// a temp folder; already written ones are reused, never overwritten. The
    /// source's byte size and date are in the path, so a replaced image gets a new copy.
    private func shrunk(_ item: Item) -> URL? {
        let src = item.url
        let stamp = (try? src.resourceValues(forKeys: [.contentModificationDateKey]))?
            .contentModificationDate.map { Int($0.timeIntervalSince1970) } ?? 0
        guard let small = Core.shrunkEmoticon(src, maxSide: size),
              let ext = UTType(small.uti)?.preferredFilenameExtension else { return nil }
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MediaDesk-emoticons/\(size)/\(item.pack)/\(Core.fileSize(src) ?? 0)-\(stamp)")
        let out = dir.appendingPathComponent(src.deletingPathExtension().lastPathComponent)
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

/// Recents, use counts and what's been "deleted" (hidden), kept in UserDefaults.
/// Keyed by `Core.emoticonID` ("pack/file"), not by path.
@MainActor @Observable
final class EmoticonStore {
    var recent: [String] { didSet { UserDefaults.standard.set(recent, forKey: "emoticonRecent") } }
    var uses: [String: Int] { didSet { UserDefaults.standard.set(uses, forKey: "emoticonUses") } }
    var hidden: Set<String> { didSet { UserDefaults.standard.set(Array(hidden), forKey: "emoticonHidden") } }
    var hiddenPacks: Set<String> { didSet { UserDefaults.standard.set(Array(hiddenPacks), forKey: "emoticonHiddenPacks") } }

    init() {
        let d = UserDefaults.standard
        recent = d.stringArray(forKey: "emoticonRecent") ?? []
        uses = d.dictionary(forKey: "emoticonUses") as? [String: Int] ?? [:]
        hidden = Set(d.stringArray(forKey: "emoticonHidden") ?? [])
        hiddenPacks = Set(d.stringArray(forKey: "emoticonHiddenPacks") ?? [])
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
