import AppKit
import PDFKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Interactive PDF view

/// PDFView where signature stamps can be dragged, resized from any corner (aspect locked) and deleted.
final class SignPDFView: PDFView {
    var onSelectionChange: ((SignatureAnnotation?) -> Void)?
    private(set) var selected: SignatureAnnotation? {
        didSet {
            overlay.needsDisplay = true
            onSelectionChange?(selected)
        }
    }

    private enum Drag { case move(start: CGPoint, original: CGRect), resize(anchor: CGPoint, aspect: CGFloat) }
    private var drag: Drag?
    private lazy var overlay = SignatureOverlay(pdfView: self)
    private var observers: [NSObjectProtocol] = []
    private var scrollHooked = false

    override var acceptsFirstResponder: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        overlay.frame = bounds
        overlay.autoresizingMask = [.width, .height]
        addSubview(overlay)
        // Repaint the overlay whenever the visible area moves or zooms.
        let nc = NotificationCenter.default
        for name in [Notification.Name.PDFViewScaleChanged, .PDFViewPageChanged, .PDFViewDocumentChanged,
                     .PDFViewDisplayModeChanged] {
            observers.append(nc.addObserver(forName: name, object: self, queue: .main) { [weak self] _ in
                self?.overlay.needsDisplay = true
            })
        }
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    deinit { observers.forEach(NotificationCenter.default.removeObserver) }

    override func layout() {
        super.layout()
        // The scroll view is created lazily; hook its scrolling once it exists, and keep the overlay on top.
        if !scrollHooked, let clip = documentView?.enclosingScrollView?.contentView {
            scrollHooked = true
            clip.postsBoundsChangedNotifications = true
            observers.append(NotificationCenter.default.addObserver(
                forName: NSView.boundsDidChangeNotification, object: clip, queue: .main) { [weak self] _ in
                    self?.overlay.needsDisplay = true
                })
        }
        if subviews.last !== overlay { addSubview(overlay, positioned: .above, relativeTo: nil) }
        overlay.needsDisplay = true
    }

    /// Signatures on pages that are at least partly visible, with their rects in this view's coordinates.
    fileprivate func visibleSignatures() -> [(SignatureAnnotation, CGRect)] {
        visiblePages.flatMap { page in
            page.annotations.compactMap { $0 as? SignatureAnnotation }.map { ($0, convert($0.bounds, from: page)) }
        }
    }

    fileprivate var selectedAnnotation: SignatureAnnotation? { selected }

    func select(_ a: SignatureAnnotation?) { selected = a }

    /// Adds a signature centered in the visible part of the current page, 30% of the page width.
    func addSignature(_ image: CGImage) {
        guard let page = currentPage else { return }
        let box = page.bounds(for: .cropBox)
        let upright = page.rotation % 180 == 0
        let aspect = CGFloat(image.width) / CGFloat(max(1, image.height))
        let pageWidth = upright ? box.width : box.height
        var size = CGSize(width: pageWidth * 0.3, height: pageWidth * 0.3 / aspect)
        if !upright { size = CGSize(width: size.height, height: size.width) }

        let visibleCenter = CGPoint(x: bounds.midX, y: bounds.midY)
        var c = convert(visibleCenter, to: page)
        if !box.contains(c) { c = CGPoint(x: box.midX, y: box.midY) }
        let rect = clamp(CGRect(x: c.x - size.width / 2, y: c.y - size.height / 2,
                                width: size.width, height: size.height), to: box)

        let a = SignatureAnnotation(bounds: rect, forType: .stamp, withProperties: nil)
        a.image = image
        page.addAnnotation(a)
        selected = a
        window?.makeFirstResponder(self)
    }

    func deleteSelected() {
        guard let a = selected, let page = a.page else { return }
        selected = nil
        page.removeAnnotation(a)
    }

    /// Copies the selected signature to the same relative position on every other page.
    func applySelectedToAllPages() {
        guard let a = selected, let image = a.image, let src = a.page, let doc = document else { return }
        let sb = src.bounds(for: .cropBox)
        let rel = CGRect(x: (a.bounds.minX - sb.minX) / sb.width, y: (a.bounds.minY - sb.minY) / sb.height,
                         width: a.bounds.width / sb.width, height: a.bounds.height / sb.height)
        for i in 0..<doc.pageCount {
            guard let page = doc.page(at: i), page != src else { continue }
            let b = page.bounds(for: .cropBox)
            // Keep the signature's physical size; position follows the relative location.
            let size = a.bounds.size
            let rect = clamp(CGRect(x: b.minX + rel.minX * b.width, y: b.minY + rel.minY * b.height,
                                    width: size.width, height: size.height), to: b)
            let copy = SignatureAnnotation(bounds: rect, forType: .stamp, withProperties: nil)
            copy.image = image
            page.addAnnotation(copy)
        }
        overlay.needsDisplay = true
    }

