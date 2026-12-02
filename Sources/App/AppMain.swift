import SwiftUI
import AppKit
import ServiceManagement

/// Headless entry points for testing:  SidecarConnect --status | --connect [extend|mirror] [--device NAME] | --disconnect
enum CLI {
    nonisolated(unsafe) static var isActive = false

    @MainActor
    static func runIfRequested() -> Bool {
        let args = Array(CommandLine.arguments.dropFirst())
        guard let cmd = args.first, cmd.hasPrefix("--"), !cmd.hasPrefix("-NS"), !cmd.hasPrefix("-Apple") else { return false }
        isActive = true
        let bridge = SidecarBridge.shared
        func out(_ s: String) { print(s); fflush(stdout) }

        switch cmd {
        case "--status":
            out("SidecarCore: \(bridge.loadError ?? "OK")")
            RunLoop.main.run(until: Date().addingTimeInterval(1.5))
            out("Devices: \(bridge.devices().map(\.name))")
            out("Connected: \(bridge.connectedDevices().map(\.name))")
            out("iPad on USB: \(USBDetector.iPadOnUSB())")
            out("Preflight: \(Preflight.run())")
            exit(0)
        case "--enable-login-item", "--disable-login-item":
            do {
                if cmd == "--enable-login-item" { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
                out("Login item: \(SMAppService.mainApp.status == .enabled ? "enabled" : "disabled") (\(Bundle.main.bundlePath))")
                exit(0)
            } catch { out("Login item error: \(error.localizedDescription)"); exit(5) }
        case "--diagnose":
            let name = args.firstIndex(of: "--device").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }
            Diagnose.run(deviceName: name)
        case "--connect", "--disconnect":
            let c = ConnectionController()
            if let i = args.firstIndex(of: "--device"), i + 1 < args.count { c.targetDevice = args[i + 1] }
            c.onFinish = { s in
                out("RESULT: \(s)")
                if case .failed = s { exit(4) } else { exit(0) }
            }
            RunLoop.main.run(until: Date().addingTimeInterval(1.5))
            if cmd == "--connect" {
                let m = args.dropFirst().first.flatMap(DisplayMode.init(rawValue:)) ?? .extend
                c.connect(mode: m)
            } else {
                c.disconnect()
                if case .idle = c.state { out("RESULT: not connected"); exit(0) }
            }
            withExtendedLifetime(c) { RunLoop.main.run() }
            return true
        default:
            out("Usage: SidecarConnect [--status | --diagnose [--device NAME] | --connect [extend|mirror] [--device NAME] | --disconnect]")
            exit(1)
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let controller = ConnectionController()

    func applicationDidFinishLaunching(_ n: Notification) {
        let c = controller
        let hk = HotKeyCenter.shared
        let ok1 = hk.register(keyCode: HotKeys.toggle, modifiers: HotKeys.mods) { c.toggle() }
        let ok2 = hk.register(keyCode: HotKeys.extend, modifiers: HotKeys.mods) { c.connect(mode: .extend) }
        let ok3 = hk.register(keyCode: HotKeys.mirror, modifiers: HotKeys.mods) { c.connect(mode: .mirror) }
        c.note(ok1 && ok2 && ok3 ? "Hotkeys: \(HotKeys.description)" : "Some hotkeys could not be registered (already in use)")
        DockSupport.apply()
    }

    /// Dock-icon click, or opening the app again from Finder/Spotlight while it runs:
    /// open the panel. Also the way back in if both the Dock icon and the menu-bar icon are hidden.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        DockSupport.showPanel(controller: controller)
        return false
    }

    /// Closing the panel window must not quit the app.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

struct SidecarConnectApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate

    var body: some Scene {
        MenuBarExtra {
            MenuContent(c: delegate.controller)
        } label: {
            MenuBarLabel(c: delegate.controller)
        }
        .menuBarExtraStyle(.window)
    }
}

@main
enum Entry {
    @MainActor static func main() {
        if !CLI.runIfRequested() { SidecarConnectApp.main() }
    }
}
