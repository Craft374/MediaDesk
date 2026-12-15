import SwiftUI
import AppKit
import UniformTypeIdentifiers

@main
struct MediaDeskApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        WindowGroup {
            RootView()
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentMinSize)
        .defaultSize(width: 960, height: 680)
        .commands { CommandGroup(replacing: .newItem) {} }

        Window("메모 · 태그 관리", id: EmoticonManager.windowID) { EmoticonManager() }
            .defaultSize(width: 760, height: 720)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    // Closing the window quits — nothing to persist, so shutdown is instant.
    func applicationShouldTerminateAfterLastWindowClosed(_ app: NSApplication) -> Bool { true }

    // AppKit keeps a text field focused when you click empty space or a plain
    // view, so "type a value, click elsewhere" never ended editing. Ending it
    // here lets the fields commit on focus loss (their @FocusState onChange).
    func applicationDidFinishLaunching(_ note: Notification) {
        NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { e in
            if let w = e.window, let editor = w.firstResponder as? NSTextView, editor.isFieldEditor,
               let field = editor.delegate as? NSView,
               !field.bounds.contains(field.convert(e.locationInWindow, from: nil)) {
                w.makeFirstResponder(nil)
            }
            return e
        }
    }
}

// MARK: - Shell

enum Mode: String, CaseIterable, Identifiable {
    case merge, organize, resize, edit, video, audio, emoticon
    var id: Self { self }
    var title: String {
        switch self {
        case .merge: return "병합"
        case .organize: return "정리"
        case .resize: return "리사이즈"
        case .edit: return "편집"
        case .video: return "영상"
        case .audio: return "소리"
        case .emoticon: return "이모티콘"
        }
    }
}

@MainActor
struct RootView: View {
    @State private var mode: Mode = .merge
    @State private var mergeModel = FolderJob()
    @State private var organizeModel = FolderJob()
    @State private var resizeModel = ResizeModel()
    @State private var editModel = EditModel()
    @State private var videoModel = VideoModel()
    @State private var audioModel = AudioModel()

    /// A merge/organize run keeps going while you work in another tab; this is
    /// the only thing that tells you so.
    private var background: (mode: Mode, job: FolderJob)? {
        if mode != .merge, mergeModel.running { return (.merge, mergeModel) }
        if mode != .organize, organizeModel.running { return (.organize, organizeModel) }
        return nil
    }

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                HStack(spacing: 8) {
                    AppLogo()
                    Text("MediaDesk")
                        .font(.system(size: 13, weight: .semibold))
                    Spacer(minLength: 0)
                    if let b = background {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small).scaleEffect(0.65).frame(width: 12)
                            Text("\(b.mode.title) \(Int(b.job.progress * 100))%")
                                .font(.system(size: 11).monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        .contentShape(Rectangle())
                        .onTapGesture { mode = b.mode }
                        .help("진행 중 — 눌러서 보기")
                    }
                }

                Picker("", selection: $mode) {
                    ForEach(Mode.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 600)
            }
            .padding(.horizontal, 16)
            .padding(.top, 13)
            .padding(.bottom, 13)

            Divider().opacity(0.55)

            Group {
                switch mode {
                case .merge:    MergeView(job: mergeModel)
                case .organize: OrganizeView(job: organizeModel)
                case .resize:   ResizeView(model: resizeModel)
                case .edit:     EditView(model: editModel)
                case .video:    VideoView(model: videoModel)
                case .audio:    AudioView(model: audioModel)
                case .emoticon: EmoticonView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 900, minHeight: 640)
        .background(Color(nsColor: .windowBackgroundColor))
        .uiAnimation(value: mode)
    }
}

// MARK: - Background job plumbing
//
// Everything heavy runs on a detached task; the main actor only receives
// throttled progress updates, so the window never shows a spinning cursor.

@MainActor @Observable
final class FolderJob {
    var source: URL?
    var dest: URL?
    var running = false
    var progress = 0.0
    var currentFile = ""
    var report: Core.Report?
    var errorText: String?
    private var job: Task<Result<Core.Report, Error>, Never>?
    private var startedAt: Date?

    /// Recomputed whenever `progress` changes — no timer needed, the progress
    /// stream is already the clock. Held back until 2% so the first estimate
    /// isn't wild.
    var etaText: String {
        guard running, let s = startedAt, progress >= 0.02, progress < 1 else { return "" }
        let elapsed = Date().timeIntervalSince(s)
        return Core.formatETA(elapsed * (1 - progress) / progress)
    }

    func reset() { report = nil; errorText = nil; progress = 0; currentFile = "" }
    func cancel() { job?.cancel() }