    /// Every signature currently on the document.
    func placements() -> [Placement] {
        guard let doc = document else { return [] }
        return (0..<doc.pageCount).flatMap { i -> [Placement] in
            guard let page = doc.page(at: i) else { return [] }
            return page.annotations.compactMap { $0 as? SignatureAnnotation }.compactMap { a in
                a.image.map { Placement(pageIndex: i, rect: a.bounds, image: $0) }
            }
        }
    }

    // MARK: Mouse

    override func mouseDown(with event: NSEvent) {
        let viewPt = convert(event.locationInWindow, from: nil)
        guard let page = page(for: viewPt, nearest: false) else { selected = nil; super.mouseDown(with: event); return }
        let p = convert(viewPt, to: page)
        let tol = 8 / max(scaleFactor, 0.01)

        let hit = page.annotations.reversed().compactMap { $0 as? SignatureAnnotation }
            .first { $0.bounds.insetBy(dx: -tol, dy: -tol).contains(p) }
        guard let a = hit else {
            selected = nil
            super.mouseDown(with: event)
            return
        }
        selected = a
        window?.makeFirstResponder(self)

        let r = a.bounds
        let corners = [CGPoint(x: r.minX, y: r.minY), CGPoint(x: r.maxX, y: r.minY),
                       CGPoint(x: r.minX, y: r.maxY), CGPoint(x: r.maxX, y: r.maxY)]
        if let c = corners.first(where: { hypot($0.x - p.x, $0.y - p.y) <= tol * 1.5 }) {
            let anchor = CGPoint(x: c.x == r.minX ? r.maxX : r.minX, y: c.y == r.minY ? r.maxY : r.minY)
            drag = .resize(anchor: anchor, aspect: r.width / max(r.height, 0.01))
        } else {
            drag = .move(start: p, original: r)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let drag, let a = selected, let page = a.page else { super.mouseDragged(with: event); return }
        let p = convert(convert(event.locationInWindow, from: nil), to: page)
        let box = page.bounds(for: .cropBox)
        switch drag {
        case let .move(start, original):
            a.bounds = clamp(original.offsetBy(dx: p.x - start.x, dy: p.y - start.y), to: box)
        case let .resize(anchor, aspect):
            // Larger of the two drag axes drives the size; aspect stays locked.
            var w = abs(p.x - anchor.x), h = abs(p.y - anchor.y)
            if w / aspect > h { h = w / aspect } else { w = h * aspect }
            let minW: CGFloat = 12
            if w < minW { w = minW; h = w / aspect }
            let x = p.x < anchor.x ? anchor.x - w : anchor.x
            let y = p.y < anchor.y ? anchor.y - h : anchor.y
            let rect = CGRect(x: x, y: y, width: w, height: h)
            if box.contains(rect) { a.bounds = rect }
        }
        overlay.needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        if drag == nil { super.mouseUp(with: event) }
        drag = nil
    }

    override func keyDown(with event: NSEvent) {
        if selected != nil, event.keyCode == 51 || event.keyCode == 117 { // delete, forward delete
            deleteSelected()
        } else {
            super.keyDown(with: event)
        }
    }

    private func clamp(_ r: CGRect, to box: CGRect) -> CGRect {
        var r = r
        r.size.width = min(r.width, box.width); r.size.height = min(r.height, box.height)
        r.origin.x = min(max(r.minX, box.minX), box.maxX - r.width)
        r.origin.y = min(max(r.minY, box.minY), box.maxY - r.height)
        return r
    }
}

/// Paints signatures above the PDF at the screen's full resolution (sharp at any zoom, Retina-aware),
/// plus the selection frame and corner handles at a constant on-screen size. Clicks pass through.
final class SignatureOverlay: NSView {
    private weak var pdfView: SignPDFView?

