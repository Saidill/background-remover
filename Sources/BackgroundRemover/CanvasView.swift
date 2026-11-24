import SwiftUI

/// Mouse position, kept out of the main view tree: only the small views that show it
/// (ruler markers, loupe, status-bar readout) observe this, so hovering never re-renders the window.
@MainActor
final class PointerModel: ObservableObject {
    @Published var location: CGPoint?   // canvas coordinates
    @Published var pixel: CGPoint?      // upright image pixel coordinates
}

/// The drafting table: grid paper, pixel rulers, crop marks, before/after split, loupe and
/// (in the Watermark tool) a draggable watermark with snapping guides.
struct CanvasView: View {
    @ObservedObject var model: EditorModel
    let pointer: PointerModel
    let before: NSImage
    let pixelSize: CGSize // upright, full resolution
    let loupeEnabled: Bool

    @State private var split: CGFloat = 0.5
    @State private var dragOffset: CGSize?
    @State private var dragPosition: CGPoint? // live position while dragging; committed on release
    @State private var guides: (x: CGFloat?, y: CGFloat?) = (nil, nil)

    static let ruler: CGFloat = 22
    private var watermarkTool: Bool { model.tool == .watermark }
    private var showsSplit: Bool { !watermarkTool && model.afterImage != nil && model.effectiveMode != .keep }

