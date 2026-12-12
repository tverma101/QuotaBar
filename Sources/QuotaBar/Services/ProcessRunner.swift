import Foundation
import Darwin

struct ProcessResult: Sendable, Equatable {
    var exitCode: Int32
    var stdout: String
    var stderr: String

    var succeeded: Bool { exitCode == 0 }
}

protocol ProcessRunning: Sendable {
    func run(
        executable: String,
        arguments: [String],
        environment: [String: String],
        timeout: TimeInterval
    ) throws -> ProcessResult

    /// Runs a child with a private stdin payload. Implementations that do not support stdin may
    /// continue to handle nil input through the default implementation.
    func run(
        executable: String,
        arguments: [String],
        environment: [String: String],
        standardInput: Data?,
        timeout: TimeInterval
    ) throws -> ProcessResult

    /// Delivers complete stdout lines as they arrive. Stderr still belongs to the process result.
    func run(
        executable: String,
        arguments: [String],
        environment: [String: String],
        timeout: TimeInterval,
        onStdoutLine: @escaping @Sendable (Data) -> Void
    ) throws -> ProcessResult
}

extension ProcessRunning {
    func run(
        executable: String,
        arguments: [String],
        environment: [String: String],
        standardInput: Data?,
        timeout: TimeInterval
    ) throws -> ProcessResult {
        guard standardInput == nil else {
            throw ProcessRunnerError.standardInputUnsupported
        }
        return try run(
            executable: executable,
            arguments: arguments,
            environment: environment,
            timeout: timeout
        )
    }

    func run(
        executable: String,
        arguments: [String],
        environment: [String: String],
        timeout: TimeInterval,
        onStdoutLine: @escaping @Sendable (Data) -> Void
    ) throws -> ProcessResult {
        let result = try run(executable: executable, arguments: arguments, environment: environment, timeout: timeout)
        for line in result.stdout.utf8.split(separator: 0x0A) {
            onStdoutLine(Data(line))
        }
        return result
    }
}

struct SystemProcessRunner: ProcessRunning {
    /// Ignore SIGPIPE process-wide (once). A write to a pipe whose reader has exited raises
    /// SIGPIPE; Darwin delivers it process-wide, so blocking it on the writer thread does not
    /// protect other threads, and the default disposition would kill this whole app (e.g. a
    /// child exiting before consuming its stdin payload). Ignored, the write simply fails with
    /// EPIPE. Children inherit the disposition; their own pipe writes then fail with EPIPE
    /// instead of dying silently, which their error handling already treats as failure.
    private static let sigpipeIgnoreInstalled: Void = {
        signal(SIGPIPE, SIG_IGN)
        return ()
    }()
    func run(
        executable: String,
        arguments: [String],
        environment: [String: String],
        timeout: TimeInterval
    ) throws -> ProcessResult {
        try run(
            executable: executable,
            arguments: arguments,
            environment: environment,
            standardInput: nil,
            timeout: timeout
        )
    }

    func run(
        executable: String,
        arguments: [String],
        environment: [String: String],
        standardInput: Data?,
        timeout: TimeInterval
    ) throws -> ProcessResult {
        try run(
            executable: executable, arguments: arguments, environment: environment,
            standardInput: standardInput, timeout: timeout, onStdoutLine: nil
        )
    }

    func run(
        executable: String,
        arguments: [String],
        environment: [String: String],
        timeout: TimeInterval,
        onStdoutLine: @escaping @Sendable (Data) -> Void
    ) throws -> ProcessResult {
        try run(
            executable: executable, arguments: arguments, environment: environment,
            standardInput: nil, timeout: timeout, onStdoutLine: onStdoutLine
        )
    }

