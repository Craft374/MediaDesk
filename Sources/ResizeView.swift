import SwiftUI
import AppKit
import UniformTypeIdentifiers

enum ResizeMode: String, CaseIterable, Identifiable {
    case percent, capacity
    var id: Self { self }
    var title: String { self == .percent ? "비율로 줄이기" : "용량 맞추기" }
}

struct SizeOption: Identifiable, Hashable {
    enum Kind: Hashable { case percent(Int), bytes(Int) }
    let kind: Kind
    let isCustom: Bool
    let title: String

    /// Custom rows carry a "c" prefix: typing 75 into the custom field would
    /// otherwise collide with the preset 75% row and hand ForEach two identical
    /// ids. Still per-value, so the result cache keeps working.
    var id: String {
        let base = switch kind {
        case .percent(let p): "p\(p)"
        case .bytes(let b):   "b\(b)"
        }
        return isCustom ? "c\(base)" : base
    }
}

@MainActor @Observable
final class ResizeModel {
    var url: URL?
    var meta: Core.ImageMeta?
    var preview: NSImage?
    var loading = false
    var status: String?
    var toast: String?

    var mode: ResizeMode = .percent { didSet { selected = defaultSelection; compute() } }
    var customPercent = 60
    var customMB = 5.0
    var percentDraft = "60"
    var mbDraft = "5"

    var results: [String: Core.Encoded] = [:]
    var busy: Set<String> = []
    var selected: String?

    private var jobs: [String: Task<Void, Never>] = [:]
    private var generation = 0

    // MARK: Options

    var customBytes: Int { max(50_000, Int(customMB * 1_000_000)) }

    var options: [SizeOption] {
        switch mode {
        case .percent:
            return [25, 50, 75].map { SizeOption(kind: .percent($0), isCustom: false, title: "\($0)%") }
                + [SizeOption(kind: .percent(customPercent), isCustom: true, title: "직접 입력")]
        case .capacity:
            return [8, 20].map { SizeOption(kind: .bytes($0 * 1_000_000), isCustom: false, title: "\($0) MB") }
                + [SizeOption(kind: .bytes(customBytes), isCustom: true, title: "직접 입력")]
        }
    }

    var defaultSelection: String { mode == .percent ? "p50" : "b8000000" }
    var selectedResult: Core.Encoded? { selected.flatMap { results[$0] } }

    // MARK: Input

    func load(_ candidate: URL) {
        guard Core.isSupportedImage(candidate) else {
            status = "지원하지 않는 형식입니다. RAW 파일은 리사이즈 대상이 아닙니다."
            return
        }
        generation += 1
        let gen = generation
        jobs.values.forEach { $0.cancel() }
        jobs.removeAll()
        results.removeAll()
        busy.removeAll()
        status = nil
        url = candidate
        meta = nil
        preview = nil
        selected = defaultSelection
        loading = true

        Task {
            let loaded = await Task.detached(priority: .userInitiated) {
                (Core.meta(of: candidate), Core.thumbnail(candidate, maxPixel: 1600))
            }.value
            guard gen == generation else { return }
            loading = false
            guard let m = loaded.0 else {
                status = "이미지를 읽을 수 없습니다."
                url = nil
                return
            }
            meta = m
            if let cg = loaded.1 {
                preview = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
            }
            compute()
        }
    }

    func clear() {
        generation += 1
        jobs.values.forEach { $0.cancel() }
        jobs.removeAll()
        url = nil; meta = nil; preview = nil; status = nil
        results.removeAll(); busy.removeAll()
    }

    /// Encodes every visible option off the main thread. Results are cached by
    /// option id, so flipping between modes or back to a previous custom value
    /// is instant.
    func compute() {
        guard let source = url, meta != nil else { return }
        let gen = generation
        for option in options where results[option.id] == nil && jobs[option.id] == nil {
            let id = option.id
            let kind = option.kind
            busy.insert(id)
            jobs[id] = Task {
                let encoded = await Task.detached(priority: .userInitiated) { () -> Core.Encoded? in
                    switch kind {
                    case .percent(let p): return Core.encode(source, scale: Double(p) / 100)
                    case .bytes(let b):   return Core.fitToBytes(source, targetBytes: b)
                    }
                }.value
                guard gen == generation else { return }
                if let encoded { results[id] = encoded }
                busy.remove(id)
                jobs[id] = nil
            }
        }
    }

