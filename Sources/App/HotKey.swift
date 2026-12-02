import Carbon.HIToolbox
import Foundation

/// Global hotkeys via Carbon RegisterEventHotKey — works without Accessibility permission.
final class HotKeyCenter {
    static let shared = HotKeyCenter()
    private var handlers: [UInt32: () -> Void] = [:]
    private var refs: [EventHotKeyRef] = []
    private var installed = false
    private var nextID: UInt32 = 1

    /// Returns false if the combo is already taken by another app.
    @discardableResult
    func register(keyCode: Int, modifiers: Int, handler: @escaping () -> Void) -> Bool {
        installIfNeeded()
        let id = nextID; nextID += 1
        var ref: EventHotKeyRef?
        let hkID = EventHotKeyID(signature: OSType(0x5343_4E43) /* 'SCNC' */, id: id)
        let status = RegisterEventHotKey(UInt32(keyCode), UInt32(modifiers), hkID, GetApplicationEventTarget(), 0, &ref)
        guard status == noErr, let ref else { return false }
        refs.append(ref)
        handlers[id] = handler
        return true
    }

    private func installIfNeeded() {
        guard !installed else { return }
        installed = true
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var hk = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                              nil, MemoryLayout<EventHotKeyID>.size, nil, &hk)
            let id = hk.id
            DispatchQueue.main.async { HotKeyCenter.shared.handlers[id]?() }
            return noErr
        }, 1, &spec, nil, nil)
    }
}

enum HotKeys {
    static let mods = controlKey | optionKey | cmdKey
    /// ⌃⌥⌘I — connect (current mode) / disconnect / cancel
    static let toggle = kVK_ANSI_I
    /// ⌃⌥⌘E — connect in Extend mode;  ⌃⌥⌘M — connect in Mirror mode
    static let extend = kVK_ANSI_E
    static let mirror = kVK_ANSI_M
    static let description = "⌃⌥⌘I toggle · ⌃⌥⌘E extend · ⌃⌥⌘M mirror"
}