    init(pdfView: SignPDFView) {
        self.pdfView = pdfView
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        guard let pdfView, let ctx = NSGraphicsContext.current?.cgContext else { return }
        // Don't paint over the scroll bars.
        if let clip = pdfView.documentView?.enclosingScrollView?.contentView {
            ctx.clip(to: convert(clip.bounds, from: clip))
        }
        ctx.interpolationQuality = .high
        let accent = CGColor(srgbRed: 0.18, green: 0.42, blue: 1, alpha: 1)
        for (annotation, viewRect) in pdfView.visibleSignatures() {
            let r = convert(viewRect, from: pdfView)
            guard r.intersects(dirtyRect), let image = annotation.image else { continue }
            // The view rect is already the upright, on-screen rect (page rotation applied).
            ctx.draw(image, in: r)
            guard annotation === pdfView.selectedAnnotation else { continue }
            ctx.saveGState()
            ctx.setStrokeColor(accent)
            ctx.setLineWidth(1)
            ctx.setLineDash(phase: 0, lengths: [4, 3])
            ctx.stroke(r.insetBy(dx: 0.5, dy: 0.5))
            ctx.setLineDash(phase: 0, lengths: [])
            let s: CGFloat = 8
            for c in [CGPoint(x: r.minX, y: r.minY), CGPoint(x: r.maxX, y: r.minY),
                      CGPoint(x: r.minX, y: r.maxY), CGPoint(x: r.maxX, y: r.maxY)] {
                let h = CGRect(x: c.x - s / 2, y: c.y - s / 2, width: s, height: s)
                ctx.setFillColor(.white); ctx.fill(h)
                ctx.setStrokeColor(accent); ctx.stroke(h.insetBy(dx: 0.5, dy: 0.5))
            }
            ctx.restoreGState()
        }
    }
}

struct SignPDFViewRepresentable: NSViewRepresentable {
    @ObservedObject var model: SignModel

    func makeNSView(context: Context) -> SignPDFView {
        let v = SignPDFView()
        v.autoScales = true
        v.displayMode = .singlePageContinuous
        v.displaysPageBreaks = true
        v.backgroundColor = NSColor(Theme.ink)
        v.onSelectionChange = { [weak model] a in model?.hasSelection = a != nil }
        model.pdfView = v
        v.document = model.document
        NotificationCenter.default.addObserver(forName: .PDFViewPageChanged, object: v, queue: .main) { [weak model, weak v] _ in
            guard let v, let page = v.currentPage, let doc = v.document else { return }
            MainActor.assumeIsolated { model?.currentPage = doc.index(for: page) }
        }
        return v
    }

    func updateNSView(_ v: SignPDFView, context: Context) {
        if v.document !== model.document { v.document = model.document }
    }
}

// MARK: - Model

@MainActor
final class SignModel: ObservableObject {
    @Published var url: URL?
    @Published var document: PDFDocument?
    @Published var signatures: [Signature] = SignatureLibrary.all()
    @Published var removePaper = true
    @Published var flatten = true
    @Published var hasSelection = false
    @Published var currentPage = 0
    @Published var isSaving = false
    @Published var error: String?
    @Published var saved: (url: URL, bytes: Int)?
    weak var pdfView: SignPDFView?
    private var original: Data?

    var pageCount: Int { document?.pageCount ?? 0 }

    func choosePDF() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.pdf]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        open(url)
    }

    func open(_ url: URL) {
        error = nil; saved = nil
        guard let data = try? Data(contentsOf: url), let doc = PDFDocument(data: data) else {
            error = "Could not read \(url.lastPathComponent)."; return
        }
        guard !doc.isLocked else { error = "\(url.lastPathComponent) is password-protected. Unlock it first."; return }
        original = data
        self.url = url
        currentPage = 0
        hasSelection = false
        document = doc
    }

    func importSignature() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.message = "Choose a signature image (PNG with transparency, or a photo/scan of ink on white paper)"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        importSignature(url)
    }

    func importSignature(_ url: URL) {
        error = nil
        let removePaper = removePaper
        Task {
            do {
                let sig = try await Task.detached(priority: .userInitiated) {
                    try SignatureLibrary.importImage(url, removePaper: removePaper)
                }.value
                signatures.insert(sig, at: 0)
                if document != nil { place(sig) }
            } catch {
                self.error = "Could not import \(url.lastPathComponent): \(error.localizedDescription)"
            }
        }
    }

    func deleteSignature(_ sig: Signature) {
        SignatureLibrary.delete(sig)
        signatures.removeAll { $0.id == sig.id }
    }

    func place(_ sig: Signature) {
        saved = nil
        pdfView?.addSignature(sig.image)
    }

    func deleteSelected() { pdfView?.deleteSelected() }
    func applyToAllPages() { saved = nil; pdfView?.applySelectedToAllPages() }

    func save() {
        guard let url, let original, let view = pdfView else { return }
        let placements = view.placements()
        guard !placements.isEmpty else { error = "Add a signature first."; return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.pdf]
        panel.directoryURL = url.deletingLastPathComponent()
        panel.nameFieldStringValue = url.deletingPathExtension().lastPathComponent + "-signed.pdf"
        guard panel.runModal() == .OK, let dest = panel.url else { return }
        let flatten = flatten
        isSaving = true
        error = nil
        Task {
            do {
                // PDFKit isn't thread-safe for one document; this works on a fresh copy of the original bytes.
                let data = try await Task.detached(priority: .userInitiated) {
                    try PDFSigner.sign(original, placements: placements, flatten: flatten)
                }.value
                try data.write(to: dest, options: .atomic)
                saved = (dest, data.count)
            } catch {
                self.error = error.localizedDescription
            }
            isSaving = false
        }
    }
}

