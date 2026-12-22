import Foundation
import Observation

extension SSHState {
    public var isBusy: Bool {
        switch self {
        case .running, .starting, .reconnecting, .awaitingTrust, .stopping: true
        case .stopped, .failed: false
        }
    }

    public var canStop: Bool { isBusy && self != .stopping }
}

@MainActor @Observable
public final class TunnelStore {
    public private(set) var tunnels: [Tunnel] = []
    public private(set) var loadError: String?
    private var states: [UUID: SSHState] = [:]
    @ObservationIgnored private var sessions: [UUID: SSHSession] = [:]
    @ObservationIgnored private var didStartAutomaticTunnels = false
    @ObservationIgnored public var onHostKeyRequest: ((Tunnel, SSHHostKey) -> Void)?
    private let file: URL
    private let makeSession: () -> SSHSession

    public convenience init(file: URL) {
        self.init(file: file) { SSHSession() }
    }

    init(file: URL, makeSession: @escaping () -> SSHSession) {
        self.file = file
        self.makeSession = makeSession
        load()
    }

    public func state(for tunnel: Tunnel) -> SSHState {
        states[tunnel.id] ?? .stopped
    }

    public var activeCount: Int {
        states.values.filter { $0 == .running }.count
    }

    public var canStopAll: Bool { states.values.contains(where: \.canStop) }

    public func load() {
        guard sessions.isEmpty else { return }
        do {
            let data = try Data(contentsOf: file)
            let profiles = try JSONDecoder().decode([Tunnel].self, from: data)
            guard Set(profiles.map(\.id)).count == profiles.count else {
                throw Tunnel.ValidationError("Duplicate tunnel identifiers.")
            }
            tunnels = try profiles.map { try $0.validated() }
            loadError = nil
        } catch CocoaError.fileReadNoSuchFile {
            tunnels = []
            loadError = nil
        } catch {
            loadError = "Couldn’t read \(file.path).\n\(error.localizedDescription)"
        }
    }

    public func save(_ draft: Tunnel) throws {
        let tunnel = try draft.validated()
        try validateAutoConnect(tunnel)
        var updated = tunnels
        if let index = updated.firstIndex(where: { $0.id == tunnel.id }) {
            updated[index] = tunnel
        } else {
            updated.append(tunnel)
        }
        try commit(updated, resettingStateFor: tunnel)
    }

    public func setAutoConnect(_ enabled: Bool, for tunnel: Tunnel) throws {
        try updatePreference(\.autoConnect, to: enabled, for: tunnel)
    }

    public func setAutoReconnect(_ enabled: Bool, for tunnel: Tunnel) throws {
        try updatePreference(\.autoReconnect, to: enabled, for: tunnel)
        sessions[tunnel.id]?.setAutoReconnect(enabled)
    }

    private func updatePreference(_ preference: WritableKeyPath<Tunnel, Bool>, to enabled: Bool,
                                  for tunnel: Tunnel) throws {
        guard let index = tunnels.firstIndex(where: { $0.id == tunnel.id }) else {
            throw Tunnel.ValidationError("This tunnel is no longer saved.")
        }
        guard tunnels[index][keyPath: preference] != enabled else { return }
        var updated = tunnels
        updated[index][keyPath: preference] = enabled
        try validateAutoConnect(updated[index])
        try commit(updated, resettingStateFor: nil)
    }

    private func validateAutoConnect(_ tunnel: Tunnel) throws {
        if tunnel.autoConnect, let other = tunnels.first(where: {
            $0.id != tunnel.id && $0.autoConnect && $0.localPort == tunnel.localPort
        }) {
            throw Tunnel.ValidationError(
                "“\(other.name)” already uses port \(tunnel.localPort) at startup. Choose another port or turn off automatic connection for one tunnel."
            )
        }
    }

    public func delete(_ tunnel: Tunnel) throws {
        try commit(tunnels.filter { $0.id != tunnel.id }, resettingStateFor: tunnel)
    }

    private func commit(_ updated: [Tunnel], resettingStateFor tunnel: Tunnel?) throws {
        if let loadError { throw Tunnel.ValidationError(loadError) }
        if let tunnel, state(for: tunnel).isBusy {
            throw Tunnel.ValidationError("Stop this tunnel before changing it.")
        }
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(updated).write(to: file, options: .atomic)
        tunnels = updated
        if let tunnel { states[tunnel.id] = nil }
    }

    public func startAutomaticTunnels(promptForHostKeys: Bool = true) {
        guard !didStartAutomaticTunnels, loadError == nil else { return }
        didStartAutomaticTunnels = true
        for tunnel in tunnels where tunnel.autoConnect {
            start(tunnel, promptForHostKey: promptForHostKeys)
        }
    }

    public func start(_ tunnel: Tunnel) {
        start(tunnel, promptForHostKey: true)
    }

    private func start(_ tunnel: Tunnel, promptForHostKey: Bool) {
        let id = tunnel.id
        // The menu may still hold a copy from before a preference changed in Settings.
        guard sessions[id] == nil, let tunnel = tunnels.first(where: { $0.id == id }) else { return }
        if let other = tunnels.first(where: {
            $0.localPort == tunnel.localPort && state(for: $0).isBusy
        }) {
            states[id] = .failed("Stop “\(other.name)” first. It’s using port \(tunnel.localPort).")
            return
        }
        do {
            let arguments = try tunnel.arguments()
            let session = makeSession()
            sessions[id] = session
            session.start(arguments: arguments, autoReconnect: tunnel.autoReconnect) { [weak self] state in
                self?.states[id] = state
                if !state.isBusy { self?.sessions[id] = nil }
                // Login launches can leave the decision pending in the menu bar.
                if promptForHostKey, case let .awaitingTrust(key) = state {
                    self?.onHostKeyRequest?(tunnel, key)
                }
            }
        } catch {
            states[id] = .failed(error.localizedDescription)
        }
    }

    public func approve(_ key: SSHHostKey, for tunnel: Tunnel) {
        sessions[tunnel.id]?.approve(key)
    }

    public func stop(_ tunnel: Tunnel) { sessions[tunnel.id]?.stop() }

    public func prepareForSleep() {
        for session in sessions.values { session.prepareForSleep() }
    }

    public func resumeAfterWake() {
        for session in sessions.values { session.resumeAfterWake() }
    }

    public func stopAll() {
        for session in Array(sessions.values) { session.stop() }
    }

    public func shutdown() {
        let active = Array(sessions.values)
        active.forEach { $0.stop() }
        active.forEach { $0.shutdown() }
    }
}
