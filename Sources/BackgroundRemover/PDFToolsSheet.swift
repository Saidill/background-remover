import AppKit
import PDFKit
import SwiftUI
import UniformTypeIdentifiers

enum PDFTool: String, CaseIterable, Identifiable {
    case organize = "Organize"
    case split = "Split"
    case compress = "Compress"
    case pageNumbers = "Page numbers"
    case watermark = "Watermark"
    case protect = "Protect"
    case unlock = "Unlock"
    var id: String { rawValue }

    var icon: String {
        switch self {
        case .organize: return "square.grid.2x2"
        case .split: return "scissors"
        case .compress: return "arrow.down.right.and.arrow.up.left"
        case .pageNumbers: return "number"
        case .watermark: return "textformat"
        case .protect: return "lock"
        case .unlock: return "lock.open"
        }
    }

    var subtitle: String {
        switch self {
        case .organize: return "Reorder, rotate, delete"
        case .split: return "Pages into separate files"
        case .compress: return "Reduce file size"
        case .pageNumbers: return "Number every page"
        case .watermark: return "Stamp text on pages"
        case .protect: return "Add a password"
        case .unlock: return "Remove a password"
        }
    }

    var action: String {
        switch self {
        case .organize: return "SAVE PDF…"
        case .split: return "SPLIT & SAVE…"
        case .compress: return "COMPRESS & SAVE…"
        case .pageNumbers: return "NUMBER & SAVE…"
        case .watermark: return "STAMP & SAVE…"
        case .protect: return "PROTECT & SAVE…"
        case .unlock: return "UNLOCK & SAVE…"
        }
    }

    /// Added to the source name for the default output name.
    var suffix: String {
        switch self {
        case .organize: return "organized"
        case .split: return "part"
        case .compress: return "compressed"
        case .pageNumbers: return "numbered"
        case .watermark: return "watermarked"
        case .protect: return "protected"
        case .unlock: return "unlocked"
        }
    }

    /// Whether the tool shows which pages it applies to with a page-range field.
    var usesTargetPages: Bool { self == .pageNumbers || self == .watermark }
}

enum CompressMode: String, CaseIterable, Identifiable {
    case preset = "Preset"
    case target = "Target size"
    case custom = "Custom"
    var id: String { rawValue }
}

/// A page in the Organize grid: which source page and its extra rotation.
struct OrganizeTile: Identifiable, Equatable {
    let id = UUID()
    let source: Int
    var rotation = 0
}

@MainActor
final class PDFToolsModel: ObservableObject {
    @Published private(set) var url: URL?
    @Published private(set) var data: Data?
    @Published private(set) var pageCount = 0
    @Published private(set) var locked = false     // needs a password to open
    @Published private(set) var encrypted = false  // has a password or permission restrictions
    @Published private(set) var thumbnails: [CGImage?] = []
    @Published private(set) var pageSizes: [CGSize] = [] // upright, points
    @Published var tool: PDFTool = .organize { didSet { saved = nil; error = nil; toolChanged() } }

    // Organize
    @Published var tiles: [OrganizeTile] = [] { didSet { saved = nil } }
    @Published var selection: Set<UUID> = []

    // Split
    @Published var splitMode: SplitMode = .everyPage { didSet { saved = nil } }
    @Published var splitText = "" { didSet { saved = nil } }
    @Published var splitEvery = 2 { didSet { saved = nil } }

    // Compress
    @Published var compressMode: CompressMode = .preset { didSet { compressChanged() } }
    @Published var level: CompressLevel = .recommended { didSet { compressChanged() } }
    @Published var sizeLimitText = "1 MB" { didSet { compressChanged() } }
    @Published var allowPageImages = true { didSet { compressChanged() } }
    @Published var grayscale = false { didSet { compressChanged() } }
    @Published var custom = CompressSettings() { didSet { compressChanged() } }
    /// Measured results, so sizes show before saving and saving reuses them.
    @Published private(set) var compressResults: [CompressRequest: CompressResult] = [:]
    private var compressTask: Task<Void, Never>?

    // Page numbers & watermark
    @Published var targetText = "" { didSet { saved = nil; scheduleDecorate() } }
    @Published var numberStyle = PageNumberStyle() { didSet { saved = nil; scheduleDecorate() } }
    @Published var watermark = PDFToolsModel.defaultWatermark { didSet { saved = nil; scheduleDecorate() } }
    @Published private(set) var decorated: [Int: CGImage] = [:]
    private var decorateTask: Task<Void, Never>?

    // Protect / unlock
    @Published var password = "" { didSet { saved = nil } }
    @Published var confirm = "" { didSet { saved = nil } }
    @Published var allowPrinting = true { didSet { saved = nil } }
    @Published var allowCopying = true { didSet { saved = nil } }
    @Published var unlockPassword = "" { didSet { saved = nil; if error != nil { error = nil } } }

    @Published private(set) var busy = false
    @Published var error: String?
    @Published private(set) var saved: (urls: [URL], bytes: Int)?

    nonisolated static let thumbnailLimit = 300
    static var defaultWatermark: WatermarkSettings {
        var s = WatermarkSettings()
        s.enabled = true
        s.text = "CONFIDENTIAL"
        s.sizePercent = 9
        s.opacity = 0.25
        s.rotation = 45
        s.red = 0.55; s.green = 0.55; s.blue = 0.55
        return s
    }

    var bytes: Int { data?.count ?? 0 }

