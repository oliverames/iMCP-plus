import CoreGraphics
import Foundation

/// The shapes of a Paper drawing, read as vectors from the PDF that Notes makes of it.
///
/// PaperKit draws a shape into a PDF as a filled and stroked path, and ink as a picture, so every path in
/// the PDF is a shape and none repeats a stroke. Reading shapes from the fallback PDF, and the limits here,
/// follow NotesCTL's `notesctl-paperkit-decode.swift` (MIT, Federico Viticci; see
/// App/THIRD-PARTY-NOTICES.md). That reader gives up on a PDF with a curve or a transform and does not
/// resolve colour spaces; this one reads all three.
struct NotesPaperShapes {
    struct Shape {
        var path: CGPath
        var fill: [Double]?
        var stroke: [Double]?
        var lineWidth: Double
        /// Whether something in the PDF hides part of the shape.
        var isClipped: Bool
    }

    static let maxPDFBytes = 16 * 1024 * 1024
    static let maxOperators = 100_000
    static let maxShapes = 1_000
    static let maxPathElements = 20_000

    /// The first page's size, in points.
    let pageSize: CGSize
    /// The shapes, in the order they are drawn, with the origin at the page's top left.
    let shapes: [Shape]
    /// Whether the PDF holds more than was read: text, further pages, patterns, or content past the limits.
    let isIncomplete: Bool

