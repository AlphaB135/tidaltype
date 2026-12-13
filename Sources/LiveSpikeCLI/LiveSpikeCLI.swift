import AVFoundation
import Foundation
import VoiceKit

@main
struct LiveSpikeCLI {
    static func main() async {
        setbuf(stdout, nil)
        let args = Array(CommandLine.arguments.dropFirst())
        let probeFilter = parseProbeArg(args)

        do {
            let keychain = KeychainStore()
            guard let apiKey = try keychain.readAPIKey(), !apiKey.isEmpty else {
                fputs("error: missing Gemini API key in Keychain (service: \(KeychainStore.defaultService), account: \(KeychainStore.defaultAccount))\n", stderr)
                Foundation.exit(1)
            }

            let tempDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("tidaltype-spike-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            defer {
                try? FileManager.default.removeItem(at: tempDir)
            }

            print("=== TidalType LiveSpikeCLI ===")
            print("Keychain lookup succeeded (key redacted).")
            print("Generating 16 kHz PCM16 LE mono speech fixtures via say + afconvert + AVAudioFile...")

            let enAudio = try AudioFixtureGenerator.generatePCM16(
                text: "Hello, testing TidalType voice transcription with Kubernetes.",
                voice: "Samantha",
                fileStem: "en",
                in: tempDir
            )
            let thAudio = try AudioFixtureGenerator.generatePCM16(
                text: "สวัสดีครับ ทดสอบระบบพิมพ์ด้วยเสียงไทดัลไทป์",
                voice: "Kanya",
                fileStem: "th",
                in: tempDir
            )

            let silence300ms = Data(count: 16_000 * 2 * 300 / 1000)
            var mixedAudio = Data()
            mixedAudio.append(thAudio.speechOnlyPCM)
            mixedAudio.append(silence300ms)
            mixedAudio.append(enAudio.pcmWithTail)

            print("EN fixture: speechBytes=\(enAudio.speechOnlyPCM.count), totalWith500msTail=\(enAudio.pcmWithTail.count), riffFLLRDetected=\(enAudio.detectedFLLRChunk)")
            print("TH fixture: speechBytes=\(thAudio.speechOnlyPCM.count), totalWith500msTail=\(thAudio.pcmWithTail.count), riffFLLRDetected=\(thAudio.detectedFLLRChunk)")
            print("Mixed TH+EN fixture: totalBytes=\(mixedAudio.count)")

            let runner = SpikeRunner(apiKey: apiKey)

            var winningAudioField: AudioPayloadStyle = .audio

            if probeFilter == "all" || probeFilter == "p1" {
                print("\n--- P1: Endpoint + Auth + Setup Baseline ---")
                await runner.runSetupProbe(label: "P1b-v1beta-headerKey", version: "v1beta", mode: "VERBATIM", languageCodes: [])
                await runner.runSetupProbe(label: "P1c-v1alpha-headerKey", version: "v1alpha", mode: "VERBATIM", languageCodes: [])
            }

            if probeFilter == "all" || probeFilter == "p2" {
                print("\n--- P2: Audio Payload Field (audio vs mediaChunks) ---")
                let rAudio = await runner.runTranscriptionProbe(
                    label: "P2a-realtimeInput.audio",
                    version: "v1beta",
                    audioStyle: .audio,
                    mode: "VERBATIM",
                    languageCodes: [],
                    customVocabulary: [],
                    pcmData: enAudio.pcmWithTail
                )
                let rMedia = await runner.runTranscriptionProbe(
                    label: "P2b-realtimeInput.mediaChunks",
                    version: "v1beta",
                    audioStyle: .mediaChunks,
                    mode: "VERBATIM",
                    languageCodes: [],
                    customVocabulary: [],
                    pcmData: enAudio.pcmWithTail
                )
                if !rAudio.receivedTranscript && rMedia.receivedTranscript {
                    winningAudioField = .mediaChunks
                }
            }

            if probeFilter == "all" || probeFilter == "p3" {
                print("\n--- P3: VERBATIM vs SMART + Raw Server Frame Schema ---")
                await runner.runTranscriptionProbe(
                    label: "P3a-VERBATIM-en",
                    version: "v1beta",
                    audioStyle: winningAudioField,
                    mode: "VERBATIM",
                    languageCodes: [],
                    customVocabulary: [],
                    pcmData: enAudio.pcmWithTail
                )
                await runner.runTranscriptionProbe(
                    label: "P3b-SMART-en",
                    version: "v1beta",
                    audioStyle: winningAudioField,
                    mode: "SMART",
                    languageCodes: [],
                    customVocabulary: [],
                    pcmData: enAudio.pcmWithTail
                )
            }

            if probeFilter == "all" || probeFilter == "p4" {
                print("\n--- P4: Thai + Mixed Thai/English + customVocabulary (small & 1000-term) ---")
                await runner.runTranscriptionProbe(
                    label: "P4a-TH-autoLang-smallVocab",
                    version: "v1beta",
                    audioStyle: winningAudioField,
                    mode: "SMART",
                    languageCodes: [],
                    customVocabulary: ["TidalType", "macOS", "สวัสดี", "ไทดัลไทป์", "พารากอน", "Kubernetes", "กรุงเทพ"],
                    pcmData: thAudio.pcmWithTail
                )
                let vocab1000 = buildVocab1000()
                await runner.runTranscriptionProbe(
                    label: "P4b-Mixed-thTH-enUS-1000Vocab",
                    version: "v1beta",
                    audioStyle: winningAudioField,
                    mode: "SMART",
                    languageCodes: ["th-TH", "en-US"],
                    customVocabulary: vocab1000,
                    pcmData: mixedAudio
                )
            }

            if probeFilter == "all" || probeFilter == "p5" {
                print("\n--- P5: Invalid Mode Error / Close Code Check ---")
                await runner.runSetupProbe(label: "P5-invalidMode", version: "v1beta", mode: "INVALID_MODE", languageCodes: [])
            }

            print("\n=== Spike Complete ===")
        } catch {
            let message = SecretScrubber.scrub(String(describing: error), apiKey: nil)
            fputs("error: \(message)\n", stderr)
            Foundation.exit(1)
        }
    }

