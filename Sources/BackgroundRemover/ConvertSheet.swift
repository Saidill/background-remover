import AppKit
import PDFKit
import SwiftUI
import UniformTypeIdentifiers

enum ConvertResolution: Double, CaseIterable, Identifiable {
    case screen = 72, standard = 150, print = 300
    var id: Double { rawValue }
    var label: String { "\(Int(rawValue)) DPI" }
}

enum ConvertQuality: Double, CaseIterable, Identifiable {
    case high = 0.92, standard = 0.82, low = 0.6
    var id: Double { rawValue }
    var label: String {
        switch self {
        case .high: return "High"
        case .standard: return "Standard"
        case .low: return "Low"
        }
    }
}

/// Parses "1-3, 5, 8-" (1-based, inclusive) into 0-based page indices. Empty means all pages.
func parsePageRange(_ text: String, pageCount: Int) -> [Int]? {
    let trimmed = text.trimmingCharacters(in: .whitespaces)
    if trimmed.isEmpty || trimmed.lowercased() == "all" { return Array(0..<pageCount) }
    var out: [Int] = []
    for part in trimmed.split(separator: ",") {
        let bits = part.split(separator: "-", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard bits.count <= 2 else { return nil }
        let lo = bits[0].isEmpty ? 1 : Int(bits[0])
        let hi = bits.count == 2 ? (bits[1].isEmpty ? pageCount : Int(bits[1]).map { min($0, pageCount) }) : lo
        guard let lo, let hi, lo >= 1, lo <= pageCount, lo <= hi else { return nil }
        for p in lo...hi where !out.contains(p - 1) { out.append(p - 1) }
    }
    return out.isEmpty ? nil : out
}

@MainActor
final class ConvertModel: ObservableObject {
    @Published var url: URL?
    @Published var document: PDFDocument?
    @Published var thumbnails: [CGImage] = []
    @Published var format: ConvertFormat = .jpg { didSet { saved = nil } }
    @Published var resolution: ConvertResolution = .standard { didSet { saved = nil } }
    @Published var quality: ConvertQuality = .standard { didSet { saved = nil } }
    @Published var pageRange = "" { didSet { saved = nil } }
    @Published var ocr = true
    @Published var progress: (done: Int, total: Int)?
    @Published var error: String?
    @Published var saved: (urls: [URL], bytes: Int)?

    var pageCount: Int { document?.pageCount ?? 0 }
    var selectedPages: [Int]? { parsePageRange(pageRange, pageCount: pageCount) }
    var bytes: Int { url.flatMap { try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize } ?? 0 }

    func choose() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.pdf]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        open(url)
    }

    func open(_ url: URL) {
        error = nil; saved = nil
        do {
            let doc = try PDFConverter.open(url)
            self.url = url
            document = doc
            pageRange = ""
            loadThumbnails(url)
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func loadThumbnails(_ url: URL) {
        thumbnails = []
        Task {
            let images = await Task.detached(priority: .userInitiated) { () -> [CGImage] in
                guard let doc = PDFDocument(url: url) else { return [] }
                return (0..<min(doc.pageCount, 60)).compactMap { i in
                    let size = PDFConverter.pageSize(doc, page: i)
                    let dpi = 72 * 260 / max(size.width, size.height, 1) // ~260 px on the long side
                    return PDFConverter.render(doc, page: i, dpi: dpi)
                }
            }.value
            if self.url == url { thumbnails = images }
        }
    }

    func convert() {
        guard let url, let pages = selectedPages else { return }
        let format = format
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: format.fileExtension) ?? .data]
        panel.directoryURL = url.deletingLastPathComponent()
        panel.nameFieldStringValue = url.deletingPathExtension().lastPathComponent + "." + format.fileExtension
        if format.isImage && pages.count > 1 {
            panel.message = "One file per page: the page number is added to the name (e.g. name-01.\(format.fileExtension))."
        }
        guard panel.runModal() == .OK, let dest = panel.url else { return }

        let options = PDFConverter.Options(dpi: resolution.rawValue, quality: quality.rawValue, ocr: ocr)
        error = nil
        saved = nil
        progress = (0, pages.count)
        Task {
            do {
                let outputs = try await Task.detached(priority: .userInitiated) { () throws -> [PDFConverter.Output] in
                    // Fresh document per conversion: PDFKit documents aren't safe to share across threads.
                    let doc = try PDFConverter.open(url)
                    return try PDFConverter.convert(doc, to: format, options: options, pages: pages) { done, total in
                        Task { @MainActor in self.progress = (done, total) }
                    }
                }.value
                let base = dest.deletingPathExtension()
                var written: [URL] = []
                for out in outputs {
                    let target = out.suffix.map {
                        base.deletingLastPathComponent()
                            .appendingPathComponent("\(base.lastPathComponent)-\($0)")
                            .appendingPathExtension(format.fileExtension)
                    } ?? dest
                    try out.data.write(to: target, options: .atomic)
                    written.append(target)
                }
                saved = (written, outputs.reduce(0) { $0 + $1.data.count })
            } catch {
                self.error = error.localizedDescription
            }
            progress = nil
        }
    }
}

