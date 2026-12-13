import AppKit
import Foundation

public enum StatusBarIconKind: String, Equatable, Sendable {
    case idle = "MenuBarIdle"
    case listening = "MenuBarListening"
    case disabled = "MenuBarDisabled"
    case warning = "MenuBarWarning"

    public var fallbackSymbolName: String {
        switch self {
        case .idle:
            return "keyboard"
        case .listening:
            return "waveform"
        case .disabled:
            return "keyboard.badge.ellipsis"
        case .warning:
            return "exclamationmark.triangle"
        }
    }
}

@MainActor
public final class StatusBarIconLoader {
    public static let iconPointSize = NSSize(width: 18, height: 18)

    private var cache: [StatusBarIconKind: NSImage] = [:]
    private let searchDirectories: [URL]

    public init(bundle: Bundle = .main, extraSearchDirectories: [URL] = []) {
        var dirs: [URL] = []
        if let resourceURL = bundle.resourceURL {
            dirs.append(resourceURL.appendingPathComponent("Icons/MenuBar", isDirectory: true))
        }
        dirs.append(contentsOf: extraSearchDirectories)
        let cwdIcons = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
            .appendingPathComponent("Resources/Icons/MenuBar", isDirectory: true)
        dirs.append(cwdIcons)
        self.searchDirectories = dirs
    }

    public func image(for kind: StatusBarIconKind, accessibilityDescription: String) -> NSImage? {
        if kind == .warning {
            let symbol = NSImage(
                systemSymbolName: kind.fallbackSymbolName,
                accessibilityDescription: accessibilityDescription
            )
            symbol?.isTemplate = true
            return symbol
        }

        if let cached = cache[kind] {
            cached.accessibilityDescription = accessibilityDescription
            return cached
        }

        if let loaded = loadMultiScaleTemplateImage(baseName: kind.rawValue, accessibilityDescription: accessibilityDescription) {
            cache[kind] = loaded
            return loaded
        }

        let fallback = NSImage(
            systemSymbolName: kind.fallbackSymbolName,
            accessibilityDescription: accessibilityDescription
        )
        fallback?.isTemplate = true
        return fallback
    }

    public func loadMultiScaleTemplateImage(baseName: String, accessibilityDescription: String) -> NSImage? {
        let fm = FileManager.default
        for directory in searchDirectories {
            var isDir = ObjCBool(false)
            guard fm.fileExists(atPath: directory.path, isDirectory: &isDir), isDir.boolValue else {
                continue
            }

            var reps: [NSBitmapImageRep] = []
            for suffix in ["", "@2x", "@3x"] {
                let fileURL = directory.appendingPathComponent("\(baseName)\(suffix).png")
                guard fm.fileExists(atPath: fileURL.path),
                      let data = try? Data(contentsOf: fileURL),
                      let rep = NSBitmapImageRep(data: data) else {
                    continue
                }
                rep.size = Self.iconPointSize
                reps.append(rep)
            }

            if !reps.isEmpty {
                let image = NSImage(size: Self.iconPointSize)
                for rep in reps {
                    image.addRepresentation(rep)
                }
                image.isTemplate = true
                image.accessibilityDescription = accessibilityDescription
                return image
            }
        }
        return nil
    }
}