    private static func parseProbeArg(_ args: [String]) -> String {
        if let idx = args.firstIndex(of: "--probe"), idx + 1 < args.count {
            return args[idx + 1].lowercased()
        }
        return "all"
    }

    private static func buildVocab1000() -> [String] {
        var terms = ["TidalType", "macOS", "Kubernetes", "ไทดัลไทป์", "สวัสดี", "กรุงเทพ", "พารากอน"]
        var index = terms.count
        while terms.count < 1000 {
            terms.append("Term\(index)")
            index += 1
        }
        return terms
    }
}

enum AudioPayloadStyle: String {
    case audio
    case mediaChunks
}

private enum SpikeReceiveError: Error {
    case timedOut
}

struct AudioFixture {
    let speechOnlyPCM: Data
    let pcmWithTail: Data
    let detectedFLLRChunk: Bool
}

enum AudioFixtureError: Error {
    case commandFailed(String, Int32, String)
    case emptyPCM
    case unsupportedBuffer
}

enum AudioFixtureGenerator {
    static func generatePCM16(
        text: String,
        voice: String,
        fileStem: String,
        in directory: URL
    ) throws -> AudioFixture {
        let aiffURL = directory.appendingPathComponent("\(fileStem).aiff")
        let wavURL = directory.appendingPathComponent("\(fileStem).wav")

        try runProcess("/usr/bin/say", arguments: ["-v", voice, "-o", aiffURL.path, text])
        try runProcess("/usr/bin/afconvert", arguments: ["-f", "WAVE", "-d", "LEI16@16000", "-c", "1", aiffURL.path, wavURL.path])

        let wavBytes = try Data(contentsOf: wavURL)
        let riffScan = try extractPCMFromRIFFWave(wavBytes)

        // Append 500 ms zero PCM16 silence tail (16000 samples/sec * 2 bytes * 0.5s = 16000 bytes).
        var withTail = Data()
        withTail.append(riffScan.pcmData)
        withTail.append(Data(count: 16_000))
        return AudioFixture(speechOnlyPCM: riffScan.pcmData, pcmWithTail: withTail, detectedFLLRChunk: riffScan.detectedFLLR)
    }

