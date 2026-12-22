import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

public enum SSHState: Equatable {
    case stopped, starting, running, reconnecting, stopping
    case awaitingTrust(SSHHostKey)
    case failed(String)
}

enum SSHRetry {
    static func delay(_ attempt: Int) -> Duration {
        .seconds([2, 4, 8, 16, 32, 60][min(attempt, 5)])
    }

    // SSH uses the same exit status for network, authentication and configuration errors.
    // Only retry recognized network failures before the forward is ready.
    static func isNetworkFailure(_ diagnostic: String) -> Bool {
        let text = diagnostic.lowercased()
        let permanent = [
            "permission denied", "authentication failed", "too many authentication failures",
            "host key", "host identification has changed", "address already in use",
            "cannot listen to port", "could not request local forwarding", "bad configuration"
        ]
        guard !permanent.contains(where: text.contains) else { return false }
        let transient = [
            "connection timed out", "operation timed out", "connection refused",
            "connection reset", "connection closed", "connection aborted", "broken pipe",
            "network is unreachable", "network is down", "no route to host", "host is down",
            "could not resolve hostname", "temporary failure in name resolution"
        ]
        return transient.contains(where: text.contains)
    }
}

/// Owns one tunnel, with at most one foreground OpenSSH process at a time.
@MainActor
public final class SSHSession {
    private let executable: URL
    private let startupTimeout: TimeInterval
    private let retryDelay: (Int) -> Duration
    private var process: Process?
    private var output: PipeReader?
    private var errors: PipeReader?
    private var onChange: ((SSHState) -> Void)?
    private var state = SSHState.stopped
    private var timedOut = false
    private var arguments: [String] = []
    private var promptMarker: String?
    private var autoReconnect = false
    private var isSleeping = false
    private var retryTask: Task<Void, Never>?
    private var retryAttempt = 0
    private var connectedAt: ContinuousClock.Instant?

    public convenience init() {
        self.init(executable: URL(fileURLWithPath: "/usr/bin/ssh"))
    }

    init(executable: URL, startupTimeout: TimeInterval = 30,
         retryDelay: @escaping (Int) -> Duration = SSHRetry.delay) {
        self.executable = executable
        self.startupTimeout = startupTimeout
        self.retryDelay = retryDelay
    }

    public func start(arguments: [String], autoReconnect: Bool = false,
                      onChange: @escaping (SSHState) -> Void) {
        guard self.onChange == nil else { return }
        self.arguments = arguments
        self.autoReconnect = autoReconnect
        retryAttempt = 0
        isSleeping = false
        self.onChange = onChange
        launch(approving: nil)
    }

    func setAutoReconnect(_ enabled: Bool) {
        autoReconnect = enabled
        if !enabled && (state == .reconnecting || (state == .starting && retryAttempt > 0)) {
            stop()
        }
    }

    func prepareForSleep() {
        isSleeping = true
        cancelRetry()
    }

    func resumeAfterWake() {
        guard isSleeping else { return }
        isSleeping = false
        guard autoReconnect else { return }
        if state == .running, let process {
            // A pre-sleep SSH process can keep the local listener open on a dead connection.
            // Wait for it to exit before rebinding the same port.
            retryAttempt = 0
            change(.reconnecting)
            terminate(process)
        } else if state == .reconnecting, process == nil {
            retryAttempt = 0
            scheduleRetry()
        }
    }

    public func approve(_ key: SSHHostKey) {
        guard case .awaitingTrust(let pending) = state, pending == key else { return }
        launch(approving: pending)
    }