    /// Nil when the data is not a PDF that can be read.
    init?(pdf data: Data) {
        guard data.count <= Self.maxPDFBytes,
            let provider = CGDataProvider(data: data as CFData),
            let document = CGPDFDocument(provider), !document.isEncrypted,
            let page = document.page(at: 1)
        else { return nil }
        let box = page.getBoxRect(.mediaBox)
        guard box.width > 0, box.height > 0, box.width.isFinite, box.height.isFinite else { return nil }
        let reader = Reader(
            transform: CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: -box.minX, ty: box.maxY)
        )
        reader.scan(CGPDFContentStreamCreateWithPage(page))
        pageSize = box.size
        shapes = reader.shapes
        isIncomplete = reader.isIncomplete || document.numberOfPages > 1
    }

    // MARK: Results

    var values: [[String: Any]] {
        shapes.map { shape in
            let box = shape.path.boundingBoxOfPath
            var value: [String: Any] = [
                "shape": Self.kind(of: shape.path),
                "frame": ["x": box.minX, "y": box.minY, "width": box.width, "height": box.height]
                    .mapValues { Self.rounded($0) },
                "svgPath": Self.svgPath(shape.path),
            ]
            if let fill = shape.fill { value["fill"] = Self.color(fill) }
            if let stroke = shape.stroke {
                value["stroke"] = Self.color(stroke)
                value["lineWidth"] = Self.rounded(shape.lineWidth)
            }
            if shape.isClipped { value["clipped"] = true }
            return value
        }
    }

    /// The shapes alone as one SVG document, the size of the PDF's page.
    var svg: String {
        let size = "\(Self.number(pageSize.width)) \(Self.number(pageSize.height))"
        var parts = [
            "<svg xmlns=\"http://www.w3.org/2000/svg\" version=\"1.1\" width=\"\(Self.number(pageSize.width))\" "
                + "height=\"\(Self.number(pageSize.height))\" viewBox=\"0 0 \(size)\">"
        ]
        func paint(_ color: [Double]?) -> String {
            guard let color else { return "none" }
            let bytes = color.prefix(3).map { String(Int(($0 * 255).rounded())) }.joined(separator: ",")
            return "rgba(\(bytes),\(Self.number(color[3])))"
        }
        for shape in shapes {
            var tag = "<path d=\"\(Self.svgPath(shape.path))\" fill=\"\(paint(shape.fill))\""
            if shape.stroke != nil {
                tag += " stroke=\"\(paint(shape.stroke))\" stroke-width=\"\(Self.number(shape.lineWidth))\""
            }
            parts.append(tag + "/>")
        }
        return (parts + ["</svg>"]).joined(separator: "\n")
    }

    /// `rectangle`, `ellipse` or `line` when the path is exactly that and upright, else `path`.
    static func kind(of path: CGPath) -> String {
        var ends: [CGPoint] = []
        var controls: [CGPoint] = []
        var lines = 0
        var curves = 0
        var subpaths = 0
        var isClosed = false
        path.applyWithBlock { element in
            let points = element.pointee.points
            switch element.pointee.type {
            case .moveToPoint:
                subpaths += 1
                ends.append(points[0])
            case .addLineToPoint:
                lines += 1
                ends.append(points[0])
            case .addCurveToPoint:
                curves += 1
                controls += [points[0], points[1]]
                ends.append(points[2])
            case .closeSubpath: isClosed = true
            default: subpaths = 2
            }
        }
        guard subpaths == 1 else { return "path" }
        if lines == 1, curves == 0, !isClosed { return "line" }
        let box = path.boundingBoxOfPath
        func near(_ a: CGFloat, _ b: CGFloat) -> Bool { abs(a - b) < 0.05 }
        func isAt(_ point: CGPoint, _ x: CGFloat, _ y: CGFloat) -> Bool { near(point.x, x) && near(point.y, y) }
        guard isClosed, box.width > 0, box.height > 0 else { return "path" }
        if curves == 0, lines == 3 || (lines == 4 && isAt(ends[4], ends[0].x, ends[0].y)) {
            let corners = [
                (box.minX, box.minY), (box.maxX, box.minY), (box.maxX, box.maxY), (box.minX, box.maxY),
            ]
            let isRectangle = corners.allSatisfy { corner in ends.contains { isAt($0, corner.0, corner.1) } }
            return isRectangle ? "rectangle" : "path"
        }
        if lines == 0, curves == 4 {
            let sides = [(box.midX, box.minY), (box.maxX, box.midY), (box.midX, box.maxY), (box.minX, box.midY)]
            let touches = sides.allSatisfy { side in ends.contains { isAt($0, side.0, side.1) } }
            // Where a quarter circle's control points lie, as a share of the radius.
            let kappa: CGFloat = 0.5523
            let isRound = controls.allSatisfy { point in
                let x = abs(point.x - box.midX) / (box.width / 2)
                let y = abs(point.y - box.midY) / (box.height / 2)
                return (abs(x - kappa) < 0.01 && abs(y - 1) < 0.01) || (abs(y - kappa) < 0.01 && abs(x - 1) < 0.01)
            }
            return touches && isRound ? "ellipse" : "path"
        }
        return "path"
    }

    static func svgPath(_ path: CGPath) -> String {
        var parts: [String] = []
        path.applyWithBlock { element in
            let points = element.pointee.points
            func add(_ command: String, _ count: Int) {
                let numbers = (0 ..< count).flatMap { [number(points[$0].x), number(points[$0].y)] }
                parts.append(([command] + numbers).joined(separator: " "))
            }
            switch element.pointee.type {
            case .moveToPoint: add("M", 1)
            case .addLineToPoint: add("L", 1)
            case .addQuadCurveToPoint: add("Q", 2)
            case .addCurveToPoint: add("C", 3)
            case .closeSubpath: parts.append("Z")
            @unknown default: break
            }
        }
        return parts.joined(separator: " ")
    }

    private static func rounded(_ value: CGFloat) -> Double { (Double(value) * 1000).rounded() / 1000 }

    private static func number(_ value: CGFloat) -> String {
        let value = rounded(value)
        return value == value.rounded() && abs(value) < 1e15 ? String(Int64(value)) : String(value)
    }

    /// The shape a stroke's color has: red, green and blue from 0 to 255, and alpha from 0 to 1.
    private static func color(_ components: [Double]) -> [String: Any] {
        [
            "red": Int((components[0] * 255).rounded()), "green": Int((components[1] * 255).rounded()),
            "blue": Int((components[2] * 255).rounded()), "alpha": rounded(components[3]),
        ]
    }
}

