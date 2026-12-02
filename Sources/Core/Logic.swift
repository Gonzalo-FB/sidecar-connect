import Foundation

// Pure, side-effect-free logic. Everything here is covered by Tests/SelfTest.swift.

public enum Transport: String, CaseIterable, Codable, Sendable {
    case usb
    case wireless

    public var label: String { self == .usb ? "USB" : "Wireless" }
    public var other: Transport { self == .usb ? .wireless : .usb }
}

public enum DisplayMode: String, CaseIterable, Codable, Sendable {
    case extend
    case mirror

    public var label: String { self == .extend ? "Extend" : "Mirror" }
}

/// Device-name matching. Sidecar reports names exactly as set on the iPad, which often
/// contain typographic apostrophes (’) and emoji (e.g. "Alex’s iPad🚧"), so an exact
/// string compare against "Alex's iPad" fails. We normalise both sides first.
public enum NameMatcher {
    public static func normalize(_ s: String) -> String {
        let apostrophes: Set<Character> = ["’", "‘", "`", "´", "ʼ", "′"]
        var out = ""
        for ch in s {
            if apostrophes.contains(ch) { out.append("'"); continue }
            if ch == "'" || ch.isLetter || ch.isNumber { out.append(ch); continue }
            if ch.isWhitespace || ch == "-" || ch == "_" { out.append(" "); continue }
            // drop emoji, symbols, punctuation
        }
        return out.lowercased()
            .split(whereSeparator: { $0 == " " })
            .joined(separator: " ")
    }

    /// Returns the index of the best match in `names`, or nil.
    /// Order: exact → normalised-equal → normalised-prefix/contains → sole device fallback.
    public static func bestMatch(target: String, in names: [String], allowSoleFallback: Bool = true) -> Int? {
        if let i = names.firstIndex(of: target) { return i }
        let t = normalize(target)
        guard !t.isEmpty else { return names.count == 1 && allowSoleFallback ? 0 : nil }
        let norm = names.map(normalize)
        if let i = norm.firstIndex(of: t) { return i }
        if let i = norm.firstIndex(where: { $0.hasPrefix(t) || t.hasPrefix($0) && !$0.isEmpty }) { return i }
        if let i = norm.firstIndex(where: { $0.contains(t) }) { return i }
        if allowSoleFallback && names.count == 1 { return 0 }
        return nil
    }
}

/// Which transports to try, in which order, and how many times.
public struct AttemptPlan: Equatable, Sendable {
    public struct Step: Equatable, Sendable {
        public let transport: Transport
        public let attempts: Int
    }
    public let steps: [Step]

    /// - USB cable present  → USB first (3 tries), then wireless (3 tries).
    /// - No cable           → wireless first (3 tries), then one forced-USB try (cheap insurance
    ///   in case cable detection missed it; it fails fast-ish with a timeout otherwise).
    public static func make(usbPresent: Bool, retries: Int = 3) -> AttemptPlan {
        let r = max(1, retries)
        if usbPresent {
            return AttemptPlan(steps: [Step(transport: .usb, attempts: r), Step(transport: .wireless, attempts: r)])
        } else {
            return AttemptPlan(steps: [Step(transport: .wireless, attempts: r), Step(transport: .usb, attempts: 1)])
        }
    }
}

public enum Backoff {
    /// Delay before retry number `attempt` (1-based: delay before the 2nd try is `delay(after: 1)`).
    /// 2s, 4s, 8s … capped.
    public static func delay(after attempt: Int, base: Double = 2, cap: Double = 15) -> Double {
        let n = max(1, attempt)
        return min(cap, base * pow(2, Double(n - 1)))
    }
}

public enum SidecarErrorKind: Equatable, Sendable {
    case timedOut
    case other(code: Int, message: String)

    public static let sidecarDomain = "SidecarErrorDomain"
    public static let timeoutCode = -201  // observed: "The device timed out."

    public static func classify(domain: String, code: Int, message: String) -> SidecarErrorKind {
        if (domain == sidecarDomain && code == timeoutCode) || message.lowercased().contains("timed out") {
            return .timedOut
        }
        return .other(code: code, message: message)
    }

    public var isTimeout: Bool { self == .timedOut }
}

/// Mac-side prerequisites for Sidecar.
public struct PreflightReport: Equatable, Sendable {
    public var bluetoothOn: Bool?   // nil = unknown
    public var wifiOn: Bool?
    public var handoffOn: Bool?

    public init(bluetoothOn: Bool?, wifiOn: Bool?, handoffOn: Bool?) {
        self.bluetoothOn = bluetoothOn; self.wifiOn = wifiOn; self.handoffOn = handoffOn
    }

