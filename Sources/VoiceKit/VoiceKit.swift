import Foundation
import LayoutKit
import LocalAuthentication
import Security

public protocol KeychainStoring: Sendable {
    func readAPIKey() throws -> String?
    func saveAPIKey(_ key: String) throws
    func deleteAPIKey() throws
    func hasAPIKey() -> Bool
}

public extension KeychainStoring {
    func hasAPIKey() -> Bool {
        ((try? readAPIKey()) ?? nil) != nil
    }
}

public enum KeychainItemPresence: Equatable, Sendable {
    case missing
    case present(modifiedAt: Date?)
    case unavailable(OSStatus)
}

public enum KeychainError: Error, Sendable, Equatable {
    case unexpectedStatus(OSStatus)
    case invalidUTF8
}

internal protocol KeychainBackend: Sendable {
    func copyMatching(_ query: [String: Any]) -> (OSStatus, Any?)
    func update(_ query: [String: Any], attributes: [String: Any]) -> OSStatus
    func add(_ query: [String: Any]) -> OSStatus
    func delete(_ query: [String: Any]) -> OSStatus
}

private struct SystemKeychainBackend: KeychainBackend {
    func copyMatching(_ query: [String: Any]) -> (OSStatus, Any?) {
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        return (status, item)
    }

    func update(_ query: [String: Any], attributes: [String: Any]) -> OSStatus {
        SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
    }

    func add(_ query: [String: Any]) -> OSStatus {
        SecItemAdd(query as CFDictionary, nil)
    }

    func delete(_ query: [String: Any]) -> OSStatus {
        SecItemDelete(query as CFDictionary)
    }
}

public struct KeychainStore: KeychainStoring {
    public static let defaultService = "tidaltype.gemini-api-key"
    public static let defaultAccount = "mac"

    private static let operationLock = NSLock()
    private static let maxSaveAttempts = 4

    public let service: String
    public let account: String
    private let backend: any KeychainBackend

    public init(service: String = Self.defaultService, account: String = Self.defaultAccount) {
        self.service = service
        self.account = account
        self.backend = SystemKeychainBackend()
    }

    internal init(
        service: String = Self.defaultService,
        account: String = Self.defaultAccount,
        backend: any KeychainBackend
    ) {
        self.service = service
        self.account = account
        self.backend = backend
    }

    /// Checks Keychain item existence using metadata only (`kSecReturnAttributes`) with
    /// non-interactive authentication (`LAContext.interactionNotAllowed = true`) so macOS
    /// never decrypts the secret or displays a Login Keychain password prompt during UI/status checks.
    public func hasAPIKey() -> Bool {
        if case .present = itemPresence() {
            return true
        }
        return false
    }

    public func itemPresence() -> KeychainItemPresence {
        Self.operationLock.lock()
        defer { Self.operationLock.unlock() }

        let authContext = LAContext()
        authContext.interactionNotAllowed = true
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnAttributes as String: true,
            kSecUseAuthenticationContext as String: authContext,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        let (status, item) = backend.copyMatching(query)
        switch status {
        case errSecSuccess:
            let attrs = item as? [String: Any]
            let modifiedAt = attrs?[kSecAttrModificationDate as String] as? Date
            return .present(modifiedAt: modifiedAt)
        case errSecInteractionNotAllowed:
            return .present(modifiedAt: nil)
        case errSecItemNotFound:
            return .missing
        default:
            return .unavailable(status)
        }
    }

    public func readAPIKey() throws -> String? {
        Self.operationLock.lock()
        defer { Self.operationLock.unlock() }

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        let (status, item) = backend.copyMatching(query)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess else {
            throw KeychainError.unexpectedStatus(status)
        }
        guard let data = item as? Data, let key = String(data: data, encoding: .utf8) else {
            throw KeychainError.invalidUTF8
        }
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    public func saveAPIKey(_ key: String) throws {
        Self.operationLock.lock()
        defer { Self.operationLock.unlock() }

        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            try performDeleteAPIKey()
            return
        }
        guard let data = trimmed.data(using: .utf8) else {
            throw KeychainError.invalidUTF8
        }

        let baseQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let authContext = LAContext()
        authContext.interactionNotAllowed = true
        var updateQuery = baseQuery
        updateQuery[kSecUseAuthenticationContext as String] = authContext

        let updateAttributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]