    /// Enter always picks the custom row; focus loss only when the value
    /// changed, so clicking a preset row out of the field keeps that click.
    func commitPercent(select: Bool = true) {
        let old = customPercent
        if let v = Int(percentDraft.trimmingCharacters(in: .whitespaces)), (1...100).contains(v) {
            customPercent = v
            compute()
        }
        percentDraft = "\(customPercent)"
        if select || customPercent != old { selected = options.last?.id }   // custom row is always last
    }

    func commitMB(select: Bool = true) {
        let old = customMB
        if let v = Double(mbDraft.trimmingCharacters(in: .whitespaces)), v >= 0.05, v <= 5000 {
            customMB = v
            compute()
        }
        mbDraft = customMB == customMB.rounded() ? "\(Int(customMB))" : "\(customMB)"
        if select || customMB != old { selected = options.last?.id }
    }

    // MARK: Clipboard
    //
    // Screenshot tools differ in what they leave on the pasteboard. A real file
    // path beats raw bitmap data (original bytes, real filename), so try in
    // that order — the middle case is clipaste, which pastes a bare path string.

    func paste() {
        let pb = NSPasteboard.general

        if let urls = pb.readObjects(forClasses: [NSURL.self]) as? [URL],
           let u = urls.first(where: Core.isSupportedImage) ?? urls.first {
            load(u)
            return
        }
        if let text = pb.string(forType: .string), let u = Core.normalizeToFileURL(text) {
            load(u)
            return
        }
        for (type, ext) in [(NSPasteboard.PasteboardType.png, "png"), (.tiff, "tiff")] {
            guard let data = pb.data(forType: type) else { continue }
            let tmp = URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("pasted-\(UUID().uuidString).\(ext)")
            if (try? data.write(to: tmp)) != nil { load(tmp); return }
        }
        status = "클립보드에 이미지가 없습니다."
    }

    /// ⌘C/⌘S while the four options are still encoding used to be a silent
    /// no-op — the button was simply disabled. For a 4000×6000 source that
    /// window is several seconds, which is exactly "안 될 때가 있는데 조건을 모르겠다".
    private var notReadyMessage: String {
        if url == nil { return "이미지를 먼저 불러오세요." }
        return busy.isEmpty ? "결과를 만들지 못했습니다." : "계산 중입니다. 잠시 후 다시 시도하세요."
    }

    /// Shared by copy and save so the pasted file and the saved file get the
    /// exact same name.
    private func outputName(_ e: Core.Encoded) -> String? {
        guard let source = url else { return nil }
        let ext = UTType(e.uti)?.preferredFilenameExtension ?? source.pathExtension
        return "\(source.deletingPathExtension().lastPathComponent)_\(e.width)x\(e.height).\(ext)"
    }

    func copyResult() {
        guard let e = selectedResult else { status = notReadyMessage; return }
        let data = e.data, uti = e.uti
        let name = outputName(e)
        Task {
            let item = NSPasteboardItem()

            // Copy the encoded bytes as a real file, not just a bitmap. Pasting a
            // bare image into Preview or an Electron app (Slack/Kakao) re-encodes
            // it to a full-res PNG — a 12MB fitted JPEG lands as 50MB+. A file URL
            // lets those targets attach the JPEG as-is.
            // ponytail: temp file lingers until the OS clears its temp dir.
            if let name, let file = await Task.detached(priority: .userInitiated, operation: { () -> URL? in
                let dir = URL(fileURLWithPath: NSTemporaryDirectory())
                    .appendingPathComponent("clip-\(UUID().uuidString)", isDirectory: true)
                guard (try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)) != nil
                else { return nil }
                let file = dir.appendingPathComponent(name)
                return (try? data.write(to: file)) != nil ? file : nil
            }).value {
                item.setString(file.absoluteString, forType: .fileURL)
            }

            item.setData(data, forType: NSPasteboard.PasteboardType(uti))
            // JPEG/PNG/TIFF already paste everywhere. HEIC and WebP are the ones
            // that land on the board as the only flavour nothing can read — and
            // the PNG re-encode is full-res, so it stays off the main thread.
            let universal = [UTType.jpeg.identifier, UTType.png.identifier, UTType.tiff.identifier]
            if !universal.contains(uti) {
                let png = await Task.detached(priority: .userInitiated) { Core.pngData(data) }.value
                if let png { item.setData(png, forType: .png) }
            }
            NSPasteboard.general.clearContents()
            guard NSPasteboard.general.writeObjects([item]) else {
                status = "클립보드에 복사하지 못했습니다."
                return
            }
            status = nil
            flash("클립보드에 복사됨 · \(e.width) × \(e.height)")
        }
    }

    func saveResult() {
        guard let e = selectedResult, let name = outputName(e) else { status = notReadyMessage; return }
        status = nil
        Panels.save(e.data, name: name, uti: e.uti) { ok in
            if ok { self.flash("저장 완료") }
        }
    }

    private func flash(_ message: String) {
        toast = message
        Task {
            try? await Task.sleep(nanoseconds: 1_600_000_000)
            if toast == message { toast = nil }
        }
    }
}

