import Foundation
import IOKit
import CoreWLAN
import CoreGraphics
import AppKit

/// Is an iPad attached over USB? Looks for an Apple (0x05AC) IOUSBHostDevice whose product name contains "iPad".
public enum USBDetector {
    public static func iPadOnUSB() -> Bool {
        guard let matching = IOServiceMatching("IOUSBHostDevice") else { return false }
        var iter: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iter) == KERN_SUCCESS else { return false }
        defer { IOObjectRelease(iter) }
        var found = false
        while case let svc = IOIteratorNext(iter), svc != 0 {
            defer { IOObjectRelease(svc) }
            let vendor = (IORegistryEntryCreateCFProperty(svc, "idVendor" as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? NSNumber)?.intValue
            let product = IORegistryEntryCreateCFProperty(svc, "USB Product Name" as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? String
            if vendor == 0x05AC, let p = product, p.localizedCaseInsensitiveContains("iPad") { found = true }
        }
        return found
    }
}

/// Mac-side Bluetooth / Wi-Fi / Handoff checks. None of these need TCC prompts.
public enum Preflight {
    public static func run() -> PreflightReport {
        PreflightReport(bluetoothOn: bluetoothOn(), wifiOn: wifiOn(), handoffOn: handoffOn())
    }

    /// Via system_profiler (~0.2s); avoids IOBluetooth/CoreBluetooth permission prompts.
    public static func bluetoothOn() -> Bool? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/system_profiler")
        p.arguments = ["SPBluetoothDataType", "-json", "-detailLevel", "mini"]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return BluetoothProfilerParser.isOn(json: data)
    }

    public static func wifiOn() -> Bool? {
        guard let iface = CWWiFiClient.shared().interface() else { return nil }  // no Wi-Fi hardware
        return iface.powerOn()
    }

    /// Handoff = "Allow Handoff between this Mac and your iCloud devices" (General ▸ AirDrop & Handoff).
    /// Stored per-host in com.apple.coreservices.useractivityd; a missing key means on (the default).
    public static func handoffOn() -> Bool? {
        let domain = "com.apple.coreservices.useractivityd" as CFString
        func read(_ key: String) -> Bool? {
            let v = CFPreferencesCopyValue(key as CFString, domain, kCFPreferencesCurrentUser, kCFPreferencesCurrentHost)
            return (v as? NSNumber)?.boolValue
        }
        let adv = read("ActivityAdvertisingAllowed") ?? true
        let rcv = read("ActivityReceivingAllowed") ?? true
        return adv && rcv
    }
}

/// Extend vs. mirror. SidecarDisplayConfig has no mirror flag, so mirroring is applied after
/// connecting through the public CoreGraphics display-configuration API.
public enum DisplayArranger {
    public static func onlineDisplays() -> [CGDirectDisplayID] {
        var n: UInt32 = 0
        CGGetOnlineDisplayList(0, nil, &n)
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(n))
        CGGetOnlineDisplayList(n, &ids, &n)
        return Array(ids.prefix(Int(n)))
    }

    /// Best-effort: find the Sidecar display.
    @MainActor
    public static func findSidecarDisplay(reported: CGDirectDisplayID?, before: [CGDirectDisplayID], deviceName: String) -> CGDirectDisplayID? {
        let now = onlineDisplays()
        if let r = reported, now.contains(r) { return r }
        let new = now.filter { !before.contains($0) }
        if new.count == 1 { return new[0] }
        let wanted = NameMatcher.normalize(deviceName)
        for screen in NSScreen.screens {
            let name = NameMatcher.normalize(screen.localizedName)
            if name.contains("sidecar") || name.contains("ipad") || (!wanted.isEmpty && name.contains(wanted)),
               let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
                return id.uint32Value
            }
        }
        return new.first
    }

    /// Mirror `sidecar` onto the main (non-Sidecar) display, or un-mirror it.
    public static func apply(_ mode: DisplayMode, sidecar: CGDirectDisplayID) -> String? {
        var main = CGMainDisplayID()
        if main == sidecar {
            main = onlineDisplays().first(where: { $0 != sidecar && CGDisplayIsBuiltin($0) != 0 })
                ?? onlineDisplays().first(where: { $0 != sidecar }) ?? main
        }
        var cfg: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&cfg) == .success, let cfg else { return "Could not begin display configuration" }
        let target: CGDirectDisplayID = mode == .mirror ? main : kCGNullDirectDisplay
        let err = CGConfigureDisplayMirrorOfDisplay(cfg, sidecar, target)
        guard err == .success else { CGCancelDisplayConfiguration(cfg); return "Mirroring failed (CGError \(err.rawValue))" }
        let done = CGCompleteDisplayConfiguration(cfg, .forSession)
        return done == .success ? nil : "Display configuration failed (CGError \(done.rawValue))"
    }

    public static func isMirrored(_ sidecar: CGDirectDisplayID) -> Bool {
        CGDisplayIsInMirrorSet(sidecar) != 0
    }
}
