import Foundation

public enum TestRepoPaths {
    public static var e2eRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Support
            .deletingLastPathComponent() // E2ETests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // e2e
    }

    public static var repoRoot: URL {
        e2eRoot.deletingLastPathComponent()
    }

    public static var wordlistsDir: URL {
        repoRoot.appendingPathComponent("Resources/Wordlists", isDirectory: true)
    }

    public static var packagingDir: URL {
        repoRoot.appendingPathComponent("Packaging", isDirectory: true)
    }

    public static var scriptsDir: URL {
        repoRoot.appendingPathComponent("scripts", isDirectory: true)
    }

    public static var sourcesDir: URL {
        repoRoot.appendingPathComponent("Sources", isDirectory: true)
    }

    public static var docsDir: URL {
        repoRoot.appendingPathComponent("docs", isDirectory: true)
    }

    public static var geminiSpikeDocURL: URL {
        docsDir.appendingPathComponent("gemini-live-spike.md")
    }

    public static var appBundleURL: URL {
        repoRoot.appendingPathComponent("build/TidalType.app", isDirectory: true)
    }

    public static var appBinaryURL: URL {
        appBundleURL.appendingPathComponent("Contents/MacOS/TidalTypeApp")
    }

    public static var appInfoPlistURL: URL {
        appBundleURL.appendingPathComponent("Contents/Info.plist")
    }

    public static var appWordlistsDir: URL {
        appBundleURL.appendingPathComponent("Contents/Resources/Wordlists", isDirectory: true)
    }

    public static var entitlementsURL: URL {
        packagingDir.appendingPathComponent("TidalType.entitlements")
    }

    public static var infoPlistTemplateURL: URL {
        packagingDir.appendingPathComponent("Info.plist.template")
    }

    public static var e2eDebugProductsDir: URL {
        e2eRoot.appendingPathComponent(".build/debug", isDirectory: true)
    }

    public static var rootDebugProductsDir: URL {
        repoRoot.appendingPathComponent(".build/debug", isDirectory: true)
    }

    public static func liveSpikeCLIURL() -> URL? {
        let candidates = [
            rootDebugProductsDir.appendingPathComponent("LiveSpikeCLI"),
            e2eDebugProductsDir.appendingPathComponent("LiveSpikeCLI"),
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    private final class BundleAnchor {}

    public static func objectFileURL(named name: String) -> URL? {
        var candidateDirs: [URL] = [
            Bundle(for: BundleAnchor.self).bundleURL.deletingLastPathComponent(),
        ]
        if let activeBundleDir = Bundle.allBundles
            .first(where: { $0.bundleURL.pathExtension == "xctest" })?
            .bundleURL
            .deletingLastPathComponent(),
           !candidateDirs.contains(activeBundleDir) {
            candidateDirs.append(activeBundleDir)
        }
        if !candidateDirs.contains(e2eDebugProductsDir) {
            candidateDirs.append(e2eDebugProductsDir)
        }

        for dir in candidateDirs {
            let candidate = dir.appendingPathComponent("\(name).o")
            if FileManager.default.fileExists(atPath: candidate.path) {
                return candidate
            }
        }
        return nil
    }
}
