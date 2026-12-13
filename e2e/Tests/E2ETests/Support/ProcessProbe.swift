import Darwin
import Foundation

public struct ProcessOutput: Sendable {
    public let status: Int32
    public let stdout: String
    public let stderr: String
    public let timedOut: Bool
}

public enum ProcessProbe {
    public static func run(
        executable: String,
        arguments: [String] = [],
        environment: [String: String]? = nil,
        timeoutSeconds: TimeInterval = 15.0
    ) throws -> ProcessOutput {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        if let environment {
            process.environment = environment
        }

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe

        final class LockedDataBox: @unchecked Sendable {
            private let lock = NSLock()
            private var storage = Data()

            func set(_ data: Data) {
                lock.lock()
                storage = data
                lock.unlock()
            }

            func get() -> Data {
                lock.lock()
                defer { lock.unlock() }
                return storage
            }
        }

        let outBox = LockedDataBox()
        let errBox = LockedDataBox()
        let readGroup = DispatchGroup()
        let outHandle = outPipe.fileHandleForReading
        let errHandle = errPipe.fileHandleForReading

        let doneSemaphore = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in
            doneSemaphore.signal()
        }

        try process.run()

        // Drain stdout and stderr concurrently before waiting on termination
        // so subprocesses emitting >64 KB (e.g. `nm` on Mach-O binaries) never deadlock on pipe writes.
        readGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            outBox.set(outHandle.readDataToEndOfFile())
            readGroup.leave()
        }

        readGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            errBox.set(errHandle.readDataToEndOfFile())
            readGroup.leave()
        }

        let waitResult = doneSemaphore.wait(timeout: .now() + timeoutSeconds)
        var timedOut = false
        if waitResult == .timedOut {
            timedOut = true
            process.terminate()
            _ = doneSemaphore.wait(timeout: .now() + 2.0)
        }

        _ = readGroup.wait(timeout: .now() + 2.0)
        let outData = outBox.get()
        let errData = errBox.get()

        return ProcessOutput(
            status: timedOut ? -1 : process.terminationStatus,
            stdout: String(data: outData, encoding: .utf8) ?? "",
            stderr: String(data: errData, encoding: .utf8) ?? "",
            timedOut: timedOut
        )
    }

    public static func undefinedSymbols(inBinaryAt url: URL) throws -> Set<String> {
        let out = try run(executable: "/usr/bin/nm", arguments: ["-u", url.path])
        guard out.status == 0 else {
            return []
        }
        return Set(
            out.stdout
                .split(whereSeparator: \.isNewline)
                .map { String($0).trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
        )
    }

    public static func allSymbols(inObjectAt url: URL) throws -> [String] {
        let out = try run(executable: "/usr/bin/nm", arguments: [url.path])
        guard out.status == 0 else {
            return []
        }
        return out.stdout
            .split(whereSeparator: \.isNewline)
            .map { String($0) }
    }

    public static func demangledSymbols(
        inObjectAt url: URL,
        timeoutSeconds: TimeInterval = 15.0
    ) throws -> [String] {
        let nmOut = try run(executable: "/usr/bin/nm", arguments: [url.path], timeoutSeconds: timeoutSeconds)
        guard nmOut.status == 0, !nmOut.stdout.isEmpty else {
            return []
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        process.arguments = ["swift-demangle"]

        let inPipe = Pipe()
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardInput = inPipe
        process.standardOutput = outPipe
        process.standardError = errPipe

        final class LockedDataBox: @unchecked Sendable {
            private let lock = NSLock()
            private var storage = Data()

            func set(_ data: Data) {
                lock.lock()
                storage = data
                lock.unlock()
            }

            func get() -> Data {
                lock.lock()
                defer { lock.unlock() }
                return storage
            }
        }

        let outBox = LockedDataBox()
        let errBox = LockedDataBox()
        let ioGroup = DispatchGroup()
        let doneSemaphore = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in
            doneSemaphore.signal()
        }

        try process.run()

        let inputData = Data(nmOut.stdout.utf8)
        let writeHandle = inPipe.fileHandleForWriting
        _ = fcntl(writeHandle.fileDescriptor, F_SETNOSIGPIPE, 1)
        ioGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            try? writeHandle.write(contentsOf: inputData)
            try? writeHandle.close()
            ioGroup.leave()
        }

        let outHandle = outPipe.fileHandleForReading
        ioGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            outBox.set(outHandle.readDataToEndOfFile())
            ioGroup.leave()
        }

        let errHandle = errPipe.fileHandleForReading
        ioGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            errBox.set(errHandle.readDataToEndOfFile())
            ioGroup.leave()
        }

        let waitResult = doneSemaphore.wait(timeout: .now() + timeoutSeconds)
        var timedOut = false
        if waitResult == .timedOut {
            timedOut = true
            process.terminate()
            _ = doneSemaphore.wait(timeout: .now() + 2.0)
        }
        if ioGroup.wait(timeout: .now() + timeoutSeconds) == .timedOut && !timedOut {
            timedOut = true
            process.terminate()
            _ = doneSemaphore.wait(timeout: .now() + 2.0)
        }

        guard !timedOut,
              process.terminationStatus == 0,
              let decoded = String(data: outBox.get(), encoding: .utf8) else {
            return nmOut.stdout
                .split(whereSeparator: \.isNewline)
                .map { String($0) }
        }
        return decoded
            .split(whereSeparator: \.isNewline)
            .map { String($0) }
    }

    public static func embeddedStrings(inBinaryAt url: URL) throws -> String {
        let out = try run(executable: "/usr/bin/strings", arguments: [url.path])
        guard out.status == 0 else {
            return ""
        }
        return out.stdout
    }
}