// MARK: - View

@MainActor
struct ResizeView: View {
    @Bindable var model: ResizeModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var over = false
    @FocusState private var editingCustom: Bool

    var body: some View {
        ZStack {
            if model.url == nil {
                emptyState
            } else {
                HStack(spacing: 18) {
                    previewPane
                    controlPane.frame(width: 328)
                        .onChange(of: editingCustom) {
                            guard !editingCustom else { return }
                            if model.mode == .percent { model.commitPercent(select: false) }
                            else { model.commitMB(select: false) }
                        }
                }
                .padding(20)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .dropDestination(for: URL.self) { items, _ in
            guard let u = items.first else { return false }
            model.load(u)
            return true
        } isTargeted: { over = $0 }
        .overlay(alignment: .bottom) { toast }
        .uiAnimation(value: model.url)
        .uiAnimation(value: over)
        .uiAnimation(.snappy(duration: 0.2), value: model.toast)
    }

    // MARK: Empty

    private var emptyState: some View {
        VStack(spacing: 18) {
            Image(systemName: "photo.on.rectangle.angled")
                .font(.system(size: 46, weight: .ultraLight))
                .foregroundStyle(.tertiary)
            VStack(spacing: 5) {
                Text("이미지를 여기에 놓으세요")
                    .font(.system(size: 17, weight: .semibold))
                Text("드래그 앤 드롭 · 붙여넣기 · 파일 선택 (RAW 제외)")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 10) {
                Button { model.paste() } label: { Label("붙여넣기", systemImage: "doc.on.clipboard") }
                    .keyboardShortcut("v", modifiers: .command)
                Button { Panels.chooseImage { model.load($0) } } label: {
                    Label("파일 선택", systemImage: "folder")
                }
            }
            .controlSize(.large)
            .padding(.top, 2)

            if let s = model.status {
                Text(s).font(.system(size: 12)).foregroundStyle(.orange).padding(.top, 4)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(40)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous)
            .fill(over ? Color.accentColor.opacity(0.10) : .clear))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous)
            .strokeBorder(over ? Color.accentColor : Color(nsColor: .separatorColor).opacity(0.8),
                          style: StrokeStyle(lineWidth: over ? 2 : 1, dash: over ? [] : [7, 6])))
        .padding(24)
    }

    // MARK: Preview

