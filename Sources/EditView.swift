import SwiftUI
import AppKit
import UniformTypeIdentifiers

// MARK: - Mode 4: edit
//
// Native port of Craft374/simple_edit — paste an image, hide what shouldn't be
// shared, copy it back. Brush / erase / mosaic, rectangle select, crop that can
// grow the canvas, layers, a jump-anywhere history, and PNG text metadata.
//
// Pixel + geometry math lives in Core (tested). This file is the canvas surface
// and the controls. Everything the user drags is in y-down image space; the one
// y-flip is at the CGContext boundary inside `Bitmap`.

enum EditTool: String, CaseIterable, Identifiable {
    case brush, select, crop
    var id: Self { self }
    var title: String {
        switch self {
        case .brush: return "브러시"
        case .select: return "선택"
        case .crop: return "자르기"
        }
    }
}

enum PaintMode: String, CaseIterable, Identifiable {
    case fill, erase, mosaic
    var id: Self { self }
    var title: String {
        switch self {
        case .fill: return "칠하기"
        case .erase: return "지우기"
        case .mosaic: return "모자이크"
        }
    }
}

// MARK: - Owned RGBA bitmap

/// A layer's live pixels: a malloc'd RGBA8 buffer with a CGContext over it, so a
/// brush stroke draws with CoreGraphics and a mosaic reads the same bytes with
/// no copy. `ctx` is y-up (CG default); callers pass y-down image points and the
/// flip happens here.
final class Bitmap {
    let width: Int
    let height: Int
    let bytesPerRow: Int
    let data: UnsafeMutableRawPointer
    let ctx: CGContext

    init?(width: Int, height: Int) {
        guard width > 0, height > 0, width <= Core.maxEditDimension, height <= Core.maxEditDimension
        else { return nil }
        self.width = width
        self.height = height
        self.bytesPerRow = width * 4
        guard let mem = calloc(height * bytesPerRow, 1) else { return nil }
        let info = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        guard let c = CGContext(data: mem, width: width, height: height,
                                bitsPerComponent: 8, bytesPerRow: bytesPerRow,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: info) else { free(mem); return nil }
        c.setShouldAntialias(true)
        c.interpolationQuality = .high
        self.data = mem
        self.ctx = c
    }

    deinit { free(data) }

    var pixelRect: CGRect { CGRect(x: 0, y: 0, width: width, height: height) }
    func makeImage() -> CGImage? { ctx.makeImage() }

    func clearAll() { ctx.clear(pixelRect) }

    func replace(with image: CGImage) {
        ctx.clear(pixelRect)
        ctx.draw(image, in: pixelRect)     // CGImage draws upright into a y-up ctx
    }

    private func flipY(_ y: CGFloat) -> CGFloat { CGFloat(height) - y }

    /// One brush segment (a dot when `from == to`). y-down points.
    func stroke(from a: CGPoint, to b: CGPoint, mode: PaintMode,
                color: CGColor, size: CGFloat, block: Int, source: Bitmap?) {
        if mode == .mosaic {
            Core.mosaicStroke(data, width: width, height: height, bytesPerRow: bytesPerRow,
                              from: a, to: b, brush: size, block: block,
                              source: source.map { UnsafeRawPointer($0.data) })
            return
        }
        let p0 = CGPoint(x: a.x, y: flipY(a.y))
        let p1 = CGPoint(x: b.x, y: flipY(b.y))
        ctx.saveGState()
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        ctx.setLineWidth(size)
        if mode == .erase {
            ctx.setBlendMode(.clear)
            ctx.setStrokeColor(gray: 0, alpha: 1)
            ctx.setFillColor(gray: 0, alpha: 1)
        } else {
            ctx.setBlendMode(.normal)
            ctx.setStrokeColor(color)
            ctx.setFillColor(color)
        }
        if p0 == p1 {
            ctx.fillEllipse(in: CGRect(x: p0.x - size / 2, y: p0.y - size / 2, width: size, height: size))
        } else {
            ctx.move(to: p0)
            ctx.addLine(to: p1)
            ctx.strokePath()
        }
        ctx.restoreGState()
    }

    /// Fill or erase a y-down rectangle (the selection action).
    func paint(rect r: CGRect, mode: PaintMode, color: CGColor) {
        let cr = CGRect(x: r.minX, y: flipY(r.maxY), width: r.width, height: r.height)
        ctx.saveGState()
        if mode == .erase {
            ctx.clear(cr)
        } else {
            ctx.setBlendMode(.normal)
            ctx.setFillColor(color)
            ctx.fill(cr)
        }
        ctx.restoreGState()
    }
}

// MARK: - Model

struct EditLayer: Identifiable, Equatable {
    let id = UUID()
    var name: String
    var visible = true
    var image: CGImage
}

struct EditSnapshot: Identifiable {
    let id = UUID()
    let label: String
    let layers: [EditLayer]
    let canvasSize: CGSize
    let activeID: UUID?
}

@MainActor @Observable
final class EditModel {
    // Document
    var layers: [EditLayer] = []
    var activeLayerID: UUID?
    var canvasSize: CGSize = .zero
    var sourceName = ""
    var sourceBytes = 0
    var scaledDown = false
    var displayImage: CGImage?

    // Tools
    var tool: EditTool = .brush {
        didSet {
            guard oldValue != tool else { return }
            cropStart = nil
            selectDrag = nil
            if tool == .crop, canvasSize != .zero {
                cropDraft = CGRect(origin: .zero, size: canvasSize)
                cropAspect = nil
            } else {
                cropDraft = nil
            }
            if tool != .select { selection = nil }
        }
    }
    var paintMode: PaintMode = .fill
    var brushSize: CGFloat = 22
    var mosaicBlock = 12
    var color = Color(red: 0.06, green: 0.09, blue: 0.16)
    var recentColors: [Color] = []

