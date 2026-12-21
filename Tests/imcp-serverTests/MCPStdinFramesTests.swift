import Foundation
import XCTest

final class MCPStdinFramesTests: XCTestCase {
    private let initialize = Data(
        #"{"jsonrpc":"2.0","id":"request-1","method":"initialize","params":{"protocolVersion":"2025-06-18","clientInfo":{"name":"codex-mcp-client","version":"0.160.0"},"capabilities":{"elicitation":{"form":{}},"roots":{"listChanged":false},"experimental":{"codex/auth-change":{},"legacy":"unchanged"}}}}"#
            .utf8
    )

    func testFragmentedMessageIsReadOnceComplete() throws {
        var frames = MCPStdinFrames()
        for byte in initialize { XCTAssertTrue(try frames.append(Data([byte])).isEmpty) }
        let result = try frames.append(Data([0x0A]))
        XCTAssertEqual(result, [initialize + Data([0x0A])])
    }

    func testBatchedRequestsPreserveOrderAndOtherBytes() throws {
        var frames = MCPStdinFrames()
        let next = Data(#"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#.utf8)
        let newline = Data([0x0A])
        let input = initialize + newline + next + newline
        XCTAssertEqual(
            try frames.append(input),
            [initialize + newline, next + newline]
        )
    }

    func testBlankLinesAndSplitUTF8() throws {
        var frames = MCPStdinFrames()
        XCTAssertTrue(try frames.append(Data(" \t\r\n\n".utf8)).isEmpty)
        let input = Data(#"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"şehir"}}"#.utf8)
        for byte in input { XCTAssertTrue(try frames.append(Data([byte])).isEmpty) }
        XCTAssertEqual(try frames.append(Data([0x0A])), [input + Data([0x0A])])
    }

    func testOversizedUnterminatedFrameFailsClosed() {
        var frames = MCPStdinFrames()
        XCTAssertThrowsError(try frames.append(Data(repeating: 0x61, count: MCPStdinFrames.maximumFrameBytes + 1)))
        XCTAssertEqual(
            MCPServiceLoop.decision(error: MCPStdinFrames.Failure.frameTooLarge, hasReadClientInput: false),
            .terminate
        )
    }

    func testOversizedTerminatedFrameFailsClosed() {
        var frames = MCPStdinFrames()
        var input = Data(repeating: 0x61, count: MCPStdinFrames.maximumFrameBytes + 1)
        input.append(0x0A)
        XCTAssertThrowsError(try frames.append(input))
    }
}
