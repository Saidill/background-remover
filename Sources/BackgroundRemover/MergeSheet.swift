import AppKit
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Page layout options

enum PageSize: String, CaseIterable, Identifiable, Sendable {
    case original = "Original"
    case a4 = "A4"
    case letter = "Letter"
    var id: String { rawValue }

    /// Portrait size in points; nil keeps each page's own size.
    var points: CGSize? {
        switch self {
        case .original: return nil
        case .a4: return CGSize(width: 595.28, height: 841.89)
        case .letter: return CGSize(width: 612, height: 792)
        }
    }
}

enum PageOrientation: String, CaseIterable, Identifiable, Sendable {
    case auto = "Auto"
    case portrait = "Portrait"
    case landscape = "Landscape"
    var id: String { rawValue }
}

enum PageMargin: String, CaseIterable, Identifiable, Sendable {
    case none = "None"
    case small = "Small"
    case large = "Large"
    var id: String { rawValue }
    var points: CGFloat {
        switch self {
        case .none: return 0
        case .small: return 18
        case .large: return 42
        }
    }
}

/// One output page: a source page plus how to place it.
struct PageJob: @unchecked Sendable {
    let page: CGPDFPage
    let rotation: Int // extra clockwise rotation, multiple of 90
    let size: PageSize
    let orientation: PageOrientation
    let margin: PageMargin

    private var box: CGRect { page.getBoxRect(.cropBox) }
    private var totalRotation: Int { ((Int(page.rotationAngle) + rotation) % 360 + 360) % 360 }

    /// Upright size of the source content after all rotation.
    var contentSize: CGSize {
        totalRotation % 180 == 0 ? box.size : CGSize(width: box.height, height: box.width)
    }

    /// Final page size in points.
    var pageSize: CGSize {
        let content = contentSize
        guard let base = size.points else { return content }
        let landscape: Bool
        switch orientation {
        case .auto: landscape = content.width > content.height
        case .portrait: landscape = false
        case .landscape: landscape = true
        }
        return landscape ? CGSize(width: base.height, height: base.width) : base
    }

    /// Draws the source page (vector, not rasterized) fitted and centered on a page of `pageSize`.
    func draw(in ctx: CGContext) {
        let target = pageSize, content = contentSize
        let m = size == .original ? 0 : margin.points
        let scale = size == .original ? 1
            : min((target.width - 2 * m) / content.width, (target.height - 2 * m) / content.height)
        let box = self.box
        ctx.saveGState()
        ctx.translateBy(x: target.width / 2, y: target.height / 2)
        ctx.scaleBy(x: scale, y: scale)
        ctx.rotate(by: -CGFloat(totalRotation) * .pi / 180) // PDF rotation is clockwise
        ctx.translateBy(x: -box.midX, y: -box.midY)
        ctx.addRect(box)
        ctx.clip()
        ctx.drawPDFPage(page)
        ctx.restoreGState()
    }

    /// White-backed bitmap of the final page at `scale` pixels per point.
    func thumbnail(scale: CGFloat) -> CGImage? {
        let size = pageSize
        let w = max(1, Int((size.width * scale).rounded())), h = max(1, Int((size.height * scale).rounded()))
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue)
        else { return nil }
        ctx.setFillColor(.white)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.interpolationQuality = .medium
        ctx.scaleBy(x: CGFloat(w) / size.width, y: CGFloat(h) / size.height)
        draw(in: ctx)
        return ctx.makeImage()
    }
}

// MARK: - Merging

/// Combines PDFs and images (each image becomes one compressed page) into a single PDF, in order.
enum PDFMerger {
    enum MergeError: LocalizedError {
        case unreadable(String)
        case locked(String)
        case empty

        var errorDescription: String? {
            switch self {
            case .unreadable(let name): return "Could not read \(name)."
            case .locked(let name): return "\(name) is password-protected. Unlock it first."
            case .empty: return "Nothing to merge."
            }
        }
    }

    static let imageQuality = 0.85

    static func isPDF(_ url: URL) -> Bool {
        UTType(filenameExtension: url.pathExtension)?.conforms(to: .pdf) ?? false
    }

    static func isSupported(_ url: URL) -> Bool {
        guard let t = UTType(filenameExtension: url.pathExtension) else { return false }
        return t.conforms(to: .pdf) || t.conforms(to: .image)
    }

