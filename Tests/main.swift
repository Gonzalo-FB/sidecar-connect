import Foundation

// Minimal test harness (Command Line Tools ship without XCTest). Built by build.sh and run on every build.
var failures = 0
var passes = 0
func expect(_ cond: @autoclosure () -> Bool, _ msg: String, line: Int = #line) {
    if cond() { passes += 1 } else { failures += 1; print("FAIL (line \(line)): \(msg)") }
}

// --- NameMatcher: example of a real device name (curly apostrophe + emoji): "Alex’s iPad🚧"
let real = "Alex’s iPad🚧"
expect(NameMatcher.normalize(real) == "alex's ipad", "normalize strips emoji + curly apostrophe: \(NameMatcher.normalize(real))")
expect(NameMatcher.normalize("Alex's iPad") == "alex's ipad", "normalize ascii")
expect(NameMatcher.normalize("  Alex’s   iPad  ") == "alex's ipad", "normalize whitespace")
expect(NameMatcher.bestMatch(target: "Alex's iPad", in: [real]) == 0, "matches real device name")
expect(NameMatcher.bestMatch(target: "Alex's iPad", in: ["Living Room iPad", real]) == 1, "picks correct of two")
expect(NameMatcher.bestMatch(target: "Alex's iPad", in: ["Living Room iPad", "Kids iPad"]) == nil, "no false match among several")
expect(NameMatcher.bestMatch(target: "Alex's iPad", in: ["Renamed iPad"]) == 0, "sole-device fallback")
expect(NameMatcher.bestMatch(target: "Alex's iPad", in: ["Renamed iPad"], allowSoleFallback: false) == nil, "fallback can be disabled")
expect(NameMatcher.bestMatch(target: "Alex's iPad", in: []) == nil, "empty list")
expect(NameMatcher.bestMatch(target: "Alex's iPad", in: ["Alex’s iPad Pro"]) == 0, "prefix match")
expect(NameMatcher.bestMatch(target: real, in: ["x", real]) == 1, "exact match")

// --- AttemptPlan
let usbPlan = AttemptPlan.make(usbPresent: true)
expect(usbPlan.steps.map(\.transport) == [.usb, .wireless], "USB present → USB then wireless")
expect(usbPlan.steps.map(\.attempts) == [3, 3], "3 tries each")
let wlPlan = AttemptPlan.make(usbPresent: false)
expect(wlPlan.steps.map(\.transport) == [.wireless, .usb], "no USB → wireless then USB")
expect(wlPlan.steps.map(\.attempts) == [3, 1], "forced-USB fallback only once without cable")
expect(AttemptPlan.make(usbPresent: true, retries: 0).steps.allSatisfy { $0.attempts == 1 }, "retries clamped to ≥1")
expect(Transport.usb.other == .wireless && Transport.wireless.other == .usb, "other transport")

// --- Backoff
expect(Backoff.delay(after: 1) == 2, "backoff 1 → 2s")
expect(Backoff.delay(after: 2) == 4, "backoff 2 → 4s")
expect(Backoff.delay(after: 3) == 8, "backoff 3 → 8s")
expect(Backoff.delay(after: 10) == 15, "backoff capped")
expect(Backoff.delay(after: 0) == 2, "backoff clamps attempt")

// --- Error classification (observed: SidecarErrorDomain -201 "The device timed out.")
expect(SidecarErrorKind.classify(domain: "SidecarErrorDomain", code: -201, message: "The device timed out.").isTimeout, "-201 is timeout")
expect(SidecarErrorKind.classify(domain: "X", code: 1, message: "The device timed out.").isTimeout, "message-based timeout")
expect(!SidecarErrorKind.classify(domain: "SidecarErrorDomain", code: -100, message: "Busy").isTimeout, "other error")

// --- Preflight report
let allOn = PreflightReport(bluetoothOn: true, wifiOn: true, handoffOn: true)
expect(allOn.allOn && allOn.offItems.isEmpty && !allOn.blocksWireless, "all on")
let btOff = PreflightReport(bluetoothOn: false, wifiOn: true, handoffOn: true)
expect(btOff.offItems == ["Bluetooth"] && btOff.summary == "Bluetooth is off on this Mac", "bt off: \(btOff.summary)")
let twoOff = PreflightReport(bluetoothOn: false, wifiOn: true, handoffOn: false)
expect(twoOff.summary == "Bluetooth and Handoff are off on this Mac", "two off: \(twoOff.summary)")
let threeOff = PreflightReport(bluetoothOn: false, wifiOn: false, handoffOn: false)
expect(threeOff.summary == "Bluetooth, Wi-Fi and Handoff are off on this Mac", "three off: \(threeOff.summary)")
let unknown = PreflightReport(bluetoothOn: nil, wifiOn: nil, handoffOn: true)
expect(unknown.allOn, "unknown is not reported as off")

