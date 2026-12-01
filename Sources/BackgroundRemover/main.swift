import AppKit
import ImageIO
import PDFKit
import SwiftUI
import UniformTypeIdentifiers

struct BackgroundRemoverApp: App {
    init() {
        // Needed when launched as a bare executable (`swift run`) rather than a .app bundle.
        NSApplication.shared.setActivationPolicy(.regular)
        NSApplication.shared.activate(ignoringOtherApps: true)
    }

    var body: some Scene {
        WindowGroup("Cutout") {
            ContentView()
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentMinSize)
    }
}

/// Headless mode for scripting/testing:
///   BackgroundRemover --process <input> <output> [--keep | --color RRGGBB] [--crisp 1-4] [--trim 0-0.4]
///       [--watermark TEXT] [--wm-size %] [--wm-opacity 0-1] [--wm-rotation deg] [--wm-tile] [--wm-pos x,y]
func runCLI(_ args: [String]) -> Int32 {
    guard args.count >= 3 else {
        print("usage: BackgroundRemover --process <input> <output> [--keep | --color RRGGBB] [--crisp 1-4] [--trim 0-0.4] "
            + "[--watermark TEXT] [--wm-size %] [--wm-opacity 0-1] [--wm-rotation deg] [--wm-tile] [--wm-pos x,y] [--quality high|original|low]")
        return 2
    }
    let input = URL(fileURLWithPath: args[1])
    var output = URL(fileURLWithPath: args[2])
    var background = Background.transparent
    var crisp = 2.0, trim = 0.0
    var wm = WatermarkSettings()
    var quality = ExportQuality.original
    var i = 3
    while i < args.count {
        let value = i + 1 < args.count ? args[i + 1] : ""
        switch args[i] {
        case "--keep": background = .keep; i -= 1
        case "--wm-tile": wm.layout = .tiled; i -= 1
        case "--color":
            if let v = UInt32(value.trimmingCharacters(in: ["#"]), radix: 16) {
                background = .color(CGColor(srgbRed: CGFloat((v >> 16) & 0xFF) / 255,
                                            green: CGFloat((v >> 8) & 0xFF) / 255,
                                            blue: CGFloat(v & 0xFF) / 255, alpha: 1))
            }
        case "--quality": quality = ExportQuality.allCases.first { $0.rawValue.lowercased() == value.lowercased() } ?? quality
        case "--crisp": crisp = Double(value) ?? crisp
        case "--trim": trim = Double(value) ?? trim
        case "--watermark": wm.enabled = true; wm.text = value
        case "--wm-size": wm.sizePercent = Double(value) ?? wm.sizePercent
        case "--wm-opacity": wm.opacity = Double(value) ?? wm.opacity
        case "--wm-rotation": wm.rotation = Double(value) ?? wm.rotation
        case "--wm-pos":
            let xy = value.split(separator: ",").compactMap { Double($0) }
            if xy.count == 2 { wm.x = xy[0]; wm.y = xy[1] }
        default: break
        }
        i += 2
    }

    do {
        let src = try SourceImage.load(from: input)
        let session = try EditSession(source: src)
        var transparent = false
        switch background {
        case .transparent: transparent = true
        case .keep: transparent = !session.raw.opaque
        case .color: break
        }
        // Honor the output extension when it's a valid choice; otherwise pick automatically.
        let requested = UTType(filenameExtension: output.pathExtension)
        let type = requested.flatMap { r in ImageWriter.choices(transparent: transparent).first { $0 == r } }
            ?? ImageWriter.outputType(for: src, transparent: transparent)
        if let ext = type.preferredFilenameExtension, output.pathExtension.lowercased() != ext,
           UTType(filenameExtension: output.pathExtension) != type {
            output = output.deletingPathExtension().appendingPathExtension(ext)
        }
        let cg = try session.render(background: background, crisp: crisp, trim: trim,
                                    watermark: wm.isVisible ? wm : nil)
        let data = try ImageWriter.encode(cg, type: type, preset: quality, source: src)
        try data.write(to: output, options: .atomic)
        print("saved \(output.path) (\(cg.width)×\(cg.height), \(type.identifier), \(quality.rawValue), "
            + "\(data.count) bytes = \(String(format: "%.2f", Double(data.count) / Double(max(1, src.fileSize))))× source)")
        return 0
    } catch {
        print("error: \(error.localizedDescription)")
        return 1
    }
}

