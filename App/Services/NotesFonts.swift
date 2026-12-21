import Foundation

/// The font names and sizes that a note's stored text carries, which TopoText does not decode.
///
/// A note's contents are a gzip-compressed protocol buffer (see TopoText's NoteStore.md). A run's font is
/// `AttributeRun` field 3: `name` [1] and `point size` [2], a float. The field layout follows the Notes
/// engine's `notes_proto.py` (MIT, Federico Viticci; see App/THIRD-PARTY-NOTICES.md).
struct NotesFonts: Equatable, Sendable {
    struct Font: Equatable, Sendable {
        var name: String?
        var size: Double?
    }

    struct Span: Equatable, Sendable {
        /// Where the span starts and ends, in UTF-16 code units of `text`.
        var range: Range<Int>
        var font: Font
    }

    let text: String
    /// The spans that name a font or a size, in text order.
    let spans: [Span]

    init(text: String, spans: [Span]) {
        self.text = text
        self.spans = spans
    }

    /// Nil when the data is not a note's contents.
    init?(noteData: Data) {
        guard let plain = Self.gunzip(noteData),
            let note = Wire(plain).bytes(2).flatMap({ Wire($0).bytes(3) }).map(Wire.init),
            let text = note.bytes(2).map({ String(decoding: $0, as: UTF8.self) })
        else { return nil }
        let length = text.utf16.count
        var spans: [Span] = []
        var offset = 0
        for run in note.all(5).map(Wire.init) {
            let end = offset + min(length - offset, Int(clamping: run.integer(1) ?? 0))
            if end > offset, let stored = run.bytes(3).map(Wire.init) {
                let name = stored.bytes(1).map { String(decoding: $0, as: UTF8.self) }
                let size = stored.float(2).map(Double.init)
                let font = Font(
                    name: name?.isEmpty == false ? name : nil,
                    size: size.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
                )
                if font != Font() { spans.append(Span(range: offset ..< end, font: font)) }
            }
            offset = end
        }
        self.init(text: text, spans: spans)
    }

    /// The pieces of a run that starts at `start`, each with the one font it has, or nil.
    func pieces(of run: String, startingAt start: Int) -> [(text: String, font: Font?)] {
        let units = run as NSString
        let end = start + units.length
        var pieces: [(text: String, font: Font?)] = []
        var position = start
        func add(to stop: Int, font: Font?) {
            guard stop > position else { return }
            pieces.append((units.substring(with: NSRange(location: position - start, length: stop - position)), font))
            position = stop
        }
        for span in spans where span.range.upperBound > start && span.range.lowerBound < end {
            add(to: span.range.lowerBound, font: nil)
            add(to: min(end, span.range.upperBound), font: span.font)
        }
        add(to: end, font: nil)
        return pieces
    }

    /// The data of a gzip member (RFC 1952). Foundation's `.zlib` reads the bare DEFLATE stream inside.
    private static func gunzip(_ data: Data) -> Data? {
        let bytes = [UInt8](data)
        guard bytes.count > 18, bytes[0] == 0x1F, bytes[1] == 0x8B, bytes[2] == 8 else { return nil }
        let flags = bytes[3]
        var index = 10
        if flags & 4 != 0 {
            index += 2 + Int(bytes[index]) + Int(bytes[index + 1]) << 8
        }
        // The original name, then a comment, each ended by a zero byte.
        for flag in [UInt8(8), 16] where flags & flag != 0 {
            guard index < bytes.count, let zero = bytes[index...].firstIndex(of: 0) else { return nil }
            index = zero + 1
        }
        if flags & 2 != 0 { index += 2 }
        guard index < bytes.count - 8 else { return nil }
        return try? (Data(bytes[index ..< bytes.count - 8]) as NSData).decompressed(using: .zlib) as Data
    }

    /// The fields of one protocol buffer message. Reading stops at the first field that is not well formed.
    private struct Wire {
        private enum Field {
            case integer(UInt64)
            case fixed32(UInt32)
            case bytes(Data)
        }

        private var fields: [(number: UInt64, value: Field)] = []

        init(_ data: Data) {
            var index = data.startIndex
            func varint() -> UInt64? {
                var value: UInt64 = 0
                for shift in stride(from: UInt64(0), to: 64, by: 7) {
                    guard index < data.endIndex else { return nil }
                    let byte = data[index]
                    index += 1
                    value |= UInt64(byte & 0x7F) << shift
                    if byte & 0x80 == 0 { return value }
                }
                return nil
            }
            func take(_ count: UInt64) -> Data? {
                guard count <= UInt64(data.endIndex - index) else { return nil }
                defer { index += Int(count) }
                return data[index ..< index + Int(count)]
            }
            while index < data.endIndex, let key = varint() {
                switch key & 7 {
                case 0:
                    guard let value = varint() else { return }
                    fields.append((key >> 3, .integer(value)))
                case 1:
                    guard take(8) != nil else { return }
                case 2:
                    guard let count = varint(), let value = take(count) else { return }
                    fields.append((key >> 3, .bytes(value)))
                case 5:
                    guard let value = take(4) else { return }
                    fields.append((key >> 3, .fixed32(value.reversed().reduce(0) { $0 << 8 | UInt32($1) })))
                default:
                    return
                }
            }
        }

        func all(_ number: UInt64) -> [Data] {
            fields.compactMap { field in
                if field.number == number, case .bytes(let value) = field.value { return value }
                return nil
            }
        }

        func bytes(_ number: UInt64) -> Data? { all(number).first }

        func integer(_ number: UInt64) -> UInt64? {
            for field in fields where field.number == number {
                if case .integer(let value) = field.value { return value }
            }
            return nil
        }

        func float(_ number: UInt64) -> Float? {
            for field in fields where field.number == number {
                if case .fixed32(let value) = field.value { return Float(bitPattern: value) }
            }
            return nil
        }
    }
}
