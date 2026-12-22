import Foundation
import XCTest
@testable import BorepathCore
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

final class ForwardingIntegrationTests: XCTestCase {
    // BOREPATH_INTEGRATION=1 swift test --filter ForwardingIntegrationTests
    @MainActor
    func testLoopbackForward() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["BOREPATH_INTEGRATION"] == "1",
                          "Set BOREPATH_INTEGRATION=1 to run a private, loopback-only sshd.")
        let directory = "/tmp/Borepath-\(UUID())"
        let files = FileManager.default
        try files.createDirectory(atPath: directory, withIntermediateDirectories: false,
                                  attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(atPath: directory) }

        for key in ["host", "client"] {
            _ = try keygen(["-q", "-t", "ed25519", "-N", "", "-f", "\(directory)/\(key)"])
        }
        let fingerprint = try keygen(["-l", "-E", "sha256", "-f", "\(directory)/host.pub"])
            .components(separatedBy: " ").first { $0.hasPrefix("SHA256:") }
        let expected = try XCTUnwrap(fingerprint)
        let knownHosts = "\(directory)/known_hosts"

        // Use sshd itself as the destination. Sessions are disabled, and only
        // the temporary key can open a forward to this one loopback endpoint.
        let port = try freePort()
        // sshd closes inherited descriptors at startup. Spawning it directly
        // keeps Linux Foundation's Process monitor free to reap the SSH client.
        let daemon = try startDaemon([
            "-D", "-e", "-f", "/dev/null", "-p", String(port), "-h", "\(directory)/host",
            "-o", "ListenAddress=127.0.0.1", "-o", "PidFile=\(directory)/pid",
            "-o", "AuthorizedKeysFile=\(directory)/client.pub", "-o", "AllowUsers=\(NSUserName())",
            "-o", "StrictModes=no", "-o", "AuthenticationMethods=publickey", "-o", "MaxSessions=0",
            "-o", "AllowTcpForwarding=local", "-o", "PermitOpen=127.0.0.1:\(port)",
            "-o", "AllowStreamLocalForwarding=no"
        ])
        defer {
            kill(daemon, SIGKILL)
            waitpid(daemon, nil, 0)
        }
        for _ in 0..<100 {
            if files.fileExists(atPath: "\(directory)/pid") { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        guard files.fileExists(atPath: "\(directory)/pid") else {
            return XCTFail("The test sshd could not start.")
        }

        let local = try freePort()
        let tunnel = Tunnel(name: "Loopback", host: "127.0.0.1", sshPort: String(port),
                            localPort: String(local), remotePort: String(port), autoReconnect: true)
        let config = "\(directory)/ssh_config"
        try """
        IdentityFile \(directory)/client
        IdentitiesOnly yes
        IdentityAgent none
        GlobalKnownHostsFile /dev/null
        UserKnownHostsFile \(knownHosts)
        """.write(toFile: config, atomically: true, encoding: .utf8)
        let options = ["-F", config]
        let arguments = try options + tunnel.arguments()
        await checkFirstUse(arguments, expected: expected, knownHosts: knownHosts)
        XCTAssertTrue(try keygen(["-l", "-E", "sha256", "-f", knownHosts]).contains(expected))

        // Try to bind the port held by sshd. Even with successful authentication,
        // OpenSSH must exit before the session can publish a ready state.
        var conflict = tunnel
        conflict.localPort = String(port)
        await checkFailure(try options + conflict.arguments(), containing: String(port))

        // The wrapper supplies the same isolated configuration to every real SSH
        // client and records its PID before exec so only this test's client is lost.
        let client = URL(fileURLWithPath: "\(directory)/ssh")
        let pidFile = "\(directory)/client.pids"
        try """
        #!/bin/sh
        echo "$$" >> "\(pidFile)"
        exec /usr/bin/ssh -F "\(config)" "$@"
        """.write(to: client, atomically: true, encoding: .utf8)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: client.path)
        let store = TunnelStore(file: URL(fileURLWithPath: "\(directory)/tunnels.json")) {
            SSHSession(executable: client, retryDelay: { _ in .milliseconds(50) })
        }
        defer { store.shutdown() }
        try store.save(tunnel)
        store.start(tunnel)

        // Check forwarding on the same port after a drop and again after wake.
        for attempt in 1...3 {
            var clients: [pid_t] = []
            for _ in 0..<400 {
                if store.state(for: tunnel) == .running {
                    clients = try String(contentsOfFile: pidFile, encoding: .utf8)
                        .split(separator: "\n").compactMap { pid_t($0) }
                    if clients.count >= attempt { break }
                }
                try await Task.sleep(for: .milliseconds(25))
            }
            guard clients.count == attempt, store.state(for: tunnel) == .running else {
                return XCTFail("Expected SSH client \(attempt) to be ready, got \(store.state(for: tunnel)).")
            }
            try checkBanner(port: local)
            if attempt == 1 {
                guard let clientPID = clients.first, clientPID > 1, kill(clientPID, SIGKILL) == 0 else {
                    return XCTFail("Could not interrupt the test SSH client.")
                }
            } else if attempt == 2 {
                store.prepareForSleep()
                store.resumeAfterWake()
            }
        }
        store.stop(tunnel)
        for _ in 0..<120 where store.state(for: tunnel) != .stopped {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(store.state(for: tunnel), .stopped)
        try withLoopback(port: local) { fd, address, size in
            let result = connect(fd, address, size)
            let error = errno
            XCTAssertEqual(result, -1, "Listener remained open after stop.")
            XCTAssertEqual(error, ECONNREFUSED)
        }

        // A different key for the same address must never trigger first-use approval.
        let wrongKey = try String(contentsOfFile: "\(directory)/client.pub", encoding: .utf8)
        let entry = "[127.0.0.1]:\(port) \(wrongKey)"
        try entry.write(toFile: knownHosts, atomically: true, encoding: .utf8)
        await checkFailure(arguments, containing: "host key")
        XCTAssertEqual(try String(contentsOfFile: knownHosts, encoding: .utf8), entry)
    }

    private func checkBanner(port: UInt16) throws {
        try withLoopback(port: port) { fd, address, size in
            guard connect(fd, address, size) == 0 else { return XCTFail("Forward did not open.") }
            var timeout = timeval(tv_sec: 3, tv_usec: 0)
            let length = socklen_t(MemoryLayout.size(ofValue: timeout))
            guard setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, length) == 0 else {
                return XCTFail("Could not set the receive timeout.")
            }
            var bytes = [UInt8](repeating: 0, count: 8)
            XCTAssertEqual(recv(fd, &bytes, 8, Int32(MSG_WAITALL)), 8)
            XCTAssertEqual(String(decoding: bytes, as: UTF8.self), "SSH-2.0-")
        }
    }

    @MainActor
    private func checkFirstUse(_ arguments: [String], expected: String, knownHosts: String) async {
        for approve in [false, true] {
            let session = SSHSession()
            defer { session.shutdown() }
            let prompt = expectation(description: "First-use host key prompt")
            let resolved = expectation(description: approve ? "Connected" : "Cancelled")
            var state = SSHState.stopped
            session.start(arguments: arguments) { update in
                state = update
                switch update {
                case .awaitingTrust: prompt.fulfill()
                case .running, .failed: resolved.fulfill()
                case .stopped where !approve: resolved.fulfill()
                default: break
                }
            }
            await fulfillment(of: [prompt], timeout: 5)
            guard case let .awaitingTrust(key) = state else {
                return XCTFail("Expected host key prompt, got \(state)")
            }
            guard key.host.contains("127.0.0.1"), key.fingerprint == expected else {
                return XCTFail("Refusing unexpected host or fingerprint: \(key.host) \(key.fingerprint)")
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: knownHosts))
            if approve { session.approve(key) } else { session.stop() }
            await fulfillment(of: [resolved], timeout: 5)
            XCTAssertEqual(state, approve ? .running : .stopped)
            XCTAssertEqual(FileManager.default.fileExists(atPath: knownHosts), approve)
        }
    }

    @MainActor
    private func checkFailure(_ arguments: [String], containing diagnostic: String) async {
        let session = SSHSession()
        defer { session.shutdown() }
        let ended = expectation(description: "SSH rejects connection")
        session.start(arguments: arguments, autoReconnect: true) { state in
            switch state {
            case let .failed(message):
                XCTAssertTrue(message.localizedCaseInsensitiveContains(diagnostic), message)
                ended.fulfill()
            case .running, .awaitingTrust:
                XCTFail("Unexpected SSH state \(state)")
                ended.fulfill()
            default: break
            }
        }
        await fulfillment(of: [ended], timeout: 5)
    }

    private func keygen(_ arguments: [String]) throws -> String {
        let tool = Process()
        tool.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
        tool.arguments = arguments
        let output = Pipe()
        tool.standardOutput = output
        try tool.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        tool.waitUntilExit()
        XCTAssertEqual(tool.terminationStatus, 0, "ssh-keygen failed")
        return String(decoding: data, as: UTF8.self)
    }

    private func startDaemon(_ options: [String]) throws -> pid_t {
        let path = "/usr/sbin/sshd"
        var arguments = ([path] + options).map { strdup($0) } + [nil]
        defer { arguments.forEach { free($0) } }
        guard !arguments.dropLast().contains(nil) else { throw POSIXError(.ENOMEM) }
        var environment: [UnsafeMutablePointer<CChar>?] = [nil]
        var pid: pid_t = 0
        let error = posix_spawn(&pid, path, nil, nil, &arguments, &environment)
        guard error == 0 else { throw POSIXError(POSIXErrorCode(rawValue: error) ?? .EIO) }
        return pid
    }

    private func freePort() throws -> UInt16 {
        try withLoopback(port: 0) { fd, address, size in
            #if canImport(Darwin)
            let bindResult = Darwin.bind(fd, address, size)
            #else
            let bindResult = Glibc.bind(fd, address, size)
            #endif
            var length = size
            guard bindResult == 0, getsockname(fd, address, &length) == 0 else {
                throw POSIXError(.EADDRNOTAVAIL)
            }
            return address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                UInt16(bigEndian: $0.pointee.sin_port)
            }
        }
    }

    private func withLoopback<T>(
        port: UInt16, _ operation: (Int32, UnsafeMutablePointer<sockaddr>, socklen_t) throws -> T
    ) throws -> T {
        #if canImport(Darwin)
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        #else
        let fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #endif
        guard fd >= 0 else { throw POSIXError(.EIO) }
        defer { close(fd) }
        var address = sockaddr_in()
        #if canImport(Darwin)
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = port.bigEndian
        return try withUnsafeMutablePointer(to: &address) {
            try $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                try operation(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
    }
}
