import Foundation
import Darwin

public struct CommandResult: Sendable {
    public var status: Int32
    var bytes: Data
    public var stdout: String {
        get { String(decoding: bytes, as: UTF8.self) }
        set { bytes = Data(newValue.utf8) }
    }
    package init(status: Int32, stdout: String, stderr: String, timedOut: Bool) {
        self.init(status: status, bytes: Data(stdout.utf8), stderr: stderr, timedOut: timedOut)
    }
    init(status: Int32, bytes: Data, stderr: String, timedOut: Bool) {
        self.status = status; self.bytes = bytes; self.stderr = stderr; self.timedOut = timedOut
    }
    public var stderr: String
    public var timedOut: Bool
    public var ok: Bool { status == 0 && !timedOut }
    public var lines: [Substring] { stdout.split(separator: "\n", omittingEmptySubsequences: true) }
}

/// Runs external commands. A protocol so the selftest can substitute canned answers.
public protocol CommandRunner: Sendable {
    var scheduled: Bool { get }
    func which(_ name: String) -> String?
    func run(_ name: String, _ args: [String], timeout: TimeInterval) -> CommandResult
}

public extension CommandRunner {
    var scheduled: Bool { false }
    func run(_ name: String, _ args: [String]) -> CommandResult { run(name, args, timeout: 15) }
}

/// Runs one external command with a hard timeout, a fixed PATH and a minimal environment.
public struct Shell: CommandRunner {
    public let binPaths: [String]
    public let home: URL
    public let scheduled: Bool

    public init(binPaths: [String], home: URL, scheduled: Bool = false) {
        self.scheduled = scheduled
        self.binPaths = binPaths.map { $0.hasPrefix("~") ? home.path + $0.dropFirst() : $0 }
        self.home = home
    }

    public func which(_ name: String) -> String? {
        let candidates = name.hasPrefix("/") ? [name] : binPaths.map { ($0 as NSString).appendingPathComponent(name) }
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    public func run(_ name: String, _ args: [String], timeout: TimeInterval) -> CommandResult {
        guard let exe = which(name) else {
            return CommandResult(status: 127, stdout: "", stderr: "\(name): not found in \(binPaths.joined(separator: ":"))", timedOut: false)
        }
        let process = Process()
        if scheduled { process.qualityOfService = .background }
        process.executableURL = URL(fileURLWithPath: exe)
        process.arguments = args
        process.environment = ["HOME": home.path, "PATH": binPaths.joined(separator: ":"), "LANG": "C", "TERM": "dumb"]
        process.standardInput = FileHandle.nullDevice
        let stdout = Pipe(), stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        do { try process.run() } catch {
            return CommandResult(status: 126, stdout: "", stderr: "\(exe): \(error.localizedDescription)", timedOut: false)
        }

        // Process.waitUntilExit spins the current run loop. Wait on the exit notification instead.
        let output = PipeDrain(stdout: stdout, stderr: stderr, scheduled: scheduled)
        let timedOut = finished.wait(timeout: .now() + timeout) == .timedOut
        if timedOut {
            if process.isRunning { process.terminate() }
            finished.wait()
        }
        output.finish()
        return CommandResult(status: process.terminationStatus, bytes: output.stdout, stderr: output.stderr, timedOut: timedOut)
    }
}

/// Reads both pipes on background threads and hands the bytes back under a lock.
private final class PipeDrain: @unchecked Sendable {
    private let lock = NSLock()
    private let group = DispatchGroup()
    private var out = Data(), err = Data()

    private let queue: DispatchQueue

    init(stdout: Pipe, stderr: Pipe, scheduled: Bool) {
        queue = DispatchQueue.global(qos: scheduled ? .background : .default)
        read(stdout) { [self] d in lock.lock(); out = d; lock.unlock() }
        read(stderr) { [self] d in lock.lock(); err = d; lock.unlock() }
    }

    private func read(_ pipe: Pipe, into store: @escaping @Sendable (Data) -> Void) {
        group.enter()
        queue.async { [group] in store(pipe.fileHandleForReading.readDataToEndOfFile()); group.leave() }
    }

    func finish() { group.wait() }
    var stdout: Data { lock.lock(); defer { lock.unlock() }; return out }
    var stderr: String { lock.lock(); defer { lock.unlock() }; return String(decoding: err, as: UTF8.self) }
}