    var selection: CGRect?
    var cropDraft: CGRect?
    /// Crop box aspect lock (width / height). nil = free. Set by the ratio
    /// presets; ⇧-drag overrides it transiently with the image's own ratio.
    var cropAspect: CGFloat?

    // History
    var history: [EditSnapshot] = []
    var historyIndex = -1
    var undoCount: Int { max(historyIndex, 0) }
    var redoCount: Int { max(history.count - historyIndex - 1, 0) }

    // Metadata (PNG text chunks)
    var meta: [Core.MetaField] = []
    var stripMetadata = false

    // 용량 줄이기 (save only)
    var shrinkOnSave = false
    var targetMB = 2.0
    var targetDraft = "2"
    var saving = false

    // Transient
    var loading = false
    var status: String?
    var toast: String?

    @ObservationIgnored private var originalImage: CGImage?
    @ObservationIgnored private var activeBitmap: Bitmap?
    @ObservationIgnored private var compositeBitmap: Bitmap?
    @ObservationIgnored private var strokeActive = false
    @ObservationIgnored private var strokeLast: CGPoint = .zero
    @ObservationIgnored private var selectDrag: (start: CGPoint, move: Bool, rect: CGRect)?
    @ObservationIgnored private var cropStart: (handle: Core.CropHandle?, rect: CGRect, point: CGPoint)?
    @ObservationIgnored private var generation = 0

    var hasImage: Bool { !layers.isEmpty }
    private var activeIndex: Int? { layers.firstIndex { $0.id == activeLayerID } }
    var cgColor: CGColor { NSColor(color).cgColor }

    var isStroking: Bool { strokeActive }
    var isSelecting: Bool { selectDrag != nil }
    var isCropping: Bool { cropStart != nil }

    // MARK: Input

    func openPanel() { Panels.chooseImage { self.load(url: $0) } }

    func load(url: URL) {
        guard Core.isSupportedImage(url) else {
            status = "지원하지 않는 형식입니다. RAW 파일은 편집 대상이 아닙니다."
            return
        }
        guard let data = try? Data(contentsOf: url) else {
            status = "이미지를 읽을 수 없습니다."
            return
        }
        load(data: data, name: url.lastPathComponent)
    }

    func load(data: Data, name: String) {
        generation += 1
        let gen = generation
        loading = true
        status = nil
        Task {
            let decoded = await Task.detached(priority: .userInitiated) {
                (Core.thumbnail(data: data, maxPixel: Core.maxEditDimension),
                 Core.dimensions(ofImageData: data),
                 Core.readMetadata(data))
            }.value
            guard gen == generation else { return }
            loading = false
            guard let cg = decoded.0, let bitmap = Bitmap(width: cg.width, height: cg.height) else {
                status = "이미지를 열지 못했습니다. PNG·JPG·WEBP로 다시 시도하세요."
                return
            }
            bitmap.replace(with: cg)
            guard let baked = bitmap.makeImage() else { status = "이미지를 열지 못했습니다."; return }

            originalImage = baked
            canvasSize = CGSize(width: cg.width, height: cg.height)
            scaledDown = decoded.1.map { max($0.0, $0.1) > Core.maxEditDimension } ?? false
            sourceName = name
            sourceBytes = data.count
            let layer = EditLayer(name: "배경", image: baked)
            layers = [layer]
            activeLayerID = layer.id
            meta = decoded.2.filter { Core.pngTextKeys.contains($0.key) }
            stripMetadata = false
            history = []
            historyIndex = -1
            selection = nil
            tool = .brush
            paintMode = .fill
            rebuildActiveBitmap()
            snapshot("이미지 열기")
            refresh()
            toast = scaledDown ? "\(Core.maxEditDimension)px 이하로 최적화해서 불러왔습니다" : "불러왔습니다"
            fadeToast(toast)
        }
    }

    func paste() {
        let pb = NSPasteboard.general
        if let urls = pb.readObjects(forClasses: [NSURL.self]) as? [URL],
           let u = urls.first(where: Core.isSupportedImage) ?? urls.first {
            load(url: u)
            return
        }
        if let text = pb.string(forType: .string), let u = Core.normalizeToFileURL(text) {
            load(url: u)
            return
        }
        for type in [NSPasteboard.PasteboardType.png, .tiff] {
            if let data = pb.data(forType: type) {
                load(data: data, name: "붙여넣은 이미지")
                return
            }
        }
        status = "클립보드에 이미지가 없습니다."
    }

    func close() {
        generation += 1
        layers = []
        activeLayerID = nil
        canvasSize = .zero
        displayImage = nil
        originalImage = nil
        activeBitmap = nil
        compositeBitmap = nil
        history = []
        historyIndex = -1
        meta = []
        selection = nil
        cropDraft = nil
        status = nil
    }

    // MARK: Rendering

    private func rebuildActiveBitmap() {
        guard let idx = activeIndex,
              let bmp = Bitmap(width: Int(canvasSize.width), height: Int(canvasSize.height)) else {
            activeBitmap = nil
            return
        }
        bmp.replace(with: layers[idx].image)
        activeBitmap = bmp
    }

    private func commitActiveLayer() {
        guard let idx = activeIndex, let img = activeBitmap?.makeImage() else { return }
        layers[idx].image = img
    }

    func refresh() { displayImage = renderComposite() }

