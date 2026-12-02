import Foundation
import SwiftUI
import CoreGraphics

enum ConnState: Equatable {
    case idle                                   // not connected
    case connecting(detail: String)
    case retrying(detail: String, warning: String?)
    case connected(transport: Transport, mode: DisplayMode)
    case disconnecting
    case failed(reason: String)

    var isBusy: Bool {
        switch self { case .connecting, .retrying, .disconnecting: return true; default: return false }
    }
}

@MainActor
final class ConnectionController: ObservableObject {
    static let defaultTarget = "Alex's iPad"

    @Published private(set) var state: ConnState = .idle
    @Published private(set) var log: [String] = []
    @Published private(set) var availableDevices: [String] = []
    @Published private(set) var lastPreflight: PreflightReport?
    @Published private(set) var usbPresent = false

    @Published var targetDevice: String = UserDefaults.standard.string(forKey: "targetDevice") ?? ConnectionController.defaultTarget {
        didSet { UserDefaults.standard.set(targetDevice, forKey: "targetDevice") }
    }
    @Published var mode: DisplayMode = DisplayMode(rawValue: UserDefaults.standard.string(forKey: "displayMode") ?? "") ?? .extend {
        didSet { UserDefaults.standard.set(mode.rawValue, forKey: "displayMode") }
    }
    var retries: Int {
        let r = UserDefaults.standard.integer(forKey: "retries"); return r > 0 ? r : 3
    }

    private let bridge = SidecarBridge.shared
    private var task: Task<Void, Never>?
    private var pollTimer: Timer?
    private var connectedTransport: Transport = .wireless

    /// For CLI/test runs: completion hook.
    var onFinish: ((ConnState) -> Void)?

