import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

public enum SSHState: Equatable {
    case stopped, starting, running, stopping
    case failed(String)
}

/// Owns one foreground OpenSSH process, from authentication until its listener closes.
@MainActor
public final class SSHSession {
    private let executable: URL
    private let startupTimeout: TimeInterval
    private var process: Process?
    private var output: PipeReader?
    private var errors: PipeReader?
    private var onChange: ((SSHState) -> Void)?
    private var state = SSHState.stopped
    private var timedOut = false

    public convenience init() {
        self.init(executable: URL(fileURLWithPath: "/usr/bin/ssh"))
    }

    init(executable: URL, startupTimeout: TimeInterval = 30) {
        self.executable = executable
        self.startupTimeout = startupTimeout
    }

    public func start(arguments: [String], onChange: @escaping (SSHState) -> Void) {
        guard process == nil else { return }
        let child = Process()
        child.executableURL = executable
        // With -N and ExitOnForwardFailure, this runs after authentication and binding.
        // Only this fixed string reaches the shell. All tunnel data stays in argv.
        child.arguments = [
            "-o", "PermitLocalCommand=yes", "-o", "LocalCommand=/bin/echo BorepathReady"
        ] + arguments
        child.standardInput = FileHandle.nullDevice
        child.terminationHandler = { [weak self] child in
            DispatchQueue.main.async { [weak self] in self?.finished(child) }
        }
        do {
            output = try PipeReader { [weak self, weak child] bytes in
                guard let self, self.process === child, self.state == .starting,
                      bytes.range(of: Data("BorepathReady\n".utf8)) != nil else { return }
                self.change(.running)
            }
            errors = try PipeReader()
            child.standardOutput = output?.pipe
            child.standardError = errors?.pipe
            try child.run()
        } catch {
            output = nil
            errors = nil
            onChange(.failed("Couldn’t start SSH. \(error.localizedDescription)"))
            return
        }
        process = child
        self.onChange = onChange
        timedOut = false
        change(.starting)
        DispatchQueue.main.asyncAfter(deadline: .now() + startupTimeout) { [weak self, weak child] in
            guard let self, self.process === child, self.state == .starting else { return }
            self.timedOut = true
            self.stop()
        }
    }

    public func stop() {
        guard let child = process, state != .stopping else { return }
        change(.stopping)
        if child.isRunning { child.terminate() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak child] in
            if let child, child.isRunning { kill(child.processIdentifier, SIGKILL) }
        }
    }

    /// The app's run loop may end before a normal stop callback can run.
    public func shutdown() {
        guard let child = process else { return }
        stop()
        for _ in 0..<10 where child.isRunning { usleep(10_000) }
        if child.isRunning { kill(child.processIdentifier, SIGKILL) }
        child.waitUntilExit()
        finished(child)
    }

    private func change(_ next: SSHState) {
        state = next
        onChange?(next)
    }

    private func finished(_ child: Process) {
        guard process === child else { return }
        // Process termination can be delivered before the final pipe event.
        errors?.drain()
        let detail = String(decoding: errors?.tail ?? Data(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let result: SSHState
        if timedOut {
            result = .failed("SSH timed out while opening the tunnel.")
        } else if state == .stopping {
            result = .stopped
        } else {
            result = .failed(detail.isEmpty ? "SSH disconnected (exit \(child.terminationStatus))." : detail)
        }

        let callback = onChange
        onChange = nil
        process = nil
        output = nil
        errors = nil
        state = result
        callback?(result)
    }

    deinit {
        if let process, process.isRunning { process.terminate() }
    }
}

/// Read only the available bytes, even when a proxy still has a pipe open.
@MainActor
private final class PipeReader {
    let pipe = Pipe()
    private let source: DispatchSourceRead
    private let notify: ((Data) -> Void)?
    private(set) var tail = Data()

    init(notify: ((Data) -> Void)? = nil) throws {
        self.notify = notify
        let reader = pipe.fileHandleForReading
        let fd = reader.fileDescriptor
        guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { throw POSIXError(.EIO) }
        source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.drain() }
        }
        source.setCancelHandler { try? reader.close() }
        source.resume()
    }

    func drain() {
        guard !source.isCancelled else { return }
        var buffer = [UInt8](repeating: 0, count: 8192)
        // Bound work per event, even when a server emits continuous diagnostics.
        for _ in 0..<16 {
            let count = read(pipe.fileHandleForReading.fileDescriptor, &buffer, buffer.count)
            if count == 0 { source.cancel() }
            guard count > 0 else { return }
            tail.append(contentsOf: buffer.prefix(count))
            notify?(tail)
            if tail.count > 4096 { tail = Data(tail.suffix(4096)) }
        }
    }

    deinit { source.cancel() }
}
