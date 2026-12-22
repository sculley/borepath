import AppKit
import BorepathCore
import SwiftUI

@MainActor
private func bringBorepathForward() {
    if NSApp.activationPolicy() != .regular {
        NSApp.setActivationPolicy(.regular)
    }
    NSApp.activate()
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let store = TunnelStore(file: URL.applicationSupportDirectory.appending(path: "Borepath/tunnels.json"))

    func applicationDidFinishLaunching(_ notification: Notification) {
        // The launch event is only available synchronously in this callback.
        let event = NSAppleEventManager.shared().currentAppleEvent
        let atLogin = event?.eventID == kAEOpenApplication &&
            event?.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem

        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(self, selector: #selector(willSleep(_:)),
                              name: NSWorkspace.willSleepNotification, object: nil)
        workspace.addObserver(self, selector: #selector(didWake(_:)),
                              name: NSWorkspace.didWakeNotification, object: nil)

        store.onHostKeyRequest = { [weak self] tunnel, key in
            // Present after the SSH exit handler returns, even for menu bar launches.
            DispatchQueue.main.async { self?.verifyHost(tunnel, key: key) }
        }
        if atLogin {
            NSApp.setActivationPolicy(.accessory)
        } else {
            showTunnels()
        }
        store.startAutomaticTunnels(promptForHostKeys: !atLogin)
    }

    @objc private func willSleep(_ notification: Notification) { store.prepareForSleep() }
    @objc private func didWake(_ notification: Notification) { store.resumeAfterWake() }

    // Create the window only on demand so a login launch never opens or restores it.
    private lazy var tunnelWindow: NSWindow = {
        let content = TunnelWindow(store: store).tint(.borepathBlue)
        let window = NSWindow(contentViewController: NSHostingController(rootView: content))
        window.title = "Borepath"
        window.styleMask.insert(.fullSizeContentView)
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isRestorable = false
        window.isReleasedWhenClosed = false
        window.center()
        return window
    }()

    func showTunnels() {
        bringBorepathForward()
        if tunnelWindow.isMiniaturized { tunnelWindow.deminiaturize(nil) }
        tunnelWindow.makeKeyAndOrderFront(nil)
    }

    private func verifyHost(_ tunnel: Tunnel, key: SSHHostKey) {
        guard store.state(for: tunnel) == .awaitingTrust(key) else { return }
        let alert = NSAlert()
        alert.messageText = "Trust this SSH server?"
        alert.informativeText = """
        “\(tunnel.name)” is connecting to \(key.host) for the first time.

        Check this \(key.algorithm) fingerprint with your server administrator. If it matches, OpenSSH will save the key and Borepath will reconnect automatically.
        """
        let fingerprint = NSTextField(labelWithString: key.fingerprint)
        fingerprint.font = .monospacedSystemFont(ofSize: 12, weight: .medium)
        fingerprint.isSelectable = true
        fingerprint.sizeToFit()
        alert.accessoryView = fingerprint
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\r"
        alert.addButton(withTitle: "Trust & Connect")

        NSApp.activate()
        let response = alert.runModal()
        guard store.state(for: tunnel) == .awaitingTrust(key) else { return }
        if response == .alertSecondButtonReturn {
            store.approve(key, for: tunnel)
        } else {
            store.stop(tunnel)
        }
    }

    private var hideDockIconOnClose: Bool {
        UserDefaults.standard.bool(forKey: hideDockIconOnCloseKey)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        if hideDockIconOnClose {
            sender.setActivationPolicy(.accessory)
        }
        return false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        showTunnels()
        return false
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        guard !windowsToClose.isEmpty else { return nil }
        let menu = NSMenu()
        menu.addItem(withTitle: "Close to Menu Bar", action: #selector(closeToMenuBar(_:)),
                     keyEquivalent: "").target = self
        return menu
    }

    private var windowsToClose: [NSWindow] {
        guard hideDockIconOnClose, NSApp.modalWindow == nil else { return [] }
        let windows = NSApp.windows.filter {
            ($0.isVisible || $0.isMiniaturized) && $0.styleMask.contains(.closable)
                && !($0 is NSPanel) && !$0.isSheet
        }
        // Keep the editor and its draft intact until the user finishes it.
        return windows.contains { $0.attachedSheet != nil } ? [] : windows
    }

    @objc private func closeToMenuBar(_ sender: Any?) {
        for window in windowsToClose { window.performClose(nil) }
    }

    func applicationWillTerminate(_ notification: Notification) {
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        store.shutdown()
    }
}

@main
@MainActor
struct BorepathApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        MenuBarExtra {
            TunnelMenu(store: delegate.store, showTunnels: delegate.showTunnels)
        } label: {
            Label("Borepath", systemImage: delegate.store.activeCount > 0
                  ? "arrow.left.arrow.right.circle.fill" : "arrow.left.arrow.right.circle")
        }

        Settings {
            BorepathSettings(store: delegate.store)
                .onAppear { bringBorepathForward() }
        }
    }
}

@MainActor
private struct TunnelMenu: View {
    #if compiler(>=6.0)
    @Environment(\.openSettings) private var openSettings
    #endif
    let store: TunnelStore
    let showTunnels: () -> Void

    var body: some View {
        Button("Open Borepath", action: showTunnels)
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
                } else if state == .reconnecting {
                    Text("Reconnecting…")
                } else if case let .awaitingTrust(key) = state {
                    Button("Verify Host Key…") { store.onHostKeyRequest?(tunnel, key) }
                }
            }
            if store.canStopAll {
                Divider()
                Button("Stop All Tunnels") { store.stopAll() }
            }
        }
        Divider()
        #if compiler(>=6.0)
        Button("Settings…") {
            bringBorepathForward()
            openSettings()
        }
        .keyboardShortcut(",")
        #else
        // Xcode 15 exposes SettingsLink but not the openSettings action.
        SettingsLink()
        #endif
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