    /// Pages (0-based) that Page numbers / Watermark apply to; nil = invalid range.
    var targetPages: [Int]? { parsePageRange(targetText, pageCount: pageCount) }

    var splitGroups: [[Int]]? {
        PDFTools.splitGroups(splitMode, pageCount: pageCount, text: splitText, n: splitEvery)
    }

    var organizeChanged: Bool {
        tiles.map(\.source) != Array(0..<pageCount) || tiles.contains { $0.rotation % 360 != 0 }
    }

    var passwordProblem: String? {
        if password.isEmpty { return "Enter a password." }
        if password != confirm { return confirm.isEmpty ? "Repeat the password." : "The passwords don't match." }
        return nil
    }

    func canRun(_ tool: PDFTool) -> Bool {
        guard data != nil, !busy else { return false }
        if locked { return tool == .unlock && !unlockPassword.isEmpty }
        switch tool {
        case .organize: return !tiles.isEmpty && organizeChanged
        case .split: return splitGroups != nil
        case .compress: return compressRequest != nil
        case .pageNumbers: return targetPages != nil
        case .watermark: return targetPages != nil && watermark.isVisible
        case .protect: return passwordProblem == nil
        case .unlock: return encrypted
        }
    }

    // MARK: Loading

    func choose() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.pdf]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        open(url)
    }

    func open(_ url: URL) {
        error = nil
        saved = nil
        guard let data = try? Data(contentsOf: url), PDFDocument(data: data) != nil else {
            error = PDFToolError.unreadable.localizedDescription
            return
        }
        self.url = url
        unlockPassword = ""
        load(data)
        if locked { tool = .unlock }
    }

    /// Shows `data` as the current document (also after unlocking it in this session).
    private func load(_ data: Data) {
        self.data = data
        let doc = PDFDocument(data: data)
        locked = doc?.isLocked ?? false
        encrypted = doc?.isEncrypted ?? false
        pageCount = locked ? 0 : doc?.pageCount ?? 0
        tiles = (0..<pageCount).map { OrganizeTile(source: $0) }
        selection = []
        targetText = ""
        compressTask?.cancel()
        compressResults = [:]
        thumbnails = []
        pageSizes = []
        decorated = [:]
        guard !locked else { return }
        Task {
            let (sizes, images) = await Task.detached(priority: .userInitiated) {
                Self.renderThumbnails(data, maxSide: 300, limit: Self.thumbnailLimit)
            }.value
            guard self.data == data else { return }
            pageSizes = sizes
            thumbnails = images
            toolChanged()
        }
    }

    nonisolated static func renderThumbnails(_ data: Data, maxSide: CGFloat, limit: Int) -> ([CGSize], [CGImage?]) {
        guard let doc = PDFDocument(data: data), !doc.isLocked else { return ([], []) }
        let sizes = (0..<doc.pageCount).map { PDFConverter.pageSize(doc, page: $0) }
        let images = sizes.prefix(limit).enumerated().map { i, size in
            PDFConverter.render(doc, page: i, dpi: 72 * maxSide / max(size.width, size.height, 1))
        }
        return (sizes, images)
    }

    private func toolChanged() {
        switch tool {
        case .compress: measureCompression()
        case .pageNumbers, .watermark: scheduleDecorate()
        default: break
        }
    }

    // MARK: Organize

    func toggleSelect(_ tile: OrganizeTile) {
        if selection.contains(tile.id) { selection.remove(tile.id) } else { selection.insert(tile.id) }
    }

    /// Rotates the selection, or every page when nothing is selected.
    func rotate(by degrees: Int) {
        for i in tiles.indices where selection.isEmpty || selection.contains(tiles[i].id) {
            tiles[i].rotation = ((tiles[i].rotation + degrees) % 360 + 360) % 360
        }
    }

    func deleteSelected() {
        tiles.removeAll { selection.contains($0.id) }
        selection = []
    }

    func reverse() { tiles.reverse() }

    func resetOrganize() {
        tiles = (0..<pageCount).map { OrganizeTile(source: $0) }
        selection = []
    }

    /// Drag-and-drop: puts `dragged` where `target` is.
    func move(_ dragged: UUID, onto target: UUID) {
        guard dragged != target, let from = tiles.firstIndex(where: { $0.id == dragged }),
              let to = tiles.firstIndex(where: { $0.id == target }) else { return }
        tiles.move(fromOffsets: [from], toOffset: to > from ? to + 1 : to)
    }

    // MARK: Compress

    /// What saving would do with the current Compress settings; nil when the size limit is invalid.
    var compressRequest: CompressRequest? {
        switch compressMode {
        case .preset: return .level(level)
        case .target:
            return parseByteSize(sizeLimitText).map {
                .target(bytes: $0, allowPageImages: allowPageImages, grayscale: allowPageImages && grayscale)
            }
        case .custom:
            var s = custom
            if s.method == .images { s.grayscale = false }
            return .custom(s)
        }
    }

    /// Whether saving might turn pages into pictures (so text would no longer be selectable).
    var mayRasterize: Bool {
        guard tool == .compress else { return false }
        switch compressRequest {
        case .target(_, let allowPageImages, _): return allowPageImages
        case .custom(let s): return s.method == .pageImages
        default: return false
        }
    }

    private func compressChanged() {
        saved = nil
        if tool == .compress { measureCompression(debounce: compressMode != .preset) }
    }

    /// Measures in the background so real sizes show before saving: every preset (so they can be compared),
    /// plus the current target or custom settings (debounced while a slider moves).
    private func measureCompression(debounce: Bool = false) {
        guard let data, !locked else { return }
        var wanted = CompressLevel.allCases.map { CompressRequest.level($0) }
        if let current = compressRequest {
            wanted.removeAll { $0 == current }
            wanted.insert(current, at: 0) // current first
        }
        // Keep the presets and the current request; drop stale target/custom results (they hold whole files).
        compressResults = compressResults.filter { key, _ in
            if case .level = key { return true }
            return key == compressRequest
        }
        let pending = wanted.filter { compressResults[$0] == nil }
        guard !pending.isEmpty else { compressTask?.cancel(); return }
        compressTask?.cancel()
        compressTask = Task {
            if debounce { try? await Task.sleep(for: .milliseconds(350)) }
            for request in pending {
                guard !Task.isCancelled else { return }
                let result = await Task.detached(priority: .userInitiated) {
                    try? PDFTools.compress(data, request)
                }.value
                guard !Task.isCancelled, self.data == data else { return }
                if let result { compressResults[request] = result }
            }
        }
    }

    // MARK: Page number / watermark previews

    private func scheduleDecorate() {
        guard tool.usesTargetPages, !thumbnails.isEmpty else { return }
        decorateTask?.cancel()
        let thumbs = thumbnails, sizes = pageSizes, tool = tool
        let style = numberStyle, wm = watermark
        let pages = targetPages ?? []
        decorateTask = Task {
            try? await Task.sleep(for: .milliseconds(60))
            guard !Task.isCancelled else { return }
            let result = await Task.detached(priority: .userInitiated) { () -> [Int: CGImage] in
                var out: [Int: CGImage] = [:]
                for (order, i) in pages.enumerated() where i < thumbs.count {
                    guard let img = thumbs[i] else { continue }
                    out[i] = Self.decorate(img, size: sizes[i]) { ctx, size in
                        if tool == .pageNumbers {
                            PDFTools.drawPageNumber(style, number: style.startAt + order,
                                                    total: pages.count + style.startAt - 1, in: ctx, size: size)
                        } else {
                            WatermarkRenderer.draw(wm, in: ctx, size: size)
                        }
                    }
                }
                return out
            }.value
            guard !Task.isCancelled else { return }
            decorated = result
        }
    }

    /// The thumbnail with an overlay drawn in page points, exactly as it will be saved.
    nonisolated static func decorate(_ image: CGImage, size: CGSize, draw: (CGContext, CGSize) -> Void) -> CGImage? {
        guard let ctx = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                                  bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue) else { return nil }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        ctx.scaleBy(x: CGFloat(image.width) / size.width, y: CGFloat(image.height) / size.height)
        draw(ctx, size)
        return ctx.makeImage()
    }

    // MARK: Running

    func run() {
        guard let data, let url, canRun(tool) else { return }
        let tool = tool
        let base = url.deletingPathExtension().lastPathComponent
        let multiFile = tool == .split && (splitGroups?.count ?? 0) > 1
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.pdf]
        panel.directoryURL = url.deletingLastPathComponent()
        panel.nameFieldStringValue = "\(base)-\(tool.suffix).pdf"
        if multiFile {
            panel.nameFieldStringValue = "\(base).pdf"
            panel.message = "One file per part: the part number is added to the name (e.g. \(base)-01.pdf)."
        }
        guard panel.runModal() == .OK, let dest = panel.url else { return }

        let job = makeJob(tool)
        error = nil
        saved = nil
        busy = true
        Task {
            do {
                let outputs = try await Task.detached(priority: .userInitiated) { try job(data) }.value
                var written: [URL] = []
                let stem = dest.deletingPathExtension()
                for (i, out) in outputs.enumerated() {
                    let target = outputs.count == 1 ? dest
                        : stem.deletingLastPathComponent()
                            .appendingPathComponent(stem.lastPathComponent + String(format: "-%02d", i + 1))
                            .appendingPathExtension("pdf")
                    try out.write(to: target, options: .atomic)
                    written.append(target)
                }
                let total = outputs.reduce(0) { $0 + $1.count }
                if tool == .unlock, let unlocked = outputs.first {
                    load(unlocked) // keep working on the unlocked file
                    self.url = dest
                }
                saved = (written, total)
            } catch {
                self.error = error.localizedDescription
            }
            busy = false
        }
    }

    /// Captures the current settings into a job that can run off the main thread.
    private func makeJob(_ tool: PDFTool) -> @Sendable (Data) throws -> [Data] {
        switch tool {
        case .organize:
            let edits = tiles.map { PageEdit(source: $0.source, rotation: $0.rotation) }
            return { [try PDFTools.organize($0, pages: edits)] }
        case .split:
            let groups = splitGroups ?? []
            return { try PDFTools.split($0, groups: groups) }
        case .compress:
            let request = compressRequest ?? .level(level), cached = compressResults[request]
            return { data in [try (cached ?? PDFTools.compress(data, request)).data] }
        case .pageNumbers:
            let style = numberStyle, pages = targetPages
            return { [try PDFTools.addPageNumbers($0, style: style, pages: pages)] }
        case .watermark:
            let wm = watermark, pages = targetPages
            return { [try PDFTools.addWatermark($0, settings: wm, pages: pages)] }
        case .protect:
            let pw = password, print = allowPrinting, copy = allowCopying
            return { [try PDFTools.protect($0, password: pw, allowPrinting: print, allowCopying: copy)] }
        case .unlock:
            let pw = locked ? unlockPassword : nil
            return { [try PDFTools.unlock($0, password: pw)] }
        }
    }
}

