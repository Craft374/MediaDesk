import SwiftUI
import AppKit
import AVKit
import UniformTypeIdentifiers

// MARK: - Mode 5: video
//
// Three jobs behind one tab: fit to a size, scale down, trim. All three feed
// the same `Video.transcode`; they differ only in the `Core.VideoPlan` they
// build. The plan (and its size estimate) is pure and recomputed live; the
// encode is the one slow, cancellable, progress-reporting step.

enum VideoMode: String, CaseIterable, Identifiable {
    case fit, resize, trim
    var id: Self { self }
    var title: String {
        switch self {
        case .fit:    return "용량 맞추기"
        case .resize: return "크기 줄이기"
        case .trim:   return "자르기"
        }
    }
}

enum FitStyle: String, CaseIterable, Identifiable {
    case preset, order, manual
    var id: Self { self }
    var title: String {
        switch self {
        case .preset: return "프리셋"
        case .order:  return "순서 직접"
        case .manual: return "값 직접"
        }
    }
}

enum ResizeStyle: String, CaseIterable, Identifiable {
    case percent, dimensions
    var id: Self { self }
    var title: String { self == .percent ? "비율" : "크기 지정" }
}

@MainActor @Observable
final class VideoModel {
    var url: URL?
    var spec: Core.VideoSpec?
    var loading = false
    var status: String?
    var toast: String?

    // Observed: the preview pane swaps in/out when this goes non-nil/nil.
    var player: AVPlayer?

    var mode: VideoMode = .fit

    // Mode 1: fit to size
    var targetMB = 20.0
    var targetDraft = "20"
    var fitStyle: FitStyle = .preset
    var presetID = "general"
    var stepOrder: [Core.ReductionStep] = Core.defaultReductionOrder
    // Mode 1 · manual values
    var manualHeightDraft = ""
    var manualFpsDraft = ""
    var manualVideoKbpsDraft = ""
    var manualAudioKbpsDraft = ""
    var manualHEVC = true

    // Mode 2: resize
    var resizeStyle: ResizeStyle = .percent
    var percent = 50
    var percentDraft = "50"
    var widthDraft = ""
    var heightDraft = ""

    // Mode 3: trim
    var trimStart = 0.0
    var trimEnd = 0.0

    // Run
    var running = false
    var progress = 0.0
    var pass = 1               // 2+ while a corrective (size-fitting) encode runs
    var result: Video.Output?
    var resultTarget: Int?     // the target `result` was fitted to, if any
    var errorText: String?
    @ObservationIgnored private var job: Task<Void, Never>?
    @ObservationIgnored private var startedAt: Date?
    @ObservationIgnored private var generation = 0

    var preset: Core.ContentPreset {
        Core.contentPresets.first { $0.id == presetID } ?? Core.contentPresets[0]
    }

    var targetBytes: Int { max(200_000, Int(targetMB * 1_000_000)) }

    var etaText: String {
        guard running, let s = startedAt, progress >= 0.03, progress < 1 else { return "" }
        let elapsed = Date().timeIntervalSince(s)
        return Core.formatETA(elapsed * (1 - progress) / progress)
    }

    /// The live plan for whatever mode/inputs are showing. Pure, instant.
    var plan: Core.VideoPlan? {
        guard let spec else { return nil }
        switch mode {
        case .fit:
            switch fitStyle {
            case .preset:
                return Core.planReduction(spec: spec, targetBytes: targetBytes, preset: preset)
            case .order:
                return Core.planReduction(spec: spec, targetBytes: targetBytes,
                                          order: stepOrder, preset: preset)
            case .manual:
                let h = Int(manualHeightDraft) ?? spec.height
                let fps = Double(manualFpsDraft) ?? spec.fps
                let vb = (Int(manualVideoKbpsDraft).map { $0 * 1000 }) ?? spec.videoBitrate
                let ab = (Int(manualAudioKbpsDraft).map { $0 * 1000 }) ?? spec.audioBitrate
                return Core.manualVideoPlan(spec: spec, height: h, fps: fps,
                                            videoBitrate: vb, audioBitrate: ab, useHEVC: manualHEVC)
            }
        case .resize:
            let (w, h) = resizeTarget(spec)
            return Core.scaleVideoPlan(spec: spec, width: w, height: h)
        case .trim:
            return Core.trimVideoPlan(spec: spec, start: trimStart, end: trimEnd)
        }
    }

