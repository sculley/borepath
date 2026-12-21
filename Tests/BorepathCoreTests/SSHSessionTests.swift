import Foundation
import XCTest
@testable import BorepathCore

final class SSHSessionTests: XCTestCase {
    // Exercise real pipes and process termination without a network or SSH credentials.
    private func fakeSSH(_ body: String) throws -> URL {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let script = """
        #!/bin/sh
        test "$1" = -o && test "$2" = PermitLocalCommand=yes || exit 11
        test "$3" = -o && test "$4" = 'LocalCommand=/bin/echo BorepathReady' || exit 12
        \(body)
        """
        try Data(script.utf8).write(to: file, options: .withoutOverwriting)
        addTeardownBlock { try FileManager.default.removeItem(at: file) }
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
        return file
    }

    @MainActor
    func testStoreBlocksDuplicateBindsAndManagesIndependentSessions() async throws {
        let ssh = try fakeSSH("""
        echo BorepathReady
        exec /bin/sleep 30
        """)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        var launches = 0
        let store = TunnelStore(file: file) {
            launches += 1
            return SSHSession(executable: ssh)
        }
        defer { store.shutdown() }
        let first = Tunnel(name: "Dev", host: "dev", localPort: "9001", remotePort: "80")
        let conflict = Tunnel(name: "Stage", host: "stage", localPort: "9001", remotePort: "80")
        let second = Tunnel(name: "DB", host: "dev", localPort: "9002", remotePort: "5432")
        for tunnel in [first, conflict, second] { try store.save(tunnel) }
        store.start(first)
        store.start(first)
        store.start(conflict)
        guard case let .failed(message) = store.state(for: conflict) else {
            return XCTFail("A second tunnel was allowed to start on the same local port.")
        }
        XCTAssertTrue(message.contains("Dev"))
        XCTAssertEqual(launches, 1)
        store.start(second)
        for _ in 0..<100 where store.activeCount != 2 { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(store.activeCount, 2)
        XCTAssertThrowsError(try store.save(first))
        XCTAssertThrowsError(try store.delete(second))
        store.stopAll()
        for _ in 0..<100 where store.state(for: first).isBusy || store.state(for: second).isBusy {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(store.state(for: first), .stopped)
        XCTAssertEqual(store.state(for: second), .stopped)
        store.start(conflict)
        XCTAssertEqual(launches, 3)
        store.shutdown()
        XCTAssertEqual(store.state(for: conflict), .stopped)
    }

    @MainActor
    func testReadyThenStopAndRestart() async throws {
        let ssh = try fakeSSH("""
        test "$5" = 'argument with spaces' || exit 13
        printf 'Bore'
        sleep 0.05
        echo pathReady
        exec /bin/sleep 30
        """)
        let session = SSHSession(executable: ssh)
        defer { session.shutdown() }
        for _ in 1...2 {
            let ready = expectation(description: "Listener is ready")
            let closed = expectation(description: "Listener was closed")
            var states: [SSHState] = []
            session.start(arguments: ["argument with spaces"]) { state in
                states.append(state)
                if state == .running { ready.fulfill() }
                if state == .stopped { closed.fulfill() }
            }
            session.start(arguments: []) { _ in XCTFail("Launched a duplicate session") }
            await fulfillment(of: [ready], timeout: 3)
            session.stop()
            session.stop()
            await fulfillment(of: [closed], timeout: 3)
            XCTAssertEqual(states, [.starting, .running, .stopping, .stopped])
        }
    }

    @MainActor
    func testReadyMarkerOnStderrDoesNotConnectAndLastDiagnosticIsKept() async throws {
        let ssh = try fakeSSH("""
        echo BorepathReady >&2
        printf '%09000d' 0 >&2
        echo 'Address already in use' >&2
        exit 255
        """)
        let session = SSHSession(executable: ssh)
        defer { session.shutdown() }
        let failure = expectation(description: "SSH failed")
        session.start(arguments: []) { state in
            XCTAssertNotEqual(state, .running)
            if case let .failed(message) = state {
                XCTAssertLessThanOrEqual(message.utf8.count, 4096)
                XCTAssertTrue(message.hasSuffix("Address already in use"))
                failure.fulfill()
            }
        }
        await fulfillment(of: [failure], timeout: 3)
    }

    @MainActor
    func testUnexpectedDisconnectReportsFailure() async throws {
        let ssh = try fakeSSH("""
        echo BorepathReady
        sleep 0.2
        echo 'Connection closed' >&2
        exit 255
        """)
        let session = SSHSession(executable: ssh)
        defer { session.shutdown() }
        let ended = expectation(description: "SSH disconnected")
        var states: [SSHState] = []
        session.start(arguments: []) { state in
            states.append(state)
            if case .failed = state { ended.fulfill() }
        }
        await fulfillment(of: [ended], timeout: 3)
        XCTAssertEqual(states, [.starting, .running, .failed("Connection closed")])
    }

    @MainActor
    func testStartupTimeoutTerminatesAnUnresponsiveChild() async throws {
        let ssh = try fakeSSH("exec /bin/sleep 30")
        let session = SSHSession(executable: ssh, startupTimeout: 0.1)
        defer { session.shutdown() }
        let failure = expectation(description: "Open timed out")
        session.start(arguments: []) { state in
            XCTAssertNotEqual(state, .running)
            if case let .failed(message) = state {
                XCTAssertTrue(message.contains("timed out"))
                failure.fulfill()
            }
        }
        await fulfillment(of: [failure], timeout: 3)
    }

    @MainActor
    func testShutdownDuringStartupFinishesSynchronously() async throws {
        let ssh = try fakeSSH("exec /bin/sleep 30")
        let session = SSHSession(executable: ssh)
        var states: [SSHState] = []
        session.start(arguments: []) { states.append($0) }
        session.shutdown()
        session.shutdown()
        XCTAssertEqual(states, [.starting, .stopping, .stopped])
    }
}
