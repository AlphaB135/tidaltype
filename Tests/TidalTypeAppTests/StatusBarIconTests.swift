import AppKit
import Foundation
import Testing
@testable import TidalTypeAppCore

@Suite("StatusBarIconLoader")
struct StatusBarIconTests {
    @Test("StatusBarIconLoader loads 1x, 2x, and 3x 18pt template PNG representations")
    @MainActor
    func loadsMultiScaleMenuBarTemplateIcons() throws {
        let repoIconsDir = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Resources/Icons/MenuBar", isDirectory: true)

        let loader = StatusBarIconLoader(extraSearchDirectories: [repoIconsDir])

        for kind in [StatusBarIconKind.idle, .listening, .disabled] {
            let image = try #require(loader.image(for: kind, accessibilityDescription: kind.rawValue))
            #expect(image.isTemplate == true)
            #expect(image.size == StatusBarIconLoader.iconPointSize)
            #expect(image.representations.count == 3)
            let pixelWidths = Set(image.representations.map(\.pixelsWide))
            #expect(pixelWidths == Set([18, 36, 54]))
        }
    }
}
