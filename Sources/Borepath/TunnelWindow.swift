import AppKit
import BorepathCore
import SwiftUI

@MainActor
struct TunnelWindow: View {
    let store: TunnelStore
    @State private var editor: Tunnel?
    @State private var deleting: Tunnel?
    @State private var error: String?

    private var windowHeight: CGFloat {
        guard !store.tunnels.isEmpty else { return 338 }
        let content = store.tunnels.reduce(CGFloat.zero) { height, tunnel in
            if case .failed = store.state(for: tunnel) { return height + 85 }
            return height + 65
        }
        return 112 + min(content, 6 * 65) + 46
    }

    var body: some View {
        VStack(spacing: 0) {
            PassHeader(active: store.activeCount)
            if let message = store.loadError {
                VStack(spacing: 12) {
                    Text("Can’t open saved tunnels").font(.headline)
                    Text(message).textSelection(.enabled).foregroundStyle(.secondary)
                    Button("Try Again") { store.load() }
                }
                .multilineTextAlignment(.center)
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if store.tunnels.isEmpty {
                VStack(spacing: 10) {
                    Text("Your first tunnel").font(.title3.weight(.semibold))
                    Text("Forward a port on this Mac to a service\nthrough an SSH server.")
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.secondary)
                        .lineSpacing(2)
                    newButton.buttonStyle(.borderedProminent).controlSize(.large).padding(.top, 8)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(store.tunnels) { tunnel in
                            TunnelRow(store: store, tunnel: tunnel,
                                      edit: { editor = tunnel }, delete: { deleting = tunnel })
                            if tunnel.id != store.tunnels.last?.id {
                                Divider().padding(.leading, 68)
                            }
                        }
                    }
                }
                .scrollBounceBehavior(.basedOnSize)
                Divider()
                HStack {
                    newButton
                        .buttonStyle(.plain)
                        .font(.system(size: 13, weight: .medium))
                    Spacer()
                    Button("Stop All") { store.stopAll() }
                        .disabled(!store.canStopAll)
                }
                .padding(.horizontal, 20)
                .frame(height: 46)
                .background(Color(nsColor: .windowBackgroundColor))
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
        .frame(minWidth: 436, idealWidth: 478, maxWidth: 630)
        .frame(height: windowHeight)
        .ignoresSafeArea(.container, edges: .top)
        .sheet(item: $editor) { draft in
            TunnelEditor(draft: draft, store: store)
        }
        .alert("Delete “\(deleting?.name ?? "")”?", isPresented: presented($deleting)) {
            Button("Cancel", role: .cancel) {}
            Button("Delete", role: .destructive) {
                guard let deleting else { return }
                do { try store.delete(deleting) } catch { self.error = error.localizedDescription }
            }
        } message: {
            Text("This removes the saved tunnel from this Mac.")
        }
        .alert("Couldn’t delete tunnel", isPresented: presented($error)) {
            Button("OK") {}
        } message: {
            Text(error ?? "")
        }
    }

    private var newButton: some View {
        Button { editor = Tunnel() } label: {
            Label("New Tunnel", systemImage: "plus")
        }
        .keyboardShortcut("n")
        .help("New Tunnel (⌘N)")
    }

    private func presented<Value>(_ item: Binding<Value?>) -> Binding<Bool> {
        Binding(get: { item.wrappedValue != nil }, set: { if !$0 { item.wrappedValue = nil } })
    }
}

@MainActor
private struct TunnelRow: View {
    let store: TunnelStore
    let tunnel: Tunnel
    let edit: () -> Void
    let delete: () -> Void
    @State private var showFailure = false

    private var state: SSHState { store.state(for: tunnel) }

