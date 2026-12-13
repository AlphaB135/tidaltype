import Foundation
import LangEngine
import LayoutKit

public struct UserDictImportReport: Equatable, Sendable {
    public let filesProcessed: Int
    public let englishAdded: Int
    public let thaiAdded: Int
    public let englishSkipped: Int
    public let thaiSkipped: Int
    public let ignoredLines: Int

    public init(
        filesProcessed: Int,
        englishAdded: Int,
        thaiAdded: Int,
        englishSkipped: Int,
        thaiSkipped: Int,
        ignoredLines: Int = 0
    ) {
        self.filesProcessed = filesProcessed
        self.englishAdded = englishAdded
        self.thaiAdded = thaiAdded
        self.englishSkipped = englishSkipped
        self.thaiSkipped = thaiSkipped
        self.ignoredLines = ignoredLines
    }

    public var totalAdded: Int {
        englishAdded + thaiAdded
    }

    public var totalSkipped: Int {
        englishSkipped + thaiSkipped
    }

    public var summaryText: String {
        if filesProcessed == 0 {
            return "No .txt word list files were found."
        }
        return "Imported \(englishAdded) English and \(thaiAdded) Thai words from \(filesProcessed) file(s) (\(totalSkipped) already present)."
    }
}

public struct UserDictionaryImporter: Sendable {
    public init() {}

    public func resolveImportFiles(
        from urls: [URL],
        fileManager: FileManager = .default
    ) -> [URL] {
        var resolvedFiles: [URL] = []
        var seen: Set<URL> = []

        func appendIfEligible(_ candidate: URL) {
            var isDir = ObjCBool(false)
            guard fileManager.fileExists(atPath: candidate.path, isDirectory: &isDir), !isDir.boolValue else {
                return
            }
            guard candidate.pathExtension.lowercased() == "txt" else {
                return
            }
            let resolved = candidate.resolvingSymlinksInPath()
            let isRegular = (try? resolved.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
            guard isRegular else { return }

            let key = resolved.standardizedFileURL
            if seen.insert(key).inserted {
                resolvedFiles.append(candidate.standardizedFileURL)
            }
        }

        for url in urls {
            var isDir = ObjCBool(false)
            guard fileManager.fileExists(atPath: url.path, isDirectory: &isDir) else {
                continue
            }
            if isDir.boolValue {
                let children = (try? fileManager.contentsOfDirectory(
                    at: url,
                    includingPropertiesForKeys: [.isRegularFileKey],
                    options: [.skipsHiddenFiles]
                )) ?? []
                let sorted = children.sorted { $0.lastPathComponent < $1.lastPathComponent }
                for child in sorted {
                    appendIfEligible(child)
                }
            } else {
                appendIfEligible(url)
            }
        }

        return resolvedFiles
    }

    public static func filenameLanguageHint(for url: URL) -> Language? {
        let name = url.lastPathComponent.lowercased()
        if name == "user.en.txt"
            || name == "words_en.txt"
            || name == "en.txt"
            || name.hasSuffix(".en.txt")
            || name.hasSuffix("_en.txt") {
            return .english
        }
        if name == "user.th.txt"
            || name == "words_th.txt"
            || name == "th.txt"
            || name.hasSuffix(".th.txt")
            || name.hasSuffix("_th.txt") {
            return .thai
        }
        return nil
    }

    public static func classifyLanguage(for word: String, filenameHint: Language?) -> Language? {
        var hasThai = false
        var hasLatin = false
        for scalar in word.unicodeScalars {
            let value = scalar.value
            if (0x0E00...0x0E7F).contains(value) {
                hasThai = true
            } else if (0x41...0x5A).contains(value) || (0x61...0x7A).contains(value) {
                hasLatin = true
            }
            if hasThai && hasLatin {
                break
            }
        }
        if hasThai && !hasLatin {
            return .thai
        }
        if hasLatin && !hasThai {
            return .english
        }
        return filenameHint
    }

    @discardableResult
    public func importUserDictionaries(
        from urls: [URL],
        englishDictionary: UserDictionary,
        thaiDictionary: UserDictionary,
        englishFilter: TrieFilter? = nil,
        thaiFilter: TrieFilter? = nil,
        fileManager: FileManager = .default
    ) throws -> UserDictImportReport {
        let files = resolveImportFiles(from: urls, fileManager: fileManager)

        var englishCandidates: [String] = []
        var thaiCandidates: [String] = []
        var ignoredLines = 0

        for fileURL in files {
            let hint = Self.filenameLanguageHint(for: fileURL)
            let lines = try WordlistLoader.loadLines(from: fileURL)
            for word in lines {
                switch Self.classifyLanguage(for: word, filenameHint: hint) {
                case .english:
                    englishCandidates.append(word)
                case .thai:
                    thaiCandidates.append(word)
                case nil:
                    ignoredLines += 1
                }
            }
        }

        let addedEnglish = try englishDictionary.learnWords(englishCandidates)
        if !addedEnglish.isEmpty {
            _ = englishFilter?.learnWords(addedEnglish)
        }
        let addedThai = try thaiDictionary.learnWords(thaiCandidates)
        if !addedThai.isEmpty {
            _ = thaiFilter?.learnWords(addedThai)
        }

        return UserDictImportReport(
            filesProcessed: files.count,
            englishAdded: addedEnglish.count,
            thaiAdded: addedThai.count,
            englishSkipped: englishCandidates.count - addedEnglish.count,
            thaiSkipped: thaiCandidates.count - addedThai.count,
            ignoredLines: ignoredLines
        )
    }
}
