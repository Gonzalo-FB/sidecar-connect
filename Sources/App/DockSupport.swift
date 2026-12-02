import AppKit
import SwiftUI

/// "Show in Dock": the menu-bar icon can be hidden behind the notch, so by default the app also
/// gets a Dock icon. Clicking it opens the same panel as the menu-bar item, in a normal window.
@MainActor
enum DockSupport {
    static let key = "showInDock"

    /// ON unless the user turned it off.
    static var showInDock: Bool {
        get { UserDefaults.standard.object(forKey: key) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: key); apply() }
    }

    static func apply() {
        // Info.plist keeps LSUIElement=true (no Dock icon while launching); promote at runtime.
        NSApp.setActivationPolicy(showInDock ? .regular : .accessory)
    }

    private static var window: NSWindow?

    static func showPanel(controller: ConnectionController) {
        if window == nil {
            // Size the window once from the panel's natural size. Do NOT let the window track the
            // SwiftUI content size (sizingOptions = .preferredContentSize): each resize changes the
            // title-bar safe area, SwiftUI re-requests layout, and AppKit aborts after 68 update-
            // constraints passes (crashed on Dock click, 2026-12-02). Content scrolls instead.
            let natural = NSHostingView(rootView: MenuContent(c: controller)).fittingSize
            let host = NSHostingController(rootView: ScrollView { MenuContent(c: controller) })
            host.sizingOptions = []
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: max(natural.width, 330), height: max(natural.height, 300)),
                             styleMask: [.titled, .closable, .miniaturizable, .resizable],
                             backing: .buffered, defer: false)
            w.contentViewController = host
            w.setContentSize(NSSize(width: max(natural.width, 330), height: max(natural.height, 300)))
            w.contentMinSize = NSSize(width: 330, height: 200)
            w.title = "Sidecar Connect"
            w.isReleasedWhenClosed = false
            w.center()
            window = w
        }
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}