/// Headless merge: BackgroundRemover --merge <output.pdf> <input> <input> … (PDFs and/or images, in order)
///     [--a4 | --letter] [--portrait | --landscape] [--margin none|small|large]
func runMergeCLI(_ args: [String]) -> Int32 {
    guard args.count >= 3 else {
        print("usage: BackgroundRemover --merge <output.pdf> <input> [<input> …] [--a4 | --letter] "
            + "[--portrait | --landscape] [--margin none|small|large]")
        return 2
    }
    let output = URL(fileURLWithPath: args[1])
    var inputs: [URL] = []
    var size = PageSize.original, orientation = PageOrientation.auto, margin = PageMargin.small
    var rest = args.dropFirst(2).makeIterator()
    while let arg = rest.next() {
        switch arg {
        case "--a4": size = .a4
        case "--letter": size = .letter
        case "--portrait": orientation = .portrait
        case "--landscape": orientation = .landscape
        case "--margin":
            let v = rest.next() ?? ""
            margin = PageMargin.allCases.first { $0.rawValue.lowercased() == v.lowercased() } ?? margin
        default: inputs.append(URL(fileURLWithPath: arg))
        }
    }
    do {
        let data = try PDFMerger.merge(inputs, size: size, orientation: orientation, margin: margin)
        try data.write(to: output, options: .atomic)
        print("saved \(output.path) (\(data.count) bytes)")
        return 0
    } catch {
        print("error: \(error.localizedDescription)")
        return 1
    }
}

/// Headless convert: BackgroundRemover --convert <input.pdf> <output.(jpg|png|tiff|heic|docx|rtf|txt)>
///     [--dpi 72|150|300] [--quality 0-1] [--pages 1-3,5] [--text] [--no-ocr]
/// Image formats write one file per page (name-01.jpg …) when more than one page is selected.
/// .docx is exact-layout (page pictures) unless --text is given (editable text).
func runConvertCLI(_ args: [String]) -> Int32 {
    guard args.count >= 3 else {
        print("usage: BackgroundRemover --convert <input.pdf> <output.jpg|png|tiff|heic|docx|rtf|txt> "
            + "[--dpi N] [--quality 0-1] [--pages 1-3,5] [--text] [--no-ocr]")
        return 2
    }
    let input = URL(fileURLWithPath: args[1]), output = URL(fileURLWithPath: args[2])
    var options = PDFConverter.Options()
    var pagesText = "", wordText = false
    var rest = args.dropFirst(3).makeIterator()
    while let arg = rest.next() {
        switch arg {
        case "--dpi": options.dpi = Double(rest.next() ?? "") ?? options.dpi
        case "--quality": options.quality = Double(rest.next() ?? "") ?? options.quality
        case "--pages": pagesText = rest.next() ?? ""
        case "--text": wordText = true
        case "--no-ocr": options.ocr = false
        default: print("unknown option \(arg)"); return 2
        }
    }
    let ext = output.pathExtension.lowercased()
    let format: ConvertFormat?
    switch ext {
    case "jpg", "jpeg": format = .jpg
    case "docx": format = wordText ? .wordText : .wordLayout
    default: format = ConvertFormat.allCases.first { $0.fileExtension == ext }
    }
    guard let format else { print("error: unsupported output type .\(ext)"); return 2 }
    do {
        let doc = try PDFConverter.open(input)
        guard let pages = parsePageRange(pagesText, pageCount: doc.pageCount) else {
            print("error: invalid page range \"\(pagesText)\""); return 2
        }
        let outputs = try PDFConverter.convert(doc, to: format, options: options, pages: pages)
        let base = output.deletingPathExtension()
        for out in outputs {
            let target = out.suffix.map { base.deletingLastPathComponent()
                .appendingPathComponent("\(base.lastPathComponent)-\($0)").appendingPathExtension(output.pathExtension) }
                ?? output
            try out.data.write(to: target, options: .atomic)
            print("saved \(target.path) (\(out.data.count) bytes)")
        }
        return 0
    } catch {
        print("error: \(error.localizedDescription)")
        return 1
    }
}

