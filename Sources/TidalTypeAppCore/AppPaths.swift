import Foundation

public struct AppPaths: Sendable, Equatable {
    public let appSupportDirectory: URL

    public init(
        appSupportDirectory: URL
    ) {
        self.appSupportDirectory = appSupportDirectory
    }

    public static func live(fileManager: FileManager = .default) -> AppPaths {
        let baseSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
                .appendingPathComponent("Library/Application Support", isDirectory: true)
        return AppPaths(
            appSupportDirectory: baseSupport.appendingPathComponent("TidalType", isDirectory: true)
        )
    }

    public var englishUserDictURL: URL {
        appSupportDirectory.appendingPathComponent("user.en.txt", isDirectory: false)
    }

    public var thaiUserDictURL: URL {
        appSupportDirectory.appendingPathComponent("user.th.txt", isDirectory: false)
    }

    public var perAppRulesURL: URL {
        appSupportDirectory.appendingPathComponent("per-app-rules.json", isDirectory: false)
    }

    public var autoLearnStateURL: URL {
        appSupportDirectory.appendingPathComponent("auto-learn-state.json", isDirectory: false)
    }
}
