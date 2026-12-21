import AppKit
import BorepathCore
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let store = TunnelStore(file: URL.applicationSupportDirectory.appending(path: "Borepath/tunnels.json"))

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationWillTerminate(_ notification: Notification) {
        store.shutdown()
    }
}

@main
@MainActor
struct BorepathApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        Window("Borepath", id: "tunnels") {
            TunnelWindow(store: delegate.store)
                .tint(.borepathBlue)
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)

        MenuBarExtra {
            TunnelMenu(store: delegate.store)
        } label: {
            Label("Borepath", systemImage: delegate.store.activeCount > 0
                  ? "arrow.left.arrow.right.circle.fill" : "arrow.left.arrow.right.circle")
        }
    }
}

@MainActor
private struct TunnelMenu: View {
    @Environment(\.openWindow) private var openWindow
    let store: TunnelStore

    var body: some View {
        Button("Open Borepath") {
            openWindow(id: "tunnels")
            NSApp.activate()
        }
        if !store.tunnels.isEmpty {
            Divider()
            ForEach(store.tunnels) { tunnel in
                let state = store.state(for: tunnel)
                Toggle(isOn: store.switchBinding(for: tunnel)) {
                    Text("\(tunnel.name)  ·  \(tunnel.localPort)")
                }
                .disabled(state == .stopping)
                if case .failed = state {
                    Text("Connection failed. Open Borepath for details.")
                } else if state == .starting {
                    Text("Connecting…")
                }
            }
            if store.canStopAll {
                Divider()
                Button("Stop All Tunnels") { store.stopAll() }
            }
        }
        Divider()
        Button("Quit Borepath") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }
}

extension TunnelStore {
    func switchBinding(for tunnel: Tunnel) -> Binding<Bool> {
        Binding(
            get: { self.state(for: tunnel).canStop },
            set: { enabled in
                if enabled { self.start(tunnel) } else { self.stop(tunnel) }
            }
        )
    }
}

extension Color {
    static let borepathBlue = Color(red: 0.20, green: 0.40, blue: 0.96)
}