    private func launch(approving key: SSHHostKey?) {
        let bundle = Bundle.main.bundleURL.pathExtension == "app" ? Bundle.main : Bundle.module
        guard let helper = bundle.url(forResource: "host-key-askpass", withExtension: nil),
              FileManager.default.isExecutableFile(atPath: helper.path) else {
            complete(.failed("Borepath’s SSH host verification helper is missing or unavailable."))
            return
        }
        let child = Process()
        child.executableURL = executable
        // Never delegate password prompts to a terminal or an inherited askpass program.
        var environment = ProcessInfo.processInfo.environment
        environment["SSH_ASKPASS"] = helper.path
        environment["SSH_ASKPASS_REQUIRE"] = "force"
        promptMarker = key == nil ? UUID().uuidString : nil
        environment["BOREPATH_PROMPT_MARKER"] = promptMarker
        environment["BOREPATH_APPROVED_PROMPT"] = key?.prompt
        environment["BOREPATH_FINGERPRINT"] = key?.fingerprint
        child.environment = environment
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
                guard let self, self.process === child, self.state == .starting, !self.timedOut,
                      bytes.range(of: Data("BorepathReady\n".utf8)) != nil else { return }
                self.connectedAt = .now
                self.change(.running)
            }
            errors = try PipeReader()
            child.standardOutput = output?.pipe
            child.standardError = errors?.pipe
            try child.run()
        } catch {
            output = nil
            errors = nil
            complete(.failed("Couldn’t start SSH. \(error.localizedDescription)"))
            return
        }
        process = child
        timedOut = false
        change(.starting)
        DispatchQueue.main.asyncAfter(deadline: .now() + startupTimeout) { [weak self, weak child] in
            guard let self, let child, self.process === child, self.state == .starting else { return }
            self.timedOut = true
            self.terminate(child)
        }
    }

    public func stop() {
        guard onChange != nil, state != .stopping else { return }
        cancelRetry()
        guard let child = process else {
            complete(.stopped)
            return
        }
        change(.stopping)
        terminate(child)
    }

    private func terminate(_ child: Process) {
        if child.isRunning { child.terminate() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak child] in
            if let child, child.isRunning { kill(child.processIdentifier, SIGKILL) }
        }
    }

    /// The app's run loop may end before a normal stop callback can run.
    public func shutdown() {
        stop()
        guard let child = process else { return }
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
        output?.drain()
        errors?.drain()
        let detail = String(decoding: errors?.tail ?? Data(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        process = nil
        output = nil
        errors = nil
        // Short-lived connections that repeatedly drop must also back off.
        if let connectedAt, connectedAt.duration(to: .now) >= .seconds(30) { retryAttempt = 0 }
        connectedAt = nil
        if state == .stopping {
            complete(.stopped)
        } else if state == .reconnecting {
            scheduleRetry()
        } else if timedOut {
            if autoReconnect { scheduleRetry() }
            else { complete(.failed("SSH timed out while opening the tunnel.")) }
        } else if state == .starting, child.terminationStatus == 255, let promptMarker,
                  let key = SSHHostKey(diagnostic: detail, marker: promptMarker) {
            change(.awaitingTrust(key))
        } else if autoReconnect && (state == .running || SSHRetry.isNetworkFailure(detail)) {
            scheduleRetry()
        } else {
            let message = promptMarker.map { detail.replacingOccurrences(of: $0, with: "") } ?? detail
            complete(.failed(message.isEmpty ? "SSH disconnected (exit \(child.terminationStatus))." : message))
        }
    }

    private func scheduleRetry() {
        if state != .reconnecting { change(.reconnecting) }
        guard state == .reconnecting, !isSleeping, retryTask == nil else { return }
        let delay = retryDelay(retryAttempt)
        retryAttempt += 1
        retryTask = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard !Task.isCancelled, let self, self.state == .reconnecting else { return }
            self.retryTask = nil
            // A previous host-key approval authorizes one attempt only.
            self.launch(approving: nil)
        }
    }

    private func cancelRetry() {
        retryTask?.cancel()
        retryTask = nil
    }

    private func complete(_ result: SSHState) {
        let callback = onChange
        onChange = nil
        arguments = []
        promptMarker = nil
        state = result
        callback?(result)
    }

    deinit {
        retryTask?.cancel()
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
