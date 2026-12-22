import CoreImage
import CoreImage.CIFilterBuiltins
import SwiftUI

/// Paired iPhones and iPads, the routes they use to reach this Mac, and what they share.
struct MobileSettingsView: View {
    @ObservedObject var serverController: ServerController
    @State private var devices: [MobileDevice] = []
    /// How each connected device reaches this Mac, by device ID.
    @State private var connected: [String: MobileTransportMode] = [:]
    @State private var code: MobilePairingCode?
    @State private var expires: Date?
    @State private var hasExpired = false
    @State private var error: String?
    @State private var isConfirmingClear = false
    @State private var clearError: String?
    @State private var removing: MobileDevice?
    @State private var siriWritesDevices = Set(UserDefaults.standard.stringArray(forKey: SiriWrites.defaultsKey) ?? [])
    @AppStorage(RemoteApprovals.defaultsKey) private var approveOnIPhone = true
    @AppStorage(RemoteApprovals.fullAccessDefaultsKey) private var iPhoneGrantsFullAccess = false
    @AppStorage(MobileService.transportModeKey) private var transportModeRaw = MobileTransportMode.automatic.rawValue
    @State private var routes: [MobileConfigurationBuilder.Entry] = []
    @AppStorage(MobileService.activityHistoryKey) private var activityHistoryEnabled = true

    private var transportMode: Binding<MobileTransportMode> {
        Binding(
            get: { MobileTransportMode(rawValue: transportModeRaw) ?? .automatic },
            set: { transportModeRaw = $0.rawValue }
        )
    }

    /// Where paired devices connect when they are away from home.
    private var hubAddress: String {
        serverController.hub.identity?.hubHost ?? "the internet"
    }

