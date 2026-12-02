@preconcurrency import Foundation

/// Thin wrapper around the private SidecarCore framework, following SidecarLauncher
/// (github.com/Ocasio-J/SidecarLauncher, MIT): dlopen the framework, grab
/// `+[SidecarDisplayManager sharedManager]`, and call `connectToDevice:[withConfig:]completion:`.
///
/// Selectors verified at runtime on macOS 26 (Darwin 25):
///   SidecarDisplayManager: +sharedManager +isSupported -devices -connectedDevices -recentDevices
///                          -configForDevice: -connectToDevice:completion:
///                          -connectToDevice:withConfig:completion: -disconnectFromDevice:completion:
///   SidecarDisplayConfig:  -setTransport:(q) -transport -displayID
///   SidecarDevice:         -name -identifier -model
public struct SidecarDeviceInfo: Equatable, @unchecked Sendable {
    public let name: String
    public let identifier: String
    public let model: String
    let object: NSObject

    public static func == (a: SidecarDeviceInfo, b: SidecarDeviceInfo) -> Bool { a.identifier == b.identifier }
}

public struct SidecarError: Error, Sendable {
    public let domain: String
    public let code: Int
    public let message: String
    public var kind: SidecarErrorKind { SidecarErrorKind.classify(domain: domain, code: code, message: message) }
}

public final class SidecarBridge: @unchecked Sendable {
    public static let shared = SidecarBridge()

    /// Value SidecarLauncher passes to -[SidecarDisplayConfig setTransport:] to force a wired session.
    static let wiredTransportValue: Int64 = 2

    private let manager: NSObject?
    public let loadError: String?

    private init() {
        guard dlopen("/System/Library/PrivateFrameworks/SidecarCore.framework/SidecarCore", RTLD_LAZY) != nil else {
            manager = nil; loadError = "SidecarCore framework could not be loaded"; return
        }
        guard let cls = NSClassFromString("SidecarDisplayManager") as? NSObject.Type else {
            manager = nil; loadError = "SidecarDisplayManager class not found"; return
        }
        guard cls.responds(to: Selector(("sharedManager"))),
              let m = cls.perform(Selector(("sharedManager")))?.takeUnretainedValue() as? NSObject else {
            manager = nil; loadError = "Could not get SidecarDisplayManager.sharedManager"; return
        }
        manager = m
        if cls.responds(to: Selector(("isSupported"))), (cls.value(forKey: "isSupported") as? Bool) == false {
            loadError = "This Mac does not support Sidecar"
        } else {
            loadError = nil
        }
    }

    public var isAvailable: Bool { manager != nil && loadError == nil }

    private func deviceList(_ key: String) -> [SidecarDeviceInfo] {
        guard let m = manager, let arr = m.value(forKey: key) as? [NSObject] else { return [] }
        return arr.map { d in
            SidecarDeviceInfo(
                name: (d.value(forKey: "name") as? String) ?? "Unknown",
                identifier: (d.value(forKey: "identifier") as? NSUUID)?.uuidString ?? "\(d.hash)",
                model: (d.value(forKey: "model") as? String) ?? "",
                object: d)
        }
    }

    public func devices() -> [SidecarDeviceInfo] { deviceList("devices") }
    public func connectedDevices() -> [SidecarDeviceInfo] { deviceList("connectedDevices") }

    /// The CGDirectDisplayID Sidecar reports for a connected device, if any.
    public func displayID(for device: SidecarDeviceInfo) -> UInt32? {
        guard let m = manager,
              m.responds(to: Selector(("configForDevice:"))),
              let cfg = m.perform(Selector(("configForDevice:")), with: device.object)?.takeUnretainedValue() as? NSObject,
              let n = cfg.value(forKey: "displayID") as? NSNumber, n.uint32Value != 0 else { return nil }
        return n.uint32Value
    }

    /// Connect. `.usb` forces a wired session (transport=2, as in SidecarLauncher's -wired);
    /// `.wireless` uses the default connect call, which is what Control Center does.
    public func connect(_ device: SidecarDeviceInfo, transport: Transport, timeout: TimeInterval = 45) async -> SidecarError? {
        guard let m = manager else { return SidecarError(domain: "SidecarConnect", code: -1, message: loadError ?? "Sidecar unavailable") }
        return await withCheckedContinuation { (cont: CheckedContinuation<SidecarError?, Never>) in
            let once = Once(cont)
            let cb: @convention(block) (NSError?) -> Void = { e in
                once.resume(e.map { SidecarError(domain: $0.domain, code: $0.code, message: $0.localizedDescription) })
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                once.resume(SidecarError(domain: "SidecarConnect", code: -2, message: "The device timed out."))
            }
            DispatchQueue.main.async {
                switch transport {
                case .wireless:
                    _ = m.perform(Selector(("connectToDevice:completion:")), with: device.object, with: cb)
                case .usb:
                    guard let cfgCls = NSClassFromString("SidecarDisplayConfig") as? NSObject.Type else {
                        once.resume(SidecarError(domain: "SidecarConnect", code: -3, message: "SidecarDisplayConfig not found")); return
                    }
                    let cfg = cfgCls.init()
                    let setSel = Selector(("setTransport:"))
                    typealias SetT = @convention(c) (AnyObject, Selector, Int64) -> Void
                    unsafeBitCast(cfg.method(for: setSel), to: SetT.self)(cfg, setSel, Self.wiredTransportValue)
                    let sel = Selector(("connectToDevice:withConfig:completion:"))
                    typealias ConnT = @convention(c) (AnyObject, Selector, AnyObject, AnyObject, AnyObject) -> Void
                    unsafeBitCast(m.method(for: sel), to: ConnT.self)(m, sel, device.object, cfg, cb as AnyObject)
                }
            }
        }
    }

    public func disconnect(_ device: SidecarDeviceInfo) async -> SidecarError? {
        guard let m = manager else { return nil }
        return await withCheckedContinuation { (cont: CheckedContinuation<SidecarError?, Never>) in
            let once = Once(cont)
            let cb: @convention(block) (NSError?) -> Void = { e in
                once.resume(e.map { SidecarError(domain: $0.domain, code: $0.code, message: $0.localizedDescription) })
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + 20) { once.resume(nil) }
            DispatchQueue.main.async {
                _ = m.perform(Selector(("disconnectFromDevice:completion:")), with: device.object, with: cb)
            }
        }
    }
}

/// Resumes a continuation at most once (Sidecar callbacks vs. our own watchdog).
private final class Once<T>: @unchecked Sendable {
    private var cont: CheckedContinuation<T, Never>?
    private let lock = NSLock()
    init(_ c: CheckedContinuation<T, Never>) { cont = c }
    func resume(_ v: T) {
        lock.lock(); let c = cont; cont = nil; lock.unlock()
        c?.resume(returning: v)
    }
}
