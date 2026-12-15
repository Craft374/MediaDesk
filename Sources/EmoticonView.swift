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
    private static let sizes = [48, 64, 96, 128]
    /// Packs shipped in the app, then the ones added here.
    static var roots: [URL] { [Bundle.main.url(forResource: "Emoticons", withExtension: nil), libraryRoot].compactMap { $0 } }

    @State private var packs: [Pack] = []
    @State private var dates: [URL: Date] = [:]
    @State private var byID: [String: Item] = [:]
    @State private var store = EmoticonStore.shared
    @Environment(\.openWindow) private var openWindow
    @State private var toast: String?
    @State private var failed = false
    @State private var hovered: String?
    @State private var importing = false
    /// The emoticon whose Discord-size preview is open (made once, on open),
    /// and the wait before it opens: a cursor just passing over opens nothing.
    @State private var preview: (id: String, row: DiscordPreview.Row)?
    @State private var previewWait: Task<Void, Never>?
    @State private var query = ""
    /// OCR of emoticons that have no memo yet, and how many are left.
    @State private var scanning: Task<Void, Never>?
    @State private var scanLeft = 0
    @State private var editing: Item?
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

    private var allTags: [String] { store.allTags }

    private var searching: Bool { !query.trimmingCharacters(in: .whitespaces).isEmpty }

    /// Every visible pack, matched on memo, tags ("#tag", so "#슬" finds tags only), file name and pack name.
    private var searchResults: [Item] {
        visiblePacks.flatMap(items).filter {
            Core.emoticonMatches(query, store.searchFields($0))
        }
    }

    /// Reads the text in every emoticon that has no memo yet (nil, not ""), the
    /// open pack first. Saved in batches; a memo the user wrote meanwhile wins.
    private func scanNotes() {
        var seen = Set<String>()
        let todo = ([currentPack].compactMap { $0 } + visiblePacks)
            .flatMap { p in p.files.map { Item(pack: p.name, url: $0) } }
            .filter { store.notes[$0.id] == nil && seen.insert($0.id).inserted }
        scanning?.cancel()
        scanLeft = todo.count
        guard !todo.isEmpty else { return }
        scanning = Task {
            for start in stride(from: 0, to: todo.count, by: 8) {
                let batch = Array(todo[start..<min(start + 8, todo.count)])
                let found = await Task.detached { batch.map { ($0.id, Core.recognizedText($0.url)) } }.value
                if Task.isCancelled { return }
                var notes = store.notes
                for (id, text) in found where notes[id] == nil { notes[id] = text }
                store.notes = notes
                scanLeft = todo.count - start - batch.count
            }
        }
    }

    private func reload() {
        packs = Core.emoticonPacks(in: Self.roots)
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
        scanNotes()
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
            TextField(scanLeft > 0 ? "검색 · 글자 읽는 중 \(scanLeft)" : "검색", text: $query)
                .textFieldStyle(.roundedBorder)
                .frame(width: 170)
                .onExitCommand { query = "" }
                .help("메모 · 태그 · 파일 이름 · 팩 이름으로 모든 팩에서 찾기 (esc로 지우기)")
            Menu {
                ForEach(allTags, id: \.self) { t in Button("#" + t) { query = "#" + t } }
                if allTags.isEmpty { Text("태그가 없습니다. 이모티콘 우클릭 → 메모 · 태그 수정") }
                Divider()
                Button("메모 · 태그 관리 창 열기…") { openWindow(id: EmoticonManager.windowID) }
            } label: {
                Image(systemName: "tag")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("태그로 찾기")
            .accessibilityLabel("태그로 찾기")
            Picker("붙여넣을 크기", selection: $size) {
                Text("원본").tag(0)
                ForEach(Self.sizes.reversed(), id: \.self) { Text("\($0)").tag($0) }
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
            .help("아카콘 · ZIP 추가")
            .accessibilityLabel("아카콘 또는 ZIP 추가")
        }
        .padding(.trailing, 16)
    }

    private func chip<Icon: View>(on: Bool, title: String, count: Int,
                                  @ViewBuilder icon: () -> Icon, action: @escaping () -> Void) -> some View {
        Button { query = ""; action() } label: {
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
            Button("ZIP으로 내보내기…") { exportZip([pack], suggested: pack.name) }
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
            Button("모든 팩 ZIP으로 내보내기…") { exportZip(visiblePacks, suggested: "이모티콘") }
                .disabled(visiblePacks.isEmpty)
            Button("최근 기록 지우기") { store.recent = [] }
                .disabled(store.recent.isEmpty)
            Button("이모티콘 폴더 열기") {
                try? FileManager.default.createDirectory(at: Self.libraryRoot, withIntermediateDirectories: true)
                NSWorkspace.shared.open(Self.libraryRoot)
            }
            Button("메모 · 태그 관리 창 열기…") { openWindow(id: EmoticonManager.windowID) }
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
        let shown = searching ? searchResults : showingRecent ? recentItems : (currentPack.map(items) ?? [])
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
            .sheet(item: $editing) { item in
                NoteSheet(url: item.url, note: store.notes[item.id] ?? "", tags: store.tags[item.id] ?? [],
                          allTags: allTags) { note, tags in
                    store.notes[item.id] = note
                    store.tags[item.id] = tags.isEmpty ? nil : tags
                }
            }
            .id(searching ? "\u{1}search" + query : showingRecent ? Self.recentTab : currentPack?.name) // each opens scrolled to the top
        }
    }

    private var emptyMessage: String {
        if searching {
            return "‘\(query)’에 맞는 이모티콘이 없습니다." + (scanLeft > 0 ? "\n아직 글자를 읽는 중입니다 (\(scanLeft)개 남음)." : "")
        }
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
            if inside {
                hovered = item.id
                previewWait?.cancel()
                let side = size
                previewWait = Task {
                    try? await Task.sleep(nanoseconds: 600_000_000)
                    guard !Task.isCancelled else { return }
                    let row = await Task.detached { Self.previewRow(item, side: side) }.value
                    if let row, !Task.isCancelled, hovered == item.id { preview = (item.id, row) }
                }
            } else {
                // Enter of the next cell can come before this exit: only undo what's ours.
                if hovered == item.id { hovered = nil; previewWait?.cancel() }
                if preview?.id == item.id { preview = nil }
            }
        }
        .popover(isPresented: Binding(get: { preview?.id == item.id },
                                      set: { if !$0 { preview = nil } }), arrowEdge: .trailing) {
            if let row = preview?.row {
                DiscordPreview(row: row, note: store.notes[item.id] ?? "", tags: store.tags[item.id] ?? [])
            }
        }
        .contextMenu {
            Button("복사") { copy(item) }
            Button("메모 · 태그 수정…") { editing = item }
            if showingRecent {
                Button("최근 목록에서 빼기") { store.recent.removeAll { $0 == item.id } }
            }
            Divider()
            Button("삭제", role: .destructive) {
                store.hidden.insert(item.id)
                flash("삭제했습니다")
            }
        }
        .help("눌러서 복사 · 우클릭으로 메모·태그 수정, 삭제")
        .accessibilityLabel("이모티콘 \(item.url.deletingPathExtension().lastPathComponent) 복사")
    }

    // MARK: Copy

    private func copy(_ item: Item) {
        let url = size > 0 ? (Self.shrunk(item, side: size) ?? item.url) : item.url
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
    /// source's byte size, date and extension are in the path, so a replaced image gets a new copy.
    nonisolated private static func shrunk(_ item: Item, side: Int) -> URL? {
        let src = item.url
        let stamp = (try? src.resourceValues(forKeys: [.contentModificationDateKey]))?
            .contentModificationDate.map { Int($0.timeIntervalSince1970) } ?? 0
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(
            "MediaDesk-emoticons/\(side)/\(item.pack)/\(Core.fileSize(src) ?? 0)-\(stamp)-\(src.pathExtension)")
        let name = src.deletingPathExtension().lastPathComponent
        // Reused before encoding: hovering would otherwise re-encode every size each time.
        if let hit = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil))?
            .first(where: { $0.deletingPathExtension().lastPathComponent == name }) { return hit }
        guard let small = Core.shrunkEmoticon(src, maxSide: side),
              let ext = UTType(small.uti)?.preferredFilenameExtension else { return nil }
        let out = dir.appendingPathComponent(name).appendingPathExtension(ext)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return (try? small.data.write(to: out, options: .withoutOverwriting)) != nil ? out : nil
    }

    /// What the chosen paste size really sends (the same file copy uses).
    nonisolated private static func previewRow(_ item: Item, side: Int) -> DiscordPreview.Row? {
        let url = side > 0 ? (shrunk(item, side: side) ?? item.url) : item.url
        guard let m = Core.meta(of: url) else { return nil }
        return .init(label: (side > 0 ? "\(side)" : "원본") + " · \(m.width)×\(m.height)",
                     url: url, width: m.width, height: m.height)
    }

    // MARK: Zip

    /// Only what's on screen goes in: emoticons and packs "deleted" here stay out.
    private func exportZip(_ chosen: [Pack], suggested: String) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.zip]
        panel.nameFieldStringValue = "\(suggested).zip"
        guard panel.runModal() == .OK, let out = panel.url else { return }
        let list = chosen.map { (name: $0.name, files: items($0).map(\.url)) }
        var meta: [URL: Core.EmoticonMeta] = [:]
        for item in chosen.flatMap(items) { meta[item.url] = store.meta(item.id) }
        Task {
            let ok = await Task.detached { (try? Core.exportEmoticonZip(list, meta: meta, to: out)) != nil }.value
            failed = !ok
            flash(ok ? "ZIP으로 내보냈습니다" : "ZIP으로 내보내지 못했습니다.")
        }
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
    /// One for the emoticon tab and the manager window, so neither saves over the other.
    static let shared = EmoticonStore()

    var recent: [String] { didSet { UserDefaults.standard.set(recent, forKey: "emoticonRecent") } }
    var uses: [String: Int] { didSet { UserDefaults.standard.set(uses, forKey: "emoticonUses") } }
    var hidden: Set<String> { didSet { UserDefaults.standard.set(Array(hidden), forKey: "emoticonHidden") } }
    var hiddenPacks: Set<String> { didSet { UserDefaults.standard.set(Array(hiddenPacks), forKey: "emoticonHiddenPacks") } }
    /// Search memo per emoticon: OCR fills it, the user edits it. Missing = not read yet.
    var notes: [String: String] { didSet { UserDefaults.standard.set(notes, forKey: "emoticonNotes") } }
    /// Situation tags ("슬픔") per emoticon, set by the user.
    var tags: [String: [String]] { didSet { UserDefaults.standard.set(tags, forKey: "emoticonTags") } }

    init() {
        let d = UserDefaults.standard
        recent = d.stringArray(forKey: "emoticonRecent") ?? []
        uses = d.dictionary(forKey: "emoticonUses") as? [String: Int] ?? [:]
        hidden = Set(d.stringArray(forKey: "emoticonHidden") ?? [])
        hiddenPacks = Set(d.stringArray(forKey: "emoticonHiddenPacks") ?? [])
        notes = d.dictionary(forKey: "emoticonNotes") as? [String: String] ?? [:]
        tags = d.dictionary(forKey: "emoticonTags") as? [String: [String]] ?? [:]
    }

    /// Memo and tags for a zip; nil when there's neither.
    func meta(_ id: String) -> Core.EmoticonMeta? {
        let n = notes[id].flatMap { $0.isEmpty ? nil : $0 }, t = tags[id].flatMap { $0.isEmpty ? nil : $0 }
        return n == nil && t == nil ? nil : .init(note: n, tags: t)
    }

    /// From an imported zip, onto emoticons that are new here.
    func merge(_ meta: [String: Core.EmoticonMeta]) {
        guard !meta.isEmpty else { return }
        var n = notes, t = tags
        for (id, m) in meta {
            if let note = m.note { n[id] = note }
            if let tg = m.tags, !tg.isEmpty { t[id] = tg }
        }
        notes = n
        tags = t
    }

    var allTags: [String] {
        Set(tags.values.joined()).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    /// What search looks in: memo, tags as "#tag" (so "#슬" finds tags only), file name, pack name.
    func searchFields(_ item: EmoticonView.Item) -> [String] {
        [notes[item.id] ?? "", item.url.deletingPathExtension().lastPathComponent, item.pack]
            + (tags[item.id] ?? []).map { "#" + $0 }
    }
}