    var body: some View {
        Form {
            Section {
                if devices.isEmpty {
                    EmptyRow(symbol: "iphone", text: "No devices paired")
                }
                ForEach(devices) { device in
                    deviceRow(device)
                }
                Button("Pair a New Device…") { Task { await beginPairing() } }
                if let error {
                    Text(error).font(.caption).foregroundStyle(.red)
                }
            } header: {
                Text("Devices")
            } footer: {
                Text("Paired devices connect over your home network, or through \(hubAddress) anywhere else.")
            }

            // The phone tries this Mac on the home network and then imcp.dev, with no routes to choose (2026-12-07).
            // The route list is set aside while the hub is the only way in.
            /*
            Section {
                ForEach(routes) { entry in
                    Toggle(isOn: routeBinding(entry.kind)) {
                        RowLabel(title: entry.kind.settingsName, subtitle: routeNote(entry)) {
                            SettingsIcon(symbol: entry.kind.settingsSymbol, color: .blue)
                        }
                    }
                    .contextMenu {
                        Button("Move Up") { moveRoute(entry.kind, by: -1) }
                        Button("Move Down") { moveRoute(entry.kind, by: 1) }
                    }
                }
                .onMove { source, destination in
                    var order = routes.map(\.kind)
                    order.move(fromOffsets: source, toOffset: destination)
                    saveRouteOrder(order)
                }
            } header: {
                Text("Routes")
            } footer: {
                Text("AI apps and your phone try these in order.")
            }

            */

            Section {
                /* Set aside with the routes: the phone always connects automatically.
                Picker(selection: transportMode) {
                    ForEach(MobileTransportMode.allCases, id: \.self) { mode in
                        Text(mode.shortLabel).tag(mode)
                    }
                } label: {
                    RowLabel(title: "Connect via") {
                        SettingsIcon(symbol: "point.3.connected.trianglepath.dotted", color: .indigo)
                    }
                }
                .pickerStyle(.menu)
                */

                Toggle(
                    isOn: Binding(
                        get: { approveOnIPhone && !devices.isEmpty },
                        set: { approveOnIPhone = $0 }
                    )
                ) {
                    RowLabel(title: "Approve on iPhone") {
                        SettingsIcon(symbol: "checkmark.message.fill", color: .green)
                    }
                }
                .disabled(devices.isEmpty)
                .onChange(of: approveOnIPhone) {
                    Task { await MobileService.shared.servicesChanged() }
                }

                Toggle(isOn: $iPhoneGrantsFullAccess) {
                    RowLabel(
                        title: "Let iPhone approvals grant full access",
                        subtitle:
                            "Otherwise an approval from the iPhone allows reading only"
                    ) {
                        SettingsIcon(symbol: "lock.open.fill", color: .red)
                    }
                }
                .disabled(devices.isEmpty || !approveOnIPhone)

                Toggle(isOn: $activityHistoryEnabled) {
                    RowLabel(title: "Activity history on iPhone") {
                        SettingsIcon(symbol: "clock.arrow.circlepath", color: .orange)
                    }
                }
                LabeledContent {
                    Button("Clear…") { isConfirmingClear = true }
                        .accessibilityLabel("Clear activity history")
                } label: {
                    RowLabel(
                        title: "Activity history on this Mac",
                        subtitle: "The latest tool calls, kept for your phone"
                    ) {
                        SettingsIcon(symbol: "trash", color: .red)
                    }
                }
                if let clearError {
                    Label(clearError, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
                }
            }
            .onChange(of: activityHistoryEnabled) { _, _ in applyTransportSettings() }
            .onChange(of: transportModeRaw) { _, _ in applyTransportSettings() }

        }
        .formStyle(.grouped)
        .navigationTitle("iPhone & iPad")
        .task {
            while !Task.isCancelled {
                await refresh()
                try? await Task.sleep(for: .seconds(2))
            }
        }
        .sheet(
            isPresented: Binding(
                get: { code != nil },
                set: { isShown in
                    if !isShown { cancelPairing() }
                }
            )
        ) {
            if let code, let expires {
                pairingSheet(code, expires: expires)
            }
        }
        .alert("Clear the activity history?", isPresented: $isConfirmingClear) {
            Button("Cancel", role: .cancel) {}
            Button("Clear", role: .destructive) {
                Task {
                    do {
                        try await MobileService.shared.clearActivity()
                        clearError = nil
                    } catch {
                        clearError = "The history wasn't cleared. \(error.localizedDescription)"
                    }
                }
            }
        } message: {
            Text("This Mac forgets the tool calls it recorded. Your phone keeps the ones it already has.")
        }
        .alert(
            "Unpair \(removing?.name ?? "this device")?",
            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } })
        ) {
            Button("Cancel", role: .cancel) { removing = nil }
            Button("Unpair", role: .destructive) {
                guard let device = removing else { return }
                removing = nil
                Task {
                    await MobileService.shared.unpair(device.id)
                    await refresh()
                }
            }
        } message: {
            Text("It can't connect again until you pair it again.")
        }
    }

    private func siriWritesBinding(_ device: MobileDevice) -> Binding<Bool> {
        Binding(
            get: { siriWritesDevices.contains(device.id) },
            set: { allowed in
                SiriWrites.setAllowed(allowed, for: device.id)
                siriWritesDevices = Set(UserDefaults.standard.stringArray(forKey: SiriWrites.defaultsKey) ?? [])
            }
        )
    }

    // MARK: Rows

    private func deviceRow(_ device: MobileDevice) -> some View {
        let isConnected = connected[device.id] != nil
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                SettingsIcon(
                    symbol: device.name.localizedCaseInsensitiveContains("ipad") ? "ipad" : "iphone",
                    color: isConnected ? .green : .gray
                )
                VStack(alignment: .leading, spacing: 2) {
                    Text(device.name)
                    HStack(spacing: 6) {
                        let seen = MobileService.lastSeen(device.id)
                        // iOS wakes the app now and then to sync, so a phone seen today is asleep, not lost.
                        let sleeps = seen.map { $0.timeIntervalSinceNow > -24 * 3600 } ?? false
                        StatusBadge(
                            text: isConnected ? "Connected" : sleeps ? "Asleep" : "Away",
                            kind: isConnected ? .good : .neutral
                        )
                        if !isConnected, let seen {
                            Text("Last synced \(seen.formatted(.relative(presentation: .named)))")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        if let transport = connected[device.id] {
                            Text("via \(transport.shortLabel)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                Spacer(minLength: 8)
                Menu {
                    Button("Send Settings Again") { applyTransportSettings() }
                    Button("Unpair…", role: .destructive) { removing = device }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel("More for \(device.name)")
            }

            HStack(spacing: 8) {
                Image(systemName: "apple.intelligence")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.purple)
                    .frame(width: 18)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Siri can make changes")
                        .font(.callout)
                    Text("Asks on \(device.name) first. Terminal tools stay read-only.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Toggle("Siri can make changes on \(device.name)", isOn: siriWritesBinding(device))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.mini)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(.quaternary.opacity(0.45))
            )
        }
        .padding(.vertical, 2)
    }

    /// The one line under a route, or nil when the route needs no explanation.
    private func routeNote(_ entry: MobileConfigurationBuilder.Entry) -> String? {
        guard entry.enabled else { return nil }
        if entry.address == nil { return "No address yet" }
        return entry.isOffered ? nil : "Not offered in local-only mode"
    }

    @ViewBuilder
    private func pairingSheet(_ code: MobilePairingCode, expires: Date) -> some View {
        if hasExpired {
            VStack(spacing: 16) {
                Image(systemName: "clock.badge.xmark")
                    .font(.largeTitle)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text("This code expired").font(.headline)
                HStack {
                    Button("Cancel", role: .cancel) { cancelPairing() }
                        .keyboardShortcut(.cancelAction)
                    Button("New Code") { Task { await beginPairing() } }
                        .keyboardShortcut(.defaultAction)
                }
                if let error {
                    Text(error).font(.caption).foregroundStyle(.red)
                }
            }
            .padding(24)
            .frame(width: 320)
        } else {
            activeCode(code, expires: expires)
        }
    }

    private func activeCode(_ code: MobilePairingCode, expires: Date) -> some View {
        VStack(spacing: 16) {
            if let image = Self.qrImage(code.url.absoluteString) {
                Image(nsImage: image)
                    .interpolation(.none)
                    .resizable()
                    .frame(width: 200, height: 200)
                    .accessibilityLabel("Pairing code")
            }
            VStack(spacing: 4) {
                Text("Scan in iMCP+ on your iPhone or iPad")
                    .font(.headline)
                Text("Works once, until \(expires.formatted(date: .omitted, time: .shortened))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            HStack {
                CopyButton(title: "Copy Link", text: code.url.absoluteString)
                Button("Cancel", role: .cancel) { cancelPairing() }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(24)
        .frame(width: 320)
    }

    private func cancelPairing() {
        Task {
            await MobileService.shared.cancelPairing()
            code = nil
            expires = nil
            hasExpired = false
        }
    }

    private func beginPairing() async {
        do {
            code = try await MobileService.shared.beginPairing()
            expires = Date().addingTimeInterval(MobileService.pairingLifetime)
            hasExpired = false
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func refresh() async {
        let service = MobileService.shared
        let before = devices
        devices = await service.devices
        connected = await service.connectedTransports
        routes = MobileConfigurationBuilder.entries(await service.currentState)
        siriWritesDevices = Set(UserDefaults.standard.stringArray(forKey: SiriWrites.defaultsKey) ?? [])
        let pairing = await service.isPairing
        if code != nil, !pairing, !hasExpired {
            let isUsed = devices.count > before.count
            if isUsed { error = nil }
            if !isUsed, PairingCodeEnd(expires: expires) == .expired {
                hasExpired = true
            } else {
                code = nil
                expires = nil
            }
        }
        if code == nil, let message = await service.pairingError { error = message }
    }

    private func applyTransportSettings() {
        serverController.refreshRemoteMobileConfiguration()
        Task {
            await MobileService.shared.applyTransportSettings()
            await refresh()
        }
    }

    private func routeBinding(_ kind: MobileRouteKind) -> Binding<Bool> {
        Binding(
            get: { routes.first { $0.kind == kind }?.enabled ?? true },
            set: { enabled in
                MobileService.setRoute(kind, enabled: enabled)
                if let index = routes.firstIndex(where: { $0.kind == kind }) { routes[index].enabled = enabled }
                applyTransportSettings()
            }
        )
    }

    private func moveRoute(_ kind: MobileRouteKind, by offset: Int) {
        var order = routes.map(\.kind)
        guard let index = order.firstIndex(of: kind), order.indices.contains(index + offset) else { return }
        order.swapAt(index, index + offset)
        saveRouteOrder(order)
    }

    private func saveRouteOrder(_ order: [MobileRouteKind]) {
        MobileService.setRouteOrder(order)
        routes = order.compactMap { kind in routes.first { $0.kind == kind } }
        applyTransportSettings()
    }

    private static let qrContext = CIContext()
    @MainActor private static var cachedQR: (text: String, image: NSImage)?

    @MainActor
    private static func qrImage(_ text: String) -> NSImage? {
        if let cached = cachedQR, cached.text == text { return cached.image }
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)),
            let image = qrContext.createCGImage(output, from: output.extent)
        else { return nil }
        let rendered = NSImage(cgImage: image, size: NSSize(width: output.extent.width, height: output.extent.height))
        cachedQR = (text, rendered)
        return rendered
    }
}

extension MobileDomain {
    var label: String {
        switch self {
        case .health: return "Health"
        case .alarms: return "Alarms"
        case .device: return "Device"
        case .contacts: return "Contacts"
        case .location: return "Location"
        case .calendar: return "Calendar"
        case .reminders: return "Reminders"
        case .home: return "Home"
        }
    }

    var symbolName: String {
        switch self {
        case .health: return "heart.fill"
        case .alarms: return "alarm.fill"
        case .device: return "iphone.gen3"
        case .contacts: return "person.crop.circle.fill"
        case .location: return "location.fill"
        case .calendar: return "calendar"
        case .reminders: return "list.bullet"
        case .home: return "house.fill"
        }
    }

    var tint: Color {
        switch self {
        case .health: return .pink
        case .alarms: return .orange
        case .device: return .teal
        case .contacts: return .brown
        case .location: return .blue
        case .calendar: return .red
        case .reminders: return .orange
        case .home: return .orange
        }
    }
}