    /// PDFs as-is; images rendered to a single JPEG-compressed page.
    static func load(_ url: URL) throws -> CGPDFDocument {
        let name = url.lastPathComponent
        if isPDF(url) {
            guard let doc = CGPDFDocument(url as CFURL) else { throw MergeError.unreadable(name) }
            guard doc.isUnlocked else { throw MergeError.locked(name) }
            return doc
        }
        guard let src = try? SourceImage.load(from: url) else { throw MergeError.unreadable(name) }
        let data = try ImageWriter.encodePDF(src.cgImage, quality: imageQuality, source: src)
        guard let provider = CGDataProvider(data: data as CFData), let doc = CGPDFDocument(provider)
        else { throw MergeError.unreadable(name) }
        return doc
    }

    static func pages(of doc: CGPDFDocument) -> [CGPDFPage] {
        doc.numberOfPages > 0 ? (1...doc.numberOfPages).compactMap { doc.page(at: $0) } : []
    }

    /// Writes every job as its own page. Content is copied as vectors, so text stays sharp and
    /// embedded JPEGs are not re-encoded.
    static func write(_ jobs: [PageJob]) throws -> Data {
        guard !jobs.isEmpty else { throw MergeError.empty }
        let data = NSMutableData()
        var first = CGRect(origin: .zero, size: jobs[0].pageSize)
        guard let consumer = CGDataConsumer(data: data),
              let ctx = CGContext(consumer: consumer, mediaBox: &first,
                                  [kCGPDFContextCreator: "Background Remover"] as CFDictionary)
        else { throw ImageError.cannotWrite }
        for job in jobs {
            var box = CGRect(origin: .zero, size: job.pageSize)
            let boxData = Data(bytes: &box, count: MemoryLayout<CGRect>.size) as CFData
            ctx.beginPDFPage([kCGPDFContextMediaBox: boxData] as CFDictionary)
            job.draw(in: ctx)
            ctx.endPDFPage()
        }
        ctx.closePDF()
        return data as Data
    }

    /// Plain merge for the command line.
    static func merge(_ urls: [URL], size: PageSize = .original, orientation: PageOrientation = .auto,
                      margin: PageMargin = .none) throws -> Data {
        let docs = try urls.map(load)
        let jobs = docs.flatMap { doc in
            pages(of: doc).map { PageJob(page: $0, rotation: 0, size: size, orientation: orientation, margin: margin) }
        }
        return try withExtendedLifetime(docs) { try write(jobs) }
    }
}

// MARK: - Model

struct MergeItem: Identifiable, @unchecked Sendable {
    let id = UUID()
    let url: URL
    let bytes: Int
    let doc: CGPDFDocument
    let pages: [CGPDFPage]
    var rotation = 0
    var size: PageSize = .original
    var isPDF: Bool { PDFMerger.isPDF(url) }
}

struct PreviewPage: Identifiable {
    let id: Int
    let image: CGImage?
    let size: CGSize // final page size in points
    let itemID: UUID
    let label: String
}

@MainActor
final class MergeModel: ObservableObject {
    @Published var items: [MergeItem] = [] { didSet { saved = nil; schedulePreview() } }
    @Published var orientation: PageOrientation = .auto { didSet { saved = nil; schedulePreview() } }
    @Published var margin: PageMargin = .small { didSet { saved = nil; schedulePreview() } }
    @Published var previews: [PreviewPage] = []
    @Published var previewScale: CGFloat = 1 // display points per page point
    @Published var loading = 0
    @Published var isMerging = false
    @Published var error: String?
    @Published var saved: (url: URL, bytes: Int)?

    private var previewTask: Task<Void, Never>?
    static let previewMaxSide: CGFloat = 200

    var totalPages: Int { items.reduce(0) { $0 + $1.pages.count } }

    /// The size every file shares, or nil when they differ.
    var commonSize: PageSize? {
        let sizes = Set(items.map(\.size))
        return sizes.count == 1 ? sizes.first : nil
    }

    func setSizeForAll(_ size: PageSize) {
        for i in items.indices { items[i].size = size }
    }