    private func resizeTarget(_ spec: Core.VideoSpec) -> (Int, Int) {
        switch resizeStyle {
        case .percent:
            let f = Double(max(1, min(100, percent))) / 100
            return (Int((Double(spec.width) * f).rounded()), Int((Double(spec.height) * f).rounded()))
        case .dimensions:
            let w = Int(widthDraft) ?? spec.width
            let h = Int(heightDraft) ?? spec.height
            return (w, h)
        }
    }

    var trimmedDuration: Double { max(0, trimEnd - trimStart) }

    // MARK: Input

    func openPanel() {
        let p = NSOpenPanel()
        p.canChooseFiles = true
        p.canChooseDirectories = false
        p.allowsMultipleSelection = false
        p.allowedContentTypes = [.movie, .video, .mpeg4Movie, .quickTimeMovie]
        p.prompt = "열기"
        if let w = NSApp.keyWindow ?? NSApp.mainWindow {
            p.beginSheetModal(for: w) { if $0 == .OK, let u = p.url { self.load(u) } }
        } else if p.runModal() == .OK, let u = p.url {
            load(u)
        }
    }

    func paste() {
        let pb = NSPasteboard.general
        if let urls = pb.readObjects(forClasses: [NSURL.self]) as? [URL],
           let u = urls.first(where: Core.isSupportedVideo) ?? urls.first {
            load(u)
            return
        }
        if let text = pb.string(forType: .string), let u = Core.normalizeToFileURL(text),
           Core.isSupportedVideo(u) {
            load(u)
            return
        }
        status = "클립보드에 영상이 없습니다."
    }

    func load(_ candidate: URL) {
        guard Core.isSupportedVideo(candidate) else {
            status = "지원하지 않는 형식입니다. 영상 파일을 넣어 주세요."
            return
        }
        generation += 1
        let gen = generation
        job?.cancel()
        running = false
        progress = 0
        result = nil
        errorText = nil
        status = nil
        url = candidate
        spec = nil
        player = AVPlayer(url: candidate)
        loading = true

        Task {
            let probed = await Video.spec(of: candidate)
            guard gen == generation else { return }
            loading = false
            guard let s = probed else {
                status = "영상을 읽을 수 없습니다."
                url = nil
                player = nil
                return
            }
            spec = s
            trimStart = 0
            trimEnd = s.duration
            targetMB = min(20, (Double(Core.fileSize(candidate) ?? 20_000_000) / 1_000_000 * 0.5)).rounded()
            targetDraft = "\(Int(targetMB))"
            manualHeightDraft = "\(s.height)"
            manualFpsDraft = "\(Int(s.fps.rounded()))"
            manualVideoKbpsDraft = "\(s.videoBitrate / 1000)"
            manualAudioKbpsDraft = "\(s.audioBitrate / 1000)"
            widthDraft = "\(s.width)"
            heightDraft = "\(s.height)"
        }
    }

    func clear() {
        generation += 1
        job?.cancel()
        player?.pause()
        player = nil
        url = nil
        spec = nil
        result = nil
        errorText = nil
        status = nil
        running = false
        progress = 0
    }

    // MARK: Run

    var ready: Bool {
        guard spec != nil, !running else { return false }
        if mode == .trim { return trimmedDuration >= 0.2 }
        return true
    }