    private static func extractPCMFromRIFFWave(_ data: Data) throws -> (pcmData: Data, detectedFLLR: Bool) {
        guard data.count >= 12,
              String(data: data[0..<4], encoding: .ascii) == "RIFF",
              String(data: data[8..<12], encoding: .ascii) == "WAVE" else {
            throw AudioFixtureError.unsupportedBuffer
        }

        var offset = 12
        var detectedFLLR = false
        var verifiedFmt = false

        while offset + 8 <= data.count {
            let chunkID = String(data: data[offset..<(offset + 4)], encoding: .ascii) ?? ""
            let chunkSize = Int(readUInt32LE(data, at: offset + 4))
            let payloadStart = offset + 8
            let payloadEnd = payloadStart + chunkSize
            guard payloadEnd <= data.count else {
                throw AudioFixtureError.unsupportedBuffer
            }

            if chunkID == "FLLR" {
                detectedFLLR = true
            } else if chunkID == "fmt " {
                guard chunkSize >= 16 else { throw AudioFixtureError.unsupportedBuffer }
                let audioFormat = readUInt16LE(data, at: payloadStart)
                let channels = readUInt16LE(data, at: payloadStart + 2)
                let sampleRate = readUInt32LE(data, at: payloadStart + 4)
                let bitsPerSample = readUInt16LE(data, at: payloadStart + 14)
                guard audioFormat == 1, channels == 1, sampleRate == 16_000, bitsPerSample == 16 else {
                    throw AudioFixtureError.unsupportedBuffer
                }
                verifiedFmt = true
            } else if chunkID == "data" {
                guard verifiedFmt, chunkSize > 0 else {
                    throw AudioFixtureError.emptyPCM
                }
                return (data.subdata(in: payloadStart..<payloadEnd), detectedFLLR)
            }

            offset = payloadEnd + (chunkSize % 2)
        }

        throw AudioFixtureError.emptyPCM
    }

    private static func readUInt16LE(_ data: Data, at offset: Int) -> UInt16 {
        UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    private static func readUInt32LE(_ data: Data, at offset: Int) -> UInt32 {
        UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }

    private static func runProcess(_ executable: String, arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let errPipe = Pipe()
        process.standardError = errPipe
        try process.run()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        if process.terminationStatus != 0 {
            let errStr = String(data: errData, encoding: .utf8) ?? ""
            throw AudioFixtureError.commandFailed(executable, process.terminationStatus, errStr)
        }
    }
}

struct ProbeOutcome {
    let setupSucceeded: Bool
    let receivedTranscript: Bool
}

final class SpikeRunner: @unchecked Sendable {
    private let apiKey: String
    private let model = "models/gemini-transcribe-live-1"
    private let session: URLSession

    init(apiKey: String) {
        self.apiKey = apiKey
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 45
        self.session = URLSession(configuration: config)
    }

    private func scrub(_ text: String) -> String {
        SecretScrubber.scrub(text, apiKey: apiKey)
    }

    private func makeWebSocketTask(version: String) -> URLSessionWebSocketTask {
        let base = "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.\(version).GenerativeService.BidiGenerateContent"
        let url = URL(string: base)!
        var request = URLRequest(url: url)
        request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        return session.webSocketTask(with: request)
    }

    private func buildSetupJSON(
        mode: String,
        languageCodes: [String],
        customVocabulary: [String]
    ) throws -> String {
        var transcription: [String: Any] = [
            "languageCodes": languageCodes,
            "mode": mode,
        ]
        if !customVocabulary.isEmpty {
            transcription["customVocabulary"] = customVocabulary
        }
        let payload: [String: Any] = [
            "setup": [
                "model": model,
                "generationConfig": [
                    "responseModalities": ["TEXT"]
                ],
                "inputAudioTranscription": transcription,
            ]
        ]
        let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        return String(data: data, encoding: .utf8)!
    }

