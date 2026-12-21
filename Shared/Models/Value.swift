import Foundation
@_exported import enum MCP.Value

extension MCP.Value {
    /// Bytes as JSON carries them between a tool and iMCP: a base64 `data:` URL.
    static func binary(mimeType: String, _ data: Data) -> MCP.Value {
        .string("data:\(mimeType);base64,\(data.base64EncodedString())")
    }

    /// The media type and bytes of a base64 `data:` URL, or `nil` for any other value.
    var binaryValue: (mimeType: String, data: Data)? {
        guard case .string(let text) = self, text.hasPrefix("data:"), let comma = text.firstIndex(of: ",") else {
            return nil
        }
        let header = text[text.index(text.startIndex, offsetBy: 5) ..< comma]
        guard header.hasSuffix(";base64"), let data = Data(base64Encoded: String(text[text.index(after: comma)...]))
        else { return nil }
        return (String(header.dropLast(";base64".count)), data)
    }
}
