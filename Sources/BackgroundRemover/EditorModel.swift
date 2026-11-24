import AppKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class EditorModel: ObservableObject {
    enum Tool: String, CaseIterable, Identifiable {
        case background = "Background"
        case watermark = "Watermark"
        var id: String { rawValue }
    }

    enum BackgroundMode: String, CaseIterable, Identifiable {
        case keep = "Keep"
        case remove = "Remove"
        case color = "Color"
        var id: String { rawValue }
    }

    /// State of the export sheet: one full-res render, then size estimates per quality preset.
    struct ExportState {
        var type: UTType
        var preset: ExportQuality = .original
        var encoded: [ExportQuality: Data] = [:]
        var isRendering = true
        var error: String?
    }

    @Published var tool: Tool = .background {
        didSet {
            if tool == .watermark && !watermarkTouched { watermarkTouched = true; watermark.enabled = true }
            if tool != oldValue { formatChoice = nil; refreshResult() }
        }
    }

    /// The Watermark tool always works on the original image (background untouched);
    /// background removal/recolor only applies in the Background tool.
    var effectiveMode: BackgroundMode { tool == .watermark ? .keep : mode }

    @Published private(set) var source: SourceImage?
    /// Screen-resolution (proxy) images for the canvas.
    @Published private(set) var beforeImage: NSImage?
    @Published private(set) var afterImage: NSImage?
    @Published private(set) var afterVersion = 0
    /// Full-resolution upright images for the loupe; filled in once settings settle.
    @Published private(set) var loupeBefore: CGImage?
    @Published private(set) var loupeAfter: CGImage?
    @Published private(set) var proxyBefore: CGImage?
    @Published private(set) var proxyAfter: CGImage?
    /// Watermark preview: a stamp (single layout, moved/rotated by SwiftUI) or a full layer (tiled).
    @Published private(set) var watermarkStamp: (image: NSImage, size: CGSize)?
    @Published private(set) var watermarkLayer: NSImage?

    @Published private(set) var isAnalyzing = false
    @Published private(set) var isRendering = false
    @Published var errorMessage: String?
    @Published var savedURL: URL?
    @Published var export: ExportState?

    @Published var mode: BackgroundMode = .remove { didSet { if mode != oldValue { formatChoice = nil; refreshResult() } } }
    @Published var color: Color = .white { didSet { if mode == .color { refreshResult() } } }
    @Published var crisp: Double = 2 { didSet { if crisp != oldValue { refreshResult() } } }
    @Published var trim: Double = 0 { didSet { if trim != oldValue { refreshResult() } } }
    @Published var watermark = WatermarkSettings() {
        didSet {
            var a = watermark, b = oldValue
            a.x = 0; a.y = 0; b.x = 0; b.y = 0
            if a != b { refreshWatermark() } // position-only changes need no re-render
        }
    }
    /// nil = automatic (original format, or PNG when transparency needs it).
    @Published var formatChoice: UTType?

    private var proxy: EditSession?
    private var full: EditSession?
    private var renderTask: Task<Void, Never>?
    private var settleTask: Task<Void, Never>?
    private var watermarkTask: Task<Void, Never>?
    private var exportTask: Task<Void, Never>?
    private var exportImage: CGImage?
    private var loadToken = UUID()
    private var watermarkTouched = false

    var isBusy: Bool { isAnalyzing || isRendering }

    var needsAlpha: Bool {
        effectiveMode == .remove || (effectiveMode == .keep && proxy.map { !$0.raw.opaque } ?? false)
    }

    var background: Background {
        switch effectiveMode {
        case .keep: return .keep
        case .remove: return .transparent
        case .color: return .color((NSColor(color).usingColorSpace(.sRGB) ?? .white).cgColor)
        }
    }

    var autoType: UTType? { source.map { ImageWriter.outputType(for: $0, transparent: needsAlpha) } }
    var outputType: UTType? { formatChoice ?? autoType }
    var formatChoices: [UTType] { ImageWriter.choices(transparent: needsAlpha) }

    // MARK: Loading

    func chooseFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url { open(url) }
    }

    func open(_ url: URL) {
        renderTask?.cancel(); settleTask?.cancel()
        let token = UUID()
        loadToken = token
        proxy = nil; full = nil // release the previous image's buffers right away
        afterImage = nil; loupeAfter = nil; loupeBefore = nil; proxyAfter = nil
        savedURL = nil; errorMessage = nil; formatChoice = nil
        Task {
            do {
                let (src, p, isFull, before) = try await Task.detached(priority: .userInitiated) {
                    let src = try SourceImage.load(from: url)
                    let small = src.proxy()
                    let p = try EditSession(source: small)
                    return (src, p, small.cgImage === src.cgImage,
                            Compositor.displayImage(small.cgImage, orientation: small.orientation))
                }.value
                guard token == loadToken else { return }
                proxy = p
                full = isFull ? p : nil
                withAnimation(Theme.Motion.standard) {
                    source = src
                    beforeImage = NSImage(display: before)
                    proxyBefore = before
                }
                refreshResult()
                refreshWatermark()
            } catch {
                guard token == loadToken else { return }
                errorMessage = error.localizedDescription
            }
        }
    }

    // MARK: Rendering

    /// Re-renders the background result on the proxy (fast), then the full-res loupe image once idle.
    private func refreshResult() {
        guard let proxy else { return }
        renderTask?.cancel(); settleTask?.cancel()
        loupeAfter = nil
        if effectiveMode == .keep {
            isAnalyzing = false; isRendering = false // a cancelled in-flight render won't reset these
            setAfter(proxyBefore)
            scheduleSettle()
            return
        }
        let background = self.background, crisp = self.crisp, trim = self.trim
        let needsMatte = !proxy.hasMatte
        if needsMatte { isAnalyzing = true } else { isRendering = true }
        renderTask = Task {
            try? await Task.sleep(for: .milliseconds(16)) // coalesce slider ticks
            guard !Task.isCancelled else { return }
            do {
                let result = try await Task.detached(priority: .userInitiated) { () -> CGImage in
                    let cg = try proxy.render(background: background, crisp: crisp, trim: trim, watermark: nil)
                    return Compositor.displayImage(cg, orientation: proxy.source.orientation)
                }.value
                guard !Task.isCancelled else { return }
                setAfter(result)
                scheduleSettle()
            } catch {
                guard !Task.isCancelled else { return }
                errorMessage = error.localizedDescription
                if needsMatte { mode = .keep } // e.g. a document with no subject: fall back to Keep
            }
            isAnalyzing = false
            isRendering = false
        }
    }

    private func setAfter(_ cg: CGImage?) {
        withAnimation(.easeOut(duration: 0.2)) {
            proxyAfter = cg
            afterImage = cg.map { NSImage(display: $0) }
            afterVersion += 1
        }
    }

    /// After ~0.7 s without changes, render true full-resolution pixels for the loupe.
    private func scheduleSettle() {
        guard let source else { return }
        let background = self.background, crisp = self.crisp, trim = self.trim, keep = effectiveMode == .keep
        let haveBefore = loupeBefore != nil
        settleTask = Task {
            try? await Task.sleep(for: .milliseconds(700))
            guard !Task.isCancelled else { return }
            let session = try? await fullSession()
            guard let session, !Task.isCancelled else { return }
            let (before, after) = await Task.detached(priority: .utility) { () -> (CGImage?, CGImage?) in
                let before = haveBefore ? nil : Compositor.displayImage(source.cgImage, orientation: source.orientation)
                if keep { return (before, nil) }
                let cg = try? session.render(background: background, crisp: crisp, trim: trim, watermark: nil)
                return (before, cg.map { Compositor.displayImage($0, orientation: source.orientation) })
            }.value
            guard !Task.isCancelled else { return }
            if let before { loupeBefore = before }
            loupeAfter = keep ? loupeBefore : after
        }
    }

    private func fullSession() async throws -> EditSession {
        if let full { return full }
        guard let source else { throw ImageError.cannotRead }
        let token = loadToken
        let s = try await Task.detached(priority: .userInitiated) { try EditSession(source: source) }.value
        guard token == loadToken else { throw CancellationError() }
        full = s
        return s
    }

    private func refreshWatermark() {
        guard let source else { return }
        watermarkTask?.cancel()
        let s = watermark, size = source.uprightSize
        watermarkTask = Task {
            let result = await Task.detached(priority: .userInitiated) { () -> (CGImage, CGSize)? in
                switch s.layout {
                case .single:
                    // ~2 screen pixels per displayed point at typical canvas sizes.
                    let k = min(1, 2400 / max(size.width, size.height))
                    return WatermarkRenderer.stamp(s, imageSize: size, pixelsPerImagePixel: k)
                case .tiled:
                    return WatermarkRenderer.preview(s, uprightSize: size).map { ($0, size) }
                }
            }.value
            guard !Task.isCancelled else { return }
            if s.layout == .single {
                watermarkStamp = result.map { (NSImage(display: $0.0), $0.1) }
                watermarkLayer = nil
            } else {
                watermarkLayer = result.map { NSImage(display: $0.0) }
                watermarkStamp = nil
            }
        }
    }

    func align(_ a: WatermarkAlign) {
        guard let source else { return }
        let c = WatermarkRenderer.center(for: a, watermark, imageSize: source.uprightSize)
        watermark.layout = .single
        watermark.x = c.x
        watermark.y = c.y
    }

    /// Which preset (if any) the current position matches.
    var currentAlign: WatermarkAlign? {
        guard let source, watermark.layout == .single else { return nil }
        return WatermarkAlign.allCases.first { a in
            let c = WatermarkRenderer.center(for: a, watermark, imageSize: source.uprightSize)
            return abs(c.x - watermark.x) < 0.002 && abs(c.y - watermark.y) < 0.002
        }
    }

    // MARK: Export

    /// Opens the export sheet and starts the full-resolution render + size estimates.
    func beginExport() {
        guard let type = outputType else { return }
        export = ExportState(type: type)
        exportImage = nil
        let background = self.background, crisp = self.crisp, trim = self.trim
        let wm: WatermarkSettings? = watermark.isVisible ? watermark : nil
        exportTask?.cancel()
        exportTask = Task {
            do {
                let session = try await fullSession()
                let cg = try await Task.detached(priority: .userInitiated) {
                    try session.render(background: background, crisp: crisp, trim: trim, watermark: wm)
                }.value
                guard !Task.isCancelled else { return }
                exportImage = cg
                await estimate()
            } catch is CancellationError {
            } catch {
                export?.error = error.localizedDescription
                export?.isRendering = false
            }
        }
    }

    func setExportType(_ type: UTType) {
        guard export?.type != type else { return }
        export?.type = type
        export?.encoded = [:]
        exportTask?.cancel()
        exportTask = Task { await estimate() }
    }

    /// Encodes each preset in memory (fast ones first) so the sheet can show real file sizes.
    private func estimate() async {
        guard let cg = exportImage, let source, let type = export?.type else { return }
        export?.isRendering = true
        guard ImageWriter.isLossy(type) else {
            let data = await Task.detached(priority: .userInitiated) {
                try? ImageWriter.encode(cg, type: type, quality: nil, source: source)
            }.value
            guard !Task.isCancelled, export?.type == type else { return }
            if let data { export?.encoded[.original] = data }
            export?.isRendering = false
            return
        }
        // Original first (finds the matching quality), then High/Low relative to it.
        let match = await Task.detached(priority: .userInitiated) {
            try? ImageWriter.encodeMatchingSize(cg, type: type, target: source.fileSize, source: source)
        }.value
        guard !Task.isCancelled, export?.type == type, let match else { export?.isRendering = false; return }
        export?.encoded[.original] = match.data
        for preset in [ExportQuality.high, .low] {
            let data = await Task.detached(priority: .userInitiated) {
                try? ImageWriter.encode(cg, type: type, quality: preset.quality(matching: match.quality), source: source)
            }.value
            guard !Task.isCancelled, export?.type == type else { return }
            if let data { export?.encoded[preset] = data }
        }
        export?.isRendering = false
    }

    func cancelExport() {
        exportTask?.cancel()
        export = nil
        exportImage = nil
    }

    func saveExport() {
        guard let state = export, let source else { return }
        let preset = ImageWriter.isLossy(state.type) ? state.preset : .original
        guard let data = state.encoded[preset] else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [state.type]
        panel.directoryURL = source.url.deletingLastPathComponent()
        let base = source.url.deletingPathExtension().lastPathComponent
        panel.nameFieldStringValue = "\(base)-edited.\(state.type.preferredFilenameExtension ?? "png")"
        guard panel.runModal() == .OK, let dest = panel.url else { return }
        do {
            try data.write(to: dest, options: .atomic)
            savedURL = dest
            cancelExport()
        } catch {
            export?.error = error.localizedDescription
        }
    }
}

private extension NSImage {
    convenience init(display cg: CGImage) {
        self.init(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    }
}