    private func renderComposite() -> CGImage? {
        guard !layers.isEmpty else { return nil }
        let w = Int(canvasSize.width), h = Int(canvasSize.height)
        if compositeBitmap?.width != w || compositeBitmap?.height != h {
            compositeBitmap = Bitmap(width: w, height: h)
        }
        guard let comp = compositeBitmap else { return nil }
        comp.clearAll()
        for (i, layer) in layers.enumerated() where layer.visible {
            let img = (i == activeIndex ? activeBitmap?.makeImage() : nil) ?? layer.image
            comp.ctx.draw(img, in: comp.pixelRect)
        }
        return comp.makeImage()
    }

    // MARK: Brush

    func brushBegin(at p: CGPoint) {
        guard tool == .brush, activeBitmap != nil else { return }
        strokeActive = true
        strokeLast = p
        activeBitmap?.stroke(from: p, to: p, mode: paintMode, color: cgColor,
                             size: brushSize, block: mosaicBlock, source: nil)
        refresh()
    }

    func brushContinue(to p: CGPoint) {
        guard strokeActive else { return }
        activeBitmap?.stroke(from: strokeLast, to: p, mode: paintMode, color: cgColor,
                             size: brushSize, block: mosaicBlock,
                             source: paintMode == .mosaic ? compositeBitmap : nil)
        strokeLast = p
        refresh()
    }

    func brushEnd() {
        guard strokeActive else { return }
        strokeActive = false
        commitActiveLayer()
        snapshot(paintMode.title)
        refresh()
    }

    // MARK: Selection

    private func clampToCanvas(_ r: CGRect) -> CGRect {
        let w = min(max(r.width, 0), canvasSize.width)
        let h = min(max(r.height, 0), canvasSize.height)
        return CGRect(x: min(max(r.minX, 0), canvasSize.width - w),
                      y: min(max(r.minY, 0), canvasSize.height - h), width: w, height: h)
    }

    func selectBegin(at p: CGPoint) {
        guard tool == .select else { return }
        if let s = selection, s.contains(p) {
            selectDrag = (p, true, s)
        } else {
            selectDrag = (p, false, .zero)
            selection = clampToCanvas(Core.normalizedRect(p, CGPoint(x: p.x + 1, y: p.y + 1)))
        }
    }

    func selectContinue(to p: CGPoint) {
        guard let drag = selectDrag else { return }
        if drag.move {
            selection = clampToCanvas(drag.rect.offsetBy(dx: p.x - drag.start.x, dy: p.y - drag.start.y))
        } else {
            selection = clampToCanvas(Core.normalizedRect(drag.start, p))
        }
    }

    func selectEnd() {
        if let s = selection, s.width < 1 || s.height < 1 { selection = nil }
        selectDrag = nil
    }

    func clearSelection() {
        selection = nil
        status = "선택 영역을 해제했습니다."
    }

    func applySelection(_ mode: PaintMode) {
        guard let s = selection, activeBitmap != nil else { return }
        activeBitmap?.paint(rect: s, mode: mode, color: cgColor)
        commitActiveLayer()
        snapshot(mode == .erase ? "선택 영역 지우기" : "선택 영역 채우기")
        refresh()
    }

    // MARK: Crop

    /// `slop` is the handle grab square in image pixels — the view passes a
    /// screen-constant value divided by the zoom so it's grabbable at any size.
    func cropBegin(at p: CGPoint, slop: CGFloat) {
        let base = cropDraft ?? CGRect(origin: .zero, size: canvasSize)
        let handle = Core.cropHandle(at: p, rect: base, hitSize: slop)
        cropStart = (handle, base, p)
        if handle == nil { cropDraft = CGRect(x: p.x, y: p.y, width: 1, height: 1) }
    }

    func cropContinue(to p: CGPoint, aspect: CGFloat?, snap: CGFloat) {
        guard let start = cropStart else { return }
        cropDraft = Core.resizeCrop(handle: start.handle, startRect: start.rect,
                                    start: start.point, current: p, bounds: canvasSize,
                                    snap: snap, aspect: aspect)
    }

    func cropEnd() { cropStart = nil }

    /// Ratio preset. Reshapes the draft to the largest centred box of `ratio`
    /// (width / height) that fits the image; nil just unlocks and leaves the box.
    func setCropAspect(_ ratio: CGFloat?) {
        cropAspect = ratio
        guard let ratio, ratio > 0, canvasSize != .zero, tool == .crop else { return }
        var w = canvasSize.width, h = w / ratio
        if h > canvasSize.height { h = canvasSize.height; w = h * ratio }
        cropDraft = CGRect(x: (canvasSize.width - w) / 2, y: (canvasSize.height - h) / 2,
                           width: w, height: h)
    }

    func applyCrop() {
        guard let draft = cropDraft, !layers.isEmpty else { return }
        let w = Int(draft.width.rounded()), h = Int(draft.height.rounded())
        guard (1...Core.maxEditDimension).contains(w), (1...Core.maxEditDimension).contains(h) else {
            status = "결과 크기는 각 변이 1~\(Core.maxEditDimension)px 여야 합니다."
            return
        }
        let oldH = canvasSize.height
        let placement = CGRect(x: -draft.minX, y: CGFloat(h) - oldH + draft.minY,
                               width: canvasSize.width, height: canvasSize.height)
        var next: [EditLayer] = []
        for layer in layers {
            guard let bmp = Bitmap(width: w, height: h) else { return }
            bmp.ctx.draw(layer.image, in: placement)
            guard let img = bmp.makeImage() else { return }
            var copy = layer
            copy.image = img
            next.append(copy)
        }
        layers = next
        canvasSize = CGSize(width: w, height: h)
        cropDraft = CGRect(x: 0, y: 0, width: w, height: h)
        rebuildActiveBitmap()
        snapshot("자르기")
        refresh()
        status = nil
    }