    @discardableResult
    func runSetupProbe(
        label: String,
        version: String,
        mode: String,
        languageCodes: [String]
    ) async -> ProbeOutcome {
        let task = makeWebSocketTask(version: version)
        let t0 = ContinuousClock.now
        task.resume()

        do {
            let setupJSON = try buildSetupJSON(mode: mode, languageCodes: languageCodes, customVocabulary: [])
            try await task.send(.string(setupJSON))
            let firstMessage = try await receiveWithTimeout(task: task, seconds: 10)
            let elapsedMs = elapsedMilliseconds(since: t0)
            print("[\(label)] setup response (\(elapsedMs) ms): \(scrub(firstMessage))")
            task.cancel(with: .normalClosure, reason: nil)
            let isSetupComplete = firstMessage.contains("setupComplete")
            return ProbeOutcome(setupSucceeded: isSetupComplete, receivedTranscript: false)
        } catch {
            let elapsedMs = elapsedMilliseconds(since: t0)
            let closeCode = task.closeCode.rawValue
            let closeReason = task.closeReason.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            print("[\(label)] failed after \(elapsedMs) ms | closeCode=\(closeCode) | closeReason=\(scrub(closeReason)) | error=\(scrub(String(describing: error)))")
            task.cancel(with: .normalClosure, reason: nil)
            return ProbeOutcome(setupSucceeded: false, receivedTranscript: false)
        }
    }

    @discardableResult
    func runTranscriptionProbe(
        label: String,
        version: String,
        audioStyle: AudioPayloadStyle,
        mode: String,
        languageCodes: [String],
        customVocabulary: [String],
        pcmData: Data
    ) async -> ProbeOutcome {
        let task = makeWebSocketTask(version: version)
        let tConnect = ContinuousClock.now
        task.resume()

        do {
            let setupJSON = try buildSetupJSON(mode: mode, languageCodes: languageCodes, customVocabulary: customVocabulary)
            try await task.send(.string(setupJSON))

            let setupReply = try await receiveWithTimeout(task: task, seconds: 10)
            let setupMs = elapsedMilliseconds(since: tConnect)
            guard setupReply.contains("setupComplete") else {
                print("[\(label)] setup failed (\(setupMs) ms): \(scrub(setupReply))")
                task.cancel(with: .normalClosure, reason: nil)
                return ProbeOutcome(setupSucceeded: false, receivedTranscript: false)
            }
            print("[\(label)] setupComplete (\(setupMs) ms): \(scrub(setupReply))")

            let chunkSize = 3_200 // 100 ms @ 16 kHz PCM16 mono
            let tStreamStart = ContinuousClock.now
            var firstTranscriptMs: Int?
            var finalTranscriptMs: Int?
            var receivedTranscript = false

            let streamEnded = LockedFlag()

            let receiveTask = Task { () -> [String] in
                var frames: [String] = []
                var sawFinalTranscript = false
                var sawGenerationComplete = false
                var sawActivityEnd = false
                while !Task.isCancelled {
                    let timeoutSecs: Double
                    if sawActivityEnd || sawGenerationComplete {
                        timeoutSecs = 1.5
                    } else if streamEnded.get() {
                        timeoutSecs = 3.0
                    } else {
                        timeoutSecs = 12.0
                    }
                    do {
                        let msg = try await receiveWithTimeout(task: task, seconds: timeoutSecs)
                        let ms = elapsedMilliseconds(since: tStreamStart)
                        let line = "t+\(ms)ms: \(scrub(msg))"
                        print("  [rx] \(line)")
                        frames.append(line)
                        if msg.contains("\"inputTranscription\"") {
                            sawFinalTranscript = true
                        }
                        if msg.contains("\"generationComplete\"") {
                            sawGenerationComplete = true
                        }
                        if msg.contains("ACTIVITY_END") || msg.contains("turnComplete") {
                            sawActivityEnd = true
                        }
                        if sawFinalTranscript && sawGenerationComplete {
                            break
                        }
                    } catch {
                        let closeCode = task.closeCode.rawValue
                        let closeReason = task.closeReason.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                        let endLine = "receive-end: closeCode=\(closeCode) closeReason=\(scrub(closeReason)) err=\(scrub(String(describing: error)))"
                        print("  [rx] \(endLine)")
                        frames.append(endLine)
                        break
                    }
                }
                return frames
            }

            let clock = ContinuousClock()
            var nextDeadline = clock.now
            var offset = 0
            while offset < pcmData.count {
                let end = min(offset + chunkSize, pcmData.count)
                let slice = pcmData[offset..<end]
                let b64 = slice.base64EncodedString()
                let frameObj: [String: Any]
                switch audioStyle {
                case .audio:
                    frameObj = [
                        "realtimeInput": [
                            "audio": [
                                "mimeType": "audio/pcm;rate=16000",
                                "data": b64,
                            ]
                        ]
                    ]
                case .mediaChunks:
                    frameObj = [
                        "realtimeInput": [
                            "mediaChunks": [
                                [
                                    "mimeType": "audio/pcm;rate=16000",
                                    "data": b64,
                                ]
                            ]
                        ]
                    ]
                }
                let frameData = try JSONSerialization.data(withJSONObject: frameObj)
                let frameStr = String(data: frameData, encoding: .utf8)!
                try await task.send(.string(frameStr))
                offset = end
                let chunkDuration = Duration.microseconds(Int64(slice.count) * 1_000_000 / 32_000)
                nextDeadline = nextDeadline.advanced(by: chunkDuration)
                if nextDeadline > clock.now {
                    try await Task.sleep(until: nextDeadline, clock: clock)
                } else {
                    nextDeadline = clock.now
                }
            }

            let tEndSignalMs = elapsedMilliseconds(since: tStreamStart)
            streamEnded.set(true)
            print("[\(label)] sent audioStreamEnd at t+\(tEndSignalMs)ms")
            let endPayload = #"{"realtimeInput":{"audioStreamEnd":true}}"#
            try await task.send(.string(endPayload))

            let rawFrames = await receiveTask.value

            for line in rawFrames {
                if line.contains("interimInputTranscription") || line.contains("\"inputTranscription\"") {
                    receivedTranscript = true
                    if let plusIdx = line.firstIndex(of: "+"),
                       let msIdx = line.range(of: "ms:")?.lowerBound,
                       let msVal = Int(line[line.index(after: plusIdx)..<msIdx]) {
                        if firstTranscriptMs == nil {
                            firstTranscriptMs = msVal
                        }
                        if line.contains("\"inputTranscription\"") {
                            finalTranscriptMs = msVal
                        }
                    }
                }
            }

            let flushLatencyMs = finalTranscriptMs.map { $0 - tEndSignalMs }
            print("[\(label)] frames=\(rawFrames.count) receivedTranscript=\(receivedTranscript) firstTranscriptMs=\(firstTranscriptMs.map(String.init) ?? "none") finalTranscriptMs=\(finalTranscriptMs.map(String.init) ?? "none") flushLatencyMs=\(flushLatencyMs.map(String.init) ?? "none")")

            task.cancel(with: .normalClosure, reason: nil)
            return ProbeOutcome(setupSucceeded: true, receivedTranscript: receivedTranscript)
        } catch {
            let closeCode = task.closeCode.rawValue
            let closeReason = task.closeReason.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            print("[\(label)] error: closeCode=\(closeCode) closeReason=\(scrub(closeReason)) err=\(scrub(String(describing: error)))")
            task.cancel(with: .normalClosure, reason: nil)
            return ProbeOutcome(setupSucceeded: false, receivedTranscript: false)
        }
    }