    var body: some View {
        GeometryReader { geo in
            let fit = Self.fitRect(in: geo.size, pixelSize: pixelSize)
            ZStack(alignment: .topLeading) {
                BlueprintGrid()
                imageStack(fit: fit)
                CropMarks().stroke(Theme.sky, lineWidth: 1)
                    .frame(width: fit.width, height: fit.height)
                    .offset(x: fit.minX, y: fit.minY)
                RulerTicks(fit: fit, pixelSize: pixelSize).equatable()
                RulerCursor(pointer: pointer, fit: fit)
                if showsSplit { divider(fit: fit); tags(fit: fit) }
                if watermarkTool { watermarkChrome(fit: fit) }
                if loupeEnabled && dragPosition == nil {
                    LoupeView(model: model, pointer: pointer, fit: fit, container: geo.size,
                              split: showsSplit ? split : nil)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
            .clipped()
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { v in
                    track(v.location, fit: fit)
                    if watermarkTool { dragWatermark(v, fit: fit) }
                    else if showsSplit { split = min(1, max(0, (v.location.x - fit.minX) / fit.width)) }
                }
                .onEnded { _ in endDrag() })
            .onContinuousHover { phase in
                if case .active(let p) = phase { track(p, fit: fit) } else { pointer.location = nil; pointer.pixel = nil }
            }
        }
        .background(Theme.ink)
    }

    static func fitRect(in size: CGSize, pixelSize: CGSize) -> CGRect {
        let pad: CGFloat = 40
        let avail = CGRect(x: ruler + pad, y: ruler + pad,
                           width: max(1, size.width - ruler - pad * 2), height: max(1, size.height - ruler - pad * 2))
        let scale = min(avail.width / pixelSize.width, avail.height / pixelSize.height)
        let w = pixelSize.width * scale, h = pixelSize.height * scale
        return CGRect(x: avail.midX - w / 2, y: avail.midY - h / 2, width: w, height: h)
    }

    private func track(_ p: CGPoint, fit: CGRect) {
        pointer.location = p
        pointer.pixel = fit.contains(p)
            ? CGPoint(x: (p.x - fit.minX) / fit.width * pixelSize.width, y: (p.y - fit.minY) / fit.height * pixelSize.height)
            : nil
    }

    // MARK: Image layers

    private func imageStack(fit: CGRect) -> some View {
        ZStack(alignment: .topLeading) {
            if model.effectiveMode == .remove { Checkerboard().transition(.opacity) }
            if let after = model.afterImage {
                Image(nsImage: after).resizable().interpolation(.medium)
                    .id(model.afterVersion)
                    .transition(.opacity) // cross-dissolve between results
            } else {
                Image(nsImage: before).resizable().interpolation(.medium)
            }
            if let layer = model.watermarkLayer {
                Image(nsImage: layer).resizable().interpolation(.medium).allowsHitTesting(false)
            }
            if showsSplit {
                Image(nsImage: before).resizable().interpolation(.medium)
                    .mask(alignment: .leading) { Rectangle().frame(width: fit.width * split) }
            }
            if model.isAnalyzing { Theme.ink.opacity(0.45).transition(.opacity) }
        }
        .frame(width: fit.width, height: fit.height)
        .overlay(alignment: .topLeading) { stamp(fit: fit) }
        .clipped()
        .overlay(Rectangle().strokeBorder(Theme.line))
        .offset(x: fit.minX, y: fit.minY)
        .animation(Theme.Motion.standard, value: model.effectiveMode)
        .animation(Theme.Motion.standard, value: model.isAnalyzing)
    }

    /// Single-layout watermark: a pre-rendered stamp, positioned and rotated by SwiftUI.
    @ViewBuilder
    private func stamp(fit: CGRect) -> some View {
        if let st = model.watermarkStamp, model.watermark.layout == .single, model.watermark.isVisible {
            let scale = fit.width / pixelSize.width
            let pos = dragPosition ?? CGPoint(x: model.watermark.x, y: model.watermark.y)
            Image(nsImage: st.image).resizable().interpolation(.medium)
                .frame(width: st.size.width * scale, height: st.size.height * scale)
                .rotationEffect(.degrees(-model.watermark.rotation))
                .position(x: pos.x * fit.width, y: pos.y * fit.height)
                .allowsHitTesting(false)
        }
    }

    private func divider(fit: CGRect) -> some View {
        let x = fit.minX + fit.width * split
        return ZStack {
            Rectangle().fill(Theme.accent).frame(width: 1.5, height: fit.height + 24)
            Rectangle().fill(Theme.accent).frame(width: 22, height: 22)
                .overlay(Image(systemName: "arrow.left.and.right").font(.system(size: 10, weight: .bold)).foregroundStyle(.white))
        }
        .position(x: x, y: fit.midY)
        .allowsHitTesting(false)
        .transition(.opacity)
    }

    private func tags(fit: CGRect) -> some View {
        HStack {
            Tag(text: "BEFORE").opacity(split > 0.15 ? 1 : 0)
            Spacer()
            Tag(text: "AFTER").opacity(split < 0.85 ? 1 : 0)
        }
        .frame(width: fit.width)
        .offset(x: fit.minX, y: fit.maxY + 10)
        .allowsHitTesting(false)
    }

    // MARK: Watermark drag

    @ViewBuilder
    private func watermarkChrome(fit: CGRect) -> some View {
        let s = model.watermark
        if s.isVisible && s.layout == .single, let st = model.watermarkStamp {
            let scale = fit.width / pixelSize.width
            let pos = dragPosition ?? CGPoint(x: s.x, y: s.y)
            Rectangle()
                .stroke(dragPosition == nil ? Theme.sky : Theme.accent, style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                .frame(width: st.size.width * scale, height: st.size.height * scale)
                .rotationEffect(.degrees(-s.rotation))
                .position(x: fit.minX + pos.x * fit.width, y: fit.minY + pos.y * fit.height)
                .allowsHitTesting(false)
        }
        Path { p in
            if let gx = guides.x {
                let x = fit.minX + gx * fit.width
                p.move(to: CGPoint(x: x, y: fit.minY - 12)); p.addLine(to: CGPoint(x: x, y: fit.maxY + 12))
            }
            if let gy = guides.y {
                let y = fit.minY + gy * fit.height
                p.move(to: CGPoint(x: fit.minX - 12, y: y)); p.addLine(to: CGPoint(x: fit.maxX + 12, y: y))
            }
        }
        .stroke(Theme.accent, style: StrokeStyle(lineWidth: 1, dash: [5, 3]))
        .allowsHitTesting(false)
    }

    /// Moves a local position only (no model updates, no re-render); committed on release.
    private func dragWatermark(_ v: DragGesture.Value, fit: CGRect) {
        let s = model.watermark
        guard s.isVisible, s.layout == .single else { return }
        if dragOffset == nil {
            let center = CGPoint(x: fit.minX + s.x * fit.width, y: fit.minY + s.y * fit.height)
            dragOffset = CGSize(width: center.x - v.startLocation.x, height: center.y - v.startLocation.y)
        }
        var nx = (v.location.x + dragOffset!.width - fit.minX) / fit.width
        var ny = (v.location.y + dragOffset!.height - fit.minY) / fit.height

        // Snap to center and the margin-aligned edges (within 8 pt on screen).
        let tl = WatermarkRenderer.center(for: .topLeft, s, imageSize: pixelSize)
        let br = WatermarkRenderer.center(for: .bottomRight, s, imageSize: pixelSize)
        let threshold: CGFloat = 8
        var gx: CGFloat?, gy: CGFloat?
        for t in [0.5, tl.x, br.x] where abs(nx - t) * fit.width < threshold { nx = t; gx = t; break }
        for t in [0.5, tl.y, br.y] where abs(ny - t) * fit.height < threshold { ny = t; gy = t; break }
        guides = (gx, gy)
        dragPosition = CGPoint(x: min(1, max(0, nx)), y: min(1, max(0, ny)))
    }

    private func endDrag() {
        if let p = dragPosition {
            model.watermark.x = p.x
            model.watermark.y = p.y
        }
        dragOffset = nil
        dragPosition = nil
        guides = (nil, nil)
    }
}

// MARK: - Loupe

/// Shows real pixels (full resolution once settled, otherwise the preview) by cropping a small
/// region — never scaling a huge image.
private struct LoupeView: View {
    @ObservedObject var model: EditorModel
    @ObservedObject var pointer: PointerModel
    let fit: CGRect
    let container: CGSize
    let split: CGFloat?

    private let size: CGFloat = 180
    private let pointsPerPixel: CGFloat = 2

    var body: some View {
        if let p = pointer.location, fit.contains(p) {
            let onBefore = split.map { p.x < fit.minX + fit.width * $0 } ?? false
            let fullRes = onBefore ? model.loupeBefore : model.loupeAfter
            let image = fullRes ?? (onBefore ? model.proxyBefore : (model.proxyAfter ?? model.proxyBefore))
            if let image {
                content(image: image, p: p, onBefore: onBefore, isFull: fullRes != nil)
            }
        }
    }

    private func content(image: CGImage, p: CGPoint, onBefore: Bool, isFull: Bool) -> some View {
        let px = (p.x - fit.minX) / fit.width * CGFloat(image.width)
        let py = (p.y - fit.minY) / fit.height * CGFloat(image.height)
        let side = size / pointsPerPixel
        let crop = CGRect(x: (px - side / 2).rounded(), y: (py - side / 2).rounded(), width: side, height: side)
        let visible = crop.intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let cropped = visible.isNull ? nil : image.cropping(to: visible)
        let pos = CGPoint(
            x: min(max(p.x + size * 0.7, size / 2 + 8), container.width - size / 2 - 8),
            y: min(max(p.y - size * 0.7, size / 2 + 8), container.height - size / 2 - 30))

        return VStack(spacing: 0) {
            ZStack(alignment: .topLeading) {
                if model.effectiveMode == .remove && !onBefore { Checkerboard() } else { Theme.ink }
                if let cropped {
                    Image(decorative: cropped, scale: 1).resizable().interpolation(.none)
                        .frame(width: visible.width * pointsPerPixel, height: visible.height * pointsPerPixel)
                        .offset(x: (visible.minX - crop.minX) * pointsPerPixel, y: (visible.minY - crop.minY) * pointsPerPixel)
                }
            }
            .frame(width: size, height: size, alignment: .topLeading)
            .clipped()
            .overlay(Path { path in
                let c = size / 2
                path.move(to: CGPoint(x: c - 10, y: c)); path.addLine(to: CGPoint(x: c + 10, y: c))
                path.move(to: CGPoint(x: c, y: c - 10)); path.addLine(to: CGPoint(x: c, y: c + 10))
            }.stroke(Theme.accent, lineWidth: 1))
            .overlay(Rectangle().strokeBorder(Theme.accent, lineWidth: 1.5))

            Text("\(onBefore ? "ORIGINAL" : "RESULT")  ·  \(isFull ? "1:1 PIXELS" : "PREVIEW")")
                .font(Theme.mono(9, .bold)).foregroundStyle(.white)
                .frame(width: size, height: 20).background(isFull ? Theme.accent : Theme.raised)
        }
        .position(pos)
        .allowsHitTesting(false)
    }
}

// MARK: - Static pieces

struct Tag: View {
    let text: String
    var body: some View {
        Text(text).font(Theme.mono(9, .bold)).tracking(1.5).foregroundStyle(Theme.sky)
            .padding(.horizontal, 6).frame(height: 18)
            .overlay(Rectangle().strokeBorder(Theme.line))
    }
}

/// Renders a small tile once; the view is then a single pattern fill.
private enum Tiles {
    static func make(size: CGFloat, draw: (CGContext) -> Void) -> Image {
        let scale: CGFloat = 2
        let px = Int(size * scale)
        let ctx = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.scaleBy(x: scale, y: scale)
        draw(ctx)
        return Image(decorative: ctx.makeImage()!, scale: scale)
    }

    static func cg(_ c: Color) -> CGColor { NSColor(c).cgColor }

    static let checker: Image = make(size: 20) { ctx in
        ctx.setFillColor(cg(Theme.checkA)); ctx.fill(CGRect(x: 0, y: 0, width: 20, height: 20))
        ctx.setFillColor(cg(Theme.checkB))
        ctx.fill(CGRect(x: 0, y: 0, width: 10, height: 10)); ctx.fill(CGRect(x: 10, y: 10, width: 10, height: 10))
    }

    static let grid: Image = make(size: 120) { ctx in
        ctx.setFillColor(cg(Theme.ink)); ctx.fill(CGRect(x: 0, y: 0, width: 120, height: 120))
        ctx.setFillColor(cg(Theme.gridMinor))
        for i in 1..<5 {
            ctx.fill(CGRect(x: CGFloat(i) * 24, y: 0, width: 1, height: 120))
            ctx.fill(CGRect(x: 0, y: CGFloat(i) * 24, width: 120, height: 1))
        }
        ctx.setFillColor(cg(Theme.gridMajor))
        ctx.fill(CGRect(x: 0, y: 0, width: 1, height: 120))
        ctx.fill(CGRect(x: 0, y: 119, width: 120, height: 1))
    }
}

struct Checkerboard: View {
    var body: some View { Rectangle().fill(ImagePaint(image: Tiles.checker)) }
}

/// Static drafting-paper grid (minor every 24 pt, major every 120 pt).
struct BlueprintGrid: View {
    var body: some View { Rectangle().fill(ImagePaint(image: Tiles.grid)) }
}

/// Ruler ticks and labels in image pixel units. Equatable: redraws only when the layout changes.
struct RulerTicks: View, Equatable {
    let fit: CGRect
    let pixelSize: CGSize
    private var thickness: CGFloat { CanvasView.ruler }

    var body: some View {
        Canvas { ctx, size in
            ctx.fill(Path(CGRect(x: 0, y: 0, width: size.width, height: thickness)), with: .color(Theme.panel))
            ctx.fill(Path(CGRect(x: 0, y: 0, width: thickness, height: size.height)), with: .color(Theme.panel))

            let ppp = pixelSize.width / fit.width // image pixels per point
            let major = Self.niceStep(64 * ppp)
            let minor = major / 5
            var ticks = Path()
            func isMajor(_ v: CGFloat) -> Bool {
                let r = v.truncatingRemainder(dividingBy: major)
                return r < 0.001 || abs(r - major) < 0.001
            }
            var v: CGFloat = 0
            while v <= pixelSize.width + 0.5 {
                let x = fit.minX + v / ppp
                ticks.move(to: CGPoint(x: x, y: thickness)); ticks.addLine(to: CGPoint(x: x, y: thickness - (isMajor(v) ? 9 : 4)))
                if isMajor(v) {
                    ctx.draw(Text(verbatim: "\(Int(v))").font(Theme.mono(8)).foregroundColor(Theme.sky),
                             at: CGPoint(x: x + 3, y: 7), anchor: .leading)
                }
                v += minor
            }
            v = 0
            while v <= pixelSize.height + 0.5 {
                let y = fit.minY + v / ppp
                ticks.move(to: CGPoint(x: thickness, y: y)); ticks.addLine(to: CGPoint(x: thickness - (isMajor(v) ? 9 : 4), y: y))
                if isMajor(v) {
                    var c = ctx
                    c.translateBy(x: 7, y: y + 3)
                    c.rotate(by: .degrees(-90))
                    c.draw(Text(verbatim: "\(Int(v))").font(Theme.mono(8)).foregroundColor(Theme.sky), at: .zero, anchor: .trailing)
                }
                v += minor
            }
            ctx.stroke(ticks, with: .color(Theme.line), lineWidth: 1)
            ctx.fill(Path(CGRect(x: fit.minX, y: thickness - 2, width: fit.width, height: 2)), with: .color(Theme.accent.opacity(0.6)))
            ctx.fill(Path(CGRect(x: thickness - 2, y: fit.minY, width: 2, height: fit.height)), with: .color(Theme.accent.opacity(0.6)))
            ctx.fill(Path(CGRect(x: 0, y: 0, width: thickness, height: thickness)), with: .color(Theme.panel))
            ctx.fill(Path(CGRect(x: 0, y: thickness - 1, width: size.width, height: 1)), with: .color(Theme.line))
            ctx.fill(Path(CGRect(x: thickness - 1, y: 0, width: 1, height: size.height)), with: .color(Theme.line))
        }
        .allowsHitTesting(false)
    }

    static func niceStep(_ minimum: CGFloat) -> CGFloat {
        let exp = pow(10, floor(log10(max(minimum, 1))))
        for m in [1.0, 2.0, 5.0, 10.0] where m * exp >= minimum { return m * exp }
        return 10 * exp
    }
}

/// Cursor markers on the rulers — the only ruler part that changes on hover.
private struct RulerCursor: View {
    @ObservedObject var pointer: PointerModel
    let fit: CGRect

    var body: some View {
        if let p = pointer.location, fit.contains(p) {
            ZStack(alignment: .topLeading) {
                Theme.accent.frame(width: 1, height: CanvasView.ruler).offset(x: p.x)
                Theme.accent.frame(width: CanvasView.ruler, height: 1).offset(y: p.y)
            }
            .allowsHitTesting(false)
        }
    }
}