    public var offItems: [String] {
        var r: [String] = []
        if bluetoothOn == false { r.append("Bluetooth") }
        if wifiOn == false { r.append("Wi-Fi") }
        if handoffOn == false { r.append("Handoff") }
        return r
    }

    public var allOn: Bool { offItems.isEmpty }

    /// Wireless Sidecar needs all three. USB only needs the cable (+ same Apple ID).
    public var blocksWireless: Bool { !offItems.isEmpty }

    public var summary: String {
        if offItems.isEmpty { return "Bluetooth, Wi-Fi and Handoff are on" }
        return "\(Self.list(offItems)) \(offItems.count == 1 ? "is" : "are") off on this Mac"
    }

    public static func list(_ items: [String]) -> String {
        switch items.count {
        case 0: return ""
        case 1: return items[0]
        case 2: return "\(items[0]) and \(items[1])"
        default: return items.dropLast().joined(separator: ", ") + " and " + items.last!
        }
    }
}

/// Parses `system_profiler SPBluetoothDataType -json` output.
public enum BluetoothProfilerParser {
    public static func isOn(json: Data) -> Bool? {
        guard let root = try? JSONSerialization.jsonObject(with: json) as? [String: Any],
              let arr = root["SPBluetoothDataType"] as? [[String: Any]] else { return nil }
        for entry in arr {
            if let props = entry["controller_properties"] as? [String: Any],
               let state = props["controller_state"] as? String {
                if state.contains("_on") { return true }
                if state.contains("_off") { return false }
            }
        }
        return nil
    }
}

/// Final human-readable failure text.
public enum FailureText {
    public static let ipadNotResponding = "The iPad's Sidecar service isn't responding. Restart the iPad."

    /// - allTimedOut: every attempt failed with -201 "The device timed out."
    public static func make(lastError: String, triedTransports: [Transport], preflight: PreflightReport?, allTimedOut: Bool = false) -> String {
        if allTimedOut, let p = preflight, p.allOn { return ipadNotResponding }
        var s = lastError.isEmpty ? "Connection failed" : lastError
        if !triedTransports.isEmpty {
            s += " (tried \(triedTransports.map(\.label).joined(separator: " → ")))"
        }
        if let p = preflight {
            if !p.allOn {
                s += ". \(p.summary) — turn \(p.offItems.count == 1 ? "it" : "them") on."
            } else {
                s += ". Mac-side Bluetooth, Wi-Fi and Handoff are on — unlock the iPad, keep it awake, and check Bluetooth, Wi-Fi and Handoff on the iPad (same Apple ID)."
            }
        }
        return s
    }
}

/// Parses unified-log output (SidecarRelay + rapportd) into per-attempt link facts.
/// An attempt runs from SidecarRelay "Connecting to IDS" to its "Close Session: SidecarErrorDomain".
/// The disconnect event rapportd sends right after a Close is deliberately not counted.
public struct LinkAttempt: Equatable, Sendable {
    public var setupDelivered = 0   // Sidecar events actually sent on the rapport link
    public var ipadReplies = 0      // Sidecar events received from the iPad
    public var timedOut = false
    public init(setupDelivered: Int = 0, ipadReplies: Int = 0, timedOut: Bool = false) {
        self.setupDelivered = setupDelivered; self.ipadReplies = ipadReplies; self.timedOut = timedOut
    }
    /// The failure mode we diagnosed: requests reached the iPad but its Sidecar service never answered.
    public var ipadSilent: Bool { timedOut && setupDelivered > 0 && ipadReplies == 0 }
}

public enum LinkLogAnalyzer {
    public static func attempts(_ log: String) -> [LinkAttempt] {
        var result: [LinkAttempt] = []
        var cur: LinkAttempt?
        for raw in log.split(separator: "\n") {
            let l = Substring(raw)
            if l.contains("SidecarRelay"), l.contains("Connecting to IDS") {
                if let c = cur { result.append(c) }
                cur = LinkAttempt()
            } else if cur != nil, l.contains("rapportd"), l.contains("SendEventID 'com.apple.sidecar', XID"), l.contains("on link") {
                cur!.setupDelivered += 1
            } else if cur != nil, l.contains("rapportd"), l.contains("Received"), l.contains("com.apple.sidecar") {
                cur!.ipadReplies += 1
            } else if cur != nil, l.contains("SidecarRelay"), l.contains("Close Session: SidecarErrorDomain") {
                cur!.timedOut = true
                result.append(cur!)
                cur = nil
            }
        }
        if let c = cur { result.append(c) }
        return result
    }

    public static func ipadSilent(_ log: String) -> Bool { attempts(log).contains(where: \.ipadSilent) }
}