// MARK: - Sheet

struct PDFToolsSheet: View {
    @StateObject private var model: PDFToolsModel
    @Environment(\.dismiss) private var dismiss
    @State private var isDropTargeted = false

    init(model: PDFToolsModel? = nil) {
        _model = StateObject(wrappedValue: model ?? PDFToolsModel())
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Rectangle().fill(Theme.line).frame(height: 1)
            HStack(spacing: 0) {
                toolList
                Rectangle().fill(Theme.line).frame(width: 1)
                PDFToolsPreview(model: model)
                Rectangle().fill(Theme.line).frame(width: 1)
                PDFToolsOptions(model: model)
            }
            Rectangle().fill(Theme.line).frame(height: 1)
            footer
        }
        .frame(width: 1140, height: 720)
        .background(Theme.panel)
        .overlay(Rectangle().strokeBorder(Theme.accent, lineWidth: isDropTargeted ? 2 : 0))
        .foregroundStyle(Theme.paper)
        .preferredColorScheme(.dark)
        .dropDestination(for: URL.self) { urls, _ in
            guard let u = urls.first(where: { $0.isFileURL && PDFMerger.isPDF($0) }) else { return false }
            model.open(u)
            return true
        } isTargeted: { isDropTargeted = $0 }
    }

    private var header: some View {
        HStack(spacing: 10) {
            LogoMark()
            Text("PDF TOOLS").font(.system(size: 14, weight: .black)).tracking(3)
            if let url = model.url {
                Text(url.lastPathComponent).font(Theme.mono(11)).foregroundStyle(Theme.sky).lineLimit(1)
                    .truncationMode(.middle)
            }
            if model.encrypted {
                Label(model.locked ? "LOCKED" : "RESTRICTED", systemImage: "lock.fill")
                    .font(Theme.mono(9, .bold)).foregroundStyle(Color(hex: 0xFFB84D))
            }
            Spacer()
            if model.data != nil {
                Text(verbatim: model.locked ? ExportSheet.format(bytes: model.bytes)
                     : "\(model.pageCount) PAGES · \(ExportSheet.format(bytes: model.bytes))")
                    .font(Theme.mono(10)).foregroundStyle(Theme.sky)
            }
            Button("OPEN PDF…") { model.choose() }.buttonStyle(OutlineButtonStyle())
        }
        .padding(.horizontal, 20)
        .frame(height: 52)
    }

    private var toolList: some View {
        VStack(spacing: 2) {
            ForEach(PDFTool.allCases) { tool in
                let selected = model.tool == tool
                let enabled = !model.locked || tool == .unlock
                Button { withAnimation(Theme.Motion.quick) { model.tool = tool } } label: {
                    HStack(spacing: 10) {
                        Image(systemName: tool.icon).font(.system(size: 13, weight: .semibold)).frame(width: 18)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(tool.rawValue.uppercased()).font(.system(size: 10, weight: .heavy)).tracking(1)
                            Text(tool.subtitle).font(.system(size: 10)).foregroundStyle(Theme.sky.opacity(0.8))
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 12).frame(height: 44)
                    .foregroundStyle(selected ? Theme.paper : Theme.sky)
                    .background(selected ? Theme.raised : .clear)
                    .overlay(alignment: .leading) { if selected { Theme.accent.frame(width: 2) } }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .hoverHighlight()
                .disabled(!enabled)
                .opacity(enabled ? 1 : 0.35)
            }
            Spacer()
        }
        .padding(.top, 8)
        .frame(width: 200)
    }

    private var footer: some View {
        HStack {
            if model.busy {
                ProgressLine(active: true).frame(width: 120)
                Text("WORKING…").font(Theme.mono(9)).foregroundStyle(Theme.sky)
            } else if let saved = model.saved {
                Rectangle().fill(Color(hex: 0x3DDC97)).frame(width: 6, height: 6)
                Text(saved.urls.count == 1
                     ? "SAVED \(saved.urls[0].lastPathComponent) · \(ExportSheet.format(bytes: saved.bytes))"
                     : "SAVED \(saved.urls.count) FILES · \(ExportSheet.format(bytes: saved.bytes))")
                    .font(Theme.mono(9)).foregroundStyle(Theme.sky).lineLimit(1)
                Button("SHOW IN FINDER") { NSWorkspace.shared.activateFileViewerSelecting(saved.urls) }
                    .buttonStyle(.plain).font(Theme.mono(9)).foregroundStyle(Theme.accent)
            } else {
                Text(model.mayRasterize ? "EVERYTHING RUNS ON THIS MAC"
                                        : "EVERYTHING RUNS ON THIS MAC · TEXT STAYS SELECTABLE")
                    .font(Theme.mono(9)).foregroundStyle(Theme.sky)
            }
            Spacer()
            Button(model.saved == nil ? "CANCEL" : "DONE") { dismiss() }
                .buttonStyle(OutlineButtonStyle())
                .keyboardShortcut(.cancelAction)
            Button(model.tool.action) { model.run() }
                .buttonStyle(PrimaryButtonStyle())
                .keyboardShortcut(.defaultAction)
                .disabled(!model.canRun(model.tool))
        }
        .padding(.horizontal, 20)
        .frame(height: 56)
    }
}

