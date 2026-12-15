import SwiftUI

/// Every emoticon in one scrolling list: memo and tags edited in place, and a
/// tag put on or taken off many at once. Same store as the emoticon tab.
@MainActor
struct EmoticonManager: View {
    static let windowID = "emoticon-manager"
    typealias Item = EmoticonView.Item

    @State private var store = EmoticonStore.shared
    @State private var items: [Item] = []
    @State private var pack = "" // "" = every pack
    @State private var query = ""
    @State private var checked = Set<String>()
    /// Tags the bulk buttons put on / take off, and one being typed.
    @State private var bulkTags: [String] = []
    @State private var bulkTag = ""

    private var packNames: [String] {
        var seen = Set<String>()
        return items.map(\.pack).filter { seen.insert($0).inserted }
    }

    private var shown: [Item] {
        items.filter { (pack.isEmpty || $0.pack == pack) && Core.emoticonMatches(query, store.searchFields($0)) }
    }

    /// Only checked rows still on screen: a filter shouldn't let a bulk edit reach rows you can't see.
    private var targets: Set<String> { checked.intersection(shown.map(\.id)) }

    /// Hidden ("deleted") emoticons and packs stay out, as in the tab.
    private func reload() {
        items = Core.emoticonPacks(in: EmoticonView.roots)
            .filter { !store.hiddenPacks.contains($0.name) }
            .flatMap { p in p.files.map { Item(pack: p.name, url: $0) } }
            .filter { !store.hidden.contains($0.id) }
    }

    var body: some View {
        VStack(spacing: 0) {
            filterBar
            Divider()
            bulkBar
            Divider()
            if shown.isEmpty {
                Text(items.isEmpty ? "이모티콘이 없습니다." : "맞는 이모티콘이 없습니다.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(shown) { item in
                            ManagerRow(item: item, store: store, checked: Binding(
                                get: { checked.contains(item.id) },
                                set: { if $0 { checked.insert(item.id) } else { checked.remove(item.id) } }))
                            Divider()
                        }
                    }
                    .padding(.horizontal, 16)
                }
            }
        }
        .frame(minWidth: 620, minHeight: 420)
        .onAppear(perform: reload)
    }

    private var filterBar: some View {
        HStack(spacing: 10) {
            Picker("팩", selection: $pack) {
                Text("모든 팩").tag("")
                ForEach(packNames, id: \.self) { Text($0).tag($0) }
            }
            .fixedSize()
            TextField("검색 (메모 · 태그 · 파일 이름, #태그)", text: $query)
                .textFieldStyle(.roundedBorder)
                .onExitCommand { query = "" }
            Text("\(shown.count)개").font(.system(size: 12).monospacedDigit()).foregroundStyle(.secondary)
            Button("새로고침", action: reload)
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
    }

    private var bulkBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Button(targets.count == shown.count ? "선택 해제" : "보이는 것 모두 선택") {
                    if targets.count == shown.count { checked.subtract(shown.map(\.id)) } else { checked.formUnion(shown.map(\.id)) }
                }
                Text("\(targets.count)개 선택").font(.system(size: 12).monospacedDigit()).foregroundStyle(.secondary)
                Spacer()
                Button("붙이기") { bulk(add: true) }
                    .disabled(pending.isEmpty || targets.isEmpty)
                Button("떼기") { bulk(add: false) }
                    .disabled(pending.isEmpty || targets.isEmpty)
            }
            Flow {
                Text("붙이거나 뗄 태그:").font(.system(size: 12)).foregroundStyle(.secondary).padding(.vertical, 4)
                ForEach(bulkTags, id: \.self) { t in
                    Button { bulkTags.removeAll { $0 == t } } label: {
                        Label("#" + t, systemImage: "xmark")
                            .font(.system(size: 12))
                            .padding(.horizontal, 8).padding(.vertical, 3)
                            .background(Capsule().fill(Color.accentColor.opacity(0.22)))
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .help("목록에서 빼기")
                }
                let unused = store.allTags.filter { !bulkTags.contains($0) }
                Menu {
                    ForEach(unused, id: \.self) { t in Button("#" + t) { bulkTags.append(t) } }
                } label: {
                    Label("태그 고르기", systemImage: "tag").font(.system(size: 12))
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .disabled(unused.isEmpty)
                TextField("+ 새 태그", text: $bulkTag)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 130)
                    .onSubmit {
                        bulkTags += Core.parseTags(bulkTag).filter { !bulkTags.contains($0) }
                        bulkTag = ""
                    }
            }
        }
        .disabled(shown.isEmpty)
        .padding(.horizontal, 16).padding(.vertical, 8)
    }

    /// Chosen tags plus one typed but not yet entered.
    private var pending: [String] { bulkTags + Core.parseTags(bulkTag).filter { !bulkTags.contains($0) } }

    private func bulk(add: Bool) {
        let t = pending
        guard !t.isEmpty, !targets.isEmpty else { return }
        store.tags = add ? Core.editTags(store.tags, ids: targets, add: t) : Core.editTags(store.tags, ids: targets, remove: t)
    }
}

private struct ManagerRow: View {
    let item: EmoticonView.Item
    let store: EmoticonStore
    @Binding var checked: Bool
    @State private var newTag = ""

    var body: some View {
        let tags = store.tags[item.id] ?? []
        HStack(alignment: .top, spacing: 12) {
            Toggle("선택", isOn: $checked).labelsHidden().toggleStyle(.checkbox).padding(.top, 22)
            AnimatedImage(url: item.url).frame(width: 64, height: 64)
            VStack(alignment: .leading, spacing: 6) {
                Text("\(item.pack) · \(item.url.lastPathComponent)")
                    .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                TextField("메모 (⌥↩ 줄바꿈)", text: Binding(get: { store.notes[item.id] ?? "" },
                                                        set: { store.notes[item.id] = $0 }), axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(1...5)
                Flow {
                    ForEach(tags, id: \.self) { t in
                        Button { store.tags = Core.editTags(store.tags, ids: [item.id], remove: [t]) } label: {
                            Label("#" + t, systemImage: "xmark")
                                .font(.system(size: 12))
                                .padding(.horizontal, 8).padding(.vertical, 3)
                                .background(Capsule().fill(Color.accentColor.opacity(0.22)))
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .help("태그 떼기")
                    }
                    let unused = store.allTags.filter { !tags.contains($0) }
                    Menu {
                        ForEach(unused, id: \.self) { t in
                            Button("#" + t) { store.tags = Core.editTags(store.tags, ids: [item.id], add: [t]) }
                        }
                    } label: {
                        Label("태그 고르기", systemImage: "tag")
                            .font(.system(size: 12))
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .disabled(unused.isEmpty)
                    .help("쓰던 태그 붙이기")
                    TextField("+ 새 태그", text: $newTag)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 110)
                        .onSubmit {
                            store.tags = Core.editTags(store.tags, ids: [item.id], add: Core.parseTags(newTag))
                            newTag = ""
                        }
                }
            }
        }
        .padding(.vertical, 10)
    }
}