    func cancelCrop() { tool = .brush }

    // MARK: Layers

    func selectLayer(_ id: UUID) {
        guard id != activeLayerID else { return }
        commitActiveLayer()
        activeLayerID = id
        rebuildActiveBitmap()
        refresh()
    }

    func addLayer() {
        guard canvasSize != .zero,
              let blank = Bitmap(width: Int(canvasSize.width), height: Int(canvasSize.height)),
              let img = blank.makeImage() else { return }
        commitActiveLayer()
        let layer = EditLayer(name: "레이어 \(layers.count)", image: img)
        layers.append(layer)
        activeLayerID = layer.id
        rebuildActiveBitmap()
        snapshot("레이어 추가")
        refresh()
    }

    func toggleVisibility(_ id: UUID) {
        guard let i = layers.firstIndex(where: { $0.id == id }) else { return }
        layers[i].visible.toggle()
        snapshot("\(layers[i].name) \(layers[i].visible ? "표시" : "숨김")")
        refresh()
    }

    /// `up` shifts the layer toward the top of the stack (later in the array,
    /// drawn last).
    func reorderLayer(_ id: UUID, up: Bool) {
        guard let i = layers.firstIndex(where: { $0.id == id }) else { return }
        let j = up ? i + 1 : i - 1
        guard layers.indices.contains(j) else { return }
        commitActiveLayer()
        layers.swapAt(i, j)
        rebuildActiveBitmap()
        snapshot("레이어 순서 변경")
        refresh()
    }

    func removeLayer(_ id: UUID) {
        guard layers.count > 1, let i = layers.firstIndex(where: { $0.id == id }) else { return }
        let name = layers[i].name
        layers.remove(at: i)
        if activeLayerID == id { activeLayerID = layers.last?.id }
        rebuildActiveBitmap()
        snapshot("\(name) 삭제")
        refresh()
    }

    // MARK: History

    private func snapshot(_ label: String) {
        commitActiveLayer()
        let entry = EditSnapshot(label: label, layers: layers,
                                 canvasSize: canvasSize, activeID: activeLayerID)
        let result = Core.appendHistory(history, index: historyIndex, entry, limit: 20)
        history = result.entries
        historyIndex = result.index
    }

    func jump(to index: Int) {
        guard history.indices.contains(index), index != historyIndex else { return }
        historyIndex = index
        let s = history[index]
        layers = s.layers
        canvasSize = s.canvasSize
        activeLayerID = s.layers.contains { $0.id == s.activeID } ? s.activeID : s.layers.last?.id
        selection = nil
        if tool == .crop { cropDraft = CGRect(origin: .zero, size: canvasSize); cropAspect = nil }
        rebuildActiveBitmap()
        refresh()
    }

    func undo() { jump(to: historyIndex - 1) }
    func redo() { jump(to: historyIndex + 1) }

    func resetToOriginal() {
        guard let original = originalImage else { return }
        let layer = EditLayer(name: "배경", image: original)
        layers = [layer]
        activeLayerID = layer.id
        canvasSize = CGSize(width: original.width, height: original.height)
        selection = nil
        if tool == .crop { cropDraft = CGRect(origin: .zero, size: canvasSize); cropAspect = nil }
        rebuildActiveBitmap()
        snapshot("처음 상태로")
        refresh()
    }

    // MARK: Output

    func rememberColor() {
        let hex = NSColor(color).hexString
        recentColors = ([color] + recentColors.filter { NSColor($0).hexString != hex }).prefix(8).map { $0 }
        toast = "색을 저장했습니다"
        fadeToast(toast)
    }

    private func exportPNG() -> Data? {
        guard let img = renderComposite() else { return nil }
        return Core.encodeWithMetadata(img, wantPNG: true,
                                       fields: stripMetadata ? [] : meta)
    }

    func copyImage() {
        shrunk { e in
            let item = NSPasteboardItem()
            item.setData(e.data, forType: NSPasteboard.PasteboardType(e.uti))
            NSPasteboard.general.clearContents()
            guard NSPasteboard.general.writeObjects([item]) else {
                self.status = "클립보드에 복사하지 못했습니다."
                return
            }
            self.toast = "클립보드에 복사됨 · \(self.sizeLabel(e))"
            self.fadeToast(self.toast)
        }
    }

    func saveImage() {
        let base = (sourceName as NSString).deletingPathExtension
        let name = "\(base.isEmpty ? "edited" : base)_edit"
        shrunk { e in
            let ext = e.uti == UTType.png.identifier ? "png" : "jpg"
            Panels.save(e.data, name: "\(name).\(ext)", uti: e.uti) { ok in
                guard ok else { return }
                self.toast = "저장 완료 · \(self.sizeLabel(e))"
                self.fadeToast(self.toast)
            }
        }
    }

    private func sizeLabel(_ e: Core.Encoded) -> String {
        "\(e.width) × \(e.height)" + (shrinkOnSave ? " · \(Core.formatBytes(e.byteSize))" : "")
    }

    /// The image as save/copy should hand it out: plain PNG, or — with
    /// 용량 줄이기 on — fitted to the target off the main thread.
    private func shrunk(_ done: @escaping (Core.Encoded) -> Void) {
        guard shrinkOnSave else {
            guard let data = exportPNG() else { status = "이미지를 만들지 못했습니다."; return }
            status = nil
            return done(Core.Encoded(data: data, width: Int(canvasSize.width), height: Int(canvasSize.height),
                                     uti: UTType.png.identifier))
        }
        guard !saving, let img = renderComposite() else { return }
        let target = Int(targetMB * 1_000_000), fields = stripMetadata ? [] : meta
        saving = true
        status = nil
        Task {
            let e = await Task.detached(priority: .userInitiated) {
                Core.fitImageToBytes(img, targetBytes: target, fields: fields)
            }.value
            saving = false
            guard let e else { status = "이미지를 만들지 못했습니다."; return }
            done(e)
        }
    }