    func add() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.pdf, .image]
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK else { return }
        add(urls: panel.urls)
    }

    /// Loads off the main thread (images are encoded to a page first), keeping the given order.
    func add(urls: [URL]) {
        let urls = urls.filter(PDFMerger.isSupported)
        guard !urls.isEmpty else { return }
        error = nil
        loading += 1
        let size = commonSize ?? .original
        Task {
            let results = await Task.detached(priority: .userInitiated) {
                urls.map { url in Result { try Self.item(for: url) } }
            }.value
            for result in results {
                switch result {
                case .success(var item): item.size = size; items.append(item)
                case .failure(let err): error = err.localizedDescription
                }
            }
            loading -= 1
        }
    }

    func remove(_ item: MergeItem) { items.removeAll { $0.id == item.id } }

    func rotate(_ item: MergeItem) {
        guard let i = items.firstIndex(where: { $0.id == item.id }) else { return }
        items[i].rotation = (items[i].rotation + 90) % 360
    }

    func setSize(_ size: PageSize, for item: MergeItem) {
        guard let i = items.firstIndex(where: { $0.id == item.id }) else { return }
        items[i].size = size
    }

    func move(from: IndexSet, to: Int) { items.move(fromOffsets: from, toOffset: to) }

    private func jobs() -> [(PageJob, MergeItem, Int)] {
        items.flatMap { item in
            item.pages.enumerated().map { i, page in
                (PageJob(page: page, rotation: item.rotation, size: item.size, orientation: orientation, margin: margin),
                 item, i)
            }
        }
    }

    /// Re-renders the page thumbnails (debounced). All pages share one scale, so relative sizes are true.
    private func schedulePreview() {
        previewTask?.cancel()
        let jobs = jobs()
        guard !jobs.isEmpty else { previews = []; return }
        let maxSide = jobs.map { max($0.0.pageSize.width, $0.0.pageSize.height) }.max() ?? 1
        let scale = Self.previewMaxSide / maxSide
        previewTask = Task {
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled else { return }
            let pixelScale = scale * 2 // retina
            let pages = await Task.detached(priority: .userInitiated) {
                jobs.enumerated().map { n, entry in
                    let (job, item, i) = entry
                    let pageCount = item.pages.count
                    let name = item.url.lastPathComponent
                    return PreviewPage(id: n, image: job.thumbnail(scale: pixelScale), size: job.pageSize, itemID: item.id,
                                       label: pageCount > 1 ? "\(name) · \(i + 1)/\(pageCount)" : name)
                }
            }.value
            guard !Task.isCancelled else { return }
            previewScale = scale
            previews = pages
        }
    }

    func mergeAndSave() {
        guard !items.isEmpty else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.pdf]
        panel.directoryURL = items[0].url.deletingLastPathComponent()
        panel.nameFieldStringValue = "merged.pdf"
        guard panel.runModal() == .OK, let dest = panel.url else { return }
        let jobs = jobs().map(\.0)
        isMerging = true
        error = nil
        Task {
            do {
                let data = try await Task.detached(priority: .userInitiated) { try PDFMerger.write(jobs) }.value
                try data.write(to: dest, options: .atomic)
                saved = (dest, data.count)
            } catch {
                self.error = error.localizedDescription
            }
            isMerging = false
        }
    }

    nonisolated private static func item(for url: URL) throws -> MergeItem {
        let doc = try PDFMerger.load(url)
        let bytes = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        return MergeItem(url: url, bytes: bytes, doc: doc, pages: PDFMerger.pages(of: doc))
    }
}

// MARK: - Views

/// iLovePDF-style merge: live page preview on the left, files and page options on the right.
struct MergeSheet: View {
    @StateObject private var model = MergeModel()
    @Environment(\.dismiss) private var dismiss
    @State private var isDropTargeted = false

    var body: some View {
        VStack(spacing: 0) {
            header
            Rectangle().fill(Theme.line).frame(height: 1)
            HStack(spacing: 0) {
                preview
                Rectangle().fill(Theme.line).frame(width: 1)
                sidebar
            }
            Rectangle().fill(Theme.line).frame(height: 1)
            footer
        }
        .frame(width: 1040, height: 700)
        .background(Theme.panel)
        .overlay(Rectangle().strokeBorder(Theme.accent, lineWidth: isDropTargeted ? 2 : 0))
        .foregroundStyle(Theme.paper)
        .preferredColorScheme(.dark)
        .dropDestination(for: URL.self) { urls, _ in
            model.add(urls: urls)
            return true
        } isTargeted: { isDropTargeted = $0 }
    }

    private var header: some View {
        HStack(spacing: 10) {
            LogoMark()
            Text("MERGE PDF").font(.system(size: 14, weight: .black)).tracking(3)
            Spacer()
            Text(verbatim: "\(model.items.count) FILES · \(model.totalPages) PAGES")
                .font(Theme.mono(10)).foregroundStyle(Theme.sky)
        }
        .padding(.horizontal, 20)
        .frame(height: 52)
    }

    // MARK: Preview