/// Discord draws a pasted image at its pixel size in points (48 px → 48 pt), so
/// these frames are fixed and don't follow the window size.
private struct DiscordPreview: View {
    struct Row {
        let label: String
        let url: URL
        let width: Int
        let height: Int
    }
    let row: Row
    let note: String
    let tags: [String]

    var body: some View {
        // shortcut: a huge original is drawn shrunk to 600 pt, not at Discord's own cap.
        let k = min(1, 600 / CGFloat(max(row.width, row.height)))
        VStack(alignment: .leading, spacing: 4) {
            Text(row.label)
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(.secondary)
            ForEach([tags.map { "#" + $0 }.joined(separator: " "), note].filter { !$0.isEmpty }, id: \.self) {
                Text($0).font(.system(size: 11)).foregroundStyle(.secondary)
                    .lineLimit(3).frame(maxWidth: CGFloat(max(row.width, 160)), alignment: .leading)
            }
            AnimatedImage(url: row.url)
                .frame(width: CGFloat(row.width) * k, height: CGFloat(row.height) * k)
                .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
        }
        .padding(12)
        .background(Color.black) // Discord's dark chat background
        .environment(\.colorScheme, .dark)
    }
}

/// Memo (several lines) and tags of one emoticon. Tags: every tag in use is a
/// chip to toggle, so the same "슬픔" is reused instead of retyped.
private struct NoteSheet: View {
    let url: URL
    @State var note: String
    @State var tags: [String]
    let allTags: [String]
    let save: (String, [String]) -> Void
    @State private var newTag = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                AnimatedImage(url: url).frame(width: 56, height: 56)
                VStack(alignment: .leading, spacing: 2) {
                    Text("메모 · 태그").font(.system(size: 15, weight: .semibold))
                    Text("검색하면 메모와 태그를 모두 찾습니다.").font(.system(size: 12)).foregroundStyle(.secondary)
                }
            }
            Text("메모").font(.system(size: 12, weight: .medium))
            TextEditor(text: $note)
                .font(.system(size: 13))
                .scrollContentBackground(.hidden)
                .padding(4)
                .frame(height: 90)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .textBackgroundColor)))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color(nsColor: .separatorColor)))
            Text("태그").font(.system(size: 12, weight: .medium))
            TextField("새 태그 (예: 슬픔, 기쁨) 입력 후 엔터", text: $newTag)
                .textFieldStyle(.roundedBorder)
                .onSubmit {
                    tags += Core.parseTags(newTag).filter { !tags.contains($0) }
                    newTag = ""
                }
            let chips = tags + allTags.filter { !tags.contains($0) }
            if !chips.isEmpty {
                Flow {
                    ForEach(chips, id: \.self) { t in
                        let on = tags.contains(t)
                        Button { if on { tags.removeAll { $0 == t } } else { tags.append(t) } } label: {
                            Label("#" + t, systemImage: on ? "checkmark" : "plus")
                                .font(.system(size: 12, weight: on ? .semibold : .regular))
                                .lineLimit(1)
                                .padding(.horizontal, 8).padding(.vertical, 4)
                                .background(Capsule().fill(on ? Color.accentColor.opacity(0.25) : Color.secondary.opacity(0.12)))
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(on ? .isSelected : [])
                    }
                }
                Text("✓ 붙은 태그 · + 다른 이모티콘에 쓴 태그. 눌러서 붙이거나 뗍니다.")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("취소") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("저장") {
                    // A tag typed but not yet entered still counts.
                    save(note.trimmingCharacters(in: .whitespacesAndNewlines),
                         tags + Core.parseTags(newTag).filter { !tags.contains($0) })
                    dismiss()
                }
                .keyboardShortcut(.return, modifiers: .command)
                .help("⌘↩")
            }
        }
        .padding(18)
        .frame(width: 380)
    }
}

/// Left to right, wrapping to the next line (a ScrollView here collapses to
/// zero height inside a sheet).
struct Flow: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(proposal.width ?? .infinity, subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (s, p) in zip(subviews, arrange(bounds.width, subviews).points) {
            s.place(at: CGPoint(x: bounds.minX + p.x, y: bounds.minY + p.y), proposal: .unspecified)
        }
    }

    private func arrange(_ width: CGFloat, _ subviews: Subviews) -> (points: [CGPoint], size: CGSize) {
        var x: CGFloat = 0, y: CGFloat = 0, line: CGFloat = 0, right: CGFloat = 0
        var points: [CGPoint] = []
        for s in subviews {
            let d = s.sizeThatFits(.unspecified)
            if x > 0 && x + d.width > width { x = 0; y += line + spacing; line = 0 }
            points.append(CGPoint(x: x, y: y))
            right = max(right, x + d.width)
            x += d.width + spacing
            line = max(line, d.height)
        }
        return (points, CGSize(width: right, height: y + line))
    }
}

/// SwiftUI's Image shows only a GIF's first frame; NSImageView plays it.
struct AnimatedImage: NSViewRepresentable {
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
