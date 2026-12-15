import SwiftUI
import AppKit
import AVFoundation
import UniformTypeIdentifiers

// MARK: - Mode 7: audio
//
// One pipeline: pick a range (keep it, or cut it out), optionally drop silent
// stretches, then encode AAC — fitted under a target size if one is set.
// Same in/out as the video tab: drop · ⌘V · file in, ⌘C (as a file) · ⌘S out.

@MainActor @Observable
final class AudioModel {
    var url: URL?
    var info: Audio.Info?
    var levels: [Float] = []
    var loading = false
    var status: String?
    var toast: String?
    var player: AVPlayer?
    var playing = false

    // Range
    var start = 0.0
    var end = 0.0
    var cutSelection = false
    // Silence
    var removeSilence = false
    var silenceDB = -45.0
    // Size
    var fitSize = true
    var targetMB = 5.0
    var targetDraft = "5"

    // Run
    var running = false
    var progress = 0.0
    var pass = 1
    var result: Audio.Output?
    var resultTarget: Int?
    var errorText: String?
    @ObservationIgnored private var job: Task<Void, Never>?
    @ObservationIgnored private var generation = 0

    nonisolated static let levelWindow = 0.05

    var stereo: Bool { (info?.channels ?? 2) >= 2 }
    var targetBytes: Int { max(20_000, Int(targetMB * 1_000_000)) }

    /// What ends up in the file, in source seconds.
    var ranges: [ClosedRange<Double>] {
        guard let info else { return [] }
        var r = Core.keptRanges(duration: info.duration, start: start, end: end, cutSelection: cutSelection)
        if removeSilence {
            r = Core.subtract(r, Core.silentSpans(levels: levels, window: Self.levelWindow,
                                                  threshold: Float(silenceDB), minLength: 0.5, pad: 0.1))
        }
        return r
    }

    var keptDuration: Double { ranges.reduce(0) { $0 + $1.upperBound - $1.lowerBound } }

    var format: Core.AudioFormat {
        fitSize ? Core.audioFormat(targetBytes: targetBytes, duration: keptDuration, stereo: stereo)
                : Core.audioFormat(bitrate: 256_000, stereo: stereo)
    }

    // MARK: Input

    func openPanel() {
        let p = NSOpenPanel()
        p.canChooseFiles = true
        p.canChooseDirectories = false
        p.allowsMultipleSelection = false
        p.allowedContentTypes = [.audio]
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
           let u = urls.first(where: Core.isSupportedAudio) ?? urls.first {
            load(u)
            return
        }
        if let text = pb.string(forType: .string), let u = Core.normalizeToFileURL(text),
           Core.isSupportedAudio(u) {
            load(u)
            return
        }
        status = "클립보드에 소리 파일이 없습니다."
    }

    func load(_ candidate: URL) {
        guard Core.isSupportedAudio(candidate) else {
            status = "지원하지 않는 형식입니다. MP3·WAV·M4A 같은 소리 파일을 넣어 주세요."
            return
        }
        generation += 1
        let gen = generation
        job?.cancel()
        player?.pause()
        running = false
        progress = 0
        result = nil
        errorText = nil
        status = nil
        url = candidate
        info = nil
        levels = []
        player = AVPlayer(url: candidate)
        playing = false
        loading = true

        Task {
            let loaded = await Task.detached(priority: .userInitiated) {
                (Audio.info(of: candidate), Audio.levels(of: candidate, window: AudioModel.levelWindow))
            }.value
            guard gen == generation else { return }
            loading = false
            guard let i = loaded.0 else {
                status = "소리 파일을 읽을 수 없습니다."
                url = nil
                player = nil
                return
            }
            info = i
            levels = loaded.1
            start = 0
            end = i.duration
            let mb = Double(Core.fileSize(candidate) ?? 10_000_000) / 1_000_000
            targetMB = max(0.1, min(5, (mb * 0.5 * 10).rounded() / 10))
            targetDraft = targetMB == targetMB.rounded() ? "\(Int(targetMB))" : "\(targetMB)"
        }
    }

    func clear() {
        generation += 1
        job?.cancel()
        player?.pause()
        player = nil
        playing = false
        url = nil
        info = nil
        levels = []
        result = nil
        errorText = nil
        status = nil
        running = false
        progress = 0
    }

    // MARK: Playback

    func togglePlay() {
        guard let player else { return }
        if player.timeControlStatus == .playing {
            player.pause()
        } else {
            // Ended (or never started): play the selection from its start.
            if let i = info, player.currentTime().seconds >= min(end, i.duration) - 0.05 { seek(start) }
            player.play()
        }
        playing = player.rate > 0
    }

    func seek(_ seconds: Double) {
        player?.seek(to: CMTime(seconds: seconds, preferredTimescale: 600),
                     toleranceBefore: .zero, toleranceAfter: .zero)
    }

    // MARK: Run

    var ready: Bool { info != nil && !running && keptDuration >= 0.1 }