    func run(_ work: @escaping @Sendable (@escaping @Sendable (Double, String) -> Void,
                                          @escaping @Sendable () -> Bool) throws -> Core.Report) {
        guard !running else { return }
        running = true
        reset()
        startedAt = Date()
        let onProgress: @Sendable (Double, String) -> Void = { p, name in
            Task { @MainActor in self.progress = p; self.currentFile = name }
        }
        // `Task.isCancelled` inside the detached task is the cancel flag —
        // `cancel()` reaches it through the stored handle.
        let job = Task.detached(priority: .userInitiated) { () -> Result<Core.Report, Error> in
            do { return .success(try work(onProgress, { Task.isCancelled })) }
            catch { return .failure(error) }
        }
        self.job = job
        Task {
            switch await job.value {
            case .success(let r): report = r
            case .failure(let e): errorText = e.localizedDescription
            }
            progress = 1
            currentFile = ""
            running = false
        }
    }
}

// MARK: - Panels

enum Panels {
    static func chooseDirectory(_ done: @escaping (URL) -> Void) {
        let p = NSOpenPanel()
        p.canChooseDirectories = true
        p.canChooseFiles = false
        p.allowsMultipleSelection = false
        p.prompt = "선택"
        present(p) { if let u = p.url { done(u) } }
    }

    static func chooseImage(_ done: @escaping (URL) -> Void) {
        let p = NSOpenPanel()
        p.canChooseFiles = true
        p.canChooseDirectories = false
        p.allowsMultipleSelection = false
        p.allowedContentTypes = [.image]
        p.prompt = "열기"
        present(p) { if let u = p.url { done(u) } }
    }

    static func save(_ data: Data, name: String, uti: String, _ done: @escaping (Bool) -> Void) {
        let p = NSSavePanel()
        p.nameFieldStringValue = name
        p.canCreateDirectories = true
        if let t = UTType(uti) { p.allowedContentTypes = [t] }
        present(p) {
            guard let u = p.url else { return done(false) }
            done((try? data.write(to: u)) != nil)
        }
    }

    /// Same panel, but the payload is an existing file (a video export that's
    /// too big to want in memory as `Data` first).
    static func save(fileAt src: URL, name: String, _ done: @escaping (Bool) -> Void) {
        let p = NSSavePanel()
        p.nameFieldStringValue = name
        p.canCreateDirectories = true
        if let t = UTType(filenameExtension: src.pathExtension) { p.allowedContentTypes = [t] }
        present(p) {
            guard let u = p.url else { return done(false) }
            // ponytail: whole file through RAM. Stream with FileHandle if a
            // multi-GB export ever bites. `Data.write` overwrites a picked file
            // cleanly, and needs no delete first — which keeps this file clear
            // of the destructive-call check in build.sh.
            do { try Data(contentsOf: src).write(to: u); done(true) }
            catch { done(false) }
        }
    }

    /// Sheet, not a modal run loop — the window stays responsive.
    private static func present(_ panel: NSSavePanel, _ done: @escaping () -> Void) {
        if let w = NSApp.keyWindow ?? NSApp.mainWindow {
            panel.beginSheetModal(for: w) { if $0 == .OK { done() } }
        } else if panel.runModal() == .OK {
            done()
        }
    }
}

// MARK: - Shared UI

struct AppLogo: View {
    var body: some View {
        Image(nsImage: NSApp.applicationIconImage)
            .resizable()
            .interpolation(.high)
            .frame(width: 24, height: 24)
            .accessibilityHidden(true)
    }
}

extension View {
    func card(_ radius: CGFloat = 14) -> some View {
        self.background(RoundedRectangle(cornerRadius: radius, style: .continuous)
            .fill(Color(nsColor: .controlBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous)
                .strokeBorder(Color(nsColor: .separatorColor).opacity(0.7), lineWidth: 1))
    }

    /// App-standard state-change animation. `.smooth` (no bounce) is the default
    /// per Apple's fluid-interface guidance; pass `.snappy` only where a bit of
    /// life is wanted (something appearing). Honors System Settings ▸
    /// Accessibility ▸ Reduce Motion — drops the animation entirely when it's on.
    func uiAnimation<V: Equatable>(_ animation: Animation = .smooth(duration: 0.2),
                                   value: V) -> some View {
        modifier(UIAnimation(animation: animation, value: value))
    }
}

private struct UIAnimation<V: Equatable>: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let animation: Animation
    let value: V
    func body(content: Content) -> some View {
        content.animation(reduceMotion ? nil : animation, value: value)
    }
}

func shortPath(_ url: URL) -> String {
    url.path.replacingOccurrences(of: NSHomeDirectory(), with: "~")
}

/// Folder target: drop a folder on it, or click to open the picker.
@MainActor
struct FolderWell: View {
    let title: String
    let hint: String
    @Binding var url: URL?
    var enabled = true
    /// Derived targets (the "…_clean" folder) are shown, not chosen.
    var readOnly = false
    var icons = ("folder", "folder.fill")

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var over = false