    init() {
        if let e = bridge.loadError { state = .failed(reason: e) }
        pollTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.poll() }
        }
        poll()
    }

    // MARK: - Public actions

    func toggle() {
        switch state {
        case .connected: disconnect()
        case .connecting, .retrying: cancel()
        default: connect()
        }
    }

    func connect(mode requested: DisplayMode? = nil) {
        if let requested { mode = requested }
        guard !state.isBusy else { return }
        task?.cancel()
        task = Task { await runConnect() }
    }

    func cancel() {
        task?.cancel()
        task = nil
        state = .idle
        note("Cancelled")
    }

    func disconnect() {
        guard let dev = findTarget(in: bridge.connectedDevices()) ?? bridge.connectedDevices().first else {
            state = .idle; return
        }
        task?.cancel()
        state = .disconnecting
        task = Task {
            if let e = await bridge.disconnect(dev) {
                note("Disconnect error: \(e.message)")
                state = .failed(reason: "Disconnect failed: \(e.message)")
            } else {
                note("Disconnected from \(dev.name)")
                state = .idle
            }
            onFinish?(state)
        }
    }

    /// Switch extend ⇄ mirror; applies live if already connected.
    func setMode(_ m: DisplayMode) {
        mode = m
        guard case .connected(let t, _) = state,
              let dev = findTarget(in: bridge.connectedDevices()) ?? bridge.connectedDevices().first else { return }
        let id = DisplayArranger.findSidecarDisplay(reported: bridge.displayID(for: dev), before: [], deviceName: dev.name)
        if let id, let err = DisplayArranger.apply(m, sidecar: id) {
            note(err)
            state = .failed(reason: err)
        } else if id == nil {
            note("Could not locate the Sidecar display to \(m.label.lowercased())")
        } else {
            note("Switched to \(m.label)")
            state = .connected(transport: t, mode: m)
        }
    }

    func runPreflightNow() {
        Task.detached {
            let p = Preflight.run()
            await MainActor.run { self.lastPreflight = p; self.note("Preflight: \(p.summary)") }
        }
    }

    // MARK: - Core flow

    private func runConnect() async {
        guard bridge.isAvailable else {
            finish(.failed(reason: bridge.loadError ?? "Sidecar unavailable")); return
        }
        state = .connecting(detail: "Looking for \(targetDevice)…")
        note("Connect requested (\(mode.label))")

        // 0. Already connected?
        if let dev = findTarget(in: bridge.connectedDevices()) {
            note("\(dev.name) already connected")
            await applyMode(device: dev, before: [], transport: connectedTransport)
            return
        }

        // 1. Find device (list can take a moment to populate after launch).
        var device: SidecarDeviceInfo?
        for _ in 0..<10 {
            device = findTarget(in: bridge.devices())
            if device != nil || Task.isCancelled { break }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        if Task.isCancelled { return }
        guard let device else {
            let p = await preflight()
            let names = bridge.devices().map(\.name)
            var reason = "\(targetDevice) not found"
            reason += names.isEmpty ? " — no Sidecar devices are visible" : " (visible: \(names.joined(separator: ", ")))"
            finish(.failed(reason: FailureText.make(lastError: reason, triedTransports: [], preflight: p)))
            return
        }
        note("Found \(device.name)")

        // 2. Choose transport order.
        let usb = USBDetector.iPadOnUSB()
        usbPresent = usb
        let plan = AttemptPlan.make(usbPresent: usb, retries: retries)
        note(usb ? "iPad detected on USB → USB first" : "No iPad on USB → wireless first")

        var tried: [Transport] = []
        var lastError = ""
        var allTimedOut = true
        let before = DisplayArranger.onlineDisplays()

        for (stepIndex, step) in plan.steps.enumerated() {
            tried.append(step.transport)
            if stepIndex > 0 { note("Falling back to \(step.transport.label)") }
            attempts: for attempt in 1...step.attempts {
                if Task.isCancelled { return }
                state = .connecting(detail: "\(step.transport.label) — attempt \(attempt)/\(step.attempts)")
                note("Connecting via \(step.transport.label) (attempt \(attempt))")
                let err = await bridge.connect(device, transport: step.transport)
                if Task.isCancelled { return }
                guard let err else {
                    connectedTransport = step.transport
                    note("Connected via \(step.transport.label)")
                    await applyMode(device: device, before: before, transport: step.transport)
                    return
                }
                lastError = err.message
                if !err.kind.isTimeout { allTimedOut = false }
                note("Error: \(err.message) [\(err.domain) \(err.code)]")

                guard err.kind.isTimeout else {
                    // Non-timeout errors are not transient; go straight to the other transport.
                    break attempts
                }
                guard attempt < step.attempts else { break attempts }

                // Before retrying: check Bluetooth / Wi-Fi / Handoff.
                let p = await preflight()
                if step.transport == .wireless && p.blocksWireless {
                    note("\(p.summary) — skipping wireless retries")
                    state = .retrying(detail: "Wireless can't work: \(p.summary)", warning: p.summary)
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                    break attempts
                }
                let delay = Backoff.delay(after: attempt)
                let warning = p.allOn ? nil : p.summary
                for remaining in stride(from: Int(delay.rounded(.up)), to: 0, by: -1) {
                    if Task.isCancelled { return }
                    state = .retrying(detail: "Timed out — retrying \(step.transport.label) in \(remaining)s", warning: warning)
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                }
            }
        }

        let p = await preflight()
        finish(.failed(reason: FailureText.make(lastError: lastError, triedTransports: tried, preflight: p, allTimedOut: allTimedOut && !tried.isEmpty)))
    }

    private func applyMode(device: SidecarDeviceInfo, before: [CGDirectDisplayID], transport: Transport) async {
        var id: CGDirectDisplayID?
        for _ in 0..<20 {  // display can take a moment to come online
            id = DisplayArranger.findSidecarDisplay(reported: bridge.displayID(for: device), before: before, deviceName: device.name)
            if id != nil { break }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        if let id {
            let wantMirror = mode == .mirror
            if wantMirror != DisplayArranger.isMirrored(id), let err = DisplayArranger.apply(mode, sidecar: id) {
                note(err)
                finish(.failed(reason: "Connected via \(transport.label), but \(err.lowercased())"))
                return
            }
        } else if mode == .mirror {
            note("Could not find the Sidecar display to mirror")
        }
        finish(.connected(transport: transport, mode: mode))
    }

    private func preflight() async -> PreflightReport {
        let p = await Task.detached { Preflight.run() }.value
        lastPreflight = p
        note("Preflight: \(p.summary)")
        return p
    }

    private func finish(_ s: ConnState) {
        state = s
        if case .failed(let r) = s { note("Failed: \(r)") }
        onFinish?(s)
    }

    private func findTarget(in list: [SidecarDeviceInfo]) -> SidecarDeviceInfo? {
        guard let i = NameMatcher.bestMatch(target: targetDevice, in: list.map(\.name)) else { return nil }
        return list[i]
    }

    /// Track connection changes made outside the app (Control Center, iPad unplugged…).
    private func poll() {
        availableDevices = bridge.devices().map(\.name)
        guard !state.isBusy else { return }
        let connected = findTarget(in: bridge.connectedDevices()) != nil
        switch state {
        case .connected where !connected:
            note("Sidecar session ended")
            state = .idle
        case .idle where connected, .failed where connected:
            state = .connected(transport: connectedTransport, mode: mode)
        default: break
        }
    }

    func note(_ s: String) {
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss"
        let line = "\(f.string(from: Date()))  \(s)"
        log.append(line)
        if log.count > 200 { log.removeFirst(log.count - 200) }
        if ProcessInfo.processInfo.environment["SIDECAR_CONNECT_VERBOSE"] != nil || CLI.isActive {
            FileHandle.standardError.write((line + "\n").data(using: .utf8)!)
        }
    }
}