// MARK: - Preview grid

private struct PDFToolsPreview: View {
    @ObservedObject var model: PDFToolsModel
    @State private var dropTarget: UUID?

    private let columns = [GridItem(.adaptive(minimum: 150), spacing: 16)]

    var body: some View {
        ZStack {
            Theme.ink
            if model.data == nil {
                emptyState
            } else if model.locked {
                VStack(spacing: 10) {
                    Image(systemName: "lock.fill").font(.system(size: 30)).foregroundStyle(Color(hex: 0xFFB84D))
                    Text("PASSWORD REQUIRED").font(Theme.mono(11, .bold)).tracking(1)
                    Text("Enter the password on the right to unlock and save an open copy.\nThe other tools work on it afterwards.")
                        .font(.system(size: 11)).foregroundStyle(Theme.sky).multilineTextAlignment(.center)
                }
            } else {
                ScrollView {
                    LazyVGrid(columns: columns, spacing: 18) {
                        if model.tool == .organize {
                            ForEach(model.tiles) { tile in organizeTile(tile) }
                        } else {
                            ForEach(0..<model.pageCount, id: \.self) { i in pageTile(i) }
                        }
                    }
                    .padding(20)
                    .animation(Theme.Motion.standard, value: model.tiles)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var emptyState: some View {
        Button { model.choose() } label: {
            VStack(spacing: 10) {
                Image(systemName: "doc.on.doc").font(.system(size: 28, weight: .semibold)).foregroundStyle(Theme.sky)
                Text("DROP A PDF HERE").font(Theme.mono(11, .bold)).tracking(1)
                Text("Organize · Split · Compress · Page numbers · Watermark · Protect · Unlock")
                    .font(.system(size: 11)).foregroundStyle(Theme.sky)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(Rectangle().strokeBorder(Theme.line, style: StrokeStyle(lineWidth: 1, dash: [4, 4])))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(40)
    }

    @ViewBuilder
    private func thumbnail(_ image: CGImage?, rotation: Int = 0) -> some View {
        ZStack {
            if let image {
                Image(decorative: image, scale: 2).resizable().aspectRatio(contentMode: .fit)
                    .shadow(color: .black.opacity(0.35), radius: 5, y: 2)
                    .rotationEffect(.degrees(Double(rotation)))
            } else {
                Rectangle().fill(Theme.raised).aspectRatio(0.77, contentMode: .fit)
            }
        }
        .frame(width: 130, height: 130)
    }

    private func organizeTile(_ tile: OrganizeTile) -> some View {
        let selected = model.selection.contains(tile.id)
        let image = tile.source < model.thumbnails.count ? model.thumbnails[tile.source] : nil
        return VStack(spacing: 6) {
            thumbnail(image, rotation: tile.rotation)
                .padding(6)
                .overlay(Rectangle().strokeBorder(selected ? Theme.accent : .clear, lineWidth: 2))
                .overlay(alignment: .leading) {
                    if dropTarget == tile.id { Theme.accent.frame(width: 3).offset(x: -10) }
                }
            HStack(spacing: 6) {
                Text(String(format: "%02d", tile.source + 1)).font(Theme.mono(9, .bold))
                if tile.rotation != 0 {
                    Text("↻\(tile.rotation)°").font(Theme.mono(9))
                }
            }
            .foregroundStyle(selected ? Theme.accent : Theme.sky.opacity(0.7))
        }
        .contentShape(Rectangle())
        .onTapGesture { model.toggleSelect(tile) }
        .draggable(tile.id.uuidString) { thumbnail(image, rotation: tile.rotation).opacity(0.8) }
        .dropDestination(for: String.self) { ids, _ in
            guard let id = ids.first.flatMap(UUID.init(uuidString:)) else { return false }
            withAnimation(Theme.Motion.standard) { model.move(id, onto: tile.id) }
            return true
        } isTargeted: { dropTarget = $0 ? tile.id : (dropTarget == tile.id ? nil : dropTarget) }
        .help("Click to select · drag to reorder")
    }

    private func pageTile(_ i: Int) -> some View {
        let (active, label) = state(of: i)
        let image = model.decorated[i] ?? (i < model.thumbnails.count ? model.thumbnails[i] : nil)
        return VStack(spacing: 6) {
            thumbnail(image).opacity(active ? 1 : 0.3)
            Text(label).font(Theme.mono(9, .bold))
                .foregroundStyle(active ? Theme.accent : Theme.sky.opacity(0.5))
        }
    }

    /// Whether page `i` is affected by the current tool, and its caption.
    private func state(of i: Int) -> (Bool, String) {
        let page = String(format: "%02d", i + 1)
        switch model.tool {
        case .split:
            guard let groups = model.splitGroups else { return (false, page) }
            guard let g = groups.firstIndex(where: { $0.contains(i) }) else { return (false, page) }
            return (true, groups.count == 1 ? "\(page) → FILE" : "\(page) → FILE \(String(format: "%02d", g + 1))")
        case .pageNumbers, .watermark:
            return ((model.targetPages ?? []).contains(i), page)
        default:
            return (true, page)
        }
    }
}

// MARK: - Options sidebar

private struct PDFToolsOptions: View {
    @ObservedObject var model: PDFToolsModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                switch model.tool {
                case .organize: organize
                case .split: split
                case .compress: compress
                case .pageNumbers: pageNumbers
                case .watermark: watermark
                case .protect: protect
                case .unlock: unlock
                }
                if let err = model.error {
                    Text(err).font(.system(size: 11)).foregroundStyle(Color(hex: 0xFF6B6B))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(18)
        }
        .frame(width: 340)
        .disabled(model.data == nil)
        .animation(Theme.Motion.standard, value: model.tool)
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.system(size: 11)).foregroundStyle(Theme.sky.opacity(0.8))
            .fixedSize(horizontal: false, vertical: true)
    }

    private func field(_ placeholder: String, text: Binding<String>, invalid: Bool = false, secure: Bool = false) -> some View {
        Group {
            if secure { SecureField(placeholder, text: text) } else { TextField(placeholder, text: text) }
        }
        .textFieldStyle(.plain).font(Theme.mono(11))
        .padding(.horizontal, 8).frame(height: 28)
        .background(Theme.raised)
        .overlay(Rectangle().strokeBorder(invalid ? Color(hex: 0xFF6B6B) : Theme.line))
    }

    // MARK: Organize

    private var organize: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 10) {
                SectionHeader(number: 1, title: "Pages")
                note("Click pages to select them; drag a page to move it. With nothing selected, rotate applies to every page.")
                Text(verbatim: "\(model.tiles.count) of \(model.pageCount) pages kept · \(model.selection.count) selected")
                    .font(Theme.mono(10)).foregroundStyle(Theme.paper)
            }
            VStack(alignment: .leading, spacing: 10) {
                SectionHeader(number: 2, title: "Edit")
                HStack(spacing: 6) {
                    Button("↺ LEFT") { withAnimation(Theme.Motion.standard) { model.rotate(by: 270) } }
                    Button("↻ RIGHT") { withAnimation(Theme.Motion.standard) { model.rotate(by: 90) } }
                    Button("DELETE") { withAnimation(Theme.Motion.standard) { model.deleteSelected() } }
                        .disabled(model.selection.isEmpty || model.selection.count == model.tiles.count)
                        .keyboardShortcut(.delete, modifiers: [])
                }
                .buttonStyle(OutlineButtonStyle())
                HStack(spacing: 6) {
                    Button("SELECT ALL") { model.selection = Set(model.tiles.map(\.id)) }
                    Button("NONE") { model.selection = [] }
                    Button("REVERSE") { withAnimation(Theme.Motion.standard) { model.reverse() } }
                    Button("RESET") { withAnimation(Theme.Motion.standard) { model.resetOrganize() } }
                }
                .buttonStyle(OutlineButtonStyle())
            }
            note("Pages are kept as they are (text, links and bookmarks); only their order and rotation change.")
        }
    }

    // MARK: Split

    private var split: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 10) {
                SectionHeader(number: 1, title: "Split by")
                SegmentedBar(options: SplitMode.allCases.map { ($0, $0.rawValue) }, selection: $model.splitMode)
                switch model.splitMode {
                case .everyPage:
                    note("One file for every page.")
                case .everyN:
                    Stepper(value: $model.splitEvery, in: 1...max(1, model.pageCount)) {
                        Text("Every \(model.splitEvery) pages").font(Theme.mono(11))
                    }
                    note("Fixed-size parts; the last part may be shorter.")
                case .ranges:
                    field("e.g. 1-3, 4-8, 9-", text: $model.splitText,
                          invalid: !model.splitText.isEmpty && model.splitGroups == nil)
                    note("One file per range, separated by commas.")
                case .extract:
                    field("e.g. 1, 3, 5-7", text: $model.splitText,
                          invalid: !model.splitText.isEmpty && model.splitGroups == nil)
                    note("The listed pages go into one new PDF.")
                }
            }
            if let groups = model.splitGroups {
                Text(verbatim: groups.count == 1 ? "1 FILE · \(groups[0].count) PAGES" : "\(groups.count) FILES")
                    .font(Theme.mono(10, .bold)).foregroundStyle(Theme.accent)
            }
        }
    }

    // MARK: Compress

    private var compress: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 10) {
                SectionHeader(number: 1, title: "Reduce size")
                SegmentedBar(options: CompressMode.allCases.map { ($0, $0.rawValue) }, selection: $model.compressMode)
            }
            switch model.compressMode {
            case .preset: compressPresets
            case .target: compressTarget
            case .custom: compressCustom
            }
        }
    }

    private var compressPresets: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(CompressLevel.allCases) { level in
                let selected = model.level == level
                Button { model.level = level } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(level.rawValue.uppercased()).font(.system(size: 10, weight: .heavy)).tracking(1)
                            Spacer()
                            Text(sizeText(.level(level))).font(Theme.mono(10, .bold))
                                .foregroundStyle(selected ? Theme.paper : Theme.sky)
                        }
                        Text(level.note).font(.system(size: 10)).foregroundStyle(Theme.sky.opacity(0.8))
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(selected ? Theme.raised : .clear)
                    .overlay(Rectangle().strokeBorder(selected ? Theme.accent : Theme.line, lineWidth: selected ? 2 : 1))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            note("Only images are re-encoded. Text, fonts and vector drawings stay as they are, so text remains sharp and selectable. If a file can't get smaller, it is saved unchanged.")
        }
    }

    private static let sizeChips = ["200 KB", "500 KB", "1 MB", "2 MB", "5 MB"]

    private var compressTarget: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 10) {
                SectionHeader(number: 2, title: "Maximum size")
                HStack(spacing: 6) {
                    ForEach(Self.sizeChips, id: \.self) { chip in
                        Button(chip) { model.sizeLimitText = chip }
                            .buttonStyle(OutlineButtonStyle(
                                active: parseByteSize(model.sizeLimitText) == parseByteSize(chip)))
                    }
                }
                field("e.g. 750 KB or 1.5 MB", text: $model.sizeLimitText,
                      invalid: parseByteSize(model.sizeLimitText) == nil)
                note("For upload forms with a size limit. Picks the best quality that still fits.")
            }
            VStack(alignment: .leading, spacing: 10) {
                SectionHeader(number: 3, title: "If needed")
                Toggle(isOn: $model.allowPageImages) {
                    Text("Turn pages into images when keeping text can't get small enough").font(.system(size: 11))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .toggleStyle(.checkbox)
                Toggle(isOn: $model.grayscale) { Text("Grayscale page images (smaller)").font(.system(size: 11)) }
                    .toggleStyle(.checkbox)
                    .disabled(!model.allowPageImages)
                    .padding(.leading, 18)
            }
            compressResult
        }
    }

    private var compressCustom: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 10) {
                SectionHeader(number: 2, title: "Method")
                SegmentedBar(options: CompressSettings.Method.allCases.map { ($0, $0.rawValue) },
                             selection: $model.custom.method)
                note(model.custom.method == .images
                     ? "Re-encodes the images inside the PDF. Text and vector drawings stay sharp and selectable."
                     : "Each page becomes one JPEG: strongest for scans and graphics-heavy pages. Text is no longer selectable; links and form fields are dropped.")
            }
            VStack(alignment: .leading, spacing: 14) {
                SectionHeader(number: 3, title: "Quality")
                FlatSlider(title: model.custom.method == .images ? "Image resolution" : "Page resolution",
                           value: Binding(get: { Double(model.custom.dpi) }, set: { model.custom.dpi = Int($0) }),
                           range: 40...300, step: 1) { "\(Int($0)) DPI" }
                FlatSlider(title: "JPEG quality", value: $model.custom.quality, range: 0.1...0.95, step: 0.05) {
                    "\(Int(($0 * 100).rounded()))%"
                }
                if model.custom.method == .pageImages {
                    Toggle(isOn: $model.custom.grayscale) { Text("Grayscale").font(.system(size: 11)) }
                        .toggleStyle(.checkbox)
                }
                note("150 DPI is sharp on screen; 96 DPI is fine for reading; below 72 DPI small text gets hard to read.")
            }
            compressResult
        }
    }

    /// The measured outcome of the current target or custom settings.
    private var compressResult: some View {
        let request = model.compressRequest
        let result = request.flatMap { model.compressResults[$0] }
        return VStack(alignment: .leading, spacing: 4) {
            if request == nil {
                Text("ENTER A SIZE").font(Theme.mono(10, .bold)).foregroundStyle(Color(hex: 0xFF6B6B))
            } else if let result {
                let color = result.fits ? Color(hex: 0x3DDC97) : Color(hex: 0xFFB84D)
                Text(verbatim: "→ \(ExportSheet.format(bytes: result.data.count))  \(savingText(result.data.count))")
                    .font(Theme.mono(12, .bold)).foregroundStyle(color)
                if !result.fits {
                    Text("Can't get under the limit; this is the smallest possible.")
                        .font(.system(size: 11)).foregroundStyle(color)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text(result.settings?.summary ?? "Already small enough: saved unchanged.")
                    .font(Theme.mono(10)).foregroundStyle(Theme.sky)
            } else {
                HStack(spacing: 8) {
                    ProgressLine(active: true).frame(width: 60)
                    Text("MEASURING…").font(Theme.mono(10, .bold)).foregroundStyle(Theme.sky)
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(Rectangle().strokeBorder(Theme.line))
    }

    private func savingText(_ bytes: Int) -> String {
        // Round the saving down, so a file that shrank to 0.9% shows −99%, never −100%.
        let saving = model.bytes > 0 ? Int((1 - Double(bytes) / Double(model.bytes)) * 100) : 0
        return saving > 0 ? "−\(saving)%" : ""
    }

    private func sizeText(_ request: CompressRequest) -> String {
        guard let out = model.compressResults[request]?.data else { return "MEASURING…" }
        let saving = savingText(out.count)
        return saving.isEmpty ? "ALREADY SMALL" : "\(ExportSheet.format(bytes: out.count)) · \(saving)"
    }

    // MARK: Page numbers

    private var pageNumbers: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 10) {
                SectionHeader(number: 1, title: "Position")
                PositionPicker(selection: $model.numberStyle.position)
            }
            VStack(alignment: .leading, spacing: 10) {
                SectionHeader(number: 2, title: "Format")
                SegmentedBar(options: NumberFormat.allCases.map { ($0, $0.rawValue) }, selection: $model.numberStyle.format)
                Stepper(value: $model.numberStyle.startAt, in: 0...9999) {
                    Text("Start at \(model.numberStyle.startAt)").font(Theme.mono(11))
                }
                FlatSlider(title: "Size", value: Binding(get: { Double(model.numberStyle.fontSize) },
                                                         set: { model.numberStyle.fontSize = CGFloat($0) }),
                           range: 6...24, step: 1) { "\(Int($0)) pt" }
                FlatSlider(title: "Margin", value: Binding(get: { Double(model.numberStyle.margin) },
                                                           set: { model.numberStyle.margin = CGFloat($0) }),
                           range: 10...72, step: 1) { "\(Int($0)) pt" }
                SegmentedBar(options: [(CGFloat(0), "Black"), (CGFloat(0.5), "Gray"), (CGFloat(1), "White")],
                             selection: $model.numberStyle.gray)
            }
            targetPages(number: 3)
        }
    }

    private func targetPages(number: Int) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionHeader(number: number, title: "Pages")
            field("All pages  (e.g. 2-  skips the cover)", text: $model.targetText, invalid: model.targetPages == nil)
            Text(model.targetPages.map { "\($0.count) of \(model.pageCount) pages" } ?? "Invalid range")
                .font(.system(size: 11)).foregroundStyle(Theme.sky.opacity(0.8))
        }
    }

    // MARK: Watermark

    private var watermark: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 10) {
                SectionHeader(number: 1, title: "Text")
                field("Watermark text", text: $model.watermark.text, invalid: !model.watermark.isVisible)
                SegmentedBar(options: WatermarkSettings.Layout.allCases.map { ($0, $0.rawValue) },
                             selection: $model.watermark.layout)
            }
            VStack(alignment: .leading, spacing: 14) {
                SectionHeader(number: 2, title: "Style")
                FlatSlider(title: "Size", value: $model.watermark.sizePercent, range: 2...30, step: 0.5) {
                    String(format: "%.1f%%", $0)
                }
                FlatSlider(title: "Opacity", value: $model.watermark.opacity, range: 0.05...1, step: 0.01) {
                    "\(Int(($0 * 100).rounded()))%"
                }
                FlatSlider(title: "Rotation", value: $model.watermark.rotation, range: -90...90, step: 1) { "\(Int($0))°" }
                HStack(spacing: 6) {
                    ForEach([-45.0, 0, 30, 45, 90], id: \.self) { deg in
                        Button("\(Int(deg))°") { model.watermark.rotation = deg }
                            .buttonStyle(OutlineButtonStyle(active: model.watermark.rotation == deg))
                    }
                }
                ColorSquares(colors: Self.colors, isSelected: { isWatermarkColor($0) }) { setWatermarkColor($0) }
            }
            targetPages(number: 3)
        }
    }

    private static let colors: [(String, Color)] = [
        ("Gray", Color(.sRGB, red: 0.55, green: 0.55, blue: 0.55)), ("Black", .black),
        ("Red", Color(.sRGB, red: 0.86, green: 0.15, blue: 0.15)), ("Blue", Color(.sRGB, red: 0.18, green: 0.42, blue: 1)),
    ]

    private func isWatermarkColor(_ c: Color) -> Bool {
        guard let ns = NSColor(c).usingColorSpace(.sRGB) else { return false }
        let w = model.watermark
        return abs(ns.redComponent - w.red) < 0.01 && abs(ns.greenComponent - w.green) < 0.01
            && abs(ns.blueComponent - w.blue) < 0.01
    }

    private func setWatermarkColor(_ c: Color) {
        guard let ns = NSColor(c).usingColorSpace(.sRGB) else { return }
        model.watermark.red = ns.redComponent
        model.watermark.green = ns.greenComponent
        model.watermark.blue = ns.blueComponent
    }

    // MARK: Protect / unlock

    private var protect: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 10) {
                SectionHeader(number: 1, title: "Password")
                field("Password", text: $model.password, secure: true)
                field("Repeat password", text: $model.confirm,
                      invalid: !model.confirm.isEmpty && model.password != model.confirm, secure: true)
                if let problem = model.passwordProblem, !model.password.isEmpty {
                    Text(problem).font(.system(size: 11)).foregroundStyle(Theme.sky.opacity(0.8))
                }
                note("Needed to open the file. Uses standard PDF 128-bit encryption (RC4, what macOS PDFKit writes): enough to keep casual readers out, not strong protection for highly sensitive data. A forgotten password can't be recovered.")
            }
            VStack(alignment: .leading, spacing: 10) {
                SectionHeader(number: 2, title: "Permissions")
                Toggle(isOn: $model.allowPrinting) { Text("Allow printing").font(.system(size: 11)) }
                    .toggleStyle(.checkbox)
                Toggle(isOn: $model.allowCopying) { Text("Allow copying text and images").font(.system(size: 11)) }
                    .toggleStyle(.checkbox)
                if !model.allowPrinting || !model.allowCopying {
                    note("Restrictions are locked with a separate random key, so the open password can't lift them. Keep your original if you may need them later.")
                }
            }
        }
    }

    private var unlock: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionHeader(number: 1, title: "Unlock")
            if model.locked {
                field("Password", text: $model.unlockPassword, secure: true)
                note("Saves a copy with no password and no restrictions. Pages are copied as they are.")
            } else if model.encrypted {
                note("This PDF opens without a password but restricts printing, copying or editing. Unlocking saves a copy without those restrictions.")
            } else if model.data != nil {
                note("This PDF is not password-protected.")
            } else {
                note("Open a password-protected PDF to remove its password.")
            }
            note("Only unlock files you own or have permission to change.")
        }
    }
}

/// Six-position picker for page numbers: three on top, three on the bottom of a page outline.
private struct PositionPicker: View {
    @Binding var selection: NumberPosition

    var body: some View {
        VStack(spacing: 0) {
            row([.topLeft, .top, .topRight])
            Spacer()
            row([.bottomLeft, .bottom, .bottomRight])
        }
        .padding(6)
        .frame(width: 96, height: 124)
        .overlay(Rectangle().strokeBorder(Theme.line))
    }

    private func row(_ positions: [NumberPosition]) -> some View {
        HStack(spacing: 0) {
            ForEach(positions) { p in
                Button { selection = p } label: {
                    Rectangle()
                        .fill(p == selection ? Theme.accent : Theme.sky.opacity(0.35))
                        .frame(width: p == selection ? 14 : 8, height: p == selection ? 6 : 4)
                        .frame(maxWidth: .infinity).frame(height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(p.cliName)
            }
        }
    }
}
