import Foundation

/// Streams the unified log (SidecarRelay, rapportd, …) to a temp file while a connect attempt runs.
final class LinkProbe {
    let url: URL
    private let process = Process()
    private var handle: FileHandle?

    init(predicate: String = Diagnose.logPredicate) {
        url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("sidecar-probe-\(UUID().uuidString.prefix(8)).log")
        FileManager.default.createFile(atPath: url.path, contents: nil)
        handle = try? FileHandle(forWritingTo: url)
        process.executableURL = URL(fileURLWithPath: "/usr/bin/log")
        process.arguments = ["stream", "--info", "--debug", "--style", "compact", "--predicate", predicate]
        process.standardOutput = handle; process.standardError = handle
    }

    @discardableResult func start() -> Bool { (try? process.run()) != nil }

    func snapshot() -> String { (try? String(contentsOf: url, encoding: .utf8)) ?? "" }

    func stop() {
        if process.isRunning { process.terminate(); process.waitUntilExit() }
        try? handle?.close(); handle = nil
    }

    deinit { stop() }
}

/// `SidecarConnect --diagnose [--device NAME]`
/// Streams the unified log while making one connect attempt per transport, checks the Mac's
/// network environment, and prints a verdict based on what actually crossed the rapport link.
enum Diagnose {
    static let logPredicate = """
        subsystem CONTAINS[c] "sidecar" OR process IN {"SidecarRelay","SidecarDisplayAgent","sharingd","rapportd","identityservicesd","bluetoothd"}
        """