    func run() {
        commitDrafts()
        guard let url, let spec, let plan, !running else { return }
        let mode = self.mode
        // "값 직접 입력" means the numbers are the user's — don't let the
        // size-fitting corrective pass quietly lower them.
        let target = (mode == .fit && fitStyle != .manual) ? targetBytes : nil
        // Mode 3 is a plain cut → passthrough remux, no re-encode.
        let trimRange: CMTimeRange? = mode == .trim
            ? CMTimeRange(start: CMTime(seconds: trimStart, preferredTimescale: 600),
                          end: CMTime(seconds: min(trimEnd, spec.duration), preferredTimescale: 600))
            : nil

        generation += 1
        let gen = generation
        running = true
        progress = 0
        pass = 1
        result = nil
        errorText = nil
        status = nil
        startedAt = Date()

        let onProgress: @Sendable (Double) -> Void = { p in
            Task { @MainActor in
                guard gen == self.generation else { return }
                self.progress = max(self.progress, min(1, p))
            }
        }
        resultTarget = target
        let onCorrectivePass: @Sendable (Int) -> Void = { n in
            Task { @MainActor in
                guard gen == self.generation else { return }
                self.pass = n
                self.progress = 0
                self.startedAt = Date()
            }
        }

        job = Task {
            let outcome: Result<Video.Output, Error>
            do {
                let o: Video.Output
                if let trimRange {
                    o = try await Video.passthroughTrim(source: url, range: trimRange,
                                                        progress: onProgress,
                                                        isCancelled: { Task.isCancelled })
                } else {
                    o = try await Video.transcode(source: url, plan: plan, targetBytes: target,
                                                  onCorrectivePass: onCorrectivePass,
                                                  progress: onProgress,
                                                  isCancelled: { Task.isCancelled })
                }
                outcome = .success(o)
            } catch {
                outcome = .failure(error)
            }
            guard gen == generation else { return }
            switch outcome {
            case .success(let o): result = o; progress = 1
            case .failure(let e): errorText = e.localizedDescription
            }
            running = false
        }
    }

    func cancel() { job?.cancel() }

    /// Typed values only reach the plan once committed — on Enter, focus loss,
    /// or here at the start of a run, so 변환 시작 never uses a stale target.
    func commitDrafts() {
        if let v = Double(targetDraft.trimmingCharacters(in: .whitespaces)), v >= 0.2, v <= 5000 {
            targetMB = v
        }
        targetDraft = targetMB == targetMB.rounded() ? "\(Int(targetMB))" : "\(targetMB)"
        if let v = Int(percentDraft.trimmingCharacters(in: .whitespaces)) { percent = min(100, max(1, v)) }
        percentDraft = "\(percent)"
    }

    // MARK: Output

    private func outputName() -> String {
        let base = url?.deletingPathExtension().lastPathComponent ?? "video"
        let ext = result?.url.pathExtension ?? "mp4"
        switch mode {
        case .fit:    return "\(base)_\(Int(targetMB))MB.\(ext)"
        case .resize: return "\(base)_\(plan?.width ?? 0)x\(plan?.height ?? 0).\(ext)"
        case .trim:   return "\(base)_trim.\(ext)"
        }
    }

    func saveResult() {
        guard let out = result else { status = "결과가 아직 없습니다."; return }
        Panels.save(fileAt: out.url, name: outputName()) { ok in
            if ok { self.flash("저장 완료") } else { self.status = "저장하지 못했습니다." }
        }
    }