// MARK: - Sheet

struct SignSheet: View {
    @StateObject private var model = SignModel()
    @Environment(\.dismiss) private var dismiss
    @State private var isDropTargeted = false

    var body: some View {
        VStack(spacing: 0) {
            header
            Rectangle().fill(Theme.line).frame(height: 1)
            HStack(spacing: 0) {
                library
                Rectangle().fill(Theme.line).frame(width: 1)
                canvas
            }
            Rectangle().fill(Theme.line).frame(height: 1)
            footer
        }
        .frame(width: 1100, height: 760)
        .background(Theme.panel)
        .overlay(Rectangle().strokeBorder(Theme.accent, lineWidth: isDropTargeted ? 2 : 0))
        .foregroundStyle(Theme.paper)
        .preferredColorScheme(.dark)
        .dropDestination(for: URL.self) { urls, _ in
            for u in urls {
                if PDFMerger.isPDF(u) { model.open(u) } else { model.importSignature(u) }
            }
            return true
        } isTargeted: { isDropTargeted = $0 }
    }

    private var header: some View {
        HStack(spacing: 10) {
            LogoMark()
            Text("SIGN PDF").font(.system(size: 14, weight: .black)).tracking(3)
            if let url = model.url {
                Text(url.lastPathComponent).font(Theme.mono(11)).foregroundStyle(Theme.sky).lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()
            if model.pageCount > 0 {
                Text(verbatim: "PAGE \(model.currentPage + 1) / \(model.pageCount)")
                    .font(Theme.mono(10)).foregroundStyle(Theme.sky)
            }
            Button("OPEN PDF…") { model.choosePDF() }.buttonStyle(OutlineButtonStyle())
        }
        .padding(.horizontal, 20)
        .frame(height: 52)
    }

    // MARK: Library

    private var library: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                SectionHeader(number: 1, title: "Signatures")
                Button("IMPORT…") { model.importSignature() }.buttonStyle(OutlineButtonStyle())
            }
            Toggle(isOn: $model.removePaper) {
                Text("Remove paper background on import").font(.system(size: 11))
            }
            .toggleStyle(.checkbox)
            .help("For photos or scans of a signature on white paper. Transparent PNGs are kept as-is.")

