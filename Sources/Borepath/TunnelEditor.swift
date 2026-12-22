import BorepathCore
import SwiftUI

@MainActor
struct TunnelEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State private var draft: Tunnel
    let store: TunnelStore
    @State private var error: String?
    @FocusState private var nameFocused: Bool

    init(draft: Tunnel, store: TunnelStore) {
        _draft = State(initialValue: draft)
        self.store = store
    }

    private var isNew: Bool { !store.tunnels.contains { $0.id == draft.id } }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(isNew ? "New Tunnel" : "Edit Tunnel").font(.title2.bold())
            field("Name", "Staging database", $draft.name)
                .focused($nameFocused)
            VStack(alignment: .leading, spacing: 7) {
                Text("SSH server").font(.headline)
                HStack(spacing: 10) {
                    field("Host or alias", "bastion.example.com", $draft.host)
                    field("User", "Default", $draft.user).frame(width: 108)
                    field("Port", "Default", $draft.sshPort).frame(width: 74)
                }
                Text("Uses your SSH config and keys. You’ll verify new hosts on first use.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 7) {
                Text("Port forwarding").font(.headline)
                HStack(alignment: .bottom, spacing: 10) {
                    field("Local port", "5433", $draft.localPort).frame(width: 88)
                    Image(systemName: "arrow.right")
                        .foregroundStyle(.secondary).frame(height: 29)
                    field("Destination host", "db.internal", $draft.destination)
                    field("Port", "5432", $draft.remotePort).frame(width: 74)
                }
                Text("Use 127.0.0.1 for a service running on the SSH server itself.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 7) {
                Toggle("Connect automatically when Borepath starts", isOn: $draft.autoConnect)
                Toggle("Auto-reconnect after a drop or when this Mac wakes", isOn: $draft.autoReconnect)
            }
            .toggleStyle(.checkbox)
            .controlSize(.regular)
            if let error {
                Label(error, systemImage: "exclamationmark.circle.fill")
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(isNew ? "Add Tunnel" : "Save") {
                    do {
                        try store.save(draft)
                        dismiss()
                    } catch {
                        self.error = error.localizedDescription
                    }
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
            }
        }
        .controlSize(.large)
        .textFieldStyle(.roundedBorder)
        .padding(24)
        .frame(width: 486)
        .onAppear { nameFocused = true }
        .onChange(of: draft) { error = nil }
    }

    private func field(_ label: String, _ hint: String, _ text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.callout).foregroundStyle(.secondary)
            TextField(label, text: text, prompt: Text(hint))
                .labelsHidden()
                .autocorrectionDisabled()
        }
    }
}
