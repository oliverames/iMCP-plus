import Foundation

/// Stdin reads may split a JSON message or contain several newline-delimited messages.
struct MCPStdinFrames {
    enum Failure: Error { case frameTooLarge }

    static let maximumFrameBytes = 10 * 1024 * 1024
    private var pending = Data()

    mutating func append(_ data: Data) throws -> [Data] {
        // What was pending holds no newline, so only the new bytes are searched.
        var searchStart = pending.endIndex
        pending.append(data)
        var frames: [Data] = []
        var cursor = pending.startIndex
        while let newline = pending[searchStart...].firstIndex(of: 0x0A) {
            var frame = Data(pending[cursor ..< newline])
            cursor = pending.index(after: newline)
            searchStart = cursor
            guard frame.count <= Self.maximumFrameBytes else { throw Failure.frameTooLarge }
            guard !frame.allSatisfy({ $0 == 0x20 || $0 == 0x09 || $0 == 0x0D }) else { continue }
            frame.append(0x0A)
            frames.append(frame)
        }
        pending.removeSubrange(pending.startIndex ..< cursor)
        guard pending.count <= Self.maximumFrameBytes else { throw Failure.frameTooLarge }
        return frames
    }
}