            ScrollView {
                VStack(spacing: 8) {
                    ForEach(model.signatures) { sig in
                        SignatureTile(signature: sig, enabled: model.document != nil,
                                      place: { model.place(sig) },
                                      delete: { withAnimation(Theme.Motion.quick) { model.deleteSignature(sig) } })
                    }
                }
            }
            .frame(maxHeight: .infinity)
            .overlay {
                if model.signatures.isEmpty {
                    Text("Import a signature image\n(PNG, JPG, HEIC…)").multilineTextAlignment(.center)
                        .font(.system(size: 11)).foregroundStyle(Theme.sky.opacity(0.7))
                }
            }
            Text("Click a signature to place it on the current page.")
                .font(.system(size: 11)).foregroundStyle(Theme.sky.opacity(0.8))
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 10) {
                SectionHeader(number: 2, title: "Selected")
                HStack(spacing: 8) {
                    Button("ALL PAGES") { model.applyToAllPages() }.buttonStyle(OutlineButtonStyle())
                        .help("Copy to the same spot on every page (e.g. initials)")
                    Button("DELETE") { model.deleteSelected() }.buttonStyle(OutlineButtonStyle())
                        .help("Delete (⌫)")
                }
                .disabled(!model.hasSelection)
                .opacity(model.hasSelection ? 1 : 0.45)
                Text("Drag to move. Drag a corner to resize.")
                    .font(.system(size: 11)).foregroundStyle(Theme.sky.opacity(0.8))
            }

            VStack(alignment: .leading, spacing: 8) {
                SectionHeader(number: 3, title: "Save mode")
                SegmentedBar(options: [(true, "Flatten"), (false, "Editable")], selection: $model.flatten)
                Text(model.flatten
                     ? "Signature becomes part of the page and can't be moved or removed. Form fields are flattened too."
                     : "Signature is added as a stamp annotation that can still be moved or deleted in other PDF apps.")
                    .font(.system(size: 11)).foregroundStyle(Theme.sky.opacity(0.8))
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let err = model.error {
                Text(err).font(.system(size: 11)).foregroundStyle(Color(hex: 0xFF6B6B))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(18)
        .frame(width: 300)
    }

    // MARK: Canvas

    @ViewBuilder
    private var canvas: some View {
        if model.document != nil {
            SignPDFViewRepresentable(model: model)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            Button { model.choosePDF() } label: {
                VStack(spacing: 10) {
                    Image(systemName: "signature").font(.system(size: 30, weight: .semibold)).foregroundStyle(Theme.sky)
                    Text("DROP A PDF HERE").font(Theme.mono(11, .bold)).tracking(1)
                    Text("or click to choose one · drop signature images on the left")
                        .font(.system(size: 11)).foregroundStyle(Theme.sky)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay(Rectangle().strokeBorder(Theme.line, style: StrokeStyle(lineWidth: 1, dash: [4, 4])))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(40)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Theme.ink)
        }
    }

    // MARK: Footer

    private var footer: some View {
        HStack {
            if model.isSaving {
                ProgressLine(active: true).frame(width: 120)
                Text("SAVING…").font(Theme.mono(9)).foregroundStyle(Theme.sky)
            } else if let saved = model.saved {
                Rectangle().fill(Color(hex: 0x3DDC97)).frame(width: 6, height: 6)
                Text("SAVED \(saved.url.lastPathComponent) · \(ExportSheet.format(bytes: saved.bytes))")
                    .font(Theme.mono(9)).foregroundStyle(Theme.sky).lineLimit(1)
                Button("SHOW IN FINDER") { NSWorkspace.shared.activateFileViewerSelecting([saved.url]) }
                    .buttonStyle(.plain).font(Theme.mono(9)).foregroundStyle(Theme.accent)
            } else {
                Text("ORIGINAL PAGES STAY VECTOR · TEXT REMAINS SELECTABLE")
                    .font(Theme.mono(9)).foregroundStyle(Theme.sky)
            }
            Spacer()
            Button(model.saved == nil ? "CANCEL" : "DONE") { dismiss() }
                .buttonStyle(OutlineButtonStyle())
                .keyboardShortcut(.cancelAction)
            Button("SAVE SIGNED PDF…") { model.save() }
                .buttonStyle(PrimaryButtonStyle())
                .keyboardShortcut("s")
                .disabled(model.document == nil || model.isSaving)
        }
        .padding(.horizontal, 20)
        .frame(height: 56)
    }
}

private struct SignatureTile: View {
    let signature: Signature
    let enabled: Bool
    let place: () -> Void
    let delete: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: place) {
            Image(decorative: signature.image, scale: 1).resizable().interpolation(.high).antialiased(true)
                .aspectRatio(contentMode: .fit)
                .padding(10)
                .frame(maxWidth: .infinity).frame(height: 76)
                .background(Color.white)
                .overlay(Rectangle().strokeBorder(hovering && enabled ? Theme.accent : Theme.line,
                                                  lineWidth: hovering && enabled ? 2 : 1))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .help(enabled ? "Place on current page" : "Open a PDF first")
        .overlay(alignment: .topTrailing) {
            if hovering {
                Button(action: delete) {
                    Image(systemName: "xmark").font(.system(size: 9, weight: .bold))
                        .frame(width: 18, height: 18).background(Theme.panel).foregroundStyle(Theme.sky)
                }
                .buttonStyle(.plain).padding(4).help("Remove from library")
            }
        }
        .onHover { h in withAnimation(Theme.Motion.quick) { hovering = h } }
    }
}