        for attempt in 0..<Self.maxSaveAttempts {
            var updateStatus = backend.update(updateQuery, attributes: updateAttributes)
            if updateStatus == errSecParam {
                let fallbackAttributes: [String: Any] = [kSecValueData as String: data]
                updateStatus = backend.update(updateQuery, attributes: fallbackAttributes)
            }

            if updateStatus == errSecSuccess {
                return
            }

            if updateStatus == errSecInteractionNotAllowed || updateStatus == errSecAuthFailed {
                try performDeleteAPIKey()
            } else if updateStatus != errSecItemNotFound {
                throw KeychainError.unexpectedStatus(updateStatus)
            }

            var addQuery = baseQuery
            addQuery[kSecValueData as String] = data
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly

            var addStatus = backend.add(addQuery)
            if addStatus == errSecParam {
                addQuery.removeValue(forKey: kSecAttrAccessible as String)
                addStatus = backend.add(addQuery)
            }

            if addStatus == errSecSuccess {
                return
            }
            if addStatus == errSecDuplicateItem && attempt + 1 < Self.maxSaveAttempts {
                continue
            }
            throw KeychainError.unexpectedStatus(addStatus)
        }
    }

    public func deleteAPIKey() throws {
        Self.operationLock.lock()
        defer { Self.operationLock.unlock() }
        try performDeleteAPIKey()
    }

    private func performDeleteAPIKey() throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let status = backend.delete(query)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainError.unexpectedStatus(status)
        }
    }
}

public enum SecretScrubber {
    private static let rfc3986Unreserved = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))

    public static func scrub(_ text: String, apiKey: String? = nil) -> String {
        var result = text
        if let apiKey, !apiKey.isEmpty {
            result = result.replacingOccurrences(of: apiKey, with: "[REDACTED]")

            if let queryEncoded = apiKey.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
               queryEncoded != apiKey,
               !queryEncoded.isEmpty {
                result = result.replacingOccurrences(
                    of: queryEncoded,
                    with: "[REDACTED]",
                    options: .caseInsensitive
                )
            }

            if let strictEncoded = apiKey.addingPercentEncoding(withAllowedCharacters: rfc3986Unreserved),
               strictEncoded != apiKey,
               !strictEncoded.isEmpty {
                result = result.replacingOccurrences(
                    of: strictEncoded,
                    with: "[REDACTED]",
                    options: .caseInsensitive
                )
            }
        }

        result = result.replacingOccurrences(
            of: #"([?&]key=)[^&\s"'>`]+"#,
            with: "$1[REDACTED]",
            options: .regularExpression
        )
        result = result.replacingOccurrences(
            of: #"(?i)("?x-goog-api-key"?\s*[:=]\s*")[^"]*(")"#,
            with: "$1[REDACTED]$2",
            options: .regularExpression
        )
        result = result.replacingOccurrences(
            of: #"(?i)("?authorization"?\s*[:=]\s*"(?:bearer\s+)?)[^"]*(")"#,
            with: "$1[REDACTED]$2",
            options: .regularExpression
        )
        result = result.replacingOccurrences(
            of: #"(?i)("?x-goog-api-key"?\s*[:=]\s*)[^\s"';,}]+"#,
            with: "$1[REDACTED]",
            options: .regularExpression
        )
        result = result.replacingOccurrences(
            of: #"(?i)("?authorization"?\s*[:=]\s*(?:bearer\s+)?)[^\s"';,}]+"#,
            with: "$1[REDACTED]",
            options: .regularExpression
        )
        return result
    }
}

public struct TranscriptEdit: Equatable, Sendable {
    public let backspaceCount: Int
    public let insertText: String

    public var isNoOp: Bool {
        backspaceCount == 0 && insertText.isEmpty
    }

    public init(backspaceCount: Int, insertText: String) {
        self.backspaceCount = backspaceCount
        self.insertText = insertText
    }
}

public struct TranscriptDiffer: Sendable {
    private var lastTyped: String = ""

    public init() {}

    public mutating func update(target: String, isFinal: Bool) -> TranscriptEdit {
        update(target: target, isFinal: isFinal, deletionGranularity: .graphemeCluster)
    }

    public mutating func update(
        target: String,
        isFinal: Bool,
        deletionGranularity: DeletionGranularity
    ) -> TranscriptEdit {
        let commonCount = zip(lastTyped, target).prefix { $0 == $1 }.count
        let removedSuffix = lastTyped.dropFirst(commonCount)
        let backspaces: Int = switch deletionGranularity {
        case .unicodeScalar:
            removedSuffix.unicodeScalars.count
        case .graphemeCluster:
            removedSuffix.count
        }
        let insert = String(target.dropFirst(commonCount))
        lastTyped = isFinal ? "" : target
        return TranscriptEdit(backspaceCount: backspaces, insertText: insert)
    }

    public mutating func reset() {
        lastTyped = ""
    }
}

public protocol GeminiLiveTransport: Sendable {
    func sendText(_ text: String) async throws
    func receiveText() async throws -> String
    func close() async
}

public enum VoiceSessionState: Equatable, Sendable {
    case idle
    case connecting
    case listening
    case finishing
    case error(String)
}