// MARK: - PDF content

/// Follows one page's drawing operators and keeps the paths it paints.
private final class Reader {
    private struct State {
        var transform: CGAffineTransform
        var fill: [Double]? = [0, 0, 0]
        var stroke: [Double]? = [0, 0, 0]
        var fillSpace: CGColorSpace?
        var strokeSpace: CGColorSpace?
        var fillAlpha = 1.0
        var strokeAlpha = 1.0
        /// The opacity of the groups the content is in.
        var groupAlpha = 1.0
        var lineWidth: CGFloat = 1
        /// The area left visible, or nil for the whole page.
        var clip: CGRect?
        var hasIrregularClip = false
    }

    private(set) var shapes: [NotesPaperShapes.Shape] = []
    private(set) var isIncomplete = false
    private var state: State
    private var saved: [State] = []
    private var path = CGMutablePath()
    private var clipsWithPath = false
    private var operators = 0
    private var elements = 0
    private var depth = 0
    private var isStopped = false

    init(transform: CGAffineTransform) {
        state = State(transform: transform)
    }

    /// Scans a content stream and releases it.
    func scan(_ stream: CGPDFContentStreamRef) {
        defer { CGPDFContentStreamRelease(stream) }
        guard let table = CGPDFOperatorTableCreate() else {
            isIncomplete = true
            return
        }
        defer { CGPDFOperatorTableRelease(table) }
        Self.register(in: table)
        let scanner = CGPDFScannerCreate(stream, table, Unmanaged.passUnretained(self).toOpaque())
        defer { CGPDFScannerRelease(scanner) }
        if !CGPDFScannerScan(scanner) { isIncomplete = true }
    }

    // MARK: Operators