    private var preview: some View {
        ZStack {
            Theme.ink
            if model.items.isEmpty {
                emptyState.padding(40)
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: MergeModel.previewMaxSide + 20), spacing: 16)],
                              spacing: 20) {
                        ForEach(model.previews) { page in
                            PreviewCard(page: page, scale: model.previewScale)
                        }
                    }
                    .padding(20)
                }
            }
            if model.loading > 0 {
                VStack {
                    Spacer()
                    HStack(spacing: 8) {
                        ProgressLine(active: true).frame(width: 100)
                        Text("LOADING FILES…").font(Theme.mono(9)).foregroundStyle(Theme.sky)
                    }
                    .padding(10)
                    .background(Theme.panel)
                    .overlay(Rectangle().strokeBorder(Theme.line))
                    .padding(.bottom, 16)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var emptyState: some View {
        Button { model.add() } label: {
            VStack(spacing: 10) {
                Image(systemName: "doc.on.doc").font(.system(size: 28, weight: .semibold)).foregroundStyle(Theme.sky)
                Text("DROP PDFS OR IMAGES HERE").font(Theme.mono(11, .bold)).tracking(1)
                Text("or click to choose files").font(.system(size: 11)).foregroundStyle(Theme.sky)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(Rectangle().strokeBorder(Theme.line, style: StrokeStyle(lineWidth: 1, dash: [4, 4])))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: Sidebar

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    SectionHeader(number: 1, title: "Files")
                    Button("ADD…") { model.add() }.buttonStyle(OutlineButtonStyle())
                }
                List {
                    ForEach(model.items) { item in
                        MergeRow(item: item, index: (model.items.firstIndex { $0.id == item.id } ?? 0) + 1,
                                 rotate: { model.rotate(item) },
                                 setSize: { model.setSize($0, for: item) },
                                 remove: { withAnimation(Theme.Motion.quick) { model.remove(item) } })
                            .listRowBackground(Color.clear)
                            .listRowSeparator(.hidden)
                            .listRowInsets(EdgeInsets(top: 3, leading: 0, bottom: 3, trailing: 0))
                    }
                    .onMove { model.move(from: $0, to: $1) }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .frame(maxHeight: .infinity)
                .overlay {
                    if model.items.isEmpty {
                        Text("No files yet").font(.system(size: 11)).foregroundStyle(Theme.sky.opacity(0.7))
                    }
                }
                Text("Drag rows to reorder.").font(.system(size: 11)).foregroundStyle(Theme.sky.opacity(0.8))
            }

            VStack(alignment: .leading, spacing: 10) {
                SectionHeader(number: 2, title: "Page size · all files")
                SegmentedBar(options: PageSize.allCases.map { ($0, $0.rawValue) },
                             selection: Binding(get: { model.commonSize ?? .original },
                                                set: { model.setSizeForAll($0) }))
                if model.commonSize == nil && !model.items.isEmpty {
                    Text("Mixed: set per file").font(.system(size: 11)).foregroundStyle(Theme.sky.opacity(0.8))
                }
            }

            VStack(alignment: .leading, spacing: 10) {
                SectionHeader(number: 3, title: "Orientation")
                SegmentedBar(options: PageOrientation.allCases.map { ($0, $0.rawValue) }, selection: $model.orientation)
                SectionHeader(number: 4, title: "Margin")
                SegmentedBar(options: PageMargin.allCases.map { ($0, $0.rawValue) }, selection: $model.margin)
                Text("Orientation and margin apply to A4/Letter pages. Pages are scaled to fit and centered.")
                    .font(.system(size: 11)).foregroundStyle(Theme.sky.opacity(0.8))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .disabled(model.items.allSatisfy { $0.size == .original })
            .opacity(model.items.allSatisfy { $0.size == .original } ? 0.45 : 1)

            if let err = model.error {
                Text(err).font(.system(size: 11)).foregroundStyle(Color(hex: 0xFF6B6B))
            }
        }
        .padding(18)
        .frame(width: 360)
    }

    // MARK: Footer

    private var footer: some View {
        HStack {
            if model.isMerging {
                ProgressLine(active: true).frame(width: 120)
                Text("MERGING…").font(Theme.mono(9)).foregroundStyle(Theme.sky)
            } else if let saved = model.saved {
                Rectangle().fill(Color(hex: 0x3DDC97)).frame(width: 6, height: 6)
                Text("SAVED \(saved.url.lastPathComponent) · \(ExportSheet.format(bytes: saved.bytes))")
                    .font(Theme.mono(9)).foregroundStyle(Theme.sky).lineLimit(1)
                Button("SHOW IN FINDER") { NSWorkspace.shared.activateFileViewerSelecting([saved.url]) }
                    .buttonStyle(.plain).font(Theme.mono(9)).foregroundStyle(Theme.accent)
            } else {
                Text("PREVIEW SHOWS PAGES AT TRUE RELATIVE SIZE").font(Theme.mono(9)).foregroundStyle(Theme.sky)
            }
            Spacer()
            Button(model.saved == nil ? "CANCEL" : "DONE") { dismiss() }
                .buttonStyle(OutlineButtonStyle())
                .keyboardShortcut(.cancelAction)
            Button("MERGE & SAVE…") { model.mergeAndSave() }
                .buttonStyle(PrimaryButtonStyle())
                .keyboardShortcut(.defaultAction)
                .disabled(model.items.isEmpty || model.isMerging || model.loading > 0)
        }
        .padding(.horizontal, 20)
        .frame(height: 56)
    }
}

private struct PreviewCard: View {
    let page: PreviewPage
    let scale: CGFloat

    var body: some View {
        VStack(spacing: 8) {
            ZStack {
                if let image = page.image {
                    Image(decorative: image, scale: 2).resizable()
                } else {
                    Color.white
                }
            }
            .frame(width: page.size.width * scale, height: page.size.height * scale)
            .shadow(color: .black.opacity(0.35), radius: 6, y: 2)
            .frame(width: MergeModel.previewMaxSide, height: MergeModel.previewMaxSide, alignment: .bottom)

            HStack(spacing: 6) {
                Text(String(format: "%02d", page.id + 1)).font(Theme.mono(9, .bold)).foregroundStyle(Theme.accent)
                Text(page.label).font(.system(size: 10)).foregroundStyle(Theme.paper).lineLimit(1).truncationMode(.middle)
            }
            Text(verbatim: Self.describe(page.size)).font(Theme.mono(8)).foregroundStyle(Theme.sky)
        }
        .frame(width: MergeModel.previewMaxSide + 10)
    }

    /// "A4 · PORTRAIT" for standard sizes, otherwise millimeters.
    static func describe(_ size: CGSize) -> String {
        let portrait = CGSize(width: min(size.width, size.height), height: max(size.width, size.height))
        let orient = size.width > size.height ? "LANDSCAPE" : "PORTRAIT"
        for s in [PageSize.a4, .letter] {
            if let p = s.points, abs(p.width - portrait.width) < 2, abs(p.height - portrait.height) < 2 {
                return "\(s.rawValue.uppercased()) · \(orient)"
            }
        }
        let mm = { (pt: CGFloat) in Int((pt / 72 * 25.4).rounded()) }
        return "\(mm(size.width)) × \(mm(size.height)) MM"
    }
}

private struct MergeRow: View {
    let item: MergeItem
    let index: Int
    let rotate: () -> Void
    let setSize: (PageSize) -> Void
    let remove: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Text(String(format: "%02d", index)).font(Theme.mono(10, .bold)).foregroundStyle(Theme.accent)
            VStack(alignment: .leading, spacing: 3) {
                Text(item.url.lastPathComponent).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                    .truncationMode(.middle)
                Text(verbatim: "\(item.isPDF ? "PDF" : "IMAGE") · \(item.pages.count) "
                    + "\(item.pages.count == 1 ? "PAGE" : "PAGES") · " + ExportSheet.format(bytes: item.bytes))
                    .font(Theme.mono(9)).foregroundStyle(Theme.sky)
            }
            Spacer(minLength: 4)
            Menu {
                ForEach(PageSize.allCases) { s in
                    Button { setSize(s) } label: {
                        if s == item.size { Label(s.rawValue, systemImage: "checkmark") } else { Text(s.rawValue) }
                    }
                }
            } label: {
                Text(item.size.rawValue.uppercased()).font(Theme.mono(9, .bold))
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .padding(.horizontal, 6).frame(height: 22)
            .overlay(Rectangle().strokeBorder(item.size == .original ? Theme.line : Theme.accent))
            .help("Page size for this file")
            iconButton("rotate.right", help: "Rotate 90°", action: rotate)
            iconButton("xmark", help: "Remove", action: remove)
        }
        .padding(8)
        .background(Theme.ink)
        .overlay(Rectangle().strokeBorder(Theme.line))
    }

    private func iconButton(_ name: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: name).font(.system(size: 11, weight: .bold))
                .frame(width: 22, height: 22)
                .overlay(Rectangle().strokeBorder(Theme.line))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(Theme.sky)
        .help(help)
    }
}