    private var service: (symbol: String, color: Color) {
        switch tunnel.remotePort {
        case "5432", "3306", "27017", "1433", "1521": ("cylinder.split.1x2", .borepathBlue)
        case "6379", "11211": ("square.3.layers.3d", .orange)
        case "80", "443", "3000", "8000", "8080", "8443": ("globe", .teal)
        case "22": ("terminal", .indigo)
        default: ("server.rack", .purple)
        }
    }

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: service.symbol)
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(service.color)
                .frame(width: 36, height: 36)
                .background(service.color.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 7) {
                    Text(tunnel.name).font(.system(size: 14, weight: .semibold))
                        .lineLimit(1)
                    if case let .awaitingTrust(key) = state {
                        Button("Verify Host Key…") { store.onHostKeyRequest?(tunnel, key) }
                            .buttonStyle(.link)
                            .controlSize(.small)
                            .fixedSize()
                    }
                    if state == .reconnecting {
                        Label("Reconnecting…", systemImage: "arrow.clockwise")
                            .font(.caption).foregroundStyle(.secondary)
                            .fixedSize()
                    } else if state == .starting || state == .stopping {
                        ProgressView().controlSize(.mini)
                        Text(state == .starting ? "Connecting" : "Stopping")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                HStack(spacing: 6) {
                    Text(tunnel.localAddress).fixedSize()
                    Image(systemName: "arrow.right").font(.system(size: 10, weight: .medium))
                    Text(tunnel.remoteAddress).truncationMode(.middle)
                }
                .lineLimit(1)
                .font(.system(size: 11.5, design: .monospaced))
                .foregroundStyle(.secondary)
                if case let .failed(reason) = state {
                    failureButton(reason)
                }
            }
            .help("\(tunnel.name) via \(tunnel.server)\n\(tunnel.localAddress) → \(tunnel.remoteAddress)")
            Spacer(minLength: 0)
            Toggle(tunnel.name, isOn: store.switchBinding(for: tunnel))
                .labelsHidden()
                .toggleStyle(.switch)
                .tint(.borepathBlue)
                .disabled(state == .stopping)
                .help(state.canStop ? "Stop tunnel" : "Start tunnel")
            Menu {
                Text("Via \(tunnel.server)")
                Button("Copy Local Address") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(tunnel.localAddress, forType: .string)
                }
                Divider()
                Button("Edit Tunnel…", action: edit).disabled(state.isBusy)
                Button("Delete Tunnel…", role: .destructive, action: delete).disabled(state.isBusy)
                if state.isBusy { Text("Stop to edit or delete") }
            } label: {
                Image(systemName: "ellipsis.circle").font(.system(size: 17))
                    .foregroundStyle(.secondary)
                    .frame(width: 22, height: 26)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("Options for \(tunnel.name)")
        }
        .padding(.leading, 20)
        .padding(.trailing, 16)
        .padding(.vertical, 12)
        .frame(minHeight: 64)
    }

    private func failureButton(_ reason: String) -> some View {
        Button {
            showFailure = true
        } label: {
            Label("Connection failed · Details", systemImage: "exclamationmark.circle")
                .font(.caption.weight(.medium))
                .foregroundStyle(.red)
        }
        .buttonStyle(.plain)
        .popover(isPresented: $showFailure) {
            VStack(alignment: .leading, spacing: 10) {
                Text("Couldn’t connect via \(tunnel.server)").font(.headline)
                ScrollView {
                    Text(reason).font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: 88)
                if reason.localizedCaseInsensitiveContains("host key") {
                    Text("Check the fingerprint with your server administrator before trying again. A changed key can mean you’re connecting to a different server.")
                } else if reason.localizedCaseInsensitiveContains("permission denied") {
                    Text("Check your SSH user and load the key into your SSH agent.")
                }
                HStack {
                    Button("Edit…") { showFailure = false; edit() }
                    Spacer()
                    Button("Retry") { showFailure = false; store.start(tunnel) }
                        .buttonStyle(.borderedProminent)
                }
            }
            .padding(16)
            .frame(width: 340)
        }
    }
}
