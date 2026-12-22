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

    private func trustPrompt(_ fingerprint: String) -> String {
        """
        The authenticity of host 'lab (127.0.0.1)' can't be established.
        ED25519 key fingerprint is: \(fingerprint)
        This key is not known by any other names.
        Are you sure you want to continue connecting (yes/no/[fingerprint])?
        """
    }

    @MainActor
    func testHostApprovalKeepsSwitchOnAndRestartsAfterTimeout() async throws {
        let fingerprint = "SHA256:" + String(repeating: "a", count: 43)
        let ssh = try fakeSSH("""
        test "$SSH_ASKPASS_REQUIRE" = force || exit 13
        answer=$("$SSH_ASKPASS" "$5") || exit 255
        test "$answer" = "$6" || exit 14
        echo BorepathReady
        exec /bin/sleep 30
        """)
        let session = SSHSession(executable: ssh, startupTimeout: 0.5)
        defer { session.shutdown() }
        let requested = expectation(description: "Awaiting the user's decision")
        let ready = expectation(description: "Same tunnel connected automatically")
        var states: [SSHState] = []
        session.start(arguments: [trustPrompt(fingerprint), fingerprint]) { state in
            states.append(state)
            if case .awaitingTrust = state { requested.fulfill() }
            if state == .running { ready.fulfill() }
        }
        await fulfillment(of: [requested], timeout: 2)
        guard case let .awaitingTrust(key) = states.last else { return XCTFail("Missing prompt") }
        XCTAssertTrue(SSHState.awaitingTrust(key).canStop)
        XCTAssertEqual(key.fingerprint, fingerprint)
        XCTAssertEqual(key.host, "lab (127.0.0.1)")
        try await Task.sleep(for: .milliseconds(650))
        XCTAssertEqual(states, [.starting, .awaitingTrust(key)])
        session.approve(key)
        await fulfillment(of: [ready], timeout: 2)
        XCTAssertEqual(states, [.starting, .awaitingTrust(key), .starting, .running])
    }

    @MainActor
    func testPendingApprovalReservesPortAndCannotSurviveStopAll() async throws {
        let prompt = trustPrompt("SHA256:" + String(repeating: "c", count: 43))
        let ssh = try fakeSSH("""
        "$SSH_ASKPASS" "\(prompt)" || exit 255
        echo BorepathReady
        exec /bin/sleep 30
        """)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let store = TunnelStore(file: file) { SSHSession(executable: ssh) }
        defer { store.shutdown() }
        let lab = Tunnel(name: "Lab", host: "lab", localPort: "9001", remotePort: "80")
        let other = Tunnel(name: "Other", host: "other", localPort: "9001", remotePort: "80")
        try store.save(lab)
        try store.save(other)
        var previous: SSHHostKey?
        for _ in 0..<2 {
            let waiting = expectation(description: "Host verification requested")
            store.onHostKeyRequest = { tunnel, _ in
                XCTAssertEqual(tunnel, lab)
                waiting.fulfill()
            }
            store.start(lab)
            await fulfillment(of: [waiting], timeout: 2)
            guard case let .awaitingTrust(key) = store.state(for: lab) else {
                return XCTFail("Missing approval request")
            }
            XCTAssertTrue(store.canStopAll)
            XCTAssertEqual(store.activeCount, 0)
            store.start(other)
            guard case .failed = store.state(for: other) else { return XCTFail("Port not reserved") }
            if let previous {
                store.approve(previous, for: lab)
                XCTAssertEqual(store.state(for: lab), .awaitingTrust(key))
            }
            previous = key
            store.stopAll()
            XCTAssertEqual(store.state(for: lab), .stopped)
        }
    }

    @MainActor
    func testApprovalCannotBeReusedForAnotherFingerprintOrPassword() async throws {
        let original = trustPrompt("SHA256:" + String(repeating: "a", count: 43))
        let changed = trustPrompt("SHA256:" + String(repeating: "b", count: 43))
        let ssh = try fakeSSH("""
        if [ -z "$BOREPATH_APPROVED_PROMPT" ]; then
            "$SSH_ASKPASS" "$5" || exit 255
        fi
        if "$SSH_ASKPASS" "$6" || "$SSH_ASKPASS" "Password: "; then
            echo 'Unexpected approval' >&2
            exit 12
        fi
        echo 'Host key verification failed.' >&2
        exit 255
        """)
        let session = SSHSession(executable: ssh)
        defer { session.shutdown() }
        let rejected = expectation(description: "Key changed during approval")
        var prompts = 0
        session.start(arguments: [original, changed]) { state in
            if case let .awaitingTrust(key) = state {
                prompts += 1
                if prompts == 1 { session.approve(key) }
            } else if case let .failed(message) = state {
                XCTAssertEqual(message, "Host key verification failed.")
                rejected.fulfill()
            }
        }
        await fulfillment(of: [rejected], timeout: 2)
        XCTAssertEqual(prompts, 1)
    }

    @MainActor
    func testQuietAutoConnectWaitsForExplicitHostApproval() async throws {
        let prompt = trustPrompt("SHA256:" + String(repeating: "d", count: 43))
        let ssh = try fakeSSH("""
        "$SSH_ASKPASS" "\(prompt)" || exit 255
        echo BorepathReady
        exec /bin/sleep 30
        """)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let store = TunnelStore(file: file) { SSHSession(executable: ssh) }
        defer { store.shutdown() }
        let lab = Tunnel(name: "Lab", host: "lab", localPort: "9001", remotePort: "80",
                         autoConnect: true, autoReconnect: true)
        try store.save(lab)
        store.onHostKeyRequest = { _, _ in XCTFail("Unexpected prompt during login") }
        store.startAutomaticTunnels(promptForHostKeys: false)
        for _ in 0..<100 where store.state(for: lab) == .starting { try await Task.sleep(for: .milliseconds(20)) }
        guard case let .awaitingTrust(key) = store.state(for: lab) else {
            return XCTFail("The untrusted host should wait for review")
        }
        store.prepareForSleep()
        store.resumeAfterWake()
        XCTAssertEqual(store.state(for: lab), .awaitingTrust(key))
        XCTAssertEqual(store.activeCount, 0)
        store.approve(key, for: lab)
        for _ in 0..<100 where store.activeCount == 0 { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(store.state(for: lab), .running)
    }

    @MainActor
    func testAutomaticTunnelsStartOnceAndSettingsPreserveRunningSessions() async throws {
        let ssh = try fakeSSH("""
        echo BorepathReady
        exec /bin/sleep 30
        """)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let saved = TunnelStore(file: file)
        let first = Tunnel(name: "Dev", host: "dev", localPort: "9001", remotePort: "80", autoConnect: true)
        let second = Tunnel(name: "DB", host: "db", localPort: "9002", remotePort: "5432", autoConnect: true)
        let manual = Tunnel(name: "Stage", host: "stage", localPort: "9003", remotePort: "80")
        for tunnel in [first, second, manual] { try saved.save(tunnel) }

        var launches = 0
        let store = TunnelStore(file: file) {
            launches += 1
            return SSHSession(executable: ssh)
        }
        defer { store.shutdown() }
        XCTAssertEqual(launches, 0)
        store.startAutomaticTunnels()
        XCTAssertEqual(launches, 2)
        for _ in 0..<100 where store.activeCount != 2 { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(store.state(for: first), .running)
        XCTAssertEqual(store.state(for: second), .running)
        XCTAssertEqual(store.state(for: manual), .stopped)

        var stale = first
        stale.host = "old-host"
        try store.setAutoConnect(false, for: stale)
        try store.setAutoConnect(true, for: manual)
        let reloaded = TunnelStore(file: file)
        XCTAssertEqual(reloaded.tunnels.first?.host, first.host)
        XCTAssertEqual(reloaded.tunnels.map(\.autoConnect), [false, true, true])
        XCTAssertEqual(store.state(for: first), .running)
        XCTAssertEqual(store.state(for: manual), .stopped)
        store.shutdown()
        XCTAssertEqual(store.state(for: first), .stopped)
        store.startAutomaticTunnels()
        XCTAssertEqual(launches, 2)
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

    func testOnlyNetworkErrorsAreRetriedBeforeConnecting() {
        XCTAssertEqual((0...7).map(SSHRetry.delay), [2, 4, 8, 16, 32, 60, 60, 60].map { .seconds($0) })
        for reason in ["Connection refused", "Network is unreachable", "No route to host",
                       "Operation timed out", "Could not resolve hostname lab: unknown host"] {
            XCTAssertTrue(SSHRetry.isNetworkFailure(reason), reason)
        }
        for reason in ["Permission denied (publickey).\nConnection closed by UNKNOWN port 65535",
                       "Host key verification failed.\nConnection reset by peer",
                       "Address already in use", "Bad configuration option", "unknown error"] {
            XCTAssertFalse(SSHRetry.isNetworkFailure(reason), reason)
        }
    }

    @MainActor
    func testReconnectBacksOffUntilNetworkReturns() async throws {
        let marker = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: marker) }
        let ssh = try fakeSSH("""
        if [ ! -f "$5" ]; then
            echo first > "$5"
            echo BorepathReady
            exit 255
        elif [ -s "$5" ]; then
            : > "$5"
            echo 'Network is unreachable' >&2
            exit 255
        fi
        echo BorepathReady
        exec /bin/sleep 30
        """)
        var attempts: [Int] = []
        let session = SSHSession(executable: ssh, retryDelay: {
            attempts.append($0)
            return .milliseconds(20)
        })
        defer { session.shutdown() }
        var states: [SSHState] = []
        let restored = expectation(description: "Tunnel restored")
        session.start(arguments: [marker.path], autoReconnect: true) { state in
            states.append(state)
            if state == .running && attempts.count == 2 { restored.fulfill() }
        }
        await fulfillment(of: [restored], timeout: 3)
        XCTAssertEqual(attempts, [0, 1])
        XCTAssertEqual(states, [.starting, .running, .reconnecting, .starting,
                                .reconnecting, .starting, .running])
    }

    @MainActor
    func testSleepPausesRetriesAndStopCancelsThem() async throws {
        let ssh = try fakeSSH("echo 'Connection refused' >&2; exit 255")
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        var attempts: [Int] = []
        let store = TunnelStore(file: file) {
            SSHSession(executable: ssh, retryDelay: {
                attempts.append($0)
                return .milliseconds(150)
            })
        }
        defer { store.shutdown() }
        let lab = Tunnel(name: "Lab", host: "lab", localPort: "9001", remotePort: "80", autoReconnect: true)
        let other = Tunnel(name: "Other", host: "alt", localPort: "9001", remotePort: "80")
        try store.save(lab)
        try store.save(other)
        store.start(lab)
        for _ in 0..<100 where attempts.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(store.state(for: lab), .reconnecting)
        XCTAssertTrue(store.canStopAll)
        XCTAssertEqual(store.activeCount, 0)
        store.prepareForSleep()
        store.start(other)
        guard case .failed = store.state(for: other) else { return XCTFail("Local port reservation lost") }
        XCTAssertThrowsError(try store.delete(lab))
        try await Task.sleep(for: .milliseconds(230))
        XCTAssertEqual(attempts, [0])
        store.resumeAfterWake()
        store.resumeAfterWake()
        XCTAssertEqual(attempts, [0, 0])
        store.stopAll()
        store.prepareForSleep()
        store.resumeAfterWake()
        try await Task.sleep(for: .milliseconds(230))
        XCTAssertEqual(store.state(for: lab), .stopped)
        XCTAssertEqual(attempts, [0, 0])
    }

    @MainActor
    func testWakeRefreshesOnlyEnabledConnectionsAndPreferenceCancelsPendingRetry() async throws {
        let ssh = try fakeSSH("echo BorepathReady; exec /bin/sleep 30")
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        var scheduled = 0
        let store = TunnelStore(file: file) {
            SSHSession(executable: ssh, retryDelay: { _ in
                scheduled += 1
                return .milliseconds(150)
            })
        }
        defer { store.shutdown() }
        let lab = Tunnel(name: "Lab", host: "lab", localPort: "9001", remotePort: "80")
        let other = Tunnel(name: "Other", host: "alt", localPort: "9002", remotePort: "80")
        let stopped = Tunnel(name: "Off", host: "off", localPort: "9003", remotePort: "80", autoReconnect: true)
        for tunnel in [lab, other, stopped] {
            try store.save(tunnel)
            store.start(tunnel)
        }
        for _ in 0..<100 where store.activeCount != 3 { try await Task.sleep(for: .milliseconds(20)) }
        try store.setAutoReconnect(true, for: lab)
        XCTAssertEqual(store.activeCount, 3)
        store.stop(stopped)
        store.prepareForSleep()
        store.resumeAfterWake()
        for _ in 0..<100 where scheduled == 0 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(store.state(for: lab), .reconnecting)
        try store.setAutoReconnect(false, for: lab)
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(scheduled, 1)
        XCTAssertEqual(store.state(for: lab), .stopped)
        XCTAssertEqual(store.state(for: stopped), .stopped)
        XCTAssertEqual(store.state(for: other), .running)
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