    private static func register(in table: CGPDFOperatorTableRef) {
        func on(_ name: String, _ callback: @escaping CGPDFOperatorCallback) {
            CGPDFOperatorTableSetCallback(table, name, callback)
        }
        on("q") { Reader.with($0, $1) { reader, _ in reader.saved.append(reader.state) } }
        on("Q") { Reader.with($0, $1) { reader, _ in if let state = reader.saved.popLast() { reader.state = state } } }
        on("cm") {
            Reader.with($0, $1) { reader, scanner in
                guard let n = Reader.numbers(scanner, 6) else { return reader.isIncomplete = true }
                reader.state.transform = CGAffineTransform(a: n[0], b: n[1], c: n[2], d: n[3], tx: n[4], ty: n[5])
                    .concatenating(reader.state.transform)
            }
        }
        on("w") {
            Reader.with($0, $1) { reader, scanner in
                if let n = Reader.numbers(scanner, 1), n[0] >= 0 { reader.state.lineWidth = n[0] }
            }
        }
        on("gs") { Reader.with($0, $1) { $0.setGraphicsState($1) } }

        on("m") {
            Reader.with($0, $1) { reader, scanner in
                reader.append(Reader.numbers(scanner, 2)) { $0.move(to: CGPoint(x: $1[0], y: $1[1]), transform: $2) }
            }
        }
        on("l") {
            Reader.with($0, $1) { reader, scanner in
                reader.append(Reader.numbers(scanner, 2), continues: true) {
                    $0.addLine(to: CGPoint(x: $1[0], y: $1[1]), transform: $2)
                }
            }
        }
        on("c") {
            Reader.with($0, $1) { reader, scanner in
                reader.append(Reader.numbers(scanner, 6), continues: true) {
                    $0.addCurve(
                        to: CGPoint(x: $1[4], y: $1[5]),
                        control1: CGPoint(x: $1[0], y: $1[1]),
                        control2: CGPoint(x: $1[2], y: $1[3]),
                        transform: $2
                    )
                }
            }
        }
        on("v") {
            Reader.with($0, $1) { reader, scanner in
                // The first control point is where the path stands, which the path holds already transformed.
                reader.append(Reader.numbers(scanner, 4), continues: true) {
                    $0.addCurve(
                        to: CGPoint(x: $1[2], y: $1[3]).applying($2),
                        control1: $0.currentPoint,
                        control2: CGPoint(x: $1[0], y: $1[1]).applying($2)
                    )
                }
            }
        }
        on("y") {
            Reader.with($0, $1) { reader, scanner in
                reader.append(Reader.numbers(scanner, 4), continues: true) {
                    let end = CGPoint(x: $1[2], y: $1[3])
                    $0.addCurve(to: end, control1: CGPoint(x: $1[0], y: $1[1]), control2: end, transform: $2)
                }
            }
        }
        on("re") {
            Reader.with($0, $1) { reader, scanner in
                reader.append(Reader.numbers(scanner, 4)) {
                    $0.addRect(CGRect(x: $1[0], y: $1[1], width: $1[2], height: $1[3]), transform: $2)
                }
            }
        }
        on("h") { Reader.with($0, $1) { reader, _ in reader.closePath() } }
        on("W") { Reader.with($0, $1) { reader, _ in reader.clipsWithPath = true } }
        on("W*") { Reader.with($0, $1) { reader, _ in reader.clipsWithPath = true } }

        on("n") { Reader.with($0, $1) { reader, _ in reader.paint() } }
        on("f") { Reader.with($0, $1) { reader, _ in reader.paint(fill: true) } }
        on("F") { Reader.with($0, $1) { reader, _ in reader.paint(fill: true) } }
        on("f*") { Reader.with($0, $1) { reader, _ in reader.paint(fill: true) } }
        on("S") { Reader.with($0, $1) { reader, _ in reader.paint(stroke: true) } }
        on("s") { Reader.with($0, $1) { reader, _ in reader.paint(stroke: true, close: true) } }
        on("B") { Reader.with($0, $1) { reader, _ in reader.paint(fill: true, stroke: true) } }
        on("B*") { Reader.with($0, $1) { reader, _ in reader.paint(fill: true, stroke: true) } }
        on("b") { Reader.with($0, $1) { reader, _ in reader.paint(fill: true, stroke: true, close: true) } }
        on("b*") { Reader.with($0, $1) { reader, _ in reader.paint(fill: true, stroke: true, close: true) } }

        on("g") { Reader.with($0, $1) { $0.setColor($1, count: 1, space: CGColorSpaceCreateDeviceGray(), \.fill) } }
        on("G") { Reader.with($0, $1) { $0.setColor($1, count: 1, space: CGColorSpaceCreateDeviceGray(), \.stroke) } }
        on("rg") {
            Reader.with($0, $1) { $0.setColor($1, count: 3, space: CGColorSpace(name: CGColorSpace.sRGB), \.fill) }
        }
        on("RG") {
            Reader.with($0, $1) { $0.setColor($1, count: 3, space: CGColorSpace(name: CGColorSpace.sRGB), \.stroke) }
        }
        on("k") { Reader.with($0, $1) { $0.setColor($1, count: 4, space: CGColorSpaceCreateDeviceCMYK(), \.fill) } }
        on("K") { Reader.with($0, $1) { $0.setColor($1, count: 4, space: CGColorSpaceCreateDeviceCMYK(), \.stroke) } }
        on("cs") { Reader.with($0, $1) { $0.setSpace($1, \.fillSpace, \.fill) } }
        on("CS") { Reader.with($0, $1) { $0.setSpace($1, \.strokeSpace, \.stroke) } }
        for name in ["sc", "scn"] {
            on(name) { Reader.with($0, $1) { $0.setColor($1, space: $0.state.fillSpace, \.fill) } }
        }
        for name in ["SC", "SCN"] {
            on(name) { Reader.with($0, $1) { $0.setColor($1, space: $0.state.strokeSpace, \.stroke) } }
        }

        on("Do") { Reader.with($0, $1) { $0.drawObject($1) } }
        for name in ["Tj", "TJ", "'", "\"", "sh"] {
            on(name) { Reader.with($0, $1) { reader, _ in reader.isIncomplete = true } }
        }
    }

