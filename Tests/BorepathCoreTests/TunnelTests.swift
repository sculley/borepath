import Foundation
import XCTest
@testable import BorepathCore

private let example = Tunnel(
    name: " PostgreSQL ", host: "stage", localPort: "05433",
    destination: "db.internal", remotePort: "5432"
)

final class TunnelTests: XCTestCase {
    func testAliasInheritsUserAndPortButAlwaysBindsLoopback() throws {
        let t = try example.validated()
        XCTAssertEqual(t.name, "PostgreSQL")
        XCTAssertEqual(t.localAddress, "127.0.0.1:5433")
        let args = try t.arguments()
        XCTAssertEqual(Array(args.suffix(4)), ["-L", "127.0.0.1:5433:db.internal:5432", "--", "stage"])
        XCTAssertFalse(args.contains("-p"))
        XCTAssertFalse(args.contains("-l"))
        for option in ["-N", "-T", "ExitOnForwardFailure=yes", "BatchMode=yes",
                       "StrictHostKeyChecking=yes", "ControlPath=none", "ForkAfterAuthentication=no"] {
            XCTAssertTrue(args.contains(option), option)
        }
    }

    func testIPv6AndCustomLogin() throws {
        let t = try Tunnel(name: "Test", host: "[::1]", user: " ops ", sshPort: "2222",
                           localPort: "1", destination: "2001:db8::a", remotePort: "65535").validated()
        XCTAssertEqual(t.server, "ops@[::1]:2222")
        XCTAssertEqual(Array(try t.arguments().suffix(8)), [
            "-l", "ops", "-p", "2222", "-L", "127.0.0.1:1:[2001:db8::a]:65535", "--", "::1"
        ])
    }

    func testInvalidInputIsRejectedBeforeLaunch() {
        var draft = example
        for bad in ["", "-1", "0", "65536", "+80", "8 0", "1.2", "１２", "80:123"] {
            draft = example
            draft.localPort = bad
            XCTAssertThrowsError(try draft.arguments())
            draft = example
            draft.remotePort = bad
            XCTAssertThrowsError(try draft.arguments())
        }
        for bad in ["", "a b", "-v", "user@host", "host:22", "x\ny", "a;id",
                    "bad/path", "2001:bad::ip", "[::1]:80", "::1\0x", "host%h"] {
            draft = example
            draft.host = bad
            XCTAssertThrowsError(try draft.arguments(), bad)
            draft = example
            draft.destination = bad
            XCTAssertThrowsError(try draft.arguments(), bad)
        }
        draft = example
        draft.name = " "
        XCTAssertThrowsError(try draft.arguments())
        draft = example
        draft.user = "a@b"
        XCTAssertThrowsError(try draft.arguments())
        draft = example
        draft.sshPort = "65536"
        XCTAssertThrowsError(try draft.arguments())
    }

    @MainActor
    func testPersistenceAndEditing() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("profiles.json")
        let store = TunnelStore(file: url)
        XCTAssertNil(store.loadError)
        try store.save(example)
        var edit = example
        edit.name = "Staging"
        try store.save(edit)
        let reopened = TunnelStore(file: url)
        XCTAssertEqual(reopened.tunnels, [try edit.validated()])
        XCTAssertEqual(reopened.state(for: edit), .stopped)
        try reopened.delete(edit)
        XCTAssertTrue(TunnelStore(file: url).tunnels.isEmpty)
    }

    @MainActor
    func testDamagedDataCannotBeOverwritten() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        for data in [Data("invalid".utf8), try JSONEncoder().encode([example, example])] {
            try data.write(to: url)
            let store = TunnelStore(file: url)
            XCTAssertNotNil(store.loadError)
            XCTAssertThrowsError(try store.save(example))
            XCTAssertEqual(try Data(contentsOf: url), data)
        }
    }
}
