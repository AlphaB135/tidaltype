import AppKit
import Foundation
import KeyPipeline
import LayoutKit

@MainActor
public final class ServiceHandler: NSObject {
    public static let utf8PlainTextType = NSPasteboard.PasteboardType("public.utf8-plain-text")

    private let secureInputChecker: any SecureInputChecking
    private let currentLanguageProvider: @Sendable () -> Language
    public var onLanguageConverted: (@MainActor (Language) -> Void)?
    private let mapper: LayoutMapper

    public init(
        secureInputChecker: any SecureInputChecking = SystemSecureInputChecker(),
        currentLanguageProvider: @escaping @Sendable () -> Language = { .english },
        onLanguageConverted: (@MainActor (Language) -> Void)? = nil,
        mapper: LayoutMapper = LayoutMapper()
    ) {
        self.secureInputChecker = secureInputChecker
        self.currentLanguageProvider = currentLanguageProvider
        self.onLanguageConverted = onLanguageConverted
        self.mapper = mapper
        super.init()
    }

    @objc(convertSelection:userData:error:)
    public func convertSelection(
        _ pboard: NSPasteboard,
        userData: String?,
        error errorPointer: AutoreleasingUnsafeMutablePointer<NSString?>?
    ) {
        _ = userData
        if secureInputChecker.isSecureInputActive() {
            errorPointer?.pointee = "Selection conversion is disabled while secure input is active." as NSString
            return
        }

        let input = pboard.string(forType: .string) ?? pboard.string(forType: Self.utf8PlainTextType)
        guard let input, !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            errorPointer?.pointee = "No plain text was provided for conversion." as NSString
            return
        }

        let activeLanguage = currentLanguageProvider()
        var (converted, targetLanguage) = SelectionConverter.convertText(
            input,
            currentLanguage: activeLanguage,
            mapper: mapper
        )

        if converted == input && activeLanguage == .thai {
            let hasThaiOrASCIIAlpha = input.unicodeScalars.contains { scalar in
                Self.isThaiScalar(scalar)
                    || (scalar.value >= 0x41 && scalar.value <= 0x5A)
                    || (scalar.value >= 0x61 && scalar.value <= 0x7A)
            }
            let hasASCIIPrintable = input.unicodeScalars.contains { $0.value >= 0x21 && $0.value <= 0x7E }
            if !hasThaiOrASCIIAlpha && hasASCIIPrintable {
                let candidate = mapper.translateString(input, from: .usQwerty, to: .thaiKedmanee)
                if candidate != input && candidate.unicodeScalars.contains(where: Self.isThaiScalar) {
                    converted = candidate
                    targetLanguage = .thai
                }
            }
        }

        guard converted != input else {
            errorPointer?.pointee = "Selection contained no convertible characters." as NSString
            return
        }

        pboard.clearContents()
        pboard.setString(converted, forType: .string)
        onLanguageConverted?(targetLanguage)
    }

    private static func isThaiScalar(_ scalar: Unicode.Scalar) -> Bool {
        scalar.value >= 0x0E00 && scalar.value <= 0x0E7F
    }
}
