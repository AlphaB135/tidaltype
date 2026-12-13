import Foundation

public struct TempWorkspace: Sendable {
    public let directoryURL: URL

    public init(prefix: String = "tidaltype-e2e") throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        self.directoryURL = url
    }

    @discardableResult
    public func writeFile(relativePath: String, content: String) throws -> URL {
        let fileURL = directoryURL.appendingPathComponent(relativePath)
        let parent = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        try content.write(to: fileURL, atomically: true, encoding: .utf8)
        return fileURL
    }

    public func readFile(relativePath: String) throws -> String {
        let fileURL = directoryURL.appendingPathComponent(relativePath)
        return try String(contentsOf: fileURL, encoding: .utf8)
    }

    public func cleanup() {
        try? FileManager.default.removeItem(at: directoryURL)
    }

    public static func withDirectory<T>(
        prefix: String = "tidaltype-e2e",
        _ body: (TempWorkspace) throws -> T
    ) throws -> T {
        let workspace = try TempWorkspace(prefix: prefix)
        defer { workspace.cleanup() }
        return try body(workspace)
    }
}
