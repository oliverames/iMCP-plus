import Foundation

/// Stdin reads may split a JSON message or contain several newline-delimited messages.
struct MCPStdinFrames {
    enum Failure: Error { case frameTooLarge }

    static let maximumFrameBytes = 10 * 1024 * 1024
    private var pending = Data()

    mutating func append(_ data: Data) throws -> [Data] {
        pending.append(data)
        var frames: [Data] = []
        while let newline = pending.firstIndex(of: 0x0A) {
            guard pending.distance(from: pending.startIndex, to: newline) <= Self.maximumFrameBytes else {
                throw Failure.frameTooLarge
            }
            var frame = Data(pending[..<newline])
            pending.removeSubrange(...newline)
            guard !frame.allSatisfy({ $0 == 0x20 || $0 == 0x09 || $0 == 0x0D }) else { continue }
            frame.append(0x0A)
            frames.append(frame)
        }
        guard pending.count <= Self.maximumFrameBytes else { throw Failure.frameTooLarge }
        return frames
    }
}