    private static func with(
        _ scanner: CGPDFScannerRef,
        _ info: UnsafeMutableRawPointer?,
        _ body: (Reader, CGPDFScannerRef) -> Void
    ) {
        guard let info else { return }
        let reader = Unmanaged<Reader>.fromOpaque(info).takeUnretainedValue()
        reader.operators += 1
        guard !reader.isStopped, reader.operators <= NotesPaperShapes.maxOperators else {
            reader.stop(scanner)
            return
        }
        body(reader, scanner)
        if reader.isStopped { CGPDFScannerStop(scanner) }
    }

    private func stop(_ scanner: CGPDFScannerRef) {
        isStopped = true
        isIncomplete = true
        CGPDFScannerStop(scanner)
    }

    /// The operator's numbers, in the order they are written, or nil if one is missing or out of range.
    private static func numbers(_ scanner: CGPDFScannerRef, _ count: Int) -> [CGFloat]? {
        var values = [CGFloat](repeating: 0, count: count)
        for index in values.indices.reversed() {
            guard CGPDFScannerPopNumber(scanner, &values[index]), values[index].isFinite,
                abs(values[index]) <= 1_000_000
            else { return nil }
        }
        return values
    }

    // MARK: Paths

    private func append(
        _ numbers: [CGFloat]?,
        continues: Bool = false,
        _ add: (CGMutablePath, [CGFloat], CGAffineTransform) -> Void
    ) {
        guard let numbers, !continues || !path.isEmpty else {
            isIncomplete = true
            return
        }
        elements += 1
        guard elements <= NotesPaperShapes.maxPathElements else {
            isStopped = true
            isIncomplete = true
            return
        }
        add(path, numbers, state.transform)
    }

    private func closePath() {
        if !path.isEmpty { path.closeSubpath() }
    }

    private func paint(fill: Bool = false, stroke: Bool = false, close: Bool = false) {
        if close { closePath() }
        let painted = Self.tidied(path)
        path = CGMutablePath()
        let clips = clipsWithPath
        clipsWithPath = false
        if (fill || stroke) && !painted.isEmpty { add(painted, fill: fill, stroke: stroke) }
        if clips {
            let box = painted.isEmpty ? .zero : painted.boundingBoxOfPath
            state.clip = state.clip.map { $0.intersection(box) } ?? box
            if NotesPaperShapes.kind(of: painted) != "rectangle" { state.hasIrregularClip = true }
        }
    }

    private func add(_ painted: CGPath, fill: Bool, stroke: Bool) {
        func color(_ components: [Double]?, _ alpha: Double) -> [Double]? {
            guard let components else {
                // A pattern, or a colour space that can't be read.
                isIncomplete = true
                return nil
            }
            return components + [min(1, max(0, alpha * state.groupAlpha))]
        }
        let transform = state.transform
        let scale = abs(transform.a * transform.d - transform.b * transform.c).squareRoot()
        var shape = NotesPaperShapes.Shape(
            path: painted,
            fill: fill ? color(state.fill, state.fillAlpha) : nil,
            stroke: stroke ? color(state.stroke, state.strokeAlpha) : nil,
            lineWidth: Double(state.lineWidth * scale),
            isClipped: false
        )
        guard shape.fill != nil || shape.stroke != nil else { return }
        let box = painted.boundingBoxOfPath
        if let clip = state.clip {
            guard clip.insetBy(dx: -1, dy: -1).intersects(box) else { return }
            shape.isClipped = state.hasIrregularClip || !clip.insetBy(dx: -1, dy: -1).contains(box)
        }
        // PaperKit fills a shape and then strokes the same path.
        if fill != stroke, stroke, let last = shapes.last, last.stroke == nil, last.path == painted,
            last.isClipped == shape.isClipped
        {
            shapes[shapes.count - 1].stroke = shape.stroke
            shapes[shapes.count - 1].lineWidth = shape.lineWidth
            return
        }
        guard shapes.count < NotesPaperShapes.maxShapes else {
            isStopped = true
            isIncomplete = true
            return
        }
        shapes.append(shape)
    }