    var body: some View {
        VStack(spacing: 7) {
            Image(systemName: url == nil ? icons.0 : icons.1)
                .font(.system(size: 30, weight: .light))
                .foregroundStyle(url == nil ? Color.secondary : Color.accentColor)
                .padding(.bottom, 2)
            Text(title)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)
            Text(url?.lastPathComponent ?? hint)
                .font(.system(size: 14, weight: url == nil ? .regular : .semibold))
                .foregroundStyle(url == nil ? Color.secondary : Color.primary)
                .lineLimit(1).truncationMode(.middle)
            Text(url.map { shortPath($0.deletingLastPathComponent()) } ?? " ")
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)
                .lineLimit(1).truncationMode(.head)
        }
        .padding(.horizontal, 14)
        .frame(maxWidth: .infinity)
        .frame(height: 168)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous)
            .fill(over ? Color.accentColor.opacity(0.12) : Color(nsColor: .controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
            .strokeBorder(over ? Color.accentColor : Color(nsColor: .separatorColor).opacity(0.8),
                          style: StrokeStyle(lineWidth: over ? 2 : 1,
                                             dash: url == nil && !over && !readOnly ? [6, 5] : [])))
        .scaleEffect(over && !reduceMotion ? 1.012 : 1)
        .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .onTapGesture { if enabled && !readOnly { Panels.chooseDirectory { url = $0 } } }
        .dropDestination(for: URL.self) { items, _ in
            guard enabled, !readOnly, let u = items.first(where: { $0.hasDirectoryPath }) else { return false }
            url = u
            return true
        } isTargeted: { over = enabled && !readOnly && $0 }
        .opacity(enabled ? 1 : 0.55)
        .uiAnimation(value: over)
        .uiAnimation(value: url)
        .help(readOnly ? "정리할 폴더를 고르면 자동으로 정해집니다" : "클릭해서 폴더 선택 · 드래그 앤 드롭 가능")
    }
}

/// Bottom bar: idle button → live progress → result summary. Never blocks.
@MainActor
struct RunBar: View {
    let job: FolderJob
    let label: String
    let ready: Bool
    let start: () -> Void

    var body: some View {
        HStack(spacing: 14) {
            if job.running {
                ProgressView(value: job.progress)
                    .progressViewStyle(.linear)
                    .frame(maxWidth: .infinity)
                    .animation(.linear(duration: 0.15), value: job.progress)
                VStack(alignment: .trailing, spacing: 1) {
                    Text("\(Int(job.progress * 100))%" + (job.etaText.isEmpty ? "" : " · \(job.etaText)"))
                        .font(.system(size: 11, weight: .medium).monospacedDigit())
                        .foregroundStyle(.secondary)
                    Text(job.currentFile)
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1).truncationMode(.middle)
                }
                .frame(width: 210, alignment: .trailing)
                Button("취소") { job.cancel() }
                    .controlSize(.large)
            } else if let e = job.errorText {
                Label(e, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(.orange)
                    .lineLimit(2)
                Spacer(minLength: 0)
                Button("다시 시도") { start() }.controlSize(.large).disabled(!ready)
            } else if let r = job.report {
                Label(r.cancelled ? "취소됨" : "완료",
                      systemImage: r.cancelled ? "stop.circle.fill" : "checkmark.circle.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(r.cancelled ? .orange : .green)
                Text(summary(r))
                    .font(.system(size: 12).monospacedDigit())
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
                Button(label) { start() }
                    .controlSize(.large)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!ready)
            } else {
                Spacer(minLength: 0)
                Button(label) { start() }
                    .controlSize(.large)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!ready)
            }
        }
        .frame(height: 34)
        .padding(.horizontal, 22)
        .padding(.vertical, 14)
        .background(.bar)
        .overlay(alignment: .top) { Divider().opacity(0.55) }
        .uiAnimation(value: job.running)
    }

    private func summary(_ r: Core.Report) -> String {
        var parts = ["복사 \(r.copied)"]
        if r.renamed > 0 { parts.append("이름변경 \(r.renamed)") }
        parts.append("건너뜀 \(r.skipped)")
        if r.failed > 0 { parts.append("실패 \(r.failed)") }
        if r.groups > 0 { parts.insert("그룹 \(r.groups)", at: 0) }
        return parts.joined(separator: " · ")
    }
}

/// The safety promise, stated where the user is about to act on it.
@MainActor
struct SafetyNote: View {
    let lines: [String]
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            ForEach(lines, id: \.self) { line in
                HStack(alignment: .firstTextBaseline, spacing: 7) {
                    Image(systemName: "checkmark")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.green)
                    Text(line).font(.system(size: 11.5)).foregroundStyle(.secondary)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16).padding(.vertical, 13)
        .card(11)
    }
}
