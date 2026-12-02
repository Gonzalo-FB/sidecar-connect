import SwiftUI
import ServiceManagement

struct MenuBarLabel: View {
    @ObservedObject var c: ConnectionController

    var body: some View {
        switch c.state {
        case .idle:
            Image(systemName: "ipad.landscape")
        case .connecting:
            HStack(spacing: 3) { Image(systemName: "arrow.triangle.2.circlepath"); Text("Connecting…") }
        case .retrying(_, let warning):
            HStack(spacing: 3) {
                Image(systemName: warning == nil ? "arrow.clockwise" : "exclamationmark.arrow.triangle.2.circlepath")
                Text(warning == nil ? "Retrying…" : "Retrying (\(shortWarning(warning!)))")
            }
        case .connected(let t, let m):
            HStack(spacing: 3) {
                Image(systemName: m == .mirror ? "rectangle.on.rectangle" : "ipad.landscape.badge.play")
                Text(t == .usb ? "USB" : "Wi-Fi")
            }
        case .disconnecting:
            HStack(spacing: 3) { Image(systemName: "eject"); Text("Disconnecting…") }
        case .failed:
            HStack(spacing: 3) { Image(systemName: "exclamationmark.triangle.fill"); Text("Failed") }
        }
    }

    private func shortWarning(_ w: String) -> String {
        w.replacingOccurrences(of: " on this Mac", with: "")
    }
}

struct MenuContent: View {
    @ObservedObject var c: ConnectionController
    @State private var showLog = false
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled
    @State private var showInDock = DockSupport.showInDock

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            statusHeader
            Divider()

            Picker("Mode", selection: Binding(get: { c.mode }, set: { c.setMode($0) })) {
                ForEach(DisplayMode.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)

            HStack {
                primaryButton
                Spacer()
                Button {
                    c.runPreflightNow()
                } label: { Label("Check", systemImage: "stethoscope") }
                .help("Check Bluetooth, Wi-Fi and Handoff on this Mac")
            }

            if let p = c.lastPreflight { preflightRow(p) }

            Divider()
            HStack {
                Text("iPad:").foregroundStyle(.secondary)
                Menu(c.targetDevice) {
                    ForEach(c.availableDevices, id: \.self) { name in
                        Button(name) { c.targetDevice = name }
                    }
                    if c.availableDevices.isEmpty { Text("No Sidecar devices visible") }
                    Divider()
                    Button("Reset to “\(ConnectionController.defaultTarget)”") { c.targetDevice = ConnectionController.defaultTarget }
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }
            Text(HotKeys.description).font(.caption).foregroundStyle(.secondary)

            DisclosureGroup("Activity log", isExpanded: $showLog) {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(Array(c.log.enumerated()), id: \.offset) { i, line in
                                Text(line).font(.system(size: 10, design: .monospaced)).textSelection(.enabled).id(i)
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(height: 140)
                    .onChange(of: c.log.count) { n in proxy.scrollTo(n - 1, anchor: .bottom) }
                }
            }
            .font(.caption)

            Divider()
            HStack {
                Toggle("Launch at login", isOn: $launchAtLogin)
                    .toggleStyle(.checkbox)
                    .onChange(of: launchAtLogin) { on in
                        do { if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() } }
                        catch { c.note("Launch at login: \(error.localizedDescription)"); launchAtLogin = !on }
                    }
                Toggle("Show in Dock", isOn: $showInDock)
                    .toggleStyle(.checkbox)
                    .onChange(of: showInDock) { on in DockSupport.showInDock = on }
                    .help("Click the Dock icon to open this panel. If off and the menu-bar icon is hidden, open the app again from Applications to get the panel.")
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }.keyboardShortcut("q")
            }
            .font(.caption)
        }
        .padding(14)
        .frame(width: 330)
    }

    @ViewBuilder private var statusHeader: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon).font(.title2).foregroundStyle(color).frame(width: 28)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.headline)
                if let d = detail { Text(d).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
                if case .retrying(_, let w?) = c.state {
                    Label(w, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.orange)
                }
            }
        }
    }

    @ViewBuilder private var primaryButton: some View {
        switch c.state {
        case .connected:
            Button { c.disconnect() } label: { Label("Disconnect", systemImage: "eject") }
        case .connecting, .retrying:
            Button(role: .cancel) { c.cancel() } label: { Label("Cancel", systemImage: "xmark") }
        case .disconnecting:
            Button {} label: { Label("Disconnecting…", systemImage: "eject") }.disabled(true)
        default:
            Button { c.connect() } label: { Label("Connect (\(c.mode.label))", systemImage: "bolt.horizontal") }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
        }
    }

    private func preflightRow(_ p: PreflightReport) -> some View {
        HStack(spacing: 12) {
            check("Bluetooth", p.bluetoothOn)
            check("Wi-Fi", p.wifiOn)
            check("Handoff", p.handoffOn)
        }.font(.caption)
    }

    private func check(_ name: String, _ v: Bool?) -> some View {
        Label(name, systemImage: v == true ? "checkmark.circle.fill" : v == false ? "xmark.octagon.fill" : "questionmark.circle")
            .foregroundStyle(v == true ? Color.green : v == false ? Color.red : Color.secondary)
    }

    private var icon: String {
        switch c.state {
        case .idle: return "ipad.landscape"
        case .connecting, .retrying: return "arrow.triangle.2.circlepath"
        case .connected: return "checkmark.circle.fill"
        case .disconnecting: return "eject"
        case .failed: return "exclamationmark.triangle.fill"
        }
    }
    private var color: Color {
        switch c.state {
        case .connected: return .green
        case .failed: return .red
        case .retrying: return .orange
        case .connecting, .disconnecting: return .blue
        case .idle: return .secondary
        }
    }
    private var title: String {
        switch c.state {
        case .idle: return "Not connected"
        case .connecting: return "Connecting to \(c.targetDevice)"
        case .retrying: return "Retrying \(c.targetDevice)"
        case .connected(let t, let m): return "Connected via \(t.label) · \(m.label)"
        case .disconnecting: return "Disconnecting"
        case .failed: return "Connection failed"
        }
    }
    private var detail: String? {
        switch c.state {
        case .connecting(let d): return d
        case .retrying(let d, _): return d
        case .failed(let r): return r
        case .connected: return c.targetDevice
        default: return nil
        }
    }
}