    func commitDrafts() {
        if let v = Double(targetDraft.trimmingCharacters(in: .whitespaces)), v >= 0.02, v <= 2000 {
            targetMB = v
        }
        targetDraft = targetMB == targetMB.rounded() ? "\(Int(targetMB))" : "\(targetMB)"
    }

    func run() {
        commitDrafts()
        guard let url, ready else { return }
        let ranges = self.ranges, format = self.format, stereo = self.stereo
        let target = fitSize ? targetBytes : nil
        generation += 1
        let gen = generation
        running = true
        progress = 0
        pass = 1
        result = nil
        resultTarget = target
        errorText = nil
        status = nil

        let onProgress: @Sendable (Double) -> Void = { p in
            Task { @MainActor in
                guard gen == self.generation else { return }
                self.progress = max(self.progress, min(1, p))
            }
        }
        let onPass: @Sendable (Int) -> Void = { n in
            Task { @MainActor in
                guard gen == self.generation else { return }
                self.pass = n
                self.progress = 0
            }
        }
        job = Task {
            let outcome: Result<Audio.Output, Error>
            do {
                outcome = .success(try await Audio.export(source: url, ranges: ranges, format: format,
                                                          stereo: stereo, targetBytes: target,
                                                          onCorrectivePass: onPass, progress: onProgress,
                                                          isCancelled: { Task.isCancelled }))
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

    // MARK: Output

    func copyResult() {
        guard let out = result else { status = ready ? "먼저 변환하세요." : "소리 파일을 먼저 불러오세요."; return }
        let item = NSPasteboardItem()
        item.setString(out.url.absoluteString, forType: .fileURL)
        NSPasteboard.general.clearContents()
        if NSPasteboard.general.writeObjects([item]) {
            flash("클립보드에 복사됨 · \(Core.formatBytes(out.bytes))")
        } else {
            status = "클립보드에 복사하지 못했습니다."
        }
    }

    func saveResult() {
        guard let out = result else { status = ready ? "먼저 변환하세요." : "소리 파일을 먼저 불러오세요."; return }
        Panels.save(fileAt: out.url, name: out.url.lastPathComponent) { ok in
            if ok { self.flash("저장 완료") } else { self.status = "저장하지 못했습니다." }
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
struct AudioView: View {
    @Bindable var model: AudioModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var over = false
    @FocusState private var editingTarget: Bool

    var body: some View {
        ZStack {
            if model.url == nil {
                emptyState
            } else {
                HStack(spacing: 18) {
                    previewPane
                    controlPane.frame(width: 340)
                        .onChange(of: editingTarget) { if !editingTarget { model.commitDrafts() } }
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
            Image(systemName: "waveform")
                .font(.system(size: 46, weight: .ultraLight))
                .foregroundStyle(.tertiary)
            VStack(spacing: 5) {
                Text("소리 파일을 여기에 놓으세요")
                    .font(.system(size: 17, weight: .semibold))
                Text("MP3 · WAV · M4A 등 · 드래그 앤 드롭 · 붙여넣기 · 파일 선택")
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
                if model.info != nil {
                    waveform.padding(16)
                } else if model.loading {
                    ProgressView().controlSize(.small)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .card()

            HStack(spacing: 8) {
                Button { model.togglePlay() } label: { Image(systemName: model.playing ? "pause.fill" : "play.fill") }
                    .help(model.playing ? "일시 정지" : "재생")
                    .disabled(model.info == nil)
                VStack(alignment: .leading, spacing: 2) {
                    Text(model.url?.lastPathComponent ?? "")
                        .font(.system(size: 12, weight: .semibold))
                        .lineLimit(1).truncationMode(.middle)
                    if let i = model.info {
                        Text("원본 \(Core.formatTimecode(i.duration)) · "
                             + String(format: "%gkHz · ", i.sampleRate / 1000)
                             + (i.channels == 1 ? "모노" : "스테레오") + " · "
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
                    .help("다른 소리 파일 열기")
                Button { model.clear() } label: { Image(systemName: "xmark") }
                    .help("비우기")
            }
            .buttonStyle(.bordered)
            .frame(height: 34)
        }
    }

    /// Peak bars, with what's kept drawn in the accent colour.
    private var waveform: some View {
        Canvas { ctx, size in
            let levels = model.levels
            guard let info = model.info, !levels.isEmpty, size.width > 0 else { return }
            let kept = model.ranges
            let bars = max(1, Int(size.width / 3))
            let perBar = max(1, levels.count / bars)
            for b in 0..<bars {
                let lo = b * levels.count / bars
                guard lo < levels.count else { break }
                let peak = levels[lo..<min(levels.count, lo + perBar)].max() ?? -120
                let h = max(1, min(1, max(0, CGFloat((Double(peak) + 60) / 60))) * size.height)
                let t = (Double(b) + 0.5) / Double(bars) * info.duration
                let on = kept.contains { $0.contains(t) }
                let x = CGFloat(b) / CGFloat(bars) * size.width
                ctx.fill(Path(CGRect(x: x, y: (size.height - h) / 2, width: 2, height: h)),
                         with: .color(on ? .accentColor : .secondary.opacity(0.35)))
            }
        }
    }

    // MARK: Controls

    private var controlPane: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: 14) {
                    rangeCard
                    silenceCard
                    sizeCard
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
        .uiAnimation(value: model.running)
        .uiAnimation(value: model.fitSize)
    }

    private var rangeCard: some View {
        VStack(spacing: 10) {
            Picker("", selection: $model.cutSelection) {
                Text("선택만 남기기").tag(false)
                Text("선택 잘라내기").tag(true)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            if let i = model.info {
                timeSlider("시작", value: $model.start, range: 0...max(0, model.end - 0.1))
                    .onChange(of: model.start) { model.seek(model.start) }
                timeSlider("끝", value: $model.end, range: min(i.duration, model.start + 0.1)...i.duration)
                    .onChange(of: model.end) { model.seek(model.end) }
            }
        }
        .padding(12)
        .card(12)
    }

    private var silenceCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle("무음 구간 잘라내기", isOn: $model.removeSilence)
                .font(.system(size: 12, weight: .semibold))
                .toggleStyle(.checkbox)
            if model.removeSilence {
                VStack(spacing: 3) {
                    HStack {
                        Text("무음 기준").font(.system(size: 11)).foregroundStyle(.secondary)
                        Spacer()
                        Text("\(Int(model.silenceDB)) dB").font(.system(size: 11, weight: .semibold).monospacedDigit())
                    }
                    Slider(value: $model.silenceDB, in: -70...(-20))
                }
                Text("이 크기보다 조용한 0.5초 이상 구간을 뺍니다. 잡음이 있으면 기준을 올리세요.")
                    .font(.system(size: 10)).foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .card(12)
    }

    private var sizeCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle("목표 용량에 맞추기", isOn: $model.fitSize)
                .font(.system(size: 12, weight: .semibold))
                .toggleStyle(.checkbox)
            HStack(spacing: 6) {
                Text("목표 용량").font(.system(size: 11)).foregroundStyle(.secondary)
                Spacer(minLength: 0)
                TextField("", text: $model.targetDraft)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12, weight: .semibold).monospacedDigit())
                    .frame(width: 60)
                    .focused($editingTarget)
                    .onSubmit { model.commitDrafts() }
                Text("MB").font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
            }
            .disabled(!model.fitSize)
            Text("결과는 M4A(AAC)입니다. 끄면 256kbps 고음질로 만듭니다.")
                .font(.system(size: 10)).foregroundStyle(.tertiary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .card(12)
    }

    private var estimateCard: some View {
        let f = model.format
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("예상 결과").font(.system(size: 12, weight: .semibold))
                Spacer()
                Text(Core.formatBytes(Core.estimateAudioBytes(f, duration: model.keptDuration)))
                    .font(.system(size: 13, weight: .bold).monospacedDigit())
            }
            Text("\(Core.formatTimecode(model.keptDuration)) · \(f.label)")
                .font(.system(size: 10.5).monospacedDigit())
                .foregroundStyle(.secondary)
            if let r = model.result {
                let over = model.resultTarget.map { r.bytes > $0 } ?? false
                Divider().opacity(0.5)
                HStack {
                    Text("실제 결과").font(.system(size: 12, weight: .semibold))
                    Spacer()
                    Text(Core.formatBytes(r.bytes)).font(.system(size: 13, weight: .bold).monospacedDigit())
                }
                .foregroundStyle(over ? .orange : .green)
                Text(r.format.label).font(.system(size: 10.5).monospacedDigit()).foregroundStyle(.secondary)
                if over {
                    Text("가장 낮은 음질까지 줄여도 목표 용량보다 큽니다. 목표를 늘리거나 더 잘라 주세요.")
                        .font(.system(size: 10)).foregroundStyle(.orange)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .card(12)
    }

    private func timeSlider(_ label: String, value: Binding<Double>, range: ClosedRange<Double>) -> some View {
        VStack(spacing: 3) {
            HStack {
                Text(label).font(.system(size: 11)).foregroundStyle(.secondary)
                Spacer()
                Text(Core.formatTimecode(value.wrappedValue))
                    .font(.system(size: 11, weight: .semibold).monospacedDigit())
            }
            Slider(value: value, in: range)
        }
    }

    private var runBar: some View {
        VStack(spacing: 8) {
            if model.running {
                ProgressView(value: model.progress).progressViewStyle(.linear)
                    .animation(.linear(duration: 0.15), value: model.progress)
                HStack {
                    Text((model.pass >= 2 ? "용량 맞추는 중 (\(model.pass)차) · " : "") + "\(Int(model.progress * 100))%")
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
                    Label("변환 시작", systemImage: "wand.and.stars").frame(maxWidth: .infinity)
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