    /// The path without the lines of no length and the last bare moves that PaperKit writes.
    private static func tidied(_ path: CGPath) -> CGPath {
        let result = CGMutablePath()
        var start: CGPoint?
        func begin() {
            if let point = start { result.move(to: point) }
            start = nil
        }
        path.applyWithBlock { element in
            let points = element.pointee.points
            switch element.pointee.type {
            case .moveToPoint: start = points[0]
            case .addLineToPoint:
                if points[0] == start ?? result.currentPoint { return }
                begin()
                result.addLine(to: points[0])
            case .addQuadCurveToPoint:
                begin()
                result.addQuadCurve(to: points[1], control: points[0])
            case .addCurveToPoint:
                begin()
                result.addCurve(to: points[2], control1: points[0], control2: points[1])
            case .closeSubpath:
                if start == nil, !result.isEmpty { result.closeSubpath() }
            @unknown default: break
            }
        }
        return result
    }

    // MARK: Colors and resources

    private static func name(_ scanner: CGPDFScannerRef) -> String? {
        var name: UnsafePointer<CChar>?
        guard CGPDFScannerPopName(scanner, &name), let name else { return nil }
        return String(cString: name)
    }

    private static func resource(_ scanner: CGPDFScannerRef, _ category: String, _ name: String) -> CGPDFObjectRef? {
        CGPDFContentStreamGetResource(CGPDFScannerGetContentStream(scanner), category, name)
    }

    private func setSpace(
        _ scanner: CGPDFScannerRef,
        _ space: WritableKeyPath<State, CGColorSpace?>,
        _ color: WritableKeyPath<State, [Double]?>
    ) {
        let name = Self.name(scanner)
        switch name {
        case "DeviceGray": state[keyPath: space] = CGColorSpaceCreateDeviceGray()
        case "DeviceRGB": state[keyPath: space] = CGColorSpace(name: CGColorSpace.sRGB)
        case "DeviceCMYK": state[keyPath: space] = CGColorSpaceCreateDeviceCMYK()
        default:
            state[keyPath: space] = name.flatMap { Self.resource(scanner, "ColorSpace", $0) }
                .flatMap(Self.profileSpace)
        }
        state[keyPath: color] = state[keyPath: space] == nil ? nil : [0, 0, 0]
    }

    /// The colour space of an `[/ICCBased stream]` array.
    private static func profileSpace(_ object: CGPDFObjectRef) -> CGColorSpace? {
        var array: CGPDFArrayRef?
        var family: UnsafePointer<CChar>?
        var stream: CGPDFStreamRef?
        var format = CGPDFDataFormat.raw
        guard CGPDFObjectGetValue(object, .array, &array), let array,
            CGPDFArrayGetName(array, 0, &family), let family, String(cString: family) == "ICCBased",
            CGPDFArrayGetStream(array, 1, &stream), let stream,
            let profile = CGPDFStreamCopyData(stream, &format)
        else { return nil }
        return CGColorSpace(iccData: profile)
    }

