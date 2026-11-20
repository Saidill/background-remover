import SwiftUI
import UniformTypeIdentifiers

/// Pick format + quality before saving. Sizes are real: each option is encoded in memory first.
struct ExportSheet: View {
    @ObservedObject var model: EditorModel

    var body: some View {
        if let state = model.export, let source = model.source {
            let lossy = ImageWriter.isLossy(state.type)
            VStack(alignment: .leading, spacing: 20) {
                header(source: source)

                VStack(alignment: .leading, spacing: 10) {
                    SectionHeader(number: 1, title: "Format")
                    SegmentedBar(
                        options: model.formatChoices.map { ($0, $0.preferredFilenameExtension?.uppercased() ?? "?") },
                        selection: Binding(get: { state.type }, set: { model.setExportType($0) }))
                    Text(formatNote(state.type)).font(.system(size: 11)).foregroundStyle(Theme.sky.opacity(0.8))
                }

                VStack(alignment: .leading, spacing: 10) {
                    SectionHeader(number: 2, title: "Quality")
                    if lossy {
                        HStack(spacing: 10) {
                            ForEach(ExportQuality.allCases) { q in
                                QualityCard(quality: q, bytes: state.encoded[q]?.count, original: source.fileSize,
                                            maxBytes: maxBytes(state, source), selected: state.preset == q) {
                                    withAnimation(Theme.Motion.quick) { model.export?.preset = q }
                                }
                            }
                        }
                    } else {
                        QualityCard(quality: .original, title: "LOSSLESS", subtitle: "Bit-identical pixels",
                                    bytes: state.encoded[.original]?.count, original: source.fileSize,
                                    maxBytes: maxBytes(state, source), selected: true) {}
                    }
                }

                if let err = state.error {
                    Text(err).font(.system(size: 11)).foregroundStyle(Color(hex: 0xFF6B6B))
                }

                footer(state: state, lossy: lossy)
            }
            .padding(24)
            .frame(width: 560)
            .background(Theme.panel)
            .foregroundStyle(Theme.paper)
            .preferredColorScheme(.dark)
            .animation(Theme.Motion.standard, value: state.encoded.count)
        }
    }

    private func header(source: SourceImage) -> some View {
        HStack(spacing: 10) {
            LogoMark()
            Text("EXPORT").font(.system(size: 14, weight: .black)).tracking(3)
            Spacer()
            Text(verbatim: "SOURCE \(source.width)×\(source.height) · \(Self.format(bytes: source.fileSize))")
                .font(Theme.mono(10)).foregroundStyle(Theme.sky)
        }
    }

    private func footer(state: EditorModel.ExportState, lossy: Bool) -> some View {
        let ready = state.encoded[lossy ? state.preset : .original] != nil
        return HStack {
            if state.isRendering {
                ProgressLine(active: true).frame(width: 120)
                Text("MEASURING SIZES…").font(Theme.mono(9)).foregroundStyle(Theme.sky)
            } else {
                Text(state.type == .pdf ? "SAME PIXELS · DPI · PROFILE" : "SAME PIXELS · DPI · PROFILE · METADATA")
                    .font(Theme.mono(9)).foregroundStyle(Theme.sky)
            }
            Spacer()
            Button("CANCEL") { model.cancelExport() }
                .buttonStyle(OutlineButtonStyle())
                .keyboardShortcut(.cancelAction)
            Button("SAVE…") { model.saveExport() }
                .buttonStyle(PrimaryButtonStyle())
                .keyboardShortcut(.defaultAction)
                .disabled(!ready)
        }
    }

    private func maxBytes(_ state: EditorModel.ExportState, _ source: SourceImage) -> Int {
        max(source.fileSize, state.encoded.values.map(\.count).max() ?? 0, 1)
    }

    private func formatNote(_ t: UTType) -> String {
        switch t {
        case .png: return "Lossless and works everywhere, but 4–6× larger for photos."
        case .tiff: return "Lossless. Largest files; for print and archiving."
        case .heic: return "Small files, supports transparency. Opens on Apple devices and modern apps."
        case .pdf: return "JPEG-compressed page sized to the source DPI. Keeps transparency."
        default: return "Smallest for photos. No transparency."
        }
    }

    static func format(bytes: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }
}

private struct QualityCard: View {
    let quality: ExportQuality
    var title: String?
    var subtitle: String?
    let bytes: Int?
    let original: Int
    let maxBytes: Int
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(title ?? quality.rawValue.uppercased()).font(.system(size: 11, weight: .heavy)).tracking(1.4)
                    Spacer()
                    if quality == .original && title == nil {
                        Text("DEFAULT").font(Theme.mono(8, .bold)).foregroundStyle(Theme.accent)
                    }
                }
                Text(subtitle ?? quality.subtitle).font(.system(size: 11)).foregroundStyle(Theme.sky)

                if let bytes {
                    Text(ExportSheet.format(bytes: bytes)).font(Theme.mono(18, .bold))
                        .contentTransition(.numericText())
                    Text(String(format: "%.2f× ORIGINAL", Double(bytes) / Double(max(1, original))))
                        .font(Theme.mono(9, .bold)).foregroundStyle(ratioColor(bytes))
                } else {
                    Text("—").font(Theme.mono(18, .bold)).foregroundStyle(Theme.sky.opacity(0.5))
                    Text("MEASURING").font(Theme.mono(9, .bold)).foregroundStyle(Theme.sky.opacity(0.5))
                }

                // Size bar with a marker at the original's size.
                GeometryReader { g in
                    let w = g.size.width
                    ZStack(alignment: .leading) {
                        Rectangle().fill(Theme.line).frame(height: 3)
                        Rectangle().fill(selected ? Theme.accent : Theme.sky.opacity(0.6))
                            .frame(width: w * CGFloat(bytes ?? 0) / CGFloat(maxBytes), height: 3)
                        Rectangle().fill(Theme.paper).frame(width: 1.5, height: 9)
                            .offset(x: w * CGFloat(original) / CGFloat(maxBytes) - 0.75)
                    }
                    .frame(height: 9)
                }
                .frame(height: 9)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(selected ? Theme.raised : Theme.ink)
            .overlay(Rectangle().strokeBorder(selected ? Theme.accent : Theme.line, lineWidth: selected ? 1.5 : 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func ratioColor(_ bytes: Int) -> Color {
        let r = Double(bytes) / Double(max(1, original))
        return r > 1.5 ? Color(hex: 0xFFB347) : (r < 0.95 ? Color(hex: 0x3DDC97) : Theme.paper)
    }
}
