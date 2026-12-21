import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

public struct Tunnel: Codable, Identifiable, Equatable {
    public let id: UUID
    public var name: String
    public var host: String
    public var user: String
    public var sshPort: String
    public var localPort: String
    public var destination: String
    public var remotePort: String

    public init(
        id: UUID = UUID(), name: String = "", host: String = "", user: String = "",
        sshPort: String = "", localPort: String = "", destination: String = "127.0.0.1",
        remotePort: String = ""
    ) {
        self.id = id
        self.name = name
        self.host = host
        self.user = user
        self.sshPort = sshPort
        self.localPort = localPort
        self.destination = destination
        self.remotePort = remotePort
    }

    public var localAddress: String { "127.0.0.1:\(localPort)" }
    public var remoteAddress: String { "\(Self.bracketed(destination)):\(remotePort)" }
    public var server: String {
        (user.isEmpty ? "" : user + "@") + Self.bracketed(host) + (sshPort.isEmpty ? "" : ":" + sshPort)
    }

    public struct ValidationError: LocalizedError, Equatable {
        public let message: String
        public var errorDescription: String? { message }
        init(_ message: String) { self.message = message }
    }

    public func validated() throws -> Tunnel {
        var value = self
        value.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.name.isEmpty, value.name.count <= 80,
              value.name.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw ValidationError("Enter a tunnel name of up to 80 characters.")
        }
        value.host = try Self.validHost(host, label: "SSH server")
        value.user = user.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.user.isEmpty || Self.isIdentifier(value.user) else {
            throw ValidationError("Use letters, numbers, dots, underscores or hyphens for the SSH user.")
        }
        value.sshPort = sshPort.trimmingCharacters(in: .whitespacesAndNewlines)
        if !value.sshPort.isEmpty {
            value.sshPort = try Self.validPort(value.sshPort, label: "SSH port")
        }
        value.localPort = try Self.validPort(localPort, label: "Local port")
        value.destination = try Self.validHost(destination, label: "Destination")
        value.remotePort = try Self.validPort(remotePort, label: "Destination port")
        return value
    }

    public func arguments() throws -> [String] {
        let t = try validated()
        var args = ["-N", "-T"]
        // Keep each session in its own foreground process, even for SSH aliases
        // configured to multiplex, background, or launch a remote command.
        for option in [
            "BatchMode=yes", "StrictHostKeyChecking=yes", "ExitOnForwardFailure=yes",
            "ClearAllForwardings=no", "ControlMaster=no", "ControlPath=none", "ControlPersist=no",
            "ForkAfterAuthentication=no", "RemoteCommand=none", "ForwardAgent=no",
            "ForwardX11=no", "ConnectTimeout=12", "ServerAliveInterval=15",
            "ServerAliveCountMax=3"
        ] {
            args += ["-o", option]
        }
        if !t.user.isEmpty { args += ["-l", t.user] }
        if !t.sshPort.isEmpty { args += ["-p", t.sshPort] }
        return args + ["-L", "\(t.localAddress):\(t.remoteAddress)", "--", t.host]
    }

    private static func validPort(_ raw: String, label: String) throws -> String {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.utf8.allSatisfy({ (48...57).contains($0) }),
              let number = UInt16(text), number > 0 else {
            throw ValidationError("\(label) must be between 1 and 65535.")
        }
        return String(number)
    }

    private static func isIdentifier(_ text: String) -> Bool {
        !text.isEmpty && text.first != "-" && text.utf8.allSatisfy {
            switch $0 {
            case 65...90, 97...122, 48...57, 45, 46, 95: return true
            default: return false
            }
        }
    }

    private static func validHost(_ raw: String, label: String) throws -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if isIdentifier(text) { return text }
        if text.hasPrefix("["), text.hasSuffix("]") {
            text = String(text.dropFirst().dropLast())
        }
        var v6 = in6_addr()
        guard !text.utf8.contains(0), inet_pton(AF_INET6, text, &v6) == 1 else {
            throw ValidationError("\(label) must be a host name or IP address without a user or port.")
        }
        return text
    }

    private static func bracketed(_ host: String) -> String {
        host.contains(":") ? "[\(host)]" : host
    }
}