    func copyResult() {
        guard let out = result else { status = "결과가 아직 없습니다."; return }
        let item = NSPasteboardItem()
        item.setString(out.url.absoluteString, forType: .fileURL)
        NSPasteboard.general.clearContents()
        if NSPasteboard.general.writeObjects([item]) {
            flash("클립보드에 복사됨")
        } else {
            status = "클립보드에 복사하지 못했습니다."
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
struct VideoView: View {
    @Bindable var model: VideoModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var over = false
    @FocusState private var editingDraft: Bool

    var body: some View {
        ZStack {
            if model.url == nil {
                emptyState
            } else {
                HStack(spacing: 18) {
                    previewPane
                    controlPane.frame(width: 340)
                        .onChange(of: editingDraft) { if !editingDraft { model.commitDrafts() } }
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
            Image(systemName: "film")
                .font(.system(size: 46, weight: .ultraLight))
                .foregroundStyle(.tertiary)
            VStack(spacing: 5) {
                Text("영상을 여기에 놓으세요")
                    .font(.system(size: 17, weight: .semibold))
                Text("드래그 앤 드롭 · 붙여넣기 · 파일 선택")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 10) {
                Button { model.paste() } label: { Label("붙여넣기", systemImage: "doc.on.clipboard") }
                    .keyboardShortcut("v", modifiers: .command)
                Button { model.openPanel() } label: { Label("파일 선택", systemImage: "folder") }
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
                if let player = model.player {
                    VideoPlayer(player: player)
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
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
                    if let s = model.spec {
                        Text("원본 \(s.width) × \(s.height) · \(Int(s.fps.rounded()))fps · "
                             + "\(Core.formatTimecode(s.duration)) · "
                             + Core.formatBytes(model.url.flatMap(Core.fileSize) ?? 0))
                            .font(.system(size: 11).monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 8)
                Button { model.paste() } label: { Image(systemName: "doc.on.clipboard") }
                    .keyboardShortcut("v", modifiers: .command)
                    .help("붙여넣기 (⌘V)")
                Button { model.openPanel() } label: { Image(systemName: "folder") }
                    .help("다른 영상 열기")
                Button { model.clear() } label: { Image(systemName: "xmark") }
                    .help("비우기")
            }
            .buttonStyle(.bordered)
            .frame(height: 34)
        }
    }

    // MARK: Controls

    private var controlPane: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: 14) {
                    Picker("", selection: $model.mode) {
                        ForEach(VideoMode.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()

                    switch model.mode {
                    case .fit:    fitControls
                    case .resize: resizeControls
                    case .trim:   trimControls
                    }

                    estimateCard

                    if let s = model.status {
                        Text(s).font(.system(size: 11)).foregroundStyle(.orange)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(.bottom, 10)
            }
            runBar
        }
        .uiAnimation(value: model.mode)
        .uiAnimation(value: model.fitStyle)
        .uiAnimation(value: model.running)
    }

    // MARK: Mode 1 — fit

    private var fitControls: some View {
        VStack(spacing: 12) {
            HStack(spacing: 6) {
                Text("목표 용량").font(.system(size: 12)).foregroundStyle(.secondary)
                Spacer(minLength: 0)
                TextField("", text: $model.targetDraft)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 13, weight: .semibold).monospacedDigit())
                    .frame(width: 60)
                    .focused($editingDraft)
                    .onSubmit { model.commitDrafts() }
                Text("MB").font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
            }

            Picker("", selection: $model.fitStyle) {
                ForEach(FitStyle.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            switch model.fitStyle {
            case .preset: presetPicker
            case .order:  orderList
            case .manual: manualFields
            }
        }
        .padding(12)
        .card(12)
    }

    private var presetPicker: some View {
        VStack(spacing: 8) {
            ForEach(Core.contentPresets) { p in
                let on = model.presetID == p.id
                VStack(alignment: .leading, spacing: 2) {
                    Text(p.title).font(.system(size: 12, weight: .semibold))
                    Text(p.detail).font(.system(size: 10.5)).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 11).padding(.vertical, 8)
                .background(RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(on ? Color.accentColor.opacity(0.12) : Color(nsColor: .controlBackgroundColor)))
                .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(on ? Color.accentColor : Color(nsColor: .separatorColor).opacity(0.6),
                                  lineWidth: on ? 1.5 : 1))
                .contentShape(Rectangle())
                .onTapGesture { model.presetID = p.id }
            }
            stepOrderReadout(model.preset.order)
        }
    }

    private var orderList: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("먼저 줄일 항목을 위로 끌어 옮기세요.")
                .font(.system(size: 11)).foregroundStyle(.secondary)
            List {
                ForEach(model.stepOrder) { step in
                    HStack(spacing: 8) {
                        Image(systemName: "line.3.horizontal").foregroundStyle(.tertiary)
                        Text(step.title).font(.system(size: 12))
                        Spacer(minLength: 0)
                    }
                    .listRowInsets(EdgeInsets(top: 2, leading: 4, bottom: 2, trailing: 4))
                }
                .onMove { from, to in model.stepOrder.move(fromOffsets: from, toOffset: to) }
            }
            .listStyle(.plain)
            .frame(height: 190)
            .scrollContentBackground(.hidden)
        }
    }

    private var manualFields: some View {
        VStack(spacing: 8) {
            manualRow("높이", $model.manualHeightDraft, "px")
            manualRow("FPS", $model.manualFpsDraft, "")
            manualRow("영상 비트레이트", $model.manualVideoKbpsDraft, "kbps")
            if model.spec?.hasAudio == true {
                manualRow("오디오 비트레이트", $model.manualAudioKbpsDraft, "kbps")
            }
            Toggle("HEVC로 인코딩", isOn: $model.manualHEVC)
                .font(.system(size: 11)).toggleStyle(.checkbox)
                .frame(maxWidth: .infinity, alignment: .leading)
            Text("입력한 값 그대로 인코딩합니다. 목표 용량은 참고용입니다.")
                .font(.system(size: 10)).foregroundStyle(.tertiary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func manualRow(_ label: String, _ text: Binding<String>, _ unit: String) -> some View {
        HStack(spacing: 6) {
            Text(label).font(.system(size: 11)).foregroundStyle(.secondary)
            Spacer(minLength: 0)
            TextField("", text: text)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 12).monospacedDigit())
                .frame(width: 66)
            if !unit.isEmpty {
                Text(unit).font(.system(size: 10)).foregroundStyle(.tertiary).frame(width: 30, alignment: .leading)
            }
        }
    }

    private func stepOrderReadout(_ steps: [Core.ReductionStep]) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("줄이는 순서").font(.system(size: 10, weight: .semibold)).foregroundStyle(.tertiary)
            ForEach(Array(steps.enumerated()), id: \.offset) { i, s in
                Text("\(i + 1). \(s.title)").font(.system(size: 10)).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, 2)
    }

    // MARK: Mode 2 — resize

    private var resizeControls: some View {
        VStack(spacing: 12) {
            Picker("", selection: $model.resizeStyle) {
                ForEach(ResizeStyle.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            switch model.resizeStyle {
            case .percent:
                VStack(spacing: 8) {
                    HStack(spacing: 6) {
                        ForEach([25, 50, 75], id: \.self) { v in
                            let on = model.percent == v && model.percentDraft == "\(v)"
                            Button { model.percent = v; model.percentDraft = "\(v)" } label: {
                                Text("\(v)%").font(.system(size: 12, weight: on ? .semibold : .regular))
                                    .frame(maxWidth: .infinity).padding(.vertical, 6)
                            }
                            .buttonStyle(.plain)
                            .background(RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(on ? Color.accentColor.opacity(0.16) : Color(nsColor: .controlBackgroundColor)))
                            .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .strokeBorder(on ? Color.accentColor : Color(nsColor: .separatorColor).opacity(0.6),
                                              lineWidth: on ? 1.5 : 1))
                        }
                    }
                    HStack(spacing: 6) {
                        Text("직접").font(.system(size: 11)).foregroundStyle(.secondary)
                        Spacer(minLength: 0)
                        TextField("", text: $model.percentDraft)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 12).monospacedDigit())
                            .frame(width: 50)
                            .focused($editingDraft)
                            .onSubmit { model.commitDrafts() }
                        Text("%").font(.system(size: 11)).foregroundStyle(.tertiary)
                    }
                }
            case .dimensions:
                HStack(spacing: 8) {
                    TextField("너비", text: $model.widthDraft)
                        .textFieldStyle(.roundedBorder).font(.system(size: 12).monospacedDigit())
                    Text("×").foregroundStyle(.secondary)
                    TextField("높이", text: $model.heightDraft)
                        .textFieldStyle(.roundedBorder).font(.system(size: 12).monospacedDigit())
                }
            }
            Text("픽셀 수에 맞춰 비트레이트도 줄입니다. FPS·오디오는 그대로입니다.")
                .font(.system(size: 10)).foregroundStyle(.tertiary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(12)
        .card(12)
    }

    // MARK: Mode 3 — trim

    private var trimControls: some View {
        VStack(spacing: 12) {
            if let s = model.spec {
                trimSlider("시작", value: $model.trimStart, range: 0...(model.trimEnd - 0.1))
                    .onChange(of: model.trimStart) { seek(to: model.trimStart) }
                trimSlider("끝", value: $model.trimEnd, range: (model.trimStart + 0.1)...s.duration)
                    .onChange(of: model.trimEnd) { seek(to: model.trimEnd) }
                HStack {
                    Text("남는 길이").font(.system(size: 11)).foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                    Text(Core.formatTimecode(model.trimmedDuration))
                        .font(.system(size: 12, weight: .semibold).monospacedDigit())
                }
                Text("빠르게 자릅니다 (재인코딩 없음). 컷은 가장 가까운 키프레임에 맞춰집니다.")
                    .font(.system(size: 10)).foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(12)
        .card(12)
    }

    private func trimSlider(_ label: String, value: Binding<Double>, range: ClosedRange<Double>) -> some View {
        VStack(spacing: 3) {
            HStack {
                Text(label).font(.system(size: 11)).foregroundStyle(.secondary)
                Spacer()
                Text(Core.formatTimecode(value.wrappedValue))
                    .font(.system(size: 11, weight: .semibold).monospacedDigit())
            }
            Slider(value: value,
                   in: range.lowerBound <= range.upperBound ? range : range.lowerBound...range.lowerBound)
        }
    }

    private func seek(to seconds: Double) {
        model.player?.seek(to: CMTime(seconds: seconds, preferredTimescale: 600),
                           toleranceBefore: .zero, toleranceAfter: .zero)
    }

    // MARK: Estimate + run

    private var estimateCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let p = model.plan, let s = model.spec {
                HStack {
                    Text("예상 결과").font(.system(size: 12, weight: .semibold))
                    Spacer()
                    Text(Core.formatBytes(p.estimatedBytes))
                        .font(.system(size: 13, weight: .bold).monospacedDigit())
                        .foregroundStyle(p.hitFloor ? .orange : .primary)
                }
                Text(planLine(p, s))
                    .font(.system(size: 10.5).monospacedDigit())
                    .foregroundStyle(.secondary)
                if model.mode == .fit, !p.stepsApplied.isEmpty {
                    Text("적용: " + p.stepsApplied.map(\.title).joined(separator: " → "))
                        .font(.system(size: 10)).foregroundStyle(.tertiary)
                }
                if p.hitFloor {
                    Text("프리셋 하한으로는 목표보다 큽니다. 변환하면 비트레이트·해상도·FPS를 더 낮춰 목표에 맞춥니다.")
                        .font(.system(size: 10)).foregroundStyle(.orange)
                }
                if let r = model.result {
                    let over = model.resultTarget.map { r.bytes > $0 } ?? false
                    Divider().opacity(0.5)
                    HStack {
                        Text("실제 결과").font(.system(size: 12, weight: .semibold))
                        Spacer()
                        Text(Core.formatBytes(r.bytes))
                            .font(.system(size: 13, weight: .bold).monospacedDigit())
                    }
                    .foregroundStyle(over ? .orange : .green)
                    if r.width > 0 {
                        Text("\(r.width)×\(r.height)").font(.system(size: 10.5).monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    if over {
                        Text("가장 낮은 설정까지 줄여도 목표 용량보다 큽니다. 목표를 늘리거나 영상을 잘라 주세요.")
                            .font(.system(size: 10)).foregroundStyle(.orange)
                    }
                }
            } else {
                Text("영상을 불러오면 예상 용량이 표시됩니다.")
                    .font(.system(size: 11)).foregroundStyle(.tertiary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .card(12)
    }

    private func planLine(_ p: Core.VideoPlan, _ s: Core.VideoSpec) -> String {
        let dur = model.mode == .trim ? model.trimmedDuration : s.duration
        var parts = ["\(p.width)×\(p.height)", "\(Int(p.fps.rounded()))fps",
                     "영상 \(p.videoBitrate / 1000)k"]
        if p.audioBitrate > 0 { parts.append("오디오 \(p.audioBitrate / 1000)k") }
        if p.useHEVC { parts.append("HEVC") }
        parts.append(Core.formatTimecode(dur))
        return parts.joined(separator: " · ")
    }

    private var runBar: some View {
        VStack(spacing: 8) {
            if model.running {
                ProgressView(value: model.progress).progressViewStyle(.linear)
                    .animation(.linear(duration: 0.15), value: model.progress)
                HStack {
                    Text((model.pass >= 2 ? "용량 맞추는 중 (\(model.pass)차) · " : "")
                         + "\(Int(model.progress * 100))%"
                         + (model.etaText.isEmpty ? "" : " · \(model.etaText)"))
                        .font(.system(size: 11, weight: .medium).monospacedDigit())
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                    Button("취소") { model.cancel() }
                }
            } else {
                if let e = model.errorText {
                    Text(e).font(.system(size: 11)).foregroundStyle(.orange)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                HStack(spacing: 8) {
                    Button { model.copyResult() } label: {
                        Label("복사", systemImage: "doc.on.doc").frame(maxWidth: .infinity)
                    }
                    .keyboardShortcut("c", modifiers: .command)
                    .disabled(model.result == nil)
                    Button { model.saveResult() } label: {
                        Label("저장", systemImage: "square.and.arrow.down").frame(maxWidth: .infinity)
                    }
                    .keyboardShortcut("s", modifiers: .command)
                    .disabled(model.result == nil)
                }
                Button { model.run() } label: {
                    Label(model.mode == .trim ? "자르기" : "변환 시작", systemImage: "wand.and.stars")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!model.ready)
            }
        }
        .controlSize(.large)
        .padding(.top, 10)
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