    private func run(
        executable: String,
        arguments: [String],
        environment: [String: String],
        standardInput: Data?,
        timeout: TimeInterval,
        onStdoutLine: (@Sendable (Data) -> Void)?
    ) throws -> ProcessResult {
        _ = Self.sigpipeIgnoreInstalled
        let process = Process()
        if executable.hasPrefix("/") {
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
        } else {
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.arguments = [executable] + arguments
        }
        if !environment.isEmpty {
            process.environment = ProcessInfo.processInfo.environment.merging(environment) { _, new in new }
        }

        // Debug-only, basename + arg count only: arg *values* can carry paths/identifiers, so they
        // are never logged here.
        AppLog.debug(.subprocess, "launch \((executable as NSString).lastPathComponent) (\(arguments.count) args)")

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        let inputPipe = standardInput.map { _ in Pipe() }
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        process.standardInput = inputPipe

        // Drain both pipes on background queues, started BEFORE the child runs. A child that writes
        // more than the OS pipe buffer (~64KB) would otherwise block on write, never exit, and trip the
        // timeout below — reading only after exit deadlocks. (`ps -ax -o command=` alone is ~240KB.)
        let output = SubprocessOutput()
        let drained = DispatchGroup()
        if let onStdoutLine {
            drainLines(stdoutPipe.fileHandleForReading, group: drained, consume: onStdoutLine)
        } else {
            drain(stdoutPipe.fileHandleForReading, into: output, isStdout: true, group: drained)
        }
        drain(stderrPipe.fileHandleForReading, into: output, isStdout: false, group: drained)

        // Register before `run()` so an instantly-exiting child can't race the waiter. Check task
        // cancellation while waiting: local database scans and superseded refreshes must not leave a
        // sqlite3 subprocess running for its full timeout after their owner has been cancelled.
        let exited = DispatchGroup()
        exited.enter()
        process.terminationHandler = { _ in exited.leave() }

        try process.run()

        // Deliver stdin from a background queue, like the drains. Writing it synchronously on
        // this thread blocks until the child consumes a >64KB payload, which bypasses the
        // deadline/cancellation checks below (and kills this process with SIGPIPE when the
        // child exits first). The writer owns closing the write handle exactly once; a failed
        // write (child exited or closed stdin early) is logged, and the child's own exit
        // status/stderr remain the result.
        let inputDone = DispatchGroup()
        if let standardInput, let inputPipe {
            inputDone.enter()
            DispatchQueue.global(qos: .utility).async {
                defer { inputDone.leave() }
                Self.writeStandardInput(standardInput, to: inputPipe.fileHandleForWriting)
            }
        }

        // After the tree is killed/exited the writer fails with EPIPE and finishes; bound the
        // wait anyway so a grandchild holding the stdin read end open can't wedge the caller.
        let settleInputWriter = {
            if inputDone.wait(timeout: .now() + 1) != .success {
                AppLog.warn(.subprocess, "stdin writer for \(executable) still blocked after child exit")
            }
        }

        let deadline = DispatchTime.now() + timeout
        while true {
            if Task<Never, Never>.isCancelled {
                terminate(
                    process,
                    pipeReaders: [stdoutPipe.fileHandleForReading, stderrPipe.fileHandleForReading],
                    exited: exited,
                    drained: drained
                )
                settleInputWriter()
                throw CancellationError()
            }
            let now = DispatchTime.now()
            guard now < deadline else {
                terminate(
                    process,
                    pipeReaders: [stdoutPipe.fileHandleForReading, stderrPipe.fileHandleForReading],
                    exited: exited,
                    drained: drained
                )
                settleInputWriter()
                throw ProcessRunnerError.timedOut(executable: executable, timeout: timeout)
            }
            let remaining = Double(deadline.uptimeNanoseconds - now.uptimeNanoseconds) / 1_000_000_000
            if exited.wait(timeout: .now() + min(remaining, 0.1)) == .success { break }
        }

        process.waitUntilExit()
        settleInputWriter()
        drained.wait()
        if Task<Never, Never>.isCancelled { throw CancellationError() }
        AppLog.debug(.subprocess, "exit \(process.terminationStatus)")
        return ProcessResult(exitCode: process.terminationStatus, stdout: output.stdoutString, stderr: output.stderrString)
    }

    /// Write the full payload, then close the handle exactly once (this writer owns it; nothing
    /// else may close it or the fd could be recycled under us). Relies on `sigpipeIgnoreInstalled`:
    /// with SIGPIPE ignored, a child that exits or closes stdin early fails the write with EPIPE
    /// (caught and logged below) instead of killing this process.
    private static func writeStandardInput(_ data: Data, to handle: FileHandle) {
        defer { try? handle.close() }
        do {
            try handle.write(contentsOf: data)
        } catch {
            AppLog.debug(.subprocess, "stdin write to child failed: \(error)")
        }
    }