    private func fadeToast(_ message: String?) {
        guard let message else { return }
        Task {
            try? await Task.sleep(nanoseconds: 1_600_000_000)
            if toast == message { toast = nil }
        }
    }
}

// MARK: - View

@MainActor
struct EditView: View {
    @Bindable var model: EditModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dropOver = false
    @State private var hoverPoint: CGPoint?
    @FocusState private var editingTarget: Bool

    var body: some View {
        ZStack {
            if model.hasImage {
                HStack(spacing: 18) {
                    canvas
                    panel.frame(width: 340)
                }
                .padding(20)
                hiddenShortcuts
            } else {
                emptyState
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .dropDestination(for: URL.self) { items, _ in
            guard let u = items.first else { return false }
            model.load(url: u)
            return true
        } isTargeted: { dropOver = $0 }
        .overlay(alignment: .bottom) { toast }
        .uiAnimation(value: model.hasImage)
        .uiAnimation(value: dropOver)
        .uiAnimation(.snappy(duration: 0.2), value: model.toast)
    }

    // MARK: Empty

    private var emptyState: some View {
        VStack(spacing: 18) {
            Image(systemName: "wand.and.stars.inverse")
                .font(.system(size: 46, weight: .ultraLight))
                .foregroundStyle(.tertiary)
            VStack(spacing: 5) {
                Text("이미지를 여기에 놓으세요")
                    .font(.system(size: 17, weight: .semibold))
                Text("드래그 앤 드롭 · 붙여넣기 · 파일 선택 · 가린 뒤 복사")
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
            .fill(dropOver ? Color.accentColor.opacity(0.10) : .clear))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous)
            .strokeBorder(dropOver ? Color.accentColor : Color(nsColor: .separatorColor).opacity(0.8),
                          style: StrokeStyle(lineWidth: dropOver ? 2 : 1, dash: dropOver ? [] : [7, 6])))
        .padding(24)
    }

    // MARK: Canvas

    private var canvasPadding: CGFloat { model.tool == .crop ? 56 : 14 }

    private var canvas: some View {
        GeometryReader { geo in
            let fit = fitted(container: geo.size, image: model.canvasSize, pad: canvasPadding)
            ZStack {
                if let cg = model.displayImage {
                    Image(nsImage: NSImage(cgImage: cg, size: model.canvasSize))
                        .resizable()
                        .interpolation(.high)
                        .frame(width: fit.size.width, height: fit.size.height)
                        .position(x: fit.rect.midX, y: fit.rect.midY)
                }
                overlay(fit: fit)
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .contentShape(Rectangle())
            .gesture(drag(fit: fit))
            .onContinuousHover { phase in
                switch phase {
                case .active(let p): hoverPoint = model.tool == .brush ? p : nil
                case .ended: hoverPoint = nil
                }
            }
        }
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous)
            .fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
            .strokeBorder(Color(nsColor: .separatorColor).opacity(0.7), lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    @ViewBuilder
    private func overlay(fit: Fit) -> some View {
        if model.tool == .brush, let hp = hoverPoint {
            Circle()
                .fill(model.paintMode == .erase ? Color.white.opacity(0.06)
                      : (model.paintMode == .mosaic ? Color.cyan : model.color).opacity(0.16))
                .overlay(Circle().strokeBorder(.white.opacity(0.95), lineWidth: 1.5))
                .frame(width: max(model.brushSize * fit.scale, 6),
                       height: max(model.brushSize * fit.scale, 6))
                .position(hp)
                .allowsHitTesting(false)
        }
        if model.tool == .select, let sel = model.selection {
            let r = imageRectToView(sel, fit: fit)
            ZStack {
                Rectangle().fill(Color.cyan.opacity(0.10))
                Rectangle().strokeBorder(.black.opacity(0.9), style: StrokeStyle(lineWidth: 1.5, dash: [6, 4]))
                Rectangle().strokeBorder(.white.opacity(0.95), style: StrokeStyle(lineWidth: 1.5, dash: [6, 4], dashPhase: 6))
            }
            .frame(width: r.width, height: r.height)
            .position(x: r.midX, y: r.midY)
            .allowsHitTesting(false)
        }
        if model.tool == .crop, let crop = model.cropDraft {
            CropOverlay(rect: imageRectToView(crop, fit: fit))
                .allowsHitTesting(false)
        }
    }

    private func drag(fit: Fit) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { g in
                let p = viewToImage(g.location, fit: fit)
                switch model.tool {
                case .brush:
                    hoverPoint = g.location
                    if model.isStroking { model.brushContinue(to: p) } else { model.brushBegin(at: p) }
                case .select:
                    if model.isSelecting { model.selectContinue(to: p) } else { model.selectBegin(at: p) }
                case .crop:
                    if model.isCropping {
                        let ratio = NSEvent.modifierFlags.contains(.shift)
                            ? model.canvasSize.width / max(model.canvasSize.height, 1)
                            : model.cropAspect
                        model.cropContinue(to: p, aspect: ratio, snap: 8 / max(fit.scale, 0.01))
                    } else {
                        model.cropBegin(at: p, slop: 26 / max(fit.scale, 0.01))
                    }
                }
            }
            .onEnded { _ in
                switch model.tool {
                case .brush: model.brushEnd()
                case .select: model.selectEnd()
                case .crop: model.cropEnd()
                }
            }
    }

    // MARK: Geometry

    struct Fit { let scale: CGFloat; let origin: CGPoint; let size: CGSize
        var rect: CGRect { CGRect(origin: origin, size: size) } }

    private func fitted(container: CGSize, image: CGSize, pad: CGFloat) -> Fit {
        guard image.width > 0, image.height > 0 else {
            return Fit(scale: 1, origin: .zero, size: .zero)
        }
        let box = CGSize(width: max(container.width - pad * 2, 1),
                         height: max(container.height - pad * 2, 1))
        let scale = min(box.width / image.width, box.height / image.height)
        let size = CGSize(width: image.width * scale, height: image.height * scale)
        let origin = CGPoint(x: (container.width - size.width) / 2,
                             y: (container.height - size.height) / 2)
        return Fit(scale: scale, origin: origin, size: size)
    }

    private func viewToImage(_ p: CGPoint, fit: Fit) -> CGPoint {
        CGPoint(x: (p.x - fit.origin.x) / fit.scale, y: (p.y - fit.origin.y) / fit.scale)
    }

    private func imageRectToView(_ r: CGRect, fit: Fit) -> CGRect {
        CGRect(x: r.minX * fit.scale + fit.origin.x, y: r.minY * fit.scale + fit.origin.y,
               width: r.width * fit.scale, height: r.height * fit.scale)
    }

    // MARK: Panel

    private var panel: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: 14) {
                    toolSection
                    contextSection
                    layersSection
                    historySection
                    shrinkSection
                    metadataSection
                }
                .padding(.bottom, 8)
            }
            actionBar
        }
    }

    private var toolSection: some View {
        VStack(spacing: 10) {
            Picker("", selection: $model.tool) {
                ForEach(EditTool.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            HStack(spacing: 8) {
                Text(model.sourceName).font(.system(size: 11)).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 4)
                Text("\(Int(model.canvasSize.width)) × \(Int(model.canvasSize.height)) · \(Core.formatBytes(model.sourceBytes))")
                    .font(.system(size: 11).monospacedDigit()).foregroundStyle(.tertiary)
                    .fixedSize()   // the file name truncates first
                Button { model.paste() } label: { Image(systemName: "doc.on.clipboard") }
                    .help("붙여넣기 (⌘V)")
                Button { model.openPanel() } label: { Image(systemName: "folder") }
                    .help("다른 이미지 열기")
                Button { model.close() } label: { Image(systemName: "xmark") }
                    .help("비우기")
            }
            .buttonStyle(.borderless)
        }
        .padding(12)
        .card(12)
    }

    @ViewBuilder
    private var contextSection: some View {
        switch model.tool {
        case .brush: brushControls
        case .select: selectControls
        case .crop: cropControls
        }
    }

    private var brushControls: some View {
        VStack(spacing: 12) {
            Picker("", selection: $model.paintMode) {
                ForEach(PaintMode.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            // Colour well sits left of the size slider — its own row pushed the
            // panel into scrolling.
            HStack(alignment: .bottom, spacing: 8) {
                if model.paintMode != .erase {
                    ColorPicker("색", selection: $model.color, supportsOpacity: false)
                        .labelsHidden()
                    Button { model.rememberColor() } label: { Image(systemName: "plus.circle") }
                        .buttonStyle(.borderless)
                        .help("이 색 저장")
                }
                slider("브러시 크기", value: $model.brushSize, range: 4...120, unit: "px")
            }

            if model.paintMode == .mosaic {
                slider("모자이크 픽셀", value: Binding(
                    get: { CGFloat(model.mosaicBlock) },
                    set: { model.mosaicBlock = Int($0) }), range: 2...64, unit: "px")
            }

            if model.paintMode != .erase, !model.recentColors.isEmpty {
                HStack(spacing: 8) {
                    ForEach(Array(model.recentColors.enumerated()), id: \.offset) { _, c in
                        Circle().fill(c).frame(width: 20, height: 20)
                            .overlay(Circle().strokeBorder(Color(nsColor: .separatorColor), lineWidth: 1))
                            .onTapGesture { model.color = c }
                    }
                    Spacer(minLength: 0)
                }
            }
            Text(hint).font(.system(size: 11)).foregroundStyle(.tertiary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(12)
        .card(12)
    }

    private var selectControls: some View {
        VStack(spacing: 10) {
            Text("드래그로 사각형을 그린 뒤 채우거나 지웁니다. 안쪽을 다시 끌면 이동합니다.")
                .font(.system(size: 11)).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 8) {
                Button { model.applySelection(.fill) } label: {
                    Label("채우기", systemImage: "paintbrush.fill").frame(maxWidth: .infinity)
                }
                Button { model.applySelection(.erase) } label: {
                    Label("지우기", systemImage: "eraser").frame(maxWidth: .infinity)
                }
                Button { model.clearSelection() } label: { Image(systemName: "xmark") }
            }
            .controlSize(.large)
            .disabled(model.selection == nil)
        }
        .padding(12)
        .card(12)
    }

    private var cropRatios: [(name: String, ratio: CGFloat?)] {
        let h = model.canvasSize.height
        return [("자유", nil), ("원본", h == 0 ? nil : model.canvasSize.width / h),
                ("1:1", 1), ("4:3", 4.0 / 3), ("3:4", 3.0 / 4), ("16:9", 16.0 / 9), ("9:16", 9.0 / 16)]
    }

    private func cropRatioActive(_ r: CGFloat?) -> Bool {
        switch (r, model.cropAspect) {
        case (nil, nil): return true
        case let (a?, b?): return abs(a - b) < 0.001
        default: return false
        }
    }

    private var cropControls: some View {
        VStack(spacing: 10) {
            Text("핸들을 이미지 밖으로 끌면 캔버스를 넓힙니다. ⇧ 드래그는 원본 비율 고정, 가장자리는 자동으로 달라붙습니다.")
                .font(.system(size: 11)).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)

            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 4), spacing: 6) {
                ForEach(cropRatios, id: \.name) { item in
                    let on = cropRatioActive(item.ratio)
                    Button { model.setCropAspect(item.ratio) } label: {
                        Text(item.name)
                            .font(.system(size: 11, weight: on ? .semibold : .regular))
                            .frame(maxWidth: .infinity).padding(.vertical, 5)
                            .background(RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(on ? Color.accentColor.opacity(0.16) : Color(nsColor: .controlBackgroundColor)))
                            .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .strokeBorder(on ? Color.accentColor : Color(nsColor: .separatorColor).opacity(0.6),
                                              lineWidth: on ? 1.5 : 1))
                    }
                    .buttonStyle(.plain)
                }
            }

            if let c = model.cropDraft {
                Text("\(Int(c.width.rounded())) × \(Int(c.height.rounded()))")
                    .font(.system(size: 12).monospacedDigit()).foregroundStyle(.secondary)
            }
            HStack(spacing: 8) {
                Button { model.applyCrop() } label: { Label("적용", systemImage: "checkmark").frame(maxWidth: .infinity) }
                    .buttonStyle(.borderedProminent)
                Button { model.cancelCrop() } label: { Label("취소", systemImage: "xmark").frame(maxWidth: .infinity) }
            }
            .controlSize(.large)
            if let s = model.status {
                Text(s).font(.system(size: 11)).foregroundStyle(.orange)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(12)
        .card(12)
    }

    private var layersSection: some View {
        VStack(spacing: 8) {
            HStack {
                Text("레이어").font(.system(size: 12, weight: .semibold))
                Spacer()
                Button { model.addLayer() } label: { Label("추가", systemImage: "plus") }
                    .buttonStyle(.borderless).font(.system(size: 11))
            }
            ForEach(model.layers.reversed()) { layer in
                let isActive = layer.id == model.activeLayerID
                HStack(spacing: 8) {
                    Button { model.toggleVisibility(layer.id) } label: {
                        Image(systemName: layer.visible ? "eye" : "eye.slash")
                            .foregroundStyle(layer.visible ? Color.primary : Color.secondary)
                    }
                    .buttonStyle(.borderless)
                    Text(layer.name).font(.system(size: 12, weight: isActive ? .semibold : .regular))
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    Button { model.reorderLayer(layer.id, up: true) } label: { Image(systemName: "chevron.up") }
                        .buttonStyle(.borderless)
                        .disabled(layer.id == model.layers.last?.id)
                    Button { model.reorderLayer(layer.id, up: false) } label: { Image(systemName: "chevron.down") }
                        .buttonStyle(.borderless)
                        .disabled(layer.id == model.layers.first?.id)
                    Button { model.removeLayer(layer.id) } label: { Image(systemName: "trash") }
                        .buttonStyle(.borderless)
                        .disabled(model.layers.count <= 1)
                }
                .font(.system(size: 11))
                .padding(.horizontal, 10).padding(.vertical, 7)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isActive ? Color.accentColor.opacity(0.12) : Color(nsColor: .controlBackgroundColor)))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(isActive ? Color.accentColor.opacity(0.9) : Color(nsColor: .separatorColor).opacity(0.6),
                                  lineWidth: isActive ? 1.5 : 1))
                .contentShape(Rectangle())
                .onTapGesture { model.selectLayer(layer.id) }
            }
        }
        .padding(12)
        .card(12)
    }

    private var historySection: some View {
        VStack(spacing: 8) {
            HStack {
                Text("히스토리").font(.system(size: 12, weight: .semibold))
                Spacer()
                Button { model.undo() } label: { Image(systemName: "arrow.uturn.backward") }
                    .buttonStyle(.borderless).disabled(model.undoCount == 0)
                Button { model.redo() } label: { Image(systemName: "arrow.uturn.forward") }
                    .buttonStyle(.borderless).disabled(model.redoCount == 0)
            }
            VStack(spacing: 3) {
                ForEach(Array(model.history.enumerated()), id: \.element.id) { index, entry in
                    let isNow = index == model.historyIndex
                    HStack(spacing: 6) {
                        Image(systemName: isNow ? "circle.fill" : "circle")
                            .font(.system(size: 7))
                            .foregroundStyle(isNow ? Color.accentColor : Color.secondary.opacity(0.5))
                        Text(entry.label).font(.system(size: 11, weight: isNow ? .semibold : .regular))
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 8).padding(.vertical, 5)
                    .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(isNow ? Color.accentColor.opacity(0.10) : .clear))
                    .contentShape(Rectangle())
                    .onTapGesture { model.jump(to: index) }
                }
            }
        }
        .padding(12)
        .card(12)
    }

    private var metadataSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("PNG 메타데이터").font(.system(size: 12, weight: .semibold))
            Toggle("저장 시 메타데이터 모두 제거", isOn: $model.stripMetadata)
                .font(.system(size: 11))
                .toggleStyle(.checkbox)
            ForEach($model.meta) { $field in
                HStack(spacing: 8) {
                    Text(field.label).font(.system(size: 11)).foregroundStyle(.secondary)
                        .frame(width: 68, alignment: .leading)
                    TextField(field.label, text: $field.value)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11))
                        .disabled(model.stripMetadata)
                }
            }
            Text("결과 PNG에는 위 항목만 기록됩니다. EXIF·기타 정보는 저장 시 사라집니다.")
                .font(.system(size: 10)).foregroundStyle(.tertiary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .card(12)
    }

    private var shrinkSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle("저장·복사 시 용량 줄이기", isOn: $model.shrinkOnSave)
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
                    .onSubmit { commitTarget() }
                    .onChange(of: editingTarget) { if !editingTarget { commitTarget() } }
                Text("MB").font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
            }
            .disabled(!model.shrinkOnSave)
            Text("목표보다 크면 해상도를 줄여 맞춥니다. 투명한 부분이 없으면 JPG, 있으면 PNG가 됩니다.")
                .font(.system(size: 10)).foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .card(12)
    }

    private func commitTarget() {
        if let v = Double(model.targetDraft.trimmingCharacters(in: .whitespaces)), v >= 0.05, v <= 500 {
            model.targetMB = v
        }
        model.targetDraft = model.targetMB == model.targetMB.rounded()
            ? "\(Int(model.targetMB))" : "\(model.targetMB)"
    }

    private var actionBar: some View {
        VStack(spacing: 8) {
            if let s = model.status, model.tool != .crop {
                Text(s).font(.system(size: 11)).foregroundStyle(.orange)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack(spacing: 8) {
                Button { commitTarget(); model.copyImage() } label: {
                    Label("이미지 복사", systemImage: "doc.on.doc").frame(maxWidth: .infinity)
                }
                .keyboardShortcut("c", modifiers: .command)
                .disabled(model.saving)
                Button { commitTarget(); model.saveImage() } label: {
                    Label(model.saving ? "줄이는 중…" : "저장", systemImage: "square.and.arrow.down")
                        .frame(maxWidth: .infinity)
                }
                .keyboardShortcut("s", modifiers: .command)
                .disabled(model.saving)
                .buttonStyle(.borderedProminent)
            }
            .controlSize(.large)
            Button { model.resetToOriginal() } label: {
                Label("처음 상태로", systemImage: "arrow.counterclockwise").frame(maxWidth: .infinity)
            }
            .controlSize(.small)
            .buttonStyle(.borderless)
        }
        .padding(.top, 10)
    }

    // MARK: Bits

    private var hint: String {
        switch model.paintMode {
        case .fill: return "브러시로 바로 칠합니다."
        case .erase: return "브러시로 바로 지웁니다."
        case .mosaic: return "필요한 부분만 문질러 모자이크합니다. 민감한 정보는 칠하기가 더 안전합니다."
        }
    }

    private func slider(_ title: String, value: Binding<CGFloat>, range: ClosedRange<CGFloat>, unit: String) -> some View {
        VStack(spacing: 3) {
            HStack {
                Text(title).font(.system(size: 11)).foregroundStyle(.secondary)
                Spacer()
                Text("\(Int(value.wrappedValue))\(unit)").font(.system(size: 11, weight: .semibold).monospacedDigit())
            }
            Slider(value: value, in: range)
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

    private var hiddenShortcuts: some View {
        Group {
            Button("") { model.undo() }.keyboardShortcut("z", modifiers: .command)
            Button("") { model.redo() }.keyboardShortcut("z", modifiers: [.command, .shift])
            Button("") { model.paste() }.keyboardShortcut("v", modifiers: .command)
        }
        .frame(width: 0, height: 0)
        .opacity(0)
        .accessibilityHidden(true)
    }
}

// MARK: - Overlay shapes

private struct CropOverlay: View {
    let rect: CGRect
    var body: some View {
        Canvas { ctx, size in
            var mask = Path(CGRect(origin: .zero, size: size))
            mask.addRect(rect)
            ctx.fill(mask, with: .color(.black.opacity(0.55)), style: FillStyle(eoFill: true))

            ctx.stroke(Path(rect), with: .color(.white.opacity(0.95)), lineWidth: 1.75)

            var guides = Path()
            for i in 1...2 {
                let gx = rect.minX + rect.width / 3 * CGFloat(i)
                let gy = rect.minY + rect.height / 3 * CGFloat(i)
                guides.move(to: CGPoint(x: gx, y: rect.minY)); guides.addLine(to: CGPoint(x: gx, y: rect.maxY))
                guides.move(to: CGPoint(x: rect.minX, y: gy)); guides.addLine(to: CGPoint(x: rect.maxX, y: gy))
            }
            ctx.stroke(guides, with: .color(.white.opacity(0.28)), lineWidth: 1)

            let len: CGFloat = 20
            var corners = Path()
            let cs: [(CGPoint, CGFloat, CGFloat)] = [
                (CGPoint(x: rect.minX, y: rect.minY), 1, 1),
                (CGPoint(x: rect.maxX, y: rect.minY), -1, 1),
                (CGPoint(x: rect.maxX, y: rect.maxY), -1, -1),
                (CGPoint(x: rect.minX, y: rect.maxY), 1, -1),
            ]
            for (p, sx, sy) in cs {
                corners.move(to: CGPoint(x: p.x + len * sx, y: p.y))
                corners.addLine(to: p)
                corners.addLine(to: CGPoint(x: p.x, y: p.y + len * sy))
            }
            ctx.stroke(corners, with: .color(Color(red: 0.55, green: 0.9, blue: 1)), lineWidth: 3)
        }
        .allowsHitTesting(false)
    }
}

private extension NSColor {
    var hexString: String {
        guard let c = usingColorSpace(.sRGB) else { return "#000000" }
        return String(format: "#%02X%02X%02X",
                      Int((c.redComponent * 255).rounded()),
                      Int((c.greenComponent * 255).rounded()),
                      Int((c.blueComponent * 255).rounded()))
    }
}