/// Headless sign: BackgroundRemover --sign <input.pdf> <output.pdf> <signature-image>
///     [--page N] [--at x,y] [--width pt] [--editable] [--keep-paper]
/// --at is the signature's bottom-left corner in points from the page's bottom-left (default: lower right).
func runSignCLI(_ args: [String]) -> Int32 {
    guard args.count >= 4 else {
        print("usage: BackgroundRemover --sign <input.pdf> <output.pdf> <signature-image> "
            + "[--page N] [--at x,y] [--width pt] [--editable] [--keep-paper]")
        return 2
    }
    let input = URL(fileURLWithPath: args[1]), output = URL(fileURLWithPath: args[2])
    let sigURL = URL(fileURLWithPath: args[3])
    var page = 1, at: CGPoint?, width: CGFloat = 150, flatten = true, removePaper = true
    var rest = args.dropFirst(4).makeIterator()
    while let arg = rest.next() {
        switch arg {
        case "--page": page = Int(rest.next() ?? "") ?? page
        case "--width": width = CGFloat(Double(rest.next() ?? "") ?? Double(width))
        case "--editable": flatten = false
        case "--keep-paper": removePaper = false
        case "--at":
            let xy = (rest.next() ?? "").split(separator: ",").compactMap { Double($0) }
            if xy.count == 2 { at = CGPoint(x: xy[0], y: xy[1]) }
        default: print("unknown option \(arg)"); return 2
        }
    }
    do {
        let data = try Data(contentsOf: input)
        guard let doc = PDFDocument(data: data), let pdfPage = doc.page(at: page - 1) else {
            print("error: page \(page) not found"); return 1
        }
        guard let raw = CGImageSourceCreateWithURL(sigURL as CFURL, nil)
            .flatMap({ CGImageSourceCreateImageAtIndex($0, 0, nil) }) else { throw ImageError.cannotRead }
        let hasAlpha = ![.none, .noneSkipFirst, .noneSkipLast].contains(raw.alphaInfo)
        guard let image = SignatureCleaner.process(raw, removePaper: removePaper && !hasAlpha)
        else { throw ImageError.renderFailed }
        let box = pdfPage.bounds(for: .cropBox)
        // Size as seen upright; on a page shown rotated 90/270° that is height × width in page space.
        var size = CGSize(width: width, height: width * CGFloat(image.height) / CGFloat(image.width))
        if pdfPage.rotation % 180 != 0 { size = CGSize(width: size.height, height: size.width) }
        let origin = at.map { CGPoint(x: box.minX + $0.x, y: box.minY + $0.y) }
            ?? CGPoint(x: box.maxX - size.width - 54, y: box.minY + 54)
        let placement = Placement(pageIndex: page - 1, rect: CGRect(origin: origin, size: size), image: image)
        let out = try PDFSigner.sign(data, placements: [placement], flatten: flatten)
        try out.write(to: output, options: .atomic)
        print("saved \(output.path) (\(out.count) bytes, \(flatten ? "flattened" : "editable stamp"))")
        return 0
    } catch {
        print("error: \(error.localizedDescription)")
        return 1
    }
}

/// Headless PDF tools: BackgroundRemover <tool> <input.pdf> <output.pdf> [options]
///   --organize   --order 3,1-2 [--rotate 90]           pages to keep, in order; rotation for all of them
///   --split      [--every N | --ranges "1-3,4-" | --extract "1,5"]   several parts → name-01.pdf, name-02.pdf …
///   --compress   [--level light|recommended|extreme] | [--target 500KB [--no-page-images] [--gray]]
///                | [--dpi N] [--quality 0-1] [--page-images [--gray]]
///   --protect    --password PW [--no-print] [--no-copy]
///   --unlock     [--password PW]
///   --number     [--position bottom|bottom-right|top-left|…] [--format plain|slash|page-of] [--start N]
///                [--size pt] [--pages 2-]
///   --stamp      --text TEXT [--tile] [--opacity 0-1] [--rotation deg] [--size %] [--pages 1-3]
let pdfToolFlags = ["--organize", "--split", "--compress", "--protect", "--unlock", "--number", "--stamp"]