struct ConvertSheet: View {
    @StateObject private var model = ConvertModel()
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
            guard let u = urls.first(where: PDFMerger.isPDF) else { return false }
            model.open(u)
            return true
        } isTargeted: { isDropTargeted = $0 }
    }

    private var header: some View {
        HStack(spacing: 10) {
            LogoMark()
            Text("CONVERT PDF").font(.system(size: 14, weight: .black)).tracking(3)
            if let url = model.url {
                Text(url.lastPathComponent).font(Theme.mono(11)).foregroundStyle(Theme.sky).lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()
            if model.document != nil {
                Text(verbatim: "\(model.pageCount) PAGES · \(ExportSheet.format(bytes: model.bytes))")
                    .font(Theme.mono(10)).foregroundStyle(Theme.sky)
            }
            Button("OPEN PDF…") { model.choose() }.buttonStyle(OutlineButtonStyle())
        }
        .padding(.horizontal, 20)
        .frame(height: 52)
    }

    // MARK: Preview

    private var preview: some View {
        ZStack {
            Theme.ink
            if model.document == nil {
                Button { model.choose() } label: {
                    VStack(spacing: 10) {
                        Image(systemName: "doc.richtext").font(.system(size: 28, weight: .semibold))
                            .foregroundStyle(Theme.sky)
                        Text("DROP A PDF HERE").font(Theme.mono(11, .bold)).tracking(1)
                        Text("or click to choose one").font(.system(size: 11)).foregroundStyle(Theme.sky)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .overlay(Rectangle().strokeBorder(Theme.line, style: StrokeStyle(lineWidth: 1, dash: [4, 4])))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(40)
            } else {
                let selected = Set(model.selectedPages ?? [])
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 16)], spacing: 18) {
                        ForEach(Array(model.thumbnails.enumerated()), id: \.offset) { i, img in
                            VStack(spacing: 6) {
                                Image(decorative: img, scale: 2).resizable().aspectRatio(contentMode: .fit)
                                    .frame(width: 130, height: 130)
                                    .shadow(color: .black.opacity(0.35), radius: 5, y: 2)
                                    .opacity(selected.contains(i) ? 1 : 0.3)
                                Text(String(format: "%02d", i + 1)).font(Theme.mono(9, .bold))
                                    .foregroundStyle(selected.contains(i) ? Theme.accent : Theme.sky.opacity(0.5))
                            }
                        }
                    }
                    .padding(20)
                    if model.pageCount > model.thumbnails.count && !model.thumbnails.isEmpty {
                        Text("+ \(model.pageCount - model.thumbnails.count) more pages")
                            .font(Theme.mono(10)).foregroundStyle(Theme.sky).padding(.bottom, 20)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: Sidebar

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 10) {
                SectionHeader(number: 1, title: "Convert to")
                SegmentedBar(options: [ConvertFormat.jpg, .png, .tiff, .heic].map { ($0, $0.rawValue) },
                             selection: $model.format)
                SegmentedBar(options: [ConvertFormat.wordLayout, .wordText, .rtf, .txt].map { ($0, $0.rawValue) },
                             selection: $model.format)
                Text(model.format.note).font(.system(size: 11)).foregroundStyle(Theme.sky.opacity(0.8))
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(alignment: .leading, spacing: 10) {
                SectionHeader(number: 2, title: "Pages")
                TextField("All pages  (e.g. 1-3, 5)", text: $model.pageRange)
                    .textFieldStyle(.plain).font(Theme.mono(11))
                    .padding(.horizontal, 8).frame(height: 28)
                    .background(Theme.raised)
                    .overlay(Rectangle().strokeBorder(model.selectedPages == nil ? Color(hex: 0xFF6B6B) : Theme.line))
                if model.document != nil {
                    Text(model.selectedPages.map { "\($0.count) of \(model.pageCount) pages" } ?? "Invalid range")
                        .font(.system(size: 11)).foregroundStyle(Theme.sky.opacity(0.8))
                }
            }

            if model.format.usesDPI {
                VStack(alignment: .leading, spacing: 10) {
                    SectionHeader(number: 3, title: "Resolution")
                    SegmentedBar(options: ConvertResolution.allCases.map { ($0, $0.label) }, selection: $model.resolution)
                    if model.format.isLossy {
                        SectionHeader(number: 4, title: "Quality")
                        SegmentedBar(options: ConvertQuality.allCases.map { ($0, $0.label) }, selection: $model.quality)
                    }
                    Text("150 DPI suits screens and email; 300 DPI is print quality (about 4× larger).")
                        .font(.system(size: 11)).foregroundStyle(Theme.sky.opacity(0.8))
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    SectionHeader(number: 3, title: "Scanned pages")
                    Toggle(isOn: $model.ocr) {
                        Text("Read text from scanned pages (OCR)").font(.system(size: 11))
                    }
                    .toggleStyle(.checkbox)
                    Text("Runs on-device with Apple Vision; only used for pages without a text layer.")
                        .font(.system(size: 11)).foregroundStyle(Theme.sky.opacity(0.8))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Spacer()
            if let err = model.error {
                Text(err).font(.system(size: 11)).foregroundStyle(Color(hex: 0xFF6B6B))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(18)
        .frame(width: 380)
        .animation(Theme.Motion.standard, value: model.format)
    }

    // MARK: Footer

    private var footer: some View {
        HStack {
            if let p = model.progress {
                ProgressLine(active: true).frame(width: 120)
                Text(verbatim: "CONVERTING PAGE \(min(p.done + 1, p.total)) / \(p.total)…")
                    .font(Theme.mono(9)).foregroundStyle(Theme.sky)
            } else if let saved = model.saved {
                Rectangle().fill(Color(hex: 0x3DDC97)).frame(width: 6, height: 6)
                Text(saved.urls.count == 1
                     ? "SAVED \(saved.urls[0].lastPathComponent) · \(ExportSheet.format(bytes: saved.bytes))"
                     : "SAVED \(saved.urls.count) FILES · \(ExportSheet.format(bytes: saved.bytes))")
                    .font(Theme.mono(9)).foregroundStyle(Theme.sky).lineLimit(1)
                Button("SHOW IN FINDER") { NSWorkspace.shared.activateFileViewerSelecting(saved.urls) }
                    .buttonStyle(.plain).font(Theme.mono(9)).foregroundStyle(Theme.accent)
            } else {
                Text("EVERYTHING RUNS ON THIS MAC").font(Theme.mono(9)).foregroundStyle(Theme.sky)
            }
            Spacer()
            Button(model.saved == nil ? "CANCEL" : "DONE") { dismiss() }
                .buttonStyle(OutlineButtonStyle())
                .keyboardShortcut(.cancelAction)
            Button("CONVERT & SAVE…") { model.convert() }
                .buttonStyle(PrimaryButtonStyle())
                .keyboardShortcut(.defaultAction)
                .disabled(model.document == nil || model.selectedPages == nil || model.progress != nil)
        }
        .padding(.horizontal, 20)
        .frame(height: 56)
    }
}