    private func setColor(
        _ scanner: CGPDFScannerRef,
        count: Int? = nil,
        space: CGColorSpace?,
        _ color: WritableKeyPath<State, [Double]?>
    ) {
        guard let space, count ?? space.numberOfComponents == space.numberOfComponents,
            let numbers = Self.numbers(scanner, space.numberOfComponents),
            let rgb = CGColorSpace(name: CGColorSpace.sRGB),
            let converted = CGColor(colorSpace: space, components: numbers + [1])?
                .converted(to: rgb, intent: .defaultIntent, options: nil)?.components,
            converted.count >= 3
        else {
            state[keyPath: color] = nil
            return
        }
        state[keyPath: color] = converted.prefix(3).map { min(1, max(0, Double($0))) }
    }

    private func setGraphicsState(_ scanner: CGPDFScannerRef) {
        var values: CGPDFDictionaryRef?
        guard let object = Self.name(scanner).flatMap({ Self.resource(scanner, "ExtGState", $0) }),
            CGPDFObjectGetValue(object, .dictionary, &values), let values
        else { return }
        var number: CGPDFReal = 0
        if CGPDFDictionaryGetNumber(values, "ca", &number) { state.fillAlpha = Double(number) }
        if CGPDFDictionaryGetNumber(values, "CA", &number) { state.strokeAlpha = Double(number) }
        if CGPDFDictionaryGetNumber(values, "LW", &number), number >= 0 { state.lineWidth = number }
    }

    /// Reads the content of a form, which is how a PDF holds a group. Pictures are left out.
    private func drawObject(_ scanner: CGPDFScannerRef) {
        var stream: CGPDFStreamRef?
        var kind: UnsafePointer<CChar>?
        guard let object = Self.name(scanner).flatMap({ Self.resource(scanner, "XObject", $0) }),
            CGPDFObjectGetValue(object, .stream, &stream), let stream,
            let dictionary = CGPDFStreamGetDictionary(stream),
            CGPDFDictionaryGetName(dictionary, "Subtype", &kind), let kind, String(cString: kind) == "Form"
        else { return }
        guard depth < 8 else {
            isIncomplete = true
            return
        }
        let outer = (state, saved)
        depth += 1
        defer {
            (state, saved) = outer
            depth -= 1
        }
        saved = []
        if let matrix = Self.numbers(dictionary, "Matrix", 6) {
            state.transform = CGAffineTransform(
                a: matrix[0],
                b: matrix[1],
                c: matrix[2],
                d: matrix[3],
                tx: matrix[4],
                ty: matrix[5]
            ).concatenating(state.transform)
        }
        if let box = Self.numbers(dictionary, "BBox", 4) {
            let area = CGRect(x: box[0], y: box[1], width: box[2] - box[0], height: box[3] - box[1])
                .standardized.applying(state.transform)
            state.clip = state.clip.map { $0.intersection(area) } ?? area
        }
        var group: CGPDFDictionaryRef?
        if CGPDFDictionaryGetDictionary(dictionary, "Group", &group) {
            // The opacity applies to the group as a whole, and starts afresh inside it.
            state.groupAlpha *= state.fillAlpha
            state.fillAlpha = 1
            state.strokeAlpha = 1
        }
        // A form that names no resources uses its parent's: the lookup passes over its own dictionary, which
        // holds none.
        var resources: CGPDFDictionaryRef?
        if !CGPDFDictionaryGetDictionary(dictionary, "Resources", &resources) { resources = dictionary }
        guard let resources else { return }
        scan(CGPDFContentStreamCreateWithStream(stream, resources, CGPDFScannerGetContentStream(scanner)))
    }

    private static func numbers(_ dictionary: CGPDFDictionaryRef, _ key: String, _ count: Int) -> [CGFloat]? {
        var array: CGPDFArrayRef?
        guard CGPDFDictionaryGetArray(dictionary, key, &array), let array, CGPDFArrayGetCount(array) == count
        else { return nil }
        var values = [CGFloat](repeating: 0, count: count)
        for index in values.indices {
            guard CGPDFArrayGetNumber(array, index, &values[index]), values[index].isFinite else { return nil }
        }
        return values
    }
}
