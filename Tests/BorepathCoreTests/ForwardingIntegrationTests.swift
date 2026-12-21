import Foundation
import XCTest
import BorepathCore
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
            let generator = Process()
            generator.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
            generator.arguments = ["-q", "-t", "ed25519", "-N", "", "-f", "\(directory)/\(key)"]
            try generator.run()
            generator.waitUntilExit()
            guard generator.terminationStatus == 0 else { return XCTFail("Key generation failed.") }
        }

        // Use sshd itself as the destination. Sessions are disabled, and only
        // the temporary key can open a forward to this one loopback endpoint.
        let port = try freePort()
        let hostKey = try String(contentsOfFile: "\(directory)/host.pub", encoding: .utf8)
        try "[127.0.0.1]:\(port) \(hostKey)".write(
            toFile: "\(directory)/known_hosts", atomically: true, encoding: .utf8
        )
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
                            localPort: String(local), remotePort: String(port))
        let options = [
            "-F", "/dev/null", "-i", "\(directory)/client", "-o", "IdentitiesOnly=yes",
            "-o", "IdentityAgent=none", "-o", "GlobalKnownHostsFile=/dev/null",
            "-o", "UserKnownHostsFile=\(directory)/known_hosts"
        ]
        // Try to bind the port held by sshd. Even with successful authentication,
        // OpenSSH must exit before the session can publish a ready state.
        var conflict = tunnel
        conflict.localPort = String(port)
        let blocked = SSHSession()
        defer { blocked.shutdown() }
        let refused = expectation(description: "Local port already in use")
        blocked.start(arguments: try options + conflict.arguments()) { update in
            XCTAssertNotEqual(update, .running)
            if case let .failed(message) = update {
                XCTAssertTrue(message.contains(String(port)), message)
                refused.fulfill()
            }
        }
        await fulfillment(of: [refused], timeout: 5)

        let session = SSHSession()
        defer { session.shutdown() }
        let ready = expectation(description: "SSH listener ready")
        let stopped = expectation(description: "SSH process stopped")
        var state = SSHState.stopped
        session.start(arguments: try options + tunnel.arguments()) {
            state = $0
            switch $0 {
            case .running, .failed: ready.fulfill()
            case .stopped: stopped.fulfill()
            default: break
            }
        }
        await fulfillment(of: [ready], timeout: 10)
        guard state == .running else { return XCTFail("Unexpected SSH state \(state)") }

        try withLoopback(port: local) { fd, address, size in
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
        session.stop()
        await fulfillment(of: [stopped], timeout: 3)
        XCTAssertEqual(state, .stopped)
        try withLoopback(port: local) { fd, address, size in
            let result = connect(fd, address, size)
            let error = errno
            XCTAssertEqual(result, -1, "Listener remained open after stop.")
            XCTAssertEqual(error, ECONNREFUSED)
        }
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
