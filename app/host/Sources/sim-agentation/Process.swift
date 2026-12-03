import Foundation

/// A command that failed, with what it wrote to stderr.
struct CommandError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

/// Runs blocking work (subprocesses, file and PDF reads) off Swift's
/// cooperative thread pool.
func blocking<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { continuation in
        // Linux: an unprivileged process can't raise a thread's priority, and
        // libdispatch logs each try.
        #if os(Linux)
        let queue = DispatchQueue.global()
        #else
        let queue = DispatchQueue.global(qos: .userInitiated)
        #endif
        queue.async {
            continuation.resume(with: Result { try body() })
        }
    }
}

/// Runs a command and returns its stdout; throws its stderr when it fails.
func run(_ command: [String]) throws -> String {
    let task = Process()
    task.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    task.arguments = command
    let stdout = Pipe(), stderr = Pipe()
    task.standardOutput = stdout
    task.standardError = stderr
    task.standardInput = FileHandle.nullDevice
    try task.run()
    // Drain stderr concurrently so neither pipe can fill up and stall the child.
    nonisolated(unsafe) var errorData = Data()
    let group = DispatchGroup()
    group.enter()
    DispatchQueue.global().async {
        errorData = stderr.fileHandleForReading.readDataToEndOfFile()
        group.leave()
    }
    let out = stdout.fileHandleForReading.readDataToEndOfFile()
    group.wait()
    task.waitUntilExit()
    if task.terminationStatus != 0 {
        let message = String(decoding: errorData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        throw CommandError(message.isEmpty ? "\(command[0]) exited \(task.terminationStatus)" : message)
    }
    return String(decoding: out, as: UTF8.self)
}