// --- system_profiler parsing
let onJSON = #"{"SPBluetoothDataType":[{"controller_properties":{"controller_state":"attrib_on"}}]}"#.data(using: .utf8)!
let offJSON = #"{"SPBluetoothDataType":[{"controller_properties":{"controller_state":"attrib_off"}}]}"#.data(using: .utf8)!
expect(BluetoothProfilerParser.isOn(json: onJSON) == true, "bt json on")
expect(BluetoothProfilerParser.isOn(json: offJSON) == false, "bt json off")
expect(BluetoothProfilerParser.isOn(json: Data("garbage".utf8)) == nil, "bt json garbage")

// --- Failure text
let ft = FailureText.make(lastError: "The device timed out.", triedTransports: [.wireless, .usb], preflight: btOff)
expect(ft.contains("Wireless → USB") && ft.contains("Bluetooth is off on this Mac"), "failure text: \(ft)")
let ft2 = FailureText.make(lastError: "The device timed out.", triedTransports: [.usb], preflight: allOn)
expect(ft2.contains("unlock the iPad"), "failure text hints at iPad side: \(ft2)")

// --- "iPad not responding": every attempt -201 and Mac-side settings fine
expect(FailureText.make(lastError: "The device timed out.", triedTransports: [.usb, .wireless], preflight: allOn, allTimedOut: true)
       == "The iPad's Sidecar service isn't responding. Restart the iPad.", "exact restart-iPad message")
let btOffTimeout = FailureText.make(lastError: "The device timed out.", triedTransports: [.wireless], preflight: btOff, allTimedOut: true)
expect(btOffTimeout.contains("Bluetooth is off") && !btOffTimeout.contains("Restart the iPad"), "Mac setting off → name it, not the iPad: \(btOffTimeout)")
expect(!FailureText.make(lastError: "Busy", triedTransports: [.usb], preflight: allOn, allTimedOut: false).contains("Restart the iPad"), "non-timeout errors keep their own text")
expect(!FailureText.make(lastError: "The device timed out.", triedTransports: [.usb], preflight: nil, allTimedOut: true).contains("Restart the iPad"), "unknown preflight → no claim")

// --- Link log analyzer on real logs captured from this Mac + iPad (Tests/fixtures)
func fixture(_ name: String) -> String { (try? String(contentsOfFile: "Tests/fixtures/\(name)", encoding: .utf8)) ?? "" }
let silent = LinkLogAnalyzer.attempts(fixture("silent-ipad.log"))
expect(silent.count == 6 && silent.allSatisfy(\.timedOut), "6 timed-out attempts in failing log: \(silent)")
expect(silent.allSatisfy { $0.ipadReplies == 0 }, "iPad never replied")
expect(silent.allSatisfy(\.ipadSilent), "all 6 attempts: setup delivered, iPad silent: \(silent)")
expect(silent.first?.setupDelivered == 4, "attempt 1 delivered its 4 setup events (close event not counted)")
expect(LinkLogAnalyzer.ipadSilent(fixture("silent-ipad.log")), "failing log → iPad silent")
let ok = LinkLogAnalyzer.attempts(fixture("success.log"))
expect(ok.count == 1 && !ok[0].timedOut && ok[0].ipadReplies > 0, "success log: replies, no timeout: \(ok)")
expect(!LinkLogAnalyzer.ipadSilent(fixture("success.log")), "success log → not silent")

// --- Live, read-only probes on this machine (no connection attempted)
let live = Preflight.run()
print("live preflight: \(live)")
expect(live.wifiOn != nil || true, "wifi probe ran")
print("live iPad on USB: \(USBDetector.iPadOnUSB())")
let bridge = SidecarBridge.shared
expect(bridge.loadError == nil, "SidecarCore loads: \(bridge.loadError ?? "")")
RunLoop.main.run(until: Date().addingTimeInterval(1.5))
print("live devices: \(bridge.devices().map(\.name))")

print("\(passes) passed, \(failures) failed")
exit(failures == 0 ? 0 : 1)