    private var previewPane: some View {
        VStack(spacing: 12) {
            ZStack {
                if let image = model.preview {
                    Image(nsImage: image)
                        .resizable()
                        .interpolation(.high)
                        .scaledToFit()
                        .padding(14)
                } else if model.loading {
                    ProgressView().controlSize(.small)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .card()

            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(model.url?.lastPathComponent ?? "")
                        .font(.system(size: 12, weight: .semibold))
                        .lineLimit(1).truncationMode(.middle)
                    if let m = model.meta {
                        Text("원본 \(m.width) × \(m.height) · \(Core.formatBytes(m.byteSize))")
                            .font(.system(size: 11).monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 8)
                Button { model.paste() } label: { Image(systemName: "doc.on.clipboard") }
                    .keyboardShortcut("v", modifiers: .command)
                    .help("클립보드에서 붙여넣기 (⌘V)")
                Button { Panels.chooseImage { model.load($0) } } label: { Image(systemName: "folder") }
                    .help("다른 이미지 열기")
                Button { model.clear() } label: { Image(systemName: "xmark") }
                    .help("비우기")
            }
            .buttonStyle(.bordered)
            .frame(height: 34)
        }
    }

    // MARK: Controls

    private var controlPane: some View {
        VStack(spacing: 14) {
            Picker("", selection: $model.mode) {
                ForEach(ResizeMode.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            VStack(spacing: 8) {
                ForEach(model.options) { option in
                    optionRow(option)
                }
            }

            if let s = model.status {
                Text(s).font(.system(size: 11)).foregroundStyle(.orange)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            Spacer(minLength: 0)

            VStack(spacing: 8) {
                Button { model.copyResult() } label: {
                    Label("이미지 복사", systemImage: "doc.on.doc").frame(maxWidth: .infinity)
                }
                .keyboardShortcut("c", modifiers: .command)
                Button { model.saveResult() } label: {
                    Label("다른 이름으로 저장", systemImage: "square.and.arrow.down").frame(maxWidth: .infinity)
                }
                .keyboardShortcut("s", modifiers: .command)
                .buttonStyle(.borderedProminent)
            }
            .controlSize(.large)
            // Deliberately not .disabled — the shortcut has to reach the handler
            // so it can say why nothing happened instead of dying silently.
        }
    }

    private func optionRow(_ option: SizeOption) -> some View {
        let selected = model.selected == option.id
        let result = model.results[option.id]
        let busy = model.busy.contains(option.id)

        return HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                if option.isCustom {
                    HStack(spacing: 5) {
                        if model.mode == .percent {
                            TextField("", text: $model.percentDraft)
                                .textFieldStyle(.plain)
                                .font(.system(size: 14, weight: .semibold).monospacedDigit())
                                .frame(width: 34)
                                .focused($editingCustom)
                                .onSubmit { model.commitPercent() }
                            Text("%").font(.system(size: 13, weight: .medium)).foregroundStyle(.secondary)
                        } else {
                            TextField("", text: $model.mbDraft)
                                .textFieldStyle(.plain)
                                .font(.system(size: 14, weight: .semibold).monospacedDigit())
                                .frame(width: 34)
                                .focused($editingCustom)
                                .onSubmit { model.commitMB() }
                            Text("MB").font(.system(size: 13, weight: .medium)).foregroundStyle(.secondary)
                        }
                    }
                } else {
                    Text(option.title)
                        .font(.system(size: 14, weight: .semibold).monospacedDigit())
                }
                detail(result: result, busy: busy)
            }
            Spacer(minLength: 0)
            Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                .font(.system(size: 15))
                .foregroundStyle(selected ? Color.accentColor : Color.secondary.opacity(0.4))
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 10)
        .frame(height: 56)
        .background(RoundedRectangle(cornerRadius: 11, style: .continuous)
            .fill(selected ? Color.accentColor.opacity(0.12) : Color(nsColor: .controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous)
            .strokeBorder(selected ? Color.accentColor.opacity(0.9) : Color(nsColor: .separatorColor).opacity(0.7),
                          lineWidth: selected ? 1.5 : 1))
        .contentShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
        .onTapGesture { model.selected = option.id }
        .uiAnimation(value: selected)
    }

    @ViewBuilder
    private func detail(result: Core.Encoded?, busy: Bool) -> some View {
        if busy {
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini).scaleEffect(0.7)
                Text("계산 중").font(.system(size: 11)).foregroundStyle(.secondary)
            }
            .frame(height: 14)
        } else if let r = result, let m = model.meta {
            let delta = 100.0 - Double(r.byteSize) / Double(max(m.byteSize, 1)) * 100
            let unchanged = r.byteSize == m.byteSize && r.width == m.width
            Text(unchanged
                 ? "원본 그대로 · 이미 목표 용량 이하"
                 : "\(r.width) × \(r.height) · \(Core.formatBytes(r.byteSize)) · \(delta >= 0 ? "−" : "+")\(abs(Int(delta.rounded())))%")
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(height: 14)
        } else {
            Text("계산 실패").font(.system(size: 11)).foregroundStyle(.tertiary).frame(height: 14)
        }
    }

    @ViewBuilder
    private var toast: some View {
        if let t = model.toast {
            Label(t, systemImage: "checkmark.circle.fill")
                .font(.system(size: 12, weight: .medium))
                .padding(.horizontal, 14).padding(.vertical, 9)
                .background(Capsule().fill(.regularMaterial))
                .overlay(Capsule().strokeBorder(Color(nsColor: .separatorColor), lineWidth: 1))
                .padding(.bottom, 26)
                .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
        }
    }
}