    @discardableResult
    static func sh(_ path: String, _ args: [String]) -> String {
        let p = Process(); p.executableURL = URL(fileURLWithPath: path); p.arguments = args
        let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
        do { try p.run() } catch { return "(failed to run \(path))" }
        let d = pipe.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
        return String(decoding: d, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    struct Analysis {
        var linkConnected = 0, linkReady = 0, queued = 0
        var context: [String] = []
    }

    static func analyze(_ log: String) -> Analysis {
        var a = Analysis()
        let lines = log.split(separator: "\n").map(String.init)
        for l in lines {
            if l.contains("rapportd"), l.contains("RDLinkCnx"), l.contains("] Connected to [") { a.linkConnected += 1 }
            if l.contains("rapportd"), l.contains("External state changed"), l.contains("-> Ready") { a.linkReady += 1 }
            if l.contains("Queuing send event ID 'com.apple.sidecar'") { a.queued += 1 }
        }
        // Context: relevant lines in the 12s before the first failure.
        if let failIdx = lines.firstIndex(where: { $0.contains("Close Session: SidecarErrorDomain") }) {
            let keys = ["com.apple.sidecar:", "RDLinkCnx", "SendEventID", "Queuing send", "Received", "### ", " E  "]
            let noise = ["Ignoring BLE", "Unable to decrypt", "ViceroyTrace", "cameracapture", "BundleID does not exist"]
            a.context = lines[..<min(lines.count, failIdx + 6)]
                .filter { l in keys.contains { l.contains($0) } && !noise.contains { l.contains($0) } }
                .suffix(30)
                .map { String($0.prefix(220)) }
        }
        return a
    }

    @MainActor
    static func run(deviceName: String?) -> Never {
        func out(_ s: String = "") { print(s); fflush(stdout) }
        let bridge = SidecarBridge.shared

        out("══ Sidecar Connect diagnostics ══")
        out("macOS \(ProcessInfo.processInfo.operatingSystemVersionString)")
        out("SidecarCore: \(bridge.loadError ?? "OK")")
        RunLoop.main.run(until: Date().addingTimeInterval(1.5))
        let devices = bridge.devices()
        for d in devices {
            let v = d.object.value(forKey: "version") ?? "?"
            out("Device: \(d.name)  model \(d.model)  sidecar v\(v)  id \(d.identifier.prefix(8))")
        }
        let target = deviceName ?? ConnectionController.defaultTarget
        guard let i = NameMatcher.bestMatch(target: target, in: devices.map(\.name)) else {
            out("✗ \(target) not visible to Sidecar"); exit(2)
        }
        let device = devices[i]

        out("\n── Mac environment ──")
        let pre = Preflight.run()
        out("Bluetooth \(pre.bluetoothOn.map { $0 ? "on" : "OFF" } ?? "?") · Wi-Fi \(pre.wifiOn.map { $0 ? "on" : "OFF" } ?? "?") · Handoff \(pre.handoffOn.map { $0 ? "on" : "OFF" } ?? "?")")
        out("iPad on USB: \(USBDetector.iPadOnUSB())")
        let vpn = sh("/usr/sbin/scutil", ["--nc", "list"]).split(separator: "\n").dropFirst().filter { $0.contains("(Connected)") }
        out("VPN connected: \(vpn.isEmpty ? "none" : vpn.joined(separator: "; "))")
        out("Firewall: \(sh("/usr/libexec/ApplicationFirewall/socketfilterfw", ["--getglobalstate"]))")
        let nat = sh("/usr/bin/defaults", ["read", "/Library/Preferences/SystemConfiguration/com.apple.nat", "NAT"])
        out("Internet Sharing: \(nat.contains("Enabled = 1") ? "ON" : "off")")
        let ext = sh("/usr/bin/systemextensionsctl", ["list"]).split(separator: "\n").filter { $0.contains("network_extension") || $0.contains("[activated") }
        out("Network extensions: \(ext.isEmpty ? "none" : "")"); ext.forEach { out("   \($0)") }
        let filt = sh("/usr/bin/log", ["show", "--last", "2h", "--style", "compact", "--predicate", "subsystem == \"com.apple.networkextension\" AND eventMessage CONTAINS \"NESMFilterSession\""])
            .split(separator: "\n").filter { $0.contains("not enabled") || $0.contains("status changed") || $0.contains("Rejected start") }.suffix(2)
        filt.forEach { out("   filter: \(String($0).suffix(150))") }

        let probe = LinkProbe()
        probe.start()
        RunLoop.main.run(until: Date().addingTimeInterval(2))

        out("\n── Connect attempts (log streaming) ──")
        var success: Transport?
        let order: [Transport] = USBDetector.iPadOnUSB() ? [.usb, .wireless] : [.wireless, .usb]
        for t in order {
            var result: SidecarError??
            let start = Date()
            Task { @MainActor in result = .some(await bridge.connect(device, transport: t)) }
            while result == nil { RunLoop.main.run(until: Date().addingTimeInterval(0.2)) }
            let secs = String(format: "%.1fs", Date().timeIntervalSince(start))
            if case .some(.some(let e)) = result { out("\(t.label): ✗ \(e.message) [\(e.domain) \(e.code)] after \(secs)") }
            else { out("\(t.label): ✓ connected after \(secs)"); success = t; break }
        }
        RunLoop.main.run(until: Date().addingTimeInterval(2))
        let logText = probe.snapshot()
        probe.stop()
        let a = analyze(logText)
        let attempts = LinkLogAnalyzer.attempts(logText)
        out("\n── What crossed the link ──")
        out("rapport links connected: \(a.linkConnected), ready: \(a.linkReady)")
        out("Sidecar events queued: \(a.queued)")
        for (n, t) in attempts.enumerated() {
            out("Attempt \(n + 1): setup events delivered \(t.setupDelivered), iPad replies \(t.ipadReplies)\(t.timedOut ? ", timed out (-201)" : "")")
        }
        if !a.context.isEmpty { out("\n── Log lines before the first failure ──"); a.context.forEach { out($0) } }

        out("\n── Verdict ──")
        if let s = success {
            out("✓ Sidecar works via \(s.label). Disconnect with --disconnect if you don't want it connected.")
        } else if a.linkReady == 0 {
            out("✗ The Mac never established a rapport link to the iPad — transport problem (cable/trust, Wi-Fi/Bluetooth, network filter).")
        } else if attempts.contains(where: \.ipadSilent) {
            out("✗ Link OK and Sidecar requests delivered, but the iPad's Sidecar service never answered. Problem is on the iPad: restart it, check Settings ▸ General ▸ AirPlay & Continuity, Screen Time/MDM restrictions, and iPadOS version.")
        } else {
            out("✗ Link came up but no Sidecar traffic was captured. log stream can drop lines under load — run --diagnose again, or check: log show --last 5m --predicate 'process == \"rapportd\"' | grep com.apple.sidecar")
        }
        out("Full log: \(probe.url.path)")
        exit(success == nil ? 4 : 0)
    }
}
