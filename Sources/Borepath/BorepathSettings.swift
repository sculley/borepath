import AppKit
import BorepathCore
import ServiceManagement
import SwiftUI

let hideDockIconOnCloseKey = "hideDockIconOnClose"

@MainActor
struct BorepathSettings: View {
    let store: TunnelStore
    @AppStorage(hideDockIconOnCloseKey) private var hideDockIconOnClose = false
    @State private var loginStatus: SMAppService.Status = .notRegistered
    @State private var error: String?

    // A bare executable launched with swift run isn't a macOS login item.
    private var loginItem: SMAppService? {
        Bundle.main.bundleURL.pathExtension == "app" ? .mainApp : nil
    }

    var body: some View {
        Form {
            Section {
                Toggle(isOn: Binding(get: { loginStatus == .enabled }, set: setLaunchAtLogin)) {
                    Text("Launch at login")
                    Text("Start in the menu bar without opening a window.")
                }
                .disabled(loginItem == nil)
                if loginItem == nil {
                    Text("Open Borepath.app to set up launch at login.")
                        .foregroundStyle(.secondary)
                } else if loginStatus == .requiresApproval || loginStatus == .notFound {
                    HStack {
                        Text(loginStatus == .requiresApproval
                             ? "Allow Borepath in Login Items." : "macOS couldn’t find Borepath.")
                        Spacer()
                        Button("Open Login Items…") { SMAppService.openSystemSettingsLoginItems() }
                    }
                    .font(.callout)
                }
                Toggle(isOn: $hideDockIconOnClose) {
                    Text("Hide Dock icon when the last window closes")
                    Text("Tunnels keep running in the menu bar.")
                }
            }
            Section {
                if let message = store.loadError {
                    Text(message).foregroundStyle(.secondary)
                } else if store.tunnels.isEmpty {
                    Text("Add a tunnel to set up auto-connect and auto-reconnect.")
                        .foregroundStyle(.secondary)
                } else {
                    tunnelSettings
                }
            } footer: {
                Text("Auto-connect starts a tunnel at launch. Auto-reconnect restores it after a drop or when your Mac wakes, unless you stopped it.")
            }
        }
        .formStyle(.grouped)
        .toggleStyle(.switch)
        .tint(.borepathBlue)
        .frame(width: 464, height: min(520, 264 + 52 * CGFloat(max(store.tunnels.count, 1))))
        .onAppear { refreshLoginStatus() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshLoginStatus()
        }
        .alert("Couldn’t update settings", isPresented: Binding(
            get: { error != nil }, set: { if !$0 { error = nil } }
        )) {
            Button("OK") {}
        } message: {
            Text(error ?? "")
        }
    }

    private func refreshLoginStatus() {
        loginStatus = loginItem?.status ?? .notFound
    }

    private func setLaunchAtLogin(_ enabled: Bool) {
        guard let loginItem else { return }
        defer { refreshLoginStatus() }
        do {
            if enabled {
                switch loginItem.status {
                case .enabled: return
                case .requiresApproval: SMAppService.openSystemSettingsLoginItems()
                default: try loginItem.register()
                }
            } else {
                try loginItem.unregister()
            }
        } catch {
            if loginItem.status != .requiresApproval {
                self.error = error.localizedDescription
            }
        }
    }

    private var tunnelSettings: some View {
        Grid(horizontalSpacing: 14, verticalSpacing: 9) {
            GridRow {
                Text("Tunnel").gridColumnAlignment(.leading)
                Text("Auto-connect").fixedSize()
                Text("Auto-reconnect").fixedSize()
            }
            .font(.callout.weight(.medium))
            .foregroundStyle(.secondary)
            ForEach(store.tunnels) { tunnel in
                Divider().gridCellUnsizedAxes(.horizontal)
                GridRow {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(tunnel.name)
                        Text("Local port \(tunnel.localPort) via \(tunnel.server)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .help("\(tunnel.name) · \(tunnel.localAddress) via \(tunnel.server)")
                    Toggle("Auto-connect \(tunnel.name)", isOn: preference(
                        tunnel.autoConnect, for: tunnel, update: store.setAutoConnect
                    ))
                    Toggle("Auto-reconnect \(tunnel.name)", isOn: preference(
                        tunnel.autoReconnect, for: tunnel, update: store.setAutoReconnect
                    ))
                }
            }
        }
        .labelsHidden()
        .controlSize(.small)
    }

    private func preference(_ enabled: Bool, for tunnel: Tunnel,
                            update: @escaping (Bool, Tunnel) throws -> Void) -> Binding<Bool> {
        Binding(get: { enabled }, set: { newValue in
            do {
                try update(newValue, tunnel)
            } catch {
                self.error = error.localizedDescription
            }
        })
    }
}
