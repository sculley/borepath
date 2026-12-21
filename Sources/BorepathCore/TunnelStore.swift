import Foundation
import Observation

extension SSHState {
    public var isBusy: Bool {
        switch self {
        case .running, .starting, .stopping: true
        case .stopped, .failed: false
        }
    }

    public var canStop: Bool { self == .starting || self == .running }
}

@MainActor @Observable
public final class TunnelStore {
    public private(set) var tunnels: [Tunnel] = []
    public private(set) var loadError: String?
    private var states: [UUID: SSHState] = [:]
    @ObservationIgnored private var sessions: [UUID: SSHSession] = [:]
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
        var updated = tunnels
        if let index = updated.firstIndex(where: { $0.id == tunnel.id }) {
            updated[index] = tunnel
        } else {
            updated.append(tunnel)
        }
        try commit(updated, changing: tunnel)
    }

    public func delete(_ tunnel: Tunnel) throws {
        try commit(tunnels.filter { $0.id != tunnel.id }, changing: tunnel)
    }

    private func commit(_ updated: [Tunnel], changing tunnel: Tunnel) throws {
        if let loadError { throw Tunnel.ValidationError(loadError) }
        guard !state(for: tunnel).isBusy else {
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
        states[tunnel.id] = nil
    }

    public func start(_ tunnel: Tunnel) {
        let id = tunnel.id
        guard tunnels.contains(tunnel), sessions[id] == nil else { return }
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
            session.start(arguments: arguments) { [weak self] state in
                self?.states[id] = state
                if !state.isBusy { self?.sessions[id] = nil }
            }
        } catch {
            states[id] = .failed(error.localizedDescription)
        }
    }

    public func stop(_ tunnel: Tunnel) { sessions[tunnel.id]?.stop() }

    public func stopAll() {
        for session in Array(sessions.values) { session.stop() }
    }

    public func shutdown() {
        let active = Array(sessions.values)
        active.forEach { $0.stop() }
        active.forEach { $0.shutdown() }
    }
}
