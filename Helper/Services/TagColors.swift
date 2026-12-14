import Darwin
import Foundation

// The colors that the person gave Finder tags.
//
// Finder keeps its tag list in iCloud key-value storage, which the sandboxed app can't read, and the Mac Catalyst
// helper has no tag API of its own. The system applies that list whenever a file is tagged by name, so the helper
// has `osascript` tag a scratch file of its own with the names and reads back the colors the system stored.
// The names go to the script as arguments, never as script text.

enum TagColors {
    static let osascriptPath = "/usr/bin/osascript"
    static let tagsAttribute = "com.apple.metadata:_kMDItemUserTags"
    static let timeoutSeconds = 15

    static let script = """
        ObjC.import("Foundation");
        function run(argv) {
            const url = $.NSURL.fileURLWithPath(argv[0]);
            if (!url.setResourceValueForKeyError($(argv.slice(1)), $.NSURLTagNamesKey, null)) {
                throw new Error("The scratch file couldn't be tagged.");
            }
            return "";
        }
        """

    static func perform(
        _ request: TagColorsRequest,
        workDirectory: URL = FileManager.default.temporaryDirectory
    ) -> TagColorsResponse {
        let names = request.names
        guard names.count <= TagColorsRequest.maximumNames else {
            return .failure("At most \(TagColorsRequest.maximumNames) tag names can be looked up at once.")
        }
        guard names.allSatisfy({ !$0.isEmpty && !$0.contains(where: \.isNewline) && $0.utf8.count <= 255 }) else {
            return .failure("A tag name is empty, too long, or has a line break.")
        }
        guard !names.isEmpty else { return TagColorsResponse(colors: [:], error: nil) }

        let probe = workDirectory.appendingPathComponent("iMCP-tag-colors-\(UUID().uuidString)")
        guard FileManager.default.createFile(atPath: probe.path, contents: nil) else {
            return .failure("The helper couldn't create a scratch file.")
        }
        defer { try? FileManager.default.removeItem(at: probe) }

        do {
            let child = try SpawnedProcess(
                executable: osascriptPath,
                arguments: ["-l", "JavaScript", "-e", script, probe.path] + names,
                environment: ShortcutSigning.environment
            )
            Darwin.close(child.input)
            let pid = child.processIdentifier
            let timeout = DispatchWorkItem { kill(pid, SIGKILL) }
            DispatchQueue.global().asyncAfter(deadline: .now() + .seconds(timeoutSeconds), execute: timeout)
            defer { timeout.cancel() }
            Thread.detachNewThread { SpawnedProcess.drain(child.output) { _ in } }
            var errorData = Data()
            SpawnedProcess.drain(child.error) { errorData.append($0) }
            let status = child.wait()
            guard status == 0 else {
                let message =
                    String(data: errorData, encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                return .failure("Finder's tag colors couldn't be read: \(message.isEmpty ? "exit \(status)" : message)")
            }
        } catch {
            return .failure(error.localizedDescription)
        }
        return TagColorsResponse(colors: colors(at: probe.path), error: nil)
    }

    /// The colors stored on a file's tags, by name, leaving out tags without a color.
    static func colors(at path: String) -> [String: Int] {
        let size = getxattr(path, tagsAttribute, nil, 0, 0, 0)
        guard size > 0 else { return [:] }
        var data = Data(count: size)
        let read = data.withUnsafeMutableBytes { getxattr(path, tagsAttribute, $0.baseAddress, size, 0, 0) }
        guard read > 0,
            let entries = try? PropertyListSerialization.propertyList(from: data.prefix(read), format: nil)
                as? [String]
        else { return [:] }
        var colors: [String: Int] = [:]
        for entry in entries {
            let parts = entry.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2, let color = Int(parts[1]), (1 ... 7).contains(color) else { continue }
            colors[String(parts[0])] = color
        }
        return colors
    }
}