    private func receiveWithTimeout(task: URLSessionWebSocketTask, seconds: Double) async throws -> String {
        try await withTaskCancellationHandler {
            try await withThrowingTaskGroup(of: String.self) { group in
                group.addTask {
                    let message = try await task.receive()
                    switch message {
                    case .string(let text):
                        return text
                    case .data(let data):
                        return String(data: data, encoding: .utf8) ?? "<binary \(data.count) bytes>"
                    @unknown default:
                        return "<unknown message>"
                    }
                }
                group.addTask {
                    try await Task.sleep(for: .seconds(seconds))
                    task.cancel(with: .normalClosure, reason: "spike idle timeout".data(using: .utf8))
                    throw SpikeReceiveError.timedOut
                }
                defer { group.cancelAll() }
                guard let first = try await group.next() else {
                    throw SpikeReceiveError.timedOut
                }
                return first
            }
        } onCancel: {
            task.cancel(with: .normalClosure, reason: nil)
        }
    }

    private func elapsedMilliseconds(since start: ContinuousClock.Instant) -> Int {
        let d = start.duration(to: ContinuousClock.now)
        let secondsMs = Double(d.components.seconds) * 1000.0
        let attoMs = Double(d.components.attoseconds) / 1_000_000_000_000_000.0
        return Int((secondsMs + attoMs).rounded())
    }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    func set(_ newValue: Bool) {
        lock.lock()
        value = newValue
        lock.unlock()
    }

    func get() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}