    /// Read a pipe to EOF on a background queue, accumulating into `output`. Started before the child
    /// runs so the pipe is continuously drained and can never fill (EOF arrives when the child exits and
    /// closes its write end).
    private func drain(_ handle: FileHandle, into output: SubprocessOutput, isStdout: Bool, group: DispatchGroup) {
        let box = FileHandleBox(handle)
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            let data = box.handle.readDataToEndOfFile()
            if isStdout { output.setStdout(data) } else { output.setStderr(data) }
            group.leave()
        }
    }

    private func drainLines(
        _ handle: FileHandle, group: DispatchGroup, consume: @escaping @Sendable (Data) -> Void
    ) {
        let box = FileHandleBox(handle)
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            defer { group.leave() }
            let descriptor = box.handle.fileDescriptor
            var line = Data()
            var buffer = [UInt8](repeating: 0, count: 64 * 1_024)
            // FileHandle can wait to fill a requested read on a pipe. A single read syscall
            // passes short writes through immediately, even if the worker remains busy.
            while true {
                let count = buffer.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, $0.count) }
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { break }
                var start = 0
                for newline in 0..<count where buffer[newline] == 0x0A {
                    line.append(contentsOf: buffer[start..<newline])
                    consume(line)
                    line.removeAll(keepingCapacity: true)
                    start = newline + 1
                }
                line.append(contentsOf: buffer[start..<count])
            }
            if !line.isEmpty { consume(line) }
        }
    }

    private func terminateProcessTree(rootPID: Int32) {
        let children = childPIDs(of: rootPID)
        for child in children {
            terminateProcessTree(rootPID: child)
        }
        kill(rootPID, SIGTERM)
        for child in children {
            kill(child, SIGKILL)
        }
    }

    private func terminate(
        _ process: Process,
        pipeReaders: [FileHandle],
        exited: DispatchGroup,
        drained: DispatchGroup
    ) {
        terminateProcessTree(rootPID: process.processIdentifier)
        if process.isRunning { process.terminate() }
        if exited.wait(timeout: .now() + 0.1) == .timedOut, process.isRunning {
            kill(process.processIdentifier, SIGKILL)
        }
        process.waitUntilExit()
        guard drained.wait(timeout: .now() + 1) == .timedOut else { return }

        // A detached descendant can inherit stdout/stderr after the process-tree snapshot. Do not
        // let its open pipe keep a cancelled refresh blocked forever.
        for reader in pipeReaders { try? reader.close() }
        if drained.wait(timeout: .now() + 1) == .timedOut {
            AppLog.warn(.subprocess, "terminated subprocess left an output pipe open after cancellation")
        }
    }

    private func childPIDs(of pid: Int32) -> [Int32] {
        let pgrep = Process()
        pgrep.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        pgrep.arguments = ["-P", String(pid)]
        let pipe = Pipe()
        pgrep.standardOutput = pipe
        pgrep.standardError = Pipe()
        do {
            try pgrep.run()
            pgrep.waitUntilExit()
        } catch {
            return []
        }

        let text = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        return text
            .split(whereSeparator: \.isNewline)
            .compactMap { Int32($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }
}

enum ProcessRunnerError: Error, LocalizedError, Equatable {
    case timedOut(executable: String, timeout: TimeInterval)
    case standardInputUnsupported

    var errorDescription: String? {
        switch self {
        case .timedOut(let executable, let timeout):
            return "\(executable) timed out after \(Int(timeout))s."
        case .standardInputUnsupported:
            return "This process runner does not support standard input."
        }
    }
}

/// Passes a non-Sendable `FileHandle` into the background drain closure under Swift 6 strict
/// concurrency. The handle is read by exactly one queue, so the unchecked conformance is sound.
private final class FileHandleBox: @unchecked Sendable {
    let handle: FileHandle
    init(_ handle: FileHandle) { self.handle = handle }
}

/// Lock-guarded accumulator for the two concurrently-drained pipes.
private final class SubprocessOutput: @unchecked Sendable {
    private let lock = NSLock()
    private var stdout = Data()
    private var stderr = Data()

    func setStdout(_ data: Data) { lock.lock(); stdout = data; lock.unlock() }
    func setStderr(_ data: Data) { lock.lock(); stderr = data; lock.unlock() }

    var stdoutString: String { lock.lock(); defer { lock.unlock() }; return String(data: stdout, encoding: .utf8) ?? "" }
    var stderrString: String { lock.lock(); defer { lock.unlock() }; return String(data: stderr, encoding: .utf8) ?? "" }
}