func runPDFToolCLI(_ args: [String]) -> Int32 {
    guard args.count >= 3 else {
        print("usage: BackgroundRemover \(pdfToolFlags.joined(separator: "|")) <input.pdf> <output.pdf> [options]")
        return 2
    }
    let tool = args[0], input = URL(fileURLWithPath: args[1]), output = URL(fileURLWithPath: args[2])
    var opts: [String: String] = [:], flags: Set<String> = []
    let valued: Set<String> = ["--order", "--rotate", "--every", "--ranges", "--extract", "--level", "--password",
                               "--position", "--format", "--start", "--size", "--pages", "--text", "--opacity",
                               "--rotation", "--target", "--dpi", "--quality"]
    var rest = args.dropFirst(3).makeIterator()
    while let arg = rest.next() {
        if valued.contains(arg) {
            guard let v = rest.next() else { print("error: \(arg) needs a value"); return 2 }
            opts[arg] = v
        } else if ["--tile", "--no-print", "--no-copy", "--page-images", "--no-page-images", "--gray"].contains(arg) {
            flags.insert(arg)
        } else {
            print("unknown option \(arg)"); return 2
        }
    }
    do {
        let data = try Data(contentsOf: input)
        let count = PDFTools.pageCount(data)
        func pages(_ key: String) throws -> [Int]? {
            guard let text = opts[key] else { return nil }
            guard let p = parsePageRange(text, pageCount: count) else { throw CLIError("invalid page range \"\(text)\"") }
            return p
        }
        var outputs: [Data]
        switch tool {
        case "--organize":
            let rotation = Int(opts["--rotate"] ?? "0") ?? 0
            let order = try pages("--order") ?? Array(0..<count)
            outputs = [try PDFTools.organize(data, pages: order.map { PageEdit(source: $0, rotation: rotation) })]
        case "--split":
            let groups: [[Int]]?
            if let n = opts["--every"] { groups = PDFTools.splitGroups(.everyN, pageCount: count, n: Int(n) ?? 0) }
            else if let r = opts["--ranges"] { groups = PDFTools.splitGroups(.ranges, pageCount: count, text: r) }
            else if let e = opts["--extract"] { groups = PDFTools.splitGroups(.extract, pageCount: count, text: e) }
            else { groups = PDFTools.splitGroups(.everyPage, pageCount: count) }
            guard let groups else { throw CLIError("invalid split option") }
            outputs = try PDFTools.split(data, groups: groups)
        case "--compress":
            let request: CompressRequest
            if let t = opts["--target"] {
                guard let bytes = parseByteSize(t) else { throw CLIError("invalid size \(t) (e.g. 500KB, 1.5MB)") }
                request = .target(bytes: bytes, allowPageImages: !flags.contains("--no-page-images"),
                                  grayscale: flags.contains("--gray"))
            } else if opts["--dpi"] != nil || opts["--quality"] != nil || flags.contains("--page-images") {
                var c = CompressSettings(method: flags.contains("--page-images") ? .pageImages : .images)
                c.dpi = Int(opts["--dpi"] ?? "") ?? c.dpi
                c.quality = Double(opts["--quality"] ?? "") ?? c.quality
                c.grayscale = flags.contains("--gray") && c.method == .pageImages
                request = .custom(c)
            } else {
                let name = (opts["--level"] ?? "recommended").lowercased()
                guard let level = CompressLevel.allCases.first(where: { $0.rawValue.lowercased() == name })
                else { throw CLIError("unknown level \(name) (light, recommended, extreme)") }
                request = .level(level)
            }
            let result = try PDFTools.compress(data, request)
            print(result.settings?.summary ?? "already small: kept unchanged")
            if !result.fits { print("warning: can't get under the target; saving the smallest possible") }
            outputs = [result.data]
        case "--protect":
            outputs = [try PDFTools.protect(data, password: opts["--password"] ?? "",
                                            allowPrinting: !flags.contains("--no-print"),
                                            allowCopying: !flags.contains("--no-copy"))]
        case "--unlock":
            outputs = [try PDFTools.unlock(data, password: opts["--password"])]
        case "--number":
            var style = PageNumberStyle()
            if let p = opts["--position"] {
                guard let pos = NumberPosition.allCases.first(where: { $0.cliName == p })
                else { throw CLIError("unknown position \(p)") }
                style.position = pos
            }
            switch opts["--format"] ?? "plain" {
            case "plain": style.format = .plain
            case "slash": style.format = .slash
            case "page-of": style.format = .pageOf
            case let f: throw CLIError("unknown format \(f) (plain, slash, page-of)")
            }
            style.startAt = Int(opts["--start"] ?? "") ?? style.startAt
            style.fontSize = CGFloat(Double(opts["--size"] ?? "") ?? Double(style.fontSize))
            outputs = [try PDFTools.addPageNumbers(data, style: style, pages: try pages("--pages"))]
        case "--stamp":
            var wm = WatermarkSettings()
            wm.text = opts["--text"] ?? ""
            if flags.contains("--tile") { wm.layout = .tiled }
            wm.opacity = Double(opts["--opacity"] ?? "") ?? 0.25
            wm.rotation = Double(opts["--rotation"] ?? "") ?? 45
            wm.sizePercent = Double(opts["--size"] ?? "") ?? 9
            wm.red = 0.55; wm.green = 0.55; wm.blue = 0.55
            outputs = [try PDFTools.addWatermark(data, settings: wm, pages: try pages("--pages"))]
        default:
            print("unknown tool \(tool)"); return 2
        }
        let stem = output.deletingPathExtension()
        for (i, out) in outputs.enumerated() {
            let target = outputs.count == 1 ? output
                : stem.deletingLastPathComponent()
                    .appendingPathComponent(stem.lastPathComponent + String(format: "-%02d", i + 1))
                    .appendingPathExtension("pdf")
            try out.write(to: target, options: .atomic)
            print("saved \(target.path) (\(PDFTools.pageCount(out)) pages, \(out.count) bytes)")
        }
        return 0
    } catch {
        print("error: \(error.localizedDescription)")
        return 1
    }
}

struct CLIError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

let arguments = Array(CommandLine.arguments.dropFirst())
if let first = arguments.first, pdfToolFlags.contains(first) {
    exit(runPDFToolCLI(arguments))
} else if arguments.first == "--process" {
    exit(runCLI(arguments))
} else if arguments.first == "--merge" {
    exit(runMergeCLI(arguments))
} else if arguments.first == "--convert" {
    exit(runConvertCLI(arguments))
} else if arguments.first == "--sign" {
    exit(runSignCLI(arguments))
} else {
    BackgroundRemoverApp.main()
}
