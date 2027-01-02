import AppKit
import Combine
import MCP
import OSLog
import Ontology
import SwiftUI
import SystemPackage
import UserNotifications

import struct Foundation.Data
import struct Foundation.Date
import class Foundation.JSONDecoder
import class Foundation.JSONEncoder

private let log = Logger.server

struct ServiceConfig: Identifiable {
    let id: String
    let name: String
    /// What clients can do with the service, as Settings describes it.
    let summary: String
    let iconName: String
    let color: Color
    let binding: Binding<Bool>

    /// The service, created the first time that something uses it.
    ///
    /// Creating a service can start it, as `LocationService` does when it has access,
    /// so a list of services, such as the Settings sidebar, doesn't create them.
    var service: any Service { makeService() }
    private let makeService: () -> any Service

    var isActivated: Bool {
        get async {
            await service.isActivated
        }
    }

    init<S: Service>(
        name: String,
        summary: String,
        iconName: String,
        color: Color,
        service: @autoclosure @escaping () -> S,
        binding: Binding<Bool>
    ) {
        self.id = String(describing: S.self)
        self.name = name
        self.summary = summary
        self.iconName = iconName
        self.color = color
        self.makeService = service
        self.binding = binding
    }
}

/// A service's name and tools, for lists of tools in Settings.
struct ToolGroup {
    let name: String
    let tools: [Tool]
}

enum ServiceRegistry {
    static let services: [any Service] = {
        var services: [any Service] = [
            AlarmsService.shared,
            CalendarService.shared,
            CaptureService.shared,
            ContactsService.shared,
            DeviceService.shared,
            FilesService.shared,
            HealthService.shared,
            HomeService.shared,
            LocationService.shared,
            MapsService.shared,
            MailService.shared,
            MessageService.shared,
            MusicService.shared,
            NotesService.shared,
            PhoneService.shared,
            PhotosService.shared,
            RemindersService.shared,
            SafariService.shared,
            ShortcutsService.shared,
            TerminalService.shared,
            UtilitiesService.shared,
            VoiceMemosService.shared,
        ]
        if VoicemailService.isSupported {
            services.append(VoicemailService.shared)
        }
        #if WEATHERKIT_AVAILABLE
            services.append(WeatherService.shared)
        #endif
        return services
    }()

    /// Which services offer each tool, for the apps whose owner chose services.
    static let toolIndex = ServiceToolIndex {
        services.map { (service: String(describing: type(of: $0)), tools: $0.tools) }
    }

    // Some clients, such as ChatGPT,
    // describe the server to the model with only the first line of the instructions,
    // so keep them on one line.
    static let instructions: String = {
        let names =
            services
            .filter { !($0 is CaptureService || $0 is UtilitiesService) }
            .map(displayName(for:))
            .sorted()
            .joined(separator: ", ")
        return """
            Use iMCP for apps and data on the user's Mac and paired iPhone or iPad: \
            \(names), and the camera, microphone, and screen. \
            Only the services that the user turns on in iMCP have tools. \
            \(ServerSkills.instructions)
            """
    }()

    static func configureServices(
        alarmsEnabled: Binding<Bool>,
        calendarEnabled: Binding<Bool>,
        captureEnabled: Binding<Bool>,
        contactsEnabled: Binding<Bool>,
        deviceEnabled: Binding<Bool>,
        filesEnabled: Binding<Bool>,
        healthEnabled: Binding<Bool>,
        homeEnabled: Binding<Bool>,
        locationEnabled: Binding<Bool>,
        mapsEnabled: Binding<Bool>,
        mailEnabled: Binding<Bool>,
        messagesEnabled: Binding<Bool>,
        musicEnabled: Binding<Bool>,
        notesEnabled: Binding<Bool>,
        phoneEnabled: Binding<Bool>,
        photosEnabled: Binding<Bool>,
        remindersEnabled: Binding<Bool>,
        safariEnabled: Binding<Bool>,
        shortcutsEnabled: Binding<Bool>,
        terminalEnabled: Binding<Bool>,
        utilitiesEnabled: Binding<Bool>,
        voiceMemosEnabled: Binding<Bool>,
        voicemailEnabled: Binding<Bool>,
        weatherEnabled: Binding<Bool>
    ) -> [ServiceConfig] {
        var configs: [ServiceConfig] = [
            ServiceConfig(
                name: "Alarms",
                summary: "List and cancel alarms, and schedule alarms and timers on your iPhone or iPad.",
                iconName: "alarm.fill",
                color: .orange,
                service: AlarmsService.shared,
                binding: alarmsEnabled
            ),
            ServiceConfig(
                name: "Calendar",
                summary: "View, create, update, and delete calendar events.",
                iconName: "calendar",
                color: .red,
                service: CalendarService.shared,
                binding: calendarEnabled
            ),
            ServiceConfig(
                name: "Capture",
                summary: "Take pictures with the camera, record audio, and take screenshots.",
                iconName: "camera.on.rectangle.fill",
                color: .gray.mix(with: .black, by: 0.7),
                service: CaptureService.shared,
                binding: captureEnabled
            ),
            ServiceConfig(
                name: "Contacts",
                summary: "Look up your own contact card, and search, create, and update contacts.",
                iconName: "person.crop.square.filled.and.at.rectangle.fill",
                color: .brown,
                service: ContactsService.shared,
                binding: contactsEnabled
            ),
            ServiceConfig(
                name: "Device",
                summary: "Read battery, Focus, motion activity, and location from your iPhone or iPad.",
                iconName: "iphone",
                color: .yellow,
                service: DeviceService.shared,
                binding: deviceEnabled
            ),
            ServiceConfig(
                name: "Files",
                summary: "Read and search the folders that you share, and, if you allow it, change files in them.",
                iconName: "folder.fill",
                color: .teal,
                service: FilesService.shared,
                binding: filesEnabled
            ),
            ServiceConfig(
                name: "Health",
                summary: "Read health samples, statistics, workouts, and clinical records from your iPhone or iPad.",
                iconName: "heart.fill",
                color: .pink,
                service: HealthService.shared,
                binding: healthEnabled
            ),
            ServiceConfig(
                name: "Home",
                summary: "Control HomeKit accessories, scenes, and automations, and organize rooms and zones.",
                iconName: "house.fill",
                color: .orange,
                service: HomeService.shared,
                binding: homeEnabled
            ),
            ServiceConfig(
                name: "Location",
                summary: "Get your current location, and convert between addresses and coordinates.",
                iconName: "location.fill",
                color: .blue,
                service: LocationService.shared,
                binding: locationEnabled
            ),
            ServiceConfig(
                name: "Maps",
                summary: "Search for places, get directions and travel times, and generate map images.",
                iconName: "mappin.and.ellipse",
                color: .purple,
                service: MapsService.shared,
                binding: mapsEnabled
            ),
            ServiceConfig(
                name: "Mail",
                summary: "Search and read the mail stored on your Mac, and open new drafts in your email app.",
                iconName: "envelope.fill",
                color: .blue,
                service: MailService.shared,
                binding: mailEnabled
            ),
            ServiceConfig(
                name: "Messages",
                summary:
                    "Read, search, and export conversations with their reactions, replies, edits, polls, and attachments, and, if you allow it, send messages and files.",
                iconName: "message.fill",
                color: .green,
                service: MessageService.shared,
                binding: messagesEnabled
            ),
            ServiceConfig(
                name: "Music",
                summary:
                    "See what's playing in Music, control playback, read your playlists and library, search the Apple Music catalog, and add to your library.",
                iconName: "music.note",
                color: .black,
                service: MusicService.shared,
                binding: musicEnabled
            ),
            ServiceConfig(
                name: "Notes",
                summary: "Search notes by text, folder, or date, and read them as Markdown.",
                iconName: "note.text",
                color: .yellow,
                service: NotesService.shared,
                binding: notesEnabled
            ),
            ServiceConfig(
                name: "Phone",
                summary: "View the call history synced from your iPhone, and start calls with confirmation.",
                iconName: "phone.fill",
                color: .green,
                service: PhoneService.shared,
                binding: phoneEnabled
            ),
            ServiceConfig(
                name: "Photos",
                summary:
                    "Find photos and videos by album, date, type, or place, view them as images, and find the objects and text in them on this Mac.",
                iconName: "photo.on.rectangle",
                color: .pink,
                service: PhotosService.shared,
                binding: photosEnabled
            ),
            ServiceConfig(
                name: "Reminders",
                summary: "View, create, update, and delete reminders and reminder lists.",
                iconName: "list.bullet",
                color: .orange,
                service: RemindersService.shared,
                binding: remindersEnabled
            ),
            ServiceConfig(
                name: "Safari",
                summary:
                    "See your tabs here and on your other devices, and search bookmarks, the Reading List, and History.",
                iconName: "safari.fill",
                color: .blue,
                service: SafariService.shared,
                binding: safariEnabled
            ),
            ServiceConfig(
                name: "Shortcuts",
                summary:
                    "List, run, view, and start creating shortcuts on your Mac. A new shortcut is added only after you confirm it in Shortcuts.",
                iconName: "square.2.layers.3d",
                color: .indigo,
                service: ShortcutsService.shared,
                binding: shortcutsEnabled
            ),
            ServiceConfig(
                name: "Terminal",
                summary: "Offer your own command-line tools to AI apps.",
                iconName: "apple.terminal.fill",
                color: .gray.mix(with: .black, by: 0.5),
                service: TerminalService.shared,
                binding: terminalEnabled
            ),
            ServiceConfig(
                name: "Voice Memos",
                summary: "Fetch recordings from Voice Memos, with their transcripts and audio, and rename them.",
                iconName: "waveform",
                color: .red,
                service: VoiceMemosService.shared,
                binding: voiceMemosEnabled
            ),
        ]
        if VoicemailService.isSupported {
            configs.append(
                ServiceConfig(
                    name: "Voicemail",
                    summary: "Fetch the voicemails synced from your iPhone, with their transcripts and audio.",
                    iconName: "recordingtape",
                    color: .green,
                    service: VoicemailService.shared,
                    binding: voicemailEnabled
                )
            )
        }
        #if WEATHERKIT_AVAILABLE
            configs.append(
                ServiceConfig(
                    name: "Weather",
                    summary: "Get current weather and daily, hourly, and minute-by-minute forecasts.",
                    iconName: "cloud.sun.fill",
                    color: .cyan,
                    service: WeatherService.shared,
                    binding: weatherEnabled
                )
            )
        #endif
        return configs
    }

    static func displayName(for service: any Service) -> String {
        switch service {
        case is AlarmsService: return "Alarms"
        case is CalendarService: return "Calendar"
        case is CaptureService: return "Capture"
        case is ContactsService: return "Contacts"
        case is DeviceService: return "Device"
        case is FilesService: return "Files"
        case is HealthService: return "Health"
        case is HomeService: return "Home"
        case is LocationService: return "Location"
        case is MapsService: return "Maps"
        case is MailService: return "Mail"
        case is MessageService: return "Messages"
        case is MusicService: return "Music"
        case is NotesService: return "Notes"
        case is PhoneService: return "Phone"
        case is PhotosService: return "Photos"
        case is RemindersService: return "Reminders"
        case is SafariService: return "Safari"
        case is ShortcutsService: return "Shortcuts"
        case is TerminalService: return "Terminal"
        case is UtilitiesService: return "Utilities"
        case is VoiceMemosService: return "Voice Memos"
        case is VoicemailService: return "Voicemail"
        default:
            #if WEATHERKIT_AVAILABLE
                if service is WeatherService { return "Weather" }
            #endif
            return service.serviceID
        }
    }
}

@MainActor
final class ServerController: ObservableObject {
    @Published var serverStatus: String = "Starting..."

    /// Connections waiting for a person's decision, keyed by
    /// ``ClientCredentialStore/Request/approvalKey(connectionID:)``:
    /// connections with the same credential or verified signature share a window,
    /// and each other connection gets its own.
    private var approvals = ApprovalQueue<ClientCredentialStore.Request, ApprovalWaiter>()
    private let approvalWindowController = ConnectionApprovalWindowController()
    /// Apps that wait for the owner to approve public access through OAuth, keyed by request ID.
    private var oauthApprovals = ApprovalQueue<OAuthApprovalRequest, OAuthApprovalWaiter>(
        policy: ApprovalPolicy(denialCooldown: .seconds(OAuthAuthority.denialCooldown))
    )

    private let networkManager = ServerNetworkManager()

    // MARK: - AppStorage for Service Enablement States
    @AppStorage("alarmsEnabled") private var alarmsEnabled = false
    @AppStorage("calendarEnabled") private var calendarEnabled = false
    @AppStorage("captureEnabled") private var captureEnabled = false
    @AppStorage("contactsEnabled") private var contactsEnabled = false
    @AppStorage("deviceEnabled") private var deviceEnabled = false
    @AppStorage(FilesService.enabledKey) private var filesEnabled = false
    @AppStorage("healthEnabled") private var healthEnabled = false
    @AppStorage("homeEnabled") private var homeEnabled = false
    @AppStorage("locationEnabled") private var locationEnabled = false
    @AppStorage("mapsEnabled") private var mapsEnabled = true  // Default enabled
    @AppStorage("mailEnabled") private var mailEnabled = false
    @AppStorage("messagesEnabled") private var messagesEnabled = false
    @AppStorage("musicEnabled") private var musicEnabled = false
    @AppStorage("notesEnabled") private var notesEnabled = false
    @AppStorage("phoneEnabled") private var phoneEnabled = false
    @AppStorage(PhotosService.enabledKey) private var photosEnabled = false
    @AppStorage("remindersEnabled") private var remindersEnabled = false
    @AppStorage("safariEnabled") private var safariEnabled = false
    @AppStorage("shortcutsEnabled") private var shortcutsEnabled = false
    @AppStorage("terminalEnabled") private var terminalEnabled = false
    @AppStorage("utilitiesEnabled") private var utilitiesEnabled = true  // Default enabled
    @AppStorage("voiceMemosEnabled") private var voiceMemosEnabled = false
    @AppStorage("voicemailEnabled") private var voicemailEnabled = false
    @AppStorage("weatherEnabled") private var weatherEnabled = false

    // MARK: - Client Credentials
    private let credentials = ClientCredentialStore(storage: KeychainClientRecordStorage())
    /// The open connections that each credential or trusted signature let in or was issued to,
    /// so that removing a trusted client closes them.
    private var credentialSessions = CredentialSessions()
    /// Which clients already got a connection notification, and which connection belongs to which client.
    private var connectionNotifications = ConnectionNotificationCoalescer()
    private var notifiedClients: [UUID: String] = [:]
    private var commandLineNotifications = CommandLineClient.Notifications()

    // MARK: - AppStorage for Disabled Tools
    @AppStorage("disabledTools") private var disabledToolsData = Data()
    private var disabledToolsGeneration = 0
    private var cachedDisabledTools: (data: Data, tools: DisabledTools)?
    private var remoteEndpointUpdateTask: Task<Void, Never>?

    // MARK: - Remote Access
    @AppStorage("remoteAccessEnabled") private var remoteAccessEnabled = false
    @AppStorage("remoteAccessPort") private var remoteAccessPortValue = Int(RemoteAccessServer.defaultPort)
    /// The host name for iMCP's node, or empty for one made from the Mac's name.
    @AppStorage("remoteAccessHostname") private var remoteAccessHostnameValue = ""
    /// Whether the server is also open to the internet through Tailscale Funnel. Off by default.
    @AppStorage("remoteAccessFunnelEnabled") private var remoteAccessFunnelEnabled = false
    @Published private(set) var remoteAccessState: RemoteAccessServer.State = .off
    private let tokenStore = AccessTokenStore.shared
    /// The apps that the owner approved through OAuth, for Settings.
    let oauthConnections = OAuthConnectionsModel()
    /// Manages Cloudflare Tunnel login, API provisioning, and `cloudflared` process lifecycle.
    let cloudflareTunnel = makeCloudflareTunnel()
    /// The hub Worker at the shared address: this Mac's heartbeats, shared settings and shared OAuth grants.
    private(set) lazy var hub = HubController(tunnel: cloudflareTunnel, defaults: Self.connectionDefaults)
    private var cloudflareCancellables: Set<AnyCancellable> = []
    /// Applies remote access settings in the order that they change.
    private var remoteAccessConfigurationTask: Task<Void, Never>?

    // MARK: - Computed Properties for Service Configurations and Bindings
    /// Which services are on without the access they need, for Settings and the menu.
    private(set) lazy var permissionCheck = PermissionCheckModel { [weak self] in
        PermissionRequirement.all(for: self?.computedServiceConfigs ?? [])
    }

    /// Why each service that the person last tried to turn on is still off.
    @Published private(set) var enableFailures: [String: ServiceEnableFailure] = [:]

    var computedServiceConfigs: [ServiceConfig] {
        ServiceRegistry.configureServices(
            alarmsEnabled: $alarmsEnabled,
            calendarEnabled: $calendarEnabled,
            captureEnabled: $captureEnabled,
            contactsEnabled: $contactsEnabled,
            deviceEnabled: $deviceEnabled,
            filesEnabled: $filesEnabled,
            healthEnabled: $healthEnabled,
            homeEnabled: $homeEnabled,
            locationEnabled: $locationEnabled,
            mapsEnabled: $mapsEnabled,
            mailEnabled: $mailEnabled,
            messagesEnabled: $messagesEnabled,
            musicEnabled: $musicEnabled,
            notesEnabled: $notesEnabled,
            phoneEnabled: $phoneEnabled,
            photosEnabled: $photosEnabled,
            remindersEnabled: $remindersEnabled,
            safariEnabled: $safariEnabled,
            shortcutsEnabled: $shortcutsEnabled,
            terminalEnabled: $terminalEnabled,
            utilitiesEnabled: $utilitiesEnabled,
            voiceMemosEnabled: $voiceMemosEnabled,
            voicemailEnabled: $voicemailEnabled,
            weatherEnabled: $weatherEnabled
        )
    }

    private var currentServiceBindings: [String: Binding<Bool>] {
        var bindings = Dictionary(
            uniqueKeysWithValues: computedServiceConfigs.map {
                ($0.id, $0.binding)
            }
        )
        // Utilities has no toggle in the menu, so it has no config,
        // but its tools still need a binding to be listed and called.
        bindings[String(describing: UtilitiesService.self)] = $utilitiesEnabled
        return bindings
    }

    // MARK: - Trusted Clients Management

    /// The clients that connect without an approval dialog, sorted by name.
    var trustedClients: [ClientRecord] {
        credentials.trustedRecords
    }

    /// The names of clients that an earlier version trusted by name.
    /// They need approval again, because a name doesn't identify a client.
    var legacyTrustedClientNames: [String] {
        credentials.legacyTrustedNames
    }

    /// Revokes the credential or the trusted signature of a client and closes its connections.
    func removeTrustedClient(_ record: ClientRecord) {
        objectWillChange.send()
        let removal = credentials.remove(id: record.id, sessions: &credentialSessions)
        if let error = removal.error {
            log.error("Failed to remove trusted client: \(String(describing: error), privacy: .public)")
        }
        closeConnections(removal.connections)
    }

    func removeLegacyTrustedClient(_ name: String) {
        objectWillChange.send()
        credentials.removeLegacyTrustedName(name)
    }

    /// Revokes every credential and trusted signature, and closes the connections that used one.
    func resetTrustedClients() {
        objectWillChange.send()
        let removal = credentials.removeAll(sessions: &credentialSessions)
        if let error = removal.error {
            log.error("Failed to remove trusted clients: \(String(describing: error), privacy: .public)")
        }
        closeConnections(removal.connections)
    }

    /// Closes connections whose credential or trusted signature was removed.
    private func closeConnections(_ connectionIDs: Set<UUID>) {
        guard !connectionIDs.isEmpty else { return }
        log.notice("Closing \(connectionIDs.count) connection(s) whose trusted client was removed")
        Task {
            for id in connectionIDs {
                await networkManager.removeConnection(id)
            }
        }
    }

    // MARK: - Disabled Tools Management
    var disabledTools: DisabledTools {
        get {
            if let cached = cachedDisabledTools, cached.data == disabledToolsData { return cached.tools }
            // `disabledToolsData` is empty for a stored value that isn't data, so read what is there.
            let tools = DisabledTools(stored: UserDefaults.standard.object(forKey: DisabledTools.key))
            if !tools.isReadable {
                log.error("Couldn't read which tools are turned off, so every tool is off until one is turned on")
            }
            cachedDisabledTools = (disabledToolsData, tools)
            return tools
        }
        set {
            objectWillChange.send()
            do {
                disabledToolsData = try JSONEncoder().encode(newValue.names)
                cachedDisabledTools = (disabledToolsData, newValue)
            } catch {
                log.error(
                    "Couldn't encode the disabled tools, so they won't persist: \(error.localizedDescription, privacy: .private)"
                )
            }
            disabledToolsGeneration += 1
            let generation = disabledToolsGeneration
            Task { await networkManager.updateDisabledTools(newValue, generation: generation) }
        }
    }

    func isToolEnabled(_ name: String) -> Bool {
        !disabledTools.contains(name)
    }

    func setTool(_ name: String, enabled: Bool) {
        var tools = disabledTools
        tools.set(name, enabled: enabled, allNames: Set(allTools.map(\.name)))
        disabledTools = tools
    }

    /// Tells clients to list the tools again after a service's "Allow tools that make changes" setting
    /// changed which of its tools it offers.
    func toolListChanged() {
        Task { await networkManager.updateServiceBindings(self.currentServiceBindings) }
    }

    /// Turns a service on or off. A service that can't turn on opens its settings, which say why,
    /// unless the caller shows `enableFailures` itself.
    func setService(_ config: ServiceConfig, enabled: Bool, opensSettingsOnFailure: Bool = true) {
        Task {
            await setServiceAndWait(config, enabled: enabled, opensSettingsOnFailure: opensSettingsOnFailure)
        }
    }

    /// Turns a service on or off and waits for activation and binding updates to finish.
    /// Onboarding uses this to activate multiple services sequentially so macOS permission prompts don't collide.
    func setServiceAndWait(_ config: ServiceConfig, enabled: Bool, opensSettingsOnFailure: Bool = true) async {
        objectWillChange.send()
        config.binding.wrappedValue = enabled
        enableFailures[config.id] = nil

        if enabled, await !config.isActivated {
            var isWaitingForLoginItems = false
            let result = await ServiceEnableFailure.activating(
                serviceID: config.id,
                name: config.name,
                refusal: { ServiceEnableFailure.refusal(for: config.service, after: $0) },
                activate: {
                    if config.service is HomeService {
                        if try await !HomeService.shared.activateAskingUser() {
                            isWaitingForLoginItems = true
                            throw HomeService.SetupError.needsApproval
                        }
                    } else {
                        try await config.service.activate()
                    }
                }
            )
            if !result.isOn {
                self.objectWillChange.send()
                config.binding.wrappedValue = false
            }
            if let failure = result.failure {
                enableFailures[config.id] = failure
                AccessibilityNotification.Announcement(failure.message).post()
                // Home already opened Login Items, which this must not cover.
                if opensSettingsOnFailure, !isWaitingForLoginItems {
                    UserDefaults.standard.set(
                        SettingsPane.service(config.id).rawValue,
                        forKey: "settingsPane"
                    )
                    SettingsWindowController.shared.show()
                }
            }
            // Settings stays behind other windows after a permission prompt closes,
            // so bring iMCP back to the front.
            NSApp.activate(ignoringOtherApps: true)
        }
        if MobileService.serves(config.service) {
            // The Mac listens for paired devices only while a mobile service is on.
            await MobileService.shared.servicesChanged()
        }
        await networkManager.updateServiceBindings(self.currentServiceBindings)
        await permissionCheck.check()
        if enabled, config.service is TerminalService, HomeService.shared.state() != .notBundled {
            TerminalService.shared.scanInBackground()
        }
    }

    /// Asks the apps that iMCP opened for tool calls to quit as iMCP quits.
    /// This runs on the main thread, which the launcher's workspace calls need,
    /// so it waits by running the run loop, and gives up after a few seconds.
    private static func quitAppsIMCPOpenedBeforeExit() {
        let finished = OSAllocatedUnfairLock(initialState: false)
        Task {
            await AppLauncher.shared.quitAppsIMCPOpened()
            finished.withLock { $0 = true }
        }
        let deadline = Date().addingTimeInterval(3)
        while !finished.withLock({ $0 }), Date() < deadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
        }
    }

    // MARK: - Remote Access Management
    var isRemoteAccessEnabled: Bool {
        get { remoteAccessEnabled }
        set {
            objectWillChange.send()
            remoteAccessEnabled = newValue
            applyRemoteAccessConfiguration()
        }
    }

    var isRemoteAccessFunnelEnabled: Bool {
        get { remoteAccessFunnelEnabled }
        set {
            guard newValue != remoteAccessFunnelEnabled else { return }
            objectWillChange.send()
            remoteAccessFunnelEnabled = newValue
            applyRemoteAccessConfiguration()
        }
    }

    var remoteAccessPort: Int {
        get { remoteAccessPortValue }
        set {
            let port = min(max(newValue, 1), Int(UInt16.max))
            guard port != remoteAccessPortValue else { return }
            objectWillChange.send()
            remoteAccessPortValue = port
            applyRemoteAccessConfiguration()
        }
    }

    /// The host name that iMCP's node asks for on the tailnet.
    /// Setting an empty name goes back to one made from the Mac's name.
    var remoteAccessHostname: String {
        get { remoteAccessHostnameValue.isEmpty ? defaultRemoteAccessHostname : remoteAccessHostnameValue }
        set {
            let name = RemoteAccessServer.sanitizedHostname(newValue) ?? ""
            let value = name == defaultRemoteAccessHostname ? "" : name
            guard value != remoteAccessHostnameValue else { return }
            objectWillChange.send()
            remoteAccessHostnameValue = value
            applyRemoteAccessConfiguration()
        }
    }

    /// A host name made from the Mac's name when iMCP starts.
    private(set) lazy var defaultRemoteAccessHostname = RemoteAccessServer.defaultHostname(
        computerName: LocalHostName.localizedName
    )

    /// Starts iMCP's node again with an auth key, which logs it in without a browser.
    func logInToRemoteAccess(authKey: String) {
        let key = authKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return }
        afterRemoteAccessConfiguration { await $0.logIn(authKey: key) }
    }

    /// Starts iMCP's node again, such as to get a new login URL.
    func restartRemoteAccessNode() {
        afterRemoteAccessConfiguration { await $0.restartNode() }
    }

    /// Logs iMCP's node out of the tailnet.
    func logOutOfRemoteAccess() {
        // Earlier builds kept this after its one use.
        try? TailscaleCredentialVault().remove()
        afterRemoteAccessConfiguration { await $0.logOut() }
    }

    var accessTokens: [AccessToken] {
        tokenStore.all.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private struct UIToolCacheKey: Hashable {
        let serviceID: String
        let writesEnabled: Bool
    }
    private var cachedUIServiceTools: [UIToolCacheKey: [Tool]] = [:]

    private func cachedTools(for service: any Service) -> [Tool] {
        if service.hasDynamicTools { return service.tools }
        let key = UIToolCacheKey(
            serviceID: String(describing: type(of: service)),
            writesEnabled: service.areWritesEnabled()
        )
        if let cached = cachedUIServiceTools[key] { return cached }
        let built = service.tools
        cachedUIServiceTools[key] = built
        return built
    }

    /// Every tool that iMCP has, whether or not its service is on.
    var allTools: [Tool] {
        ServiceRegistry.services.flatMap { cachedTools(for: $0) }
    }

    /// The tokens and grants whose last fetched tool list isn't the current one.
    func outdatedToolLists() async -> Set<UUID> {
        await networkManager.outdatedToolLists()
    }

    /// Each service's tools, in Settings order, with Utilities last.
    var toolGroups: [ToolGroup] {
        var groups = computedServiceConfigs.map { ToolGroup(name: $0.name, tools: cachedTools(for: $0.service)) }
        groups.append(ToolGroup(name: "Utilities", tools: cachedTools(for: UtilitiesService.shared)))
        return groups
    }

    /// The tools that iMCP's own settings let clients use:
    /// their services are on and the tools aren't turned off.
    var availableToolNames: Set<String> {
        let disabled = disabledTools
        let bindings = currentServiceBindings
        var names: Set<String> = []
        for service in ServiceRegistry.services
        where bindings[String(describing: type(of: service))]?.wrappedValue == true {
            for tool in cachedTools(for: service) where !disabled.contains(tool.name) {
                names.insert(tool.name)
            }
        }
        return names
    }

    /// Why iMCP can't read its access tokens, or `nil` if it can.
    var accessTokenStorageError: String? {
        tokenStore.storageError?.localizedDescription
    }

    /// Creates an access token and returns its secret, which iMCP can't show again.
    /// Throws if iMCP can't save the token.
    func createAccessToken(name: String, permissions: ToolPermissions) throws -> String {
        let (token, secret) = AccessToken.make(name: name, permissions: permissions)
        objectWillChange.send()
        try tokenStore.add(token)
        return secret
    }

    /// Changes a token's name and permissions.
    /// If iMCP can't save the change, the token stops working until a change saves.
    func updateAccessToken(id: UUID, name: String, permissions: ToolPermissions) throws {
        objectWillChange.send()
        do {
            try tokenStore.modify(id: id) {
                $0.name = name
                $0.permissions = permissions
            }
        } catch {
            Task { await networkManager.remoteAccess.closeSessions(forToken: id) }
            throw error
        }
        Task { await networkManager.remoteAccess.notifyToolListChanged(forToken: id) }
    }

    /// Gives a token a new secret and returns it.
    /// Clients that use the old secret lose access,
    /// even if iMCP can't save the new secret.
    func rerollAccessToken(id: UUID) throws -> String? {
        objectWillChange.send()
        defer { Task { await networkManager.remoteAccess.closeSessions(forToken: id) } }
        return try tokenStore.modify(id: id) { $0.reroll() }
    }

    /// Deletes a token.
    /// Clients that use it lose access, even if iMCP can't save the deletion.
    func deleteAccessToken(id: UUID) throws {
        objectWillChange.send()
        defer { Task { await networkManager.remoteAccess.closeSessions(forToken: id) } }
        try tokenStore.remove(id: id)
    }

    /// All currently active public MCP endpoints (`https://<host>/mcp`) from Cloudflare Tunnel and Tailscale Funnel.
    var activePublicURLs: [(provider: String, url: String)] {
        var urls: [(provider: String, url: String)] = []
        if let cfURL = cloudflareTunnel.state.activeURL {
            urls.append(("Cloudflare Tunnel", cfURL))
        }
        if case .running(let endpoint) = remoteAccessState,
            case .active(let funnelURL) = endpoint.funnel
        {
            urls.append(("Tailscale Funnel", funnelURL))
        }
        return urls
    }

    /// Preferred URL shown in token setup instructions.
    var preferredClientEndpoint: String? {
        activePublicURLs.first?.url ?? remoteAccessState.endpoint
    }

    func refreshRemoteMobileConfiguration() {
        applyRemoteAccessConfiguration()
        if remoteAccessEnabled {
            afterRemoteAccessConfiguration { await $0.refreshStatusNow() }
        }
    }

    /// An Xcode preview runs beside the installed app and shares its defaults and keychain,
    /// so it never joins the hub or changes the tunnel's sign-in.
    static let isPreview = ProcessInfo.processInfo.environment["XCODE_RUNNING_FOR_PREVIEWS"] == "1"

    private static var connectionDefaults: UserDefaults {
        #if DEBUG
            if isPreview, let defaults = UserDefaults(suiteName: "previews") { return defaults }
        #endif
        return .standard
    }

    /// A preview has its own defaults, so it can't see that the person logged out of Cloudflare.
    /// It therefore gets no saved account and no `cert.pem` to sign in with either.
    private static func makeCloudflareTunnel() -> CloudflareTunnelController {
        #if DEBUG
            if isPreview {
                return CloudflareTunnelController(
                    secretStorage: InMemoryCloudflareSecretStorage(),
                    defaults: connectionDefaults,
                    certSearchURLs: []
                )
            }
        #endif
        return CloudflareTunnelController(defaults: connectionDefaults)
    }

    /// Debug captures of Settings draw the views only, so nothing connects to the network.
    static var isCapturingSettings: Bool {
        #if DEBUG
            isPreview
                || ProcessInfo.processInfo.arguments.contains {
                    $0.hasPrefix("--snapshot-settings=") || $0.hasPrefix("--snapshot-onboarding")
                }
        #else
            false
        #endif
    }

    private func applyRemoteAccessConfiguration() {
        guard !Self.isCapturingSettings else { return }
        let mobileVPNEnabled =
            UserDefaults.standard.object(forKey: MobileService.tailscaleVPNEnabledKey) as? Bool ?? true
        let storedMobilePort = UserDefaults.standard.integer(forKey: MobileService.remotePortKey)
        let mobilePort: UInt16? =
            mobileVPNEnabled
            ? ((storedMobilePort > 0 && storedMobilePort <= Int(UInt16.max))
                ? UInt16(storedMobilePort) : MobileLink.defaultRemotePort)
            : nil
        let configuration = RemoteAccessServer.Configuration(
            isEnabled: remoteAccessEnabled,
            port: UInt16(clamping: remoteAccessPortValue),
            hostname: remoteAccessHostname,
            funnelEnabled: remoteAccessFunnelEnabled,
            cloudflareHostname: cloudflareTunnel.activeHostname,
            cloudflareAliasHostnames: cloudflareTunnel.activeAliasHostnames,
            mobilePort: mobilePort
        )
        afterRemoteAccessConfiguration { await $0.configure(configuration) }
    }

    /// Runs remote access changes one at a time, in the order that they're made.
    private func afterRemoteAccessConfiguration(_ body: @escaping @Sendable (RemoteAccessServer) async -> Void) {
        let previous = remoteAccessConfigurationTask
        let networkManager = self.networkManager
        remoteAccessConfigurationTask = Task {
            await previous?.value
            await body(await networkManager.remoteAccess)
        }
    }

    // MARK: - OAuth Approval

    /// Asks the owner to approve an app that wants public access, and waits for the answer.
    /// A denial, an expiry, and a refusal for too many requests all answer `.denied`.
    func requestOAuthApproval(_ request: OAuthApprovalRequest) async -> OAuthDecision {
        await withCheckedContinuation { continuation in
            let admission = oauthApprovals.enqueue(
                key: request.id,
                cooldownKey: OAuthAuthority.throttleKey(clientID: request.clientID, remote: request.remote),
                request: request,
                id: request.id,
                waiter: OAuthApprovalWaiter(resume: { continuation.resume(returning: $0) }),
                now: .now
            )
            switch admission {
            case .show(let deadline):
                scheduleOAuthExpiry(at: deadline)
                if let entry = oauthApprovals.entries.last { presentOAuthApproval(entry) }
            case .queued(let deadline):
                scheduleOAuthExpiry(at: deadline)
            case .coalesced, .rejected:
                continuation.resume(returning: .denied)
            }
        }
    }

    private func presentOAuthApproval(_ entry: ApprovalQueue<OAuthApprovalRequest, OAuthApprovalWaiter>.Entry) {
        let key = entry.key
        // The authority holds the code and compares it by request ID; the window and the phone never get it.
        let request = entry.request.withoutCode
        let authority = OAuthAuthority.shared
        approvalWindowController.showOAuthApprovalWindow(
            id: key,
            request: request,
            services: computedServiceConfigs.map(ServiceAccessList.Item.init),
            checkCode: { authority.checkVerificationCode($0, forPending: request.id) },
            onApprove: { readOnly, services, code in
                self.finishOAuthApproval(
                    key: key,
                    decision: .approved(readOnly: readOnly, services: services, code: code)
                )
            },
            onDeny: { self.finishOAuthApproval(key: key, decision: .denied) }
        )
        offerOAuthOnPhone(key: key, request: request, authority: authority)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Offers an OAuth approval to the phone. The phone must send back the code that the owner typed;
    /// a wrong one leaves the request open there with a note, until the tries run out.
    private func offerOAuthOnPhone(
        key: String,
        request: OAuthApprovalRequest,
        authority: OAuthAuthority,
        expiresAt: Date? = nil,
        note: String? = nil
    ) {
        var details = [
            "App (the name it gave itself): \(request.clientName)",
            "Returns to: \(request.redirectURI)",
            "Client ID: \(request.clientID)",
            request.confirmationPrompt,
        ]
        if let note { details.insert(note, at: 0) }
        details.append(contentsOf: request.warnings)
        // The setting is read when the prompt goes out and again when the answer arrives.
        let offersFull = request.offersFullAccessOnPhone(allowsFullAccess: RemoteApprovals.allowsFullAccess)
        if request.requestsReadOnlyOnly {
            details.append("The app asked for read-only access, so that is all that it can get.")
        } else if offersFull {
            details.append("Approve read-only, or approve full access to allow tools that change things.")
        } else {
            details.append("Approving on iPhone gives read-only access. Approve on the Mac to allow changes.")
        }
        if let earlier = request.earlierServices {
            let names = computedServiceConfigs.filter { earlier.contains($0.id) }.map(\.name)
            let list = names.isEmpty ? "none" : ListFormatter.localizedString(byJoining: names)
            details.append("It keeps the services you chose for it before: \(list).")
        }
        let deadline =
            expiresAt ?? Date().addingTimeInterval(Double(oauthApprovals.policy.expiry.components.seconds))
        offerOnPhone(
            key: key,
            kind: .oauth,
            title: "Allow “\(request.clientName)” to use iMCP+ over the internet?",
            details: details,
            expiresAt: deadline,
            offersFullAccess: offersFull,
            // A wrong code leaves the request open, so the Mac's window stays until the request ends.
            closesWindow: false
        ) { [weak self] outcome, code in
            self?.answerOAuthFromPhone(
                key: key,
                request: request,
                authority: authority,
                expiresAt: deadline,
                outcome: outcome,
                code: code
            )
        }
    }

    /// Applies the phone's answer to an OAuth request. An approval needs the right code: a missing or wrong one
    /// asks again on the phone, and the last wrong one denies the request.
    private func answerOAuthFromPhone(
        key: String,
        request: OAuthApprovalRequest,
        authority: OAuthAuthority,
        expiresAt: Date,
        outcome: RemoteApprovalOutcome,
        code: String?
    ) {
        var decision = request.phoneDecision(
            for: outcome,
            code: code,
            allowsFullAccess: RemoteApprovals.allowsFullAccess
        )
        if outcome.isApproved {
            guard let code, !code.isEmpty else {
                // An older iPhone sends no code, so it can't approve a sign-in. Ask again there instead.
                offerOAuthOnPhone(
                    key: key,
                    request: request,
                    authority: authority,
                    expiresAt: expiresAt,
                    note: "Update iMCP+ on this iPhone to approve sign-ins here, or approve on the Mac."
                )
                return
            }
            switch authority.checkVerificationCode(code, forPending: request.id) {
            case .accepted:
                break
            case .rejected(let left):
                offerOAuthOnPhone(
                    key: key,
                    request: request,
                    authority: authority,
                    expiresAt: expiresAt,
                    note: "That code didn’t match. \(left) \(left == 1 ? "try" : "tries") left."
                )
                return
            case .exhausted:
                decision = .denied
            }
        }
        finishOAuthApproval(key: key, decision: decision)
        approvalWindowController.closeWindow(for: key)
    }

    /// Closes the prompt for a request that a newer one from the same app replaced. It isn't a denial.
    private func cancelOAuthApproval(id: String) {
        let (waiter, resolution) = oauthApprovals.cancel(id: id)
        waiter?.resume(.denied)
        for entry in resolution.removed {
            withdrawFromPhone(key: entry.key)
            approvalWindowController.closeWindow(for: entry.key)
        }
        resolution.promoted.forEach(presentOAuthApproval)
    }

    private func finishOAuthApproval(key: String, decision: OAuthDecision) {
        withdrawFromPhone(key: key)
        let resolution = oauthApprovals.resolve(key: key, approved: decision != .denied, now: .now)
        guard let entry = resolution.removed.first else { return }
        log.notice(
            "\(decision == .denied ? "Denying" : "Approving") public access for app: \(entry.request.clientName, privacy: .public)"
        )
        for (_, waiter) in entry.waiters { waiter.resume(decision) }
        resolution.promoted.forEach(presentOAuthApproval)
    }

    private func scheduleOAuthExpiry(at deadline: ContinuousClock.Instant) {
        Task { @MainActor [weak self] in
            try? await Task.sleep(until: deadline, clock: .continuous)
            guard let self else { return }
            let resolution = self.oauthApprovals.expire(now: .now)
            for entry in resolution.removed {
                self.withdrawFromPhone(key: entry.key)
                self.approvalWindowController.closeWindow(for: entry.key)
                for (_, waiter) in entry.waiters { waiter.resume(.denied) }
            }
            resolution.promoted.forEach(self.presentOAuthApproval)
        }
    }

    // MARK: - Connection Approval Methods

    /// Shows the dialog for a request in the approval queue.
    private func presentApproval(_ entry: ApprovalQueue<ClientCredentialStore.Request, ApprovalWaiter>.Entry) {
        let key = entry.key
        approvalWindowController.showApprovalWindow(
            id: key,
            request: entry.request,
            enabledServiceNames: ClientCredentialStore.Request.serviceNames(
                turnedOn: computedServiceConfigs.filter(\.binding.wrappedValue).map(\.name),
                includingUtilities: utilitiesEnabled
            ),
            onApprove: { alwaysTrust in
                self.finishApproval(key: key, approved: true, alwaysTrust: alwaysTrust)
            },
            onDeny: {
                self.finishApproval(key: key, approved: false, alwaysTrust: false)
            }
        )
        // CLI login (`imcp auth login`) creates a permanently trusted credential and relies on matching the
        // 6-digit code shown in the Mac's terminal, so it must be approved on the Mac, never from the phone.
        if !entry.request.isLogin {
            offerOnPhone(
                key: key,
                kind: .connection,
                title: entry.request.title,
                details: connectionDetails(entry.request),
                lifetime: approvals.policy.expiry
            ) { [weak self] outcome in
                // Approving from the phone allows this connection once; it never trusts the client.
                self?.finishApproval(key: key, approved: outcome.isApproved, alwaysTrust: false)
            }
        }
    }

    // MARK: - Approve on iPhone

    /// Approvals that are also on the paired phone, by approval key.
    /// The phone sees a random ID, never the key, which can derive from a credential.
    private var phoneApprovals = PhoneApprovalBindings()

    private func offerOnPhone(
        key: String,
        kind: RemoteApprovalKind,
        title: String,
        details: [String],
        lifetime: Duration,
        offersFullAccess: Bool? = nil,
        onResolved: @escaping @MainActor (RemoteApprovalOutcome) -> Void
    ) {
        offerOnPhone(
            key: key,
            kind: kind,
            title: title,
            details: details,
            expiresAt: Date().addingTimeInterval(Double(lifetime.components.seconds)),
            offersFullAccess: offersFullAccess
        ) { outcome, _ in onResolved(outcome) }
    }

    /// Offers an approval to the phone. `onAnswer` also gets the code that an approval carries.
    /// `closesWindow` closes the Mac's window when the phone answers; an answer that may only ask again
    /// (an OAuth approval with a wrong code) leaves it to `onAnswer`.
    private func offerOnPhone(
        key: String,
        kind: RemoteApprovalKind,
        title: String,
        details: [String],
        expiresAt: Date,
        offersFullAccess: Bool? = nil,
        closesWindow: Bool = true,
        onAnswer: @escaping @MainActor (RemoteApprovalOutcome, String?) -> Void
    ) {
        let id = phoneApprovals.register(key)
        RemoteApprovals.shared.offer(
            RemoteApprovalRequest(
                id: id,
                kind: kind,
                title: title,
                details: details,
                expiresAt: expiresAt,
                offersFullAccess: offersFullAccess
            )
        ) { [weak self] (outcome: RemoteApprovalOutcome, code: String?) in
            // Runs on the main actor, after the hop from the broker:
            // the answer counts only for this request, not a later one with the same key.
            guard let self else { return }
            self.phoneApprovals.answer(
                key: key,
                id: id,
                outcome: outcome,
                resolve: { onAnswer($0, code) },
                closeWindow: { if closesWindow { self.approvalWindowController.closeWindow(for: key) } }
            )
        }
    }

    /// Removes an approval from the phone once the Mac has decided it.
    private func withdrawFromPhone(key: String) {
        guard let id = phoneApprovals.remove(key) else { return }
        RemoteApprovals.shared.withdraw(id)
    }

    private func connectionDetails(_ request: ClientCredentialStore.Request) -> [String] {
        [
            "Client: \(request.displayName)",
            request.verifiedPublisherAccessibilityLabel,
            request.identityNote,
            request.sharedAccessNote,
        ].compactMap { $0 }
    }

    /// Applies a person's decision to every connection waiting on the dialog for `key`.
    private func finishApproval(key: String, approved: Bool, alwaysTrust: Bool) {
        withdrawFromPhone(key: key)
        let resolution = approvals.resolve(key: key, approved: approved, now: .now)
        // The request expired or its connections closed while the dialog was open.
        guard let entry = resolution.removed.first else { return }
        let request = entry.request

        // A login issues its credential in its own waiter, and gives it to `imcp`, not to the person.
        if approved && alwaysTrust && !request.isLogin {
            objectWillChange.send()
            do {
                let trust = try credentials.alwaysTrust(request)
                // Removing the trusted client closes the connections that it was trusted for.
                for case let (connectionID as UUID, _) in entry.waiters {
                    credentialSessions.approve(connectionID, recordID: trust.record.id)
                }
            } catch {
                log.error("Failed to trust client: \(String(describing: error), privacy: .public)")
                showTrustError(error, clientName: request.displayName)
            }

            requestNotificationPermission()
        }

        log.notice(
            "\(approved ? "Approving" : "Denying") \(entry.waiters.count) connection(s) for client: \(request.displayName)"
        )
        for (_, waiter) in entry.waiters {
            approved ? waiter.approve(request.admission) : waiter.deny()
        }
        resolution.promoted.forEach(presentApproval)
    }

    /// Asks for notification permission, to alert on future trusted connections.
    private func requestNotificationPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [
            .alert, .sound, .badge,
        ]) { granted, error in
            if let error = error {
                log.error(
                    "Failed to request notification permissions: \(error.localizedDescription)"
                )
            } else {
                log.info("Notification permissions granted: \(granted)")
            }
        }
    }

    /// Denies requests that waited too long, and closes their dialogs.
    private func expireApprovals() {
        let resolution = approvals.expire(now: .now)
        for entry in resolution.removed {
            log.notice("Approval request for client \(entry.request.displayName) expired")
            withdrawFromPhone(key: entry.key)
            approvalWindowController.closeWindow(for: entry.key)
            for (id, waiter) in entry.waiters {
                if let connectionID = id as? UUID, entry.request.isLogin {
                    expiredLogins.insert(connectionID)
                }
                waiter.deny()
            }
        }
        resolution.promoted.forEach(presentApproval)
    }

    // MARK: - Command-line client

    /// Logins whose dialogs expired, so that `imcp` learns that nobody answered.
    private var expiredLogins: Set<UUID> = []

    /// Asks the person to approve the command-line client, and issues it a trusted credential.
    ///
    /// - Parameters:
    ///   - connectionID: The connection that sent the login.
    ///   - sendCode: Sends the code that the dialog shows to `imcp`, and returns whether it could.
    ///   - isReadOnly: Whether the login asks for access that only reads.
    ///   - isPeerWaiting: Whether `imcp` still waits for the answer.
    private func loginCommandLineClient(
        connectionID: UUID,
        sendCode: (LoginCode) -> Bool,
        isReadOnly: Bool,
        isPeerWaiting: @escaping () -> Bool,
        finish: @escaping (CommandLineClient.LoginOutcome) -> Void
    ) {
        // `imcp` can quit before the request is in the queue, where closing the connection would find it.
        guard isPeerWaiting() else { return finish(.denied) }
        let code = LoginCode.generate()
        let request = credentials.loginRequest(code: code, isReadOnly: isReadOnly)
        log.notice("Login requested for client: \(request.claimedName)")
        let waiter = ApprovalWaiter(
            approve: { [weak self] _ in
                guard let self else { return finish(.failed) }
                guard isPeerWaiting() else { return finish(.denied) }
                self.objectWillChange.send()
                do {
                    finish(.approved(credential: try self.credentials.login(isReadOnly: isReadOnly).credential))
                    self.requestNotificationPermission()
                } catch {
                    log.error(
                        "Failed to log in the command-line client: \(String(describing: error), privacy: .public)"
                    )
                    finish(.failed)
                }
            },
            deny: { [weak self] in
                finish(self?.expiredLogins.remove(connectionID) != nil ? .expired : .denied)
            }
        )
        let admission = approvals.enqueue(
            key: request.approvalKey(connectionID: connectionID),
            cooldownKey: request.cooldownKey,
            request: request,
            id: connectionID,
            waiter: waiter,
            now: .now
        )
        if case .rejected = admission {
            log.notice("Refused a login: one was denied moments ago, or too many requests are waiting")
            return finish(.busy)
        }
        // The terminal gets the code before the dialog can show it, even if the dialog waits for others.
        guard sendCode(code) else { return cancelApproval(for: connectionID) }
        switch admission {
        case .show(let deadline):
            scheduleExpiry(at: deadline)
            if let entry = approvals.entries.last {
                presentApproval(entry)
            }
        case .queued(let deadline):
            scheduleExpiry(at: deadline)
        case .coalesced, .rejected:
            break
        }
    }

    /// Removes the earlier logins after `imcp` saved the credential of a new one.
    private func completeCommandLineLogin(credential: String) -> LocalSocketReply {
        guard let result = credentials.completeLogin(credential: credential, sessions: &credentialSessions) else {
            return LocalSocketReply(error: LocalSocketReply.failed)
        }
        objectWillChange.send()
        closeConnections(result.removal.connections)
        if let error = result.removal.error {
            log.error("Failed to remove an earlier login: \(String(describing: error), privacy: .public)")
            // The new login works, but the earlier one can too.
            return LocalSocketReply(error: LocalSocketReply.failed, revoked: false, saved: true)
        }
        return LocalSocketReply(revoked: result.removedEarlier, saved: true)
    }

    /// Removes the record for the credential that a logout presented.
    private func logoutCommandLineClient(credential: String?) -> LocalSocketReply {
        guard let removal = credentials.logout(credential: credential, sessions: &credentialSessions) else {
            return CommandLineClient.logoutReply(revoked: false, error: nil)
        }
        objectWillChange.send()
        closeConnections(removal.connections)
        if let error = removal.error {
            log.error("Failed to log out the command-line client: \(String(describing: error), privacy: .public)")
        }
        return CommandLineClient.logoutReply(revoked: true, error: removal.error)
    }

    /// Records that a trusted client connected or ran a tool.
    private func recordTrustedClientUse(id: String) {
        if credentials.recordUse(id: id) {
            objectWillChange.send()
        }
    }

    /// Records activity for the trusted client behind a connection, if any.
    private func recordTrustedClientUse(for connectionID: UUID) {
        guard let recordID = credentialSessions.approvedRecordID(for: connectionID) else { return }
        recordTrustedClientUse(id: recordID)
    }

    /// Releases what the app holds for a connection that closed.
    private func connectionClosed(_ connectionID: UUID) {
        if let client = notifiedClients.removeValue(forKey: connectionID) {
            connectionNotifications.disconnected(client: client, now: Date())
        }
        credentialSessions.remove(connectionID)
        cancelApproval(for: connectionID)
        PhotosService.removeReferenceFiles(for: connectionID)
    }

    /// Stops waiting for a decision on a connection that closed.
    func cancelApproval(for connectionID: UUID) {
        let (waiter, resolution) = approvals.cancel(id: connectionID)
        waiter?.deny()
        for entry in resolution.removed {
            withdrawFromPhone(key: entry.key)
            approvalWindowController.closeWindow(for: entry.key)
        }
        resolution.promoted.forEach(presentApproval)
    }

    private func scheduleExpiry(at deadline: ContinuousClock.Instant) {
        Task { @MainActor [weak self] in
            try? await Task.sleep(until: deadline, clock: .continuous)
            self?.expireApprovals()
        }
    }

    init() {
        ServiceWrites.migrateLegacySettings()
        ServiceWrites.keepEarlierDefault(true, serviceID: MusicService.shared.serviceID, ifOn: "musicEnabled")
        // Before anything reads the per-tool switches: a Reminders tool that takes over from an engine tool
        // that was off starts off too. Nothing is ever turned on. Settings says what moved.
        RemindersMigration.migrate()
        // Then the switches of engine tools that took new names follow them (after the step above, whose steps name
        // the tools as they were called then).
        ToolNameMigration.migrateDisabledTools()
        cloudflareTunnel.canRun = !Self.isCapturingSettings
        cloudflareTunnel.onActiveHostnameChanged = { [weak self] _ in
            self?.applyRemoteAccessConfiguration()
        }
        cloudflareTunnel.objectWillChange
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
            .store(in: &cloudflareCancellables)
        hub.onMacNotification = { title, text, node in
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = text
            content.userInfo = [ConnectionNotificationContent.settingsPaneInfoKey: SettingsPane.remoteAccess.rawValue]
            // One identifier for each Mac, so that "is back" takes the place of "is offline".
            let request = UNNotificationRequest(identifier: "hub-mac-\(node)", content: content, trigger: nil)
            UNUserNotificationCenter.current().add(request) { error in
                if let error { log.error("Failed to send notification: \(error.localizedDescription)") }
            }
        }
        hub.settingsWillChange
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
            .store(in: &cloudflareCancellables)
        NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)
            .sink { [weak self] _ in
                self?.cloudflareTunnel.stopRunningProcess()
                Self.quitAppsIMCPOpenedBeforeExit()
            }
            .store(in: &cloudflareCancellables)

        let isHomeOn = UserDefaults.standard.bool(forKey: "homeEnabled")
        Task { await HomeService.shared.carryOverHomeAccess(isHomeOn: isHomeOn) }

        // No client can still read the image files that an earlier launch wrote.
        // A capture runs beside the app, whose clients can.
        if !Self.isCapturingSettings { PhotosService.removeAllReferenceFiles() }

        // A tool that a client adds shows in Settings and in clients' lists at once.
        TerminalService.shared.onToolsChanged = { [weak self] in
            Task { @MainActor in
                self?.objectWillChange.send()
                self?.toolListChanged()
            }
        }
        // Look for command-line tools in the background, so that Settings and clients have the result ready.
        if UserDefaults.standard.bool(forKey: "terminalEnabled"), HomeService.shared.state() != .notBundled {
            TerminalService.shared.scanInBackground()
        }

        // A capture of Settings draws the views only, so it never listens for clients.
        guard !Self.isCapturingSettings else { return }

        Task { [self] in
            // Initialize bindings from AppStorage before the server starts.
            // The menu sends the enabled state only when its content first appears,
            // so read the stored value here, before the socket accepts connections.
            await networkManager.setEnabled(UserDefaults.standard.object(forKey: "isEnabled") as? Bool ?? true)
            await networkManager.updateServiceBindings(self.currentServiceBindings)
            await networkManager.updateDisabledTools(self.disabledTools, generation: 0)

            // Register the approval handler before listening on the socket.
            // Otherwise the first connection after launch is rejected
            // immediately because the handler is still nil.
            await networkManager.setAnswerNote { [weak self] isWrite, failed in
                await self?.hub.answerNote(isWrite: isWrite, failed: failed)
            }
            await networkManager.setConnectionClosedHandler { [weak self] connectionID in
                await self?.connectionClosed(connectionID)
            }
            await networkManager.setConnectionUsedHandler { [weak self] connectionID in
                await self?.recordTrustedClientUse(for: connectionID)
            }
            await networkManager.setCommandLineClientHandlers(
                login: { [weak self] connectionID, sendCode, isReadOnly, isPeerWaiting in
                    guard let self else { return .failed }
                    return await withCheckedContinuation { continuation in
                        let resumeGate = ResumeGate()
                        Task { @MainActor in
                            self.loginCommandLineClient(
                                connectionID: connectionID,
                                sendCode: sendCode,
                                isReadOnly: isReadOnly,
                                isPeerWaiting: isPeerWaiting
                            ) { outcome in
                                Task {
                                    guard await resumeGate.shouldResume() else { return }
                                    continuation.resume(returning: outcome)
                                }
                            }
                        }
                    }
                },
                completeLogin: { [weak self] credential in
                    await self?.completeCommandLineLogin(credential: credential)
                        ?? LocalSocketReply(error: LocalSocketReply.failed)
                },
                logout: { [weak self] credential in
                    await self?.logoutCommandLineClient(credential: credential)
                        ?? LocalSocketReply(error: LocalSocketReply.failed)
                }
            )
            await networkManager.setConnectionApprovalHandler {
                [weak self] connectionID, clientInfo, credential, pairing, verification, clientApplicationURL, prompts
                in
                guard let self = self else {
                    return nil
                }

                log.debug("ServerManager: Approval handler called for client \(clientInfo.name)")

                // Bridge approval UI actions back into the async handler.
                return await withCheckedContinuation { continuation in
                    let resumeGate = ResumeGate()
                    let resumeOnce: (ClientAdmission?) async -> Void = { value in
                        guard await resumeGate.shouldResume() else { return }
                        continuation.resume(returning: value)
                    }

                    Task { @MainActor in
                        // A client that closed at once was already gone when its window would have been withdrawn.
                        guard await self.networkManager.isConnected(connectionID) else {
                            return await resumeOnce(nil)
                        }
                        self.showConnectionApprovalAlert(
                            connectionID: connectionID,
                            clientName: clientInfo.name,
                            credential: credential,
                            pairing: pairing,
                            verification: verification,
                            clientApplicationURL: clientApplicationURL,
                            prompts: prompts,
                            approve: { admission in
                                Task { await resumeOnce(admission) }
                            },
                            deny: {
                                Task { await resumeOnce(nil) }
                            }
                        )
                    }
                }
            }

            await self.networkManager.start()
            self.updateServerStatus("Running")

            // A paired iPhone or iPad that asks for the Mac's tools gets iMCP's usual handlers,
            // whether it pairs now or while iMCP is already serving.
            let networkManager = self.networkManager
            await MobileService.shared.setMacToolServerProvider { device in
                await networkManager.siriToolServer(device: device)
            }
            await LocalSiriBridge.shared.setServerProvider { confirmed in
                await networkManager.localSiriToolServer(confirmed: confirmed)
            }
            if !Self.isCapturingSettings {
                Task {
                    try? await Task.sleep(for: .seconds(5))
                    try? await LocalEntityIndex.refresh()
                }
            }
            // Listen for a paired iPhone or iPad so it can sync before the first tool call
            // or receive approval requests even when Health and Alarms are off.
            if !Self.isCapturingSettings,
                self.alarmsEnabled || self.deviceEnabled || self.healthEnabled
                    || MobileService.shared.hasPairedDevice
            {
                try? await MobileService.shared.start()
            }
            await self.networkManager.remoteAccess.setHandlers(
                state: { [weak self] state in
                    Task { @MainActor in
                        guard let self else { return }
                        self.remoteAccessState = state
                        let previous = self.remoteEndpointUpdateTask
                        self.remoteEndpointUpdateTask = Task {
                            await previous?.value
                            if case .running(let endpoint) = state {
                                await MobileService.shared.updateRemoteEndpoints(
                                    tailnetHost: endpoint.dnsName ?? endpoint.ipv4Address,
                                    funnelURL: endpoint.mobileWebSocketURL
                                )
                            } else {
                                await MobileService.shared.updateRemoteEndpoints(tailnetHost: nil, funnelURL: nil)
                            }
                        }
                    }
                },
                tokenUsage: { [weak self] in
                    Task { @MainActor in
                        self?.objectWillChange.send()
                        self?.oauthConnections.reload()
                    }
                }
            )
            await self.networkManager.remoteAccess.setSessionStartedHandler { [weak self] info in
                Task { @MainActor in self?.announceConnection(info) }
            }
            await self.networkManager.remoteAccess.setPublicLoopbackHandler { [weak self] loopbackState in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    switch loopbackState {
                    case .listening(let port):
                        self.cloudflareTunnel.handleLoopbackPortChange(port)
                    case .stopped:
                        self.cloudflareTunnel.handleLoopbackPortChange(nil)
                    case .failed(let message):
                        self.cloudflareTunnel.reportLoopbackFailure(message)
                    }
                }
            }
            await self.networkManager.remoteAccess.setMobileHandlers(
                tcp: { connection in await MobileService.shared.acceptTailnetConnection(connection) },
                webSocket: { wire, transportMode in
                    await MobileService.shared.acceptWebSocket(wire, transportMode: transportMode)
                }
            )
            await self.networkManager.remoteAccess.setOAuthApprovalHandler { [weak self] request in
                guard let self else { return .denied }
                return await self.requestOAuthApproval(request)
            }
            await self.networkManager.remoteAccess.setOAuthCancelHandler { [weak self] id in
                Task { @MainActor in self?.cancelOAuthApproval(id: id) }
            }
            self.oauthConnections.didRevoke = { [weak self] id in
                guard let self else { return }
                Task { await self.networkManager.remoteAccess.closeSessions(forToken: id) }
            }
            self.oauthConnections.didChangeAccess = { [weak self] id in
                guard let self else { return }
                Task { await self.networkManager.remoteAccess.notifyToolListChanged(forToken: id) }
            }
            self.applyRemoteAccessConfiguration()
            self.hub.onSettingsApplied = { [weak self] keys in self?.applySyncedSettings(keys) }
            self.hub.mobileDomainsProvider = { await MobileService.shared.liveDomains() }
            self.hub.pairingsProvider = { await MobileService.shared.sharedPairings() }
            self.hub.onPairings = { await MobileService.shared.mergeSharedPairings($0) }
            await self.networkManager.remoteAccess.setPeerSyncHandler { [weak self] in
                await self?.hub.syncFresh()
            }
            self.hub.start()
        }
    }

    /// Picks up settings that another Mac changed, which the hub just wrote to `UserDefaults`.
    ///
    /// A service turned on elsewhere is only switched on here, never activated: activating can ask for access
    /// with a modal alert, which on a Mac nobody is watching blocks the main thread (and with it the hub and the
    /// tunnel). A service without access here answers its calls with the usual error until someone allows it.
    private func applySyncedSettings(_ keys: Set<String>) {
        objectWillChange.send()
        let servicesChanged = !keys.isDisjoint(with: SyncedSettings.serviceKeys)
        // The iPhone's activity history is part of its configuration, as when the toggle changes here.
        let activityChanged = keys.contains(MobileService.activityHistoryKey)
        // A phone-domain preference changed on another Mac goes to the phone in its configuration.
        let phonePreferencesChanged = !keys.isDisjoint(
            with: Set(MobileDomain.allCases.map(\.preferenceKey))
                .union(MobileDomain.allCases.map(\.preferenceTimeKey))
        )
        if activityChanged { refreshRemoteMobileConfiguration() }
        disabledToolsGeneration += 1
        let generation = disabledToolsGeneration
        let tools = disabledTools
        Task {
            if servicesChanged { await MobileService.shared.servicesChanged() }
            if activityChanged { await MobileService.shared.applyTransportSettings() }
            if phonePreferencesChanged { await MobileService.shared.pushConfiguration() }
            await networkManager.updateDisabledTools(tools, generation: generation)
            await networkManager.updateServiceBindings(self.currentServiceBindings)
        }
    }

    func setEnabled(_ enabled: Bool) async {
        guard !Self.isCapturingSettings else { return }
        await networkManager.setEnabled(enabled)
        updateServerStatus(enabled ? "Running" : "Disabled")
    }

    private func updateServerStatus(_ status: String) {
        log.info("Server status updated: \(status)")
        self.serverStatus = status
    }

    /// Posts the notification for a connection, unless the setting or the coalescer says to stay quiet.
    private func announceConnection(_ info: ConnectionNotificationInfo, connectionID: UUID? = nil) {
        // A remote session has no close event here, so its quiet time starts when it connects.
        let key = info.clientName
        let shouldNotify = connectionNotifications.connected(
            client: key,
            mode: ConnectionNotificationMode.current(),
            now: Date()
        )
        if let connectionID {
            notifiedClients[connectionID] = key
        } else {
            connectionNotifications.disconnected(client: key, now: Date())
        }
        guard shouldNotify, !MutedConnectionApps.load().isMuted(key) else { return }

        let message = ConnectionNotificationContent(info)
        let content = UNMutableNotificationContent()
        content.title = message.title
        content.body = message.body
        content.threadIdentifier = message.threadIdentifier
        content.categoryIdentifier = ConnectionNotificationContent.categoryIdentifier
        content.userInfo = message.userInfo

        let request = UNNotificationRequest(
            identifier: "\(message.threadIdentifier)-\(Date().timeIntervalSince1970)",
            content: content,
            trigger: nil
        )

        UNUserNotificationCenter.current().add(request) { error in
            if let error = error {
                log.error("Failed to send notification: \(error.localizedDescription)")
            } else {
                log.info("Sent notification for client connection: \(info.clientName)")
            }
        }
    }

    private func showConnectionApprovalAlert(
        connectionID: UUID,
        clientName: String,
        credential: String?,
        pairing: PairingOffer?,
        verification: ClientVerification,
        clientApplicationURL: URL?,
        prompts: Bool,
        approve: @escaping (ClientAdmission) -> Void,
        deny: @escaping () -> Void
    ) {
        log.notice("Connection approval requested for client: \(clientName)")

        // A connection that turns the dialog off gets in only with a trusted credential.
        guard prompts else {
            guard let record = credentials.recordWithoutPrompt(credential: credential) else {
                log.notice("Denied client \(clientName): it has no trusted credential and asked for no dialog")
                deny()
                return
            }
            credentialSessions.approve(connectionID, recordID: record.id)
            recordTrustedClientUse(id: record.id)
            approve(record.admission)
            // Only `imcp` turns the dialog off.
            if commandLineNotifications.connect(recordID: record.id) {
                let signature = verification.verifiedClient?.signature ?? record.signature
                announceConnection(
                    ConnectionNotificationInfo(
                        clientName: record.displayName,
                        publisher: signature?.publisher,
                        isSigned: signature != nil,
                        route: .thisMac,
                        trust: record.signature == nil ? .credential : .signature
                    ),
                    connectionID: connectionID
                )
            }
            return
        }

        // Only a trusted credential or signature skips the dialog; the reported name never does.
        let request: ClientCredentialStore.Request
        switch credentials.evaluate(
            credential: credential,
            pairing: pairing,
            verification: verification,
            claimedName: clientName
        ) {
        case .approve(let record):
            log.notice(
                "Client \(record.displayName) presented a trusted \(record.signature == nil ? "credential" : "signature"), auto-approving"
            )
            credentialSessions.approve(connectionID, recordID: record.id)
            recordTrustedClientUse(id: record.id)
            approve(record.admission)

            // Notify the user on auto-approved connections.
            let signature = verification.verifiedClient?.signature ?? record.signature
            announceConnection(
                ConnectionNotificationInfo(
                    clientName: record.displayName,
                    publisher: signature?.publisher,
                    isSigned: signature != nil,
                    route: .thisMac,
                    trust: record.signature == nil ? .credential : .signature
                ),
                connectionID: connectionID
            )

            return
        case .ask(var pendingRequest):
            pendingRequest.clientApplicationURL = clientApplicationURL
            request = pendingRequest
            // Revoking the credential also closes a connection that waits for approval.
            if let record = pendingRequest.record {
                credentialSessions.add(connectionID, credentialID: record.id)
            }
        }

        if request.hasUnrecognizedCredential {
            log.notice("Client \(clientName) presented a credential that iMCP didn't issue or revoked")
        }
        if let failure = request.pairingFailure {
            // Fail closed: the dialog can allow the client once, but not always.
            log.notice("Client \(clientName) can't pair: \(failure.description, privacy: .public)")
        }

        // Coalesce concurrent approvals for the same credential or signature,
        // and bound the dialogs that clients can open.
        let admission = approvals.enqueue(
            key: request.approvalKey(connectionID: connectionID),
            cooldownKey: request.cooldownKey,
            request: request,
            id: connectionID,
            waiter: ApprovalWaiter(approve: approve, deny: deny),
            now: .now
        )
        switch admission {
        case .show(let deadline):
            scheduleExpiry(at: deadline)
            if let entry = approvals.entries.last {
                presentApproval(entry)
            }
        case .queued(let deadline):
            log.info("Queued approval for client \(clientName) until another dialog closes")
            scheduleExpiry(at: deadline)
        case .coalesced:
            log.info("Added connection to the open approval for client: \(clientName)")
        case .rejected(.coolingDown):
            log.notice("Denied client \(clientName): a request from it was denied moments ago")
            deny()
        case .rejected(.tooManyWaiting):
            log.notice("Denied client \(clientName): too many connections are waiting for approval")
            deny()
        }
    }

    private func showTrustError(_ error: any Swift.Error, clientName: String) {
        let alert = NSAlert()
        alert.messageText = "iMCP+ Couldn't Trust \(clientName)"
        alert.informativeText = """
            The connection is allowed this time, \
            but iMCP couldn't save its trust in the client's signature or credential: \(error)
            """
        alert.alertStyle = .warning
        Task { @MainActor in
            alert.runModal()
        }
    }
}

/// Resumes an app that waits for the owner to decide on public access.
private struct OAuthApprovalWaiter {
    let resume: (OAuthDecision) -> Void
}

/// The callbacks that resume a connection waiting for approval.
private struct ApprovalWaiter {
    let approve: (ClientAdmission) -> Void
    let deny: () -> Void
}

// MARK: - Connection Management Components

extension RemoteAccessServer {
    /// Where iMCP's node keeps its keys and state, in the app's container.
    static var nodeStateDirectory: URL {
        URL.applicationSupportDirectory
            .appending(path: Bundle.main.bundleIdentifier ?? "iMCP", directoryHint: .isDirectory)
            .appending(path: "Tailscale", directoryHint: .isDirectory)
    }

    init(tokenStore: AccessTokenStore, networkManager: ServerNetworkManager) {
        OAuthAuthority.shared.setServiceTools(ServiceRegistry.toolIndex)
        self.init(
            tokenStore: tokenStore,
            stateDirectory: Self.nodeStateDirectory,
            makeNode: { try await EmbeddedTailnetNode.start($0) },
            makeSessionServerWithCalls: Self.sessionServer(tokenStore: tokenStore, networkManager: networkManager),
            toolListDigest: { [weak networkManager] tokenID in
                await networkManager?.toolListDigest { Self.allows($0, tokenID: tokenID, tokenStore: tokenStore) }
            },
            makeLocalListener: { route in
                try await LoopbackListener.start(preferredPort: route.preferredPort())
            }
        )
    }

    /// Whether the access token or OAuth grant with this ID allows the tool now.
    private static func allows(_ tool: Tool, tokenID: UUID, tokenStore: AccessTokenStore) -> Bool {
        if let token = tokenStore.token(id: tokenID) { return token.permissions.allows(tool) }
        return OAuthAuthority.shared.allows(tool, grant: tokenID)
    }

    private static func sessionServer(
        tokenStore: AccessTokenStore,
        networkManager: ServerNetworkManager
    ) -> @Sendable (UUID, ConnectionToolCalls) async -> MCP.Server? {
        { [weak networkManager] tokenID, calls in
            guard let networkManager else { return nil }
            let server = MCP.Server.iMCP()
            // A valid access token approves a remote session,
            // so the session doesn't ask the user.
            let gate = ConnectionApprovalGate()
            try? await gate.approve { true }
            // Read current permissions so changes apply to open sessions.
            let initialClientName =
                tokenStore.token(id: tokenID)?.name
                ?? OAuthAuthority.shared.grant(id: tokenID)?.displayName
                ?? "Remote access"
            // A session belongs to an access token or to an OAuth grant.
            // Read current permissions so that revoking or editing applies at once.
            let isToolAllowed: @Sendable (Tool) async -> Bool = { tool in
                Self.allows(tool, tokenID: tokenID, tokenStore: tokenStore)
            }
            await networkManager.serveSkills(on: server, gate: gate, isToolAllowed: isToolAllowed)
            await networkManager.registerHandlers(
                for: server,
                connectionID: UUID(),
                client: ToolCallClient(name: initialClientName, isVerified: false),
                gate: gate,
                calls: calls,
                clientNameProvider: {
                    tokenStore.token(id: tokenID)?.name
                        ?? OAuthAuthority.shared.grant(id: tokenID)?.displayName
                        ?? initialClientName
                },
                isRemote: true,
                isToolAllowed: isToolAllowed
            )
            return server
        }
    }
}

extension MCP.Server {
    /// A server for one client connection.
    ///
    /// - Parameters:
    ///   - gate: Asks for approval on the client's first request. `nil` for a client that is already approved.
    ///   - protocolVersions: The MCP revisions that the connection can carry.
    static func iMCP(
        gate: ConnectionApprovalGate? = nil,
        protocolVersions: [String] = MCP.Version.stateless + MCP.Version.handshake
    ) -> MCP.Server {
        MCP.Server(
            info: .init(
                name: Bundle.main.name ?? "iMCP",
                version: Bundle.main.serverVersion,
                title: ServerIdentity.title
            ),
            instructions: ServiceRegistry.instructions,
            capabilities: MCP.Server.Capabilities(
                completions: .init(),
                prompts: .init(listChanged: true),
                resources: .init(listChanged: true),
                tools: .init(listChanged: true)
            ),
            configuration: .init(protocolVersions: protocolVersions),
            admissionCheck: gate?.admissionCheck
        )
    }
}

// Manages a single MCP connection.
actor MCPConnectionManager {
    private let connectionID: UUID
    private let server: MCP.Server
    private let transport: SocketTransport
    private let parentManager: ServerNetworkManager
    private let approvalGate = ConnectionApprovalGate()
    private let toolCalls: ConnectionToolCalls
    private var isStopping = false

    /// How long a denied connection stays open for the error response to `initialize`.
    static let denialResponseTimeout: Duration = .seconds(1)

    /// Creates a manager for a socket whose client passed the code-signing check.
    /// The manager owns `descriptor` and closes it when it stops.
    init(connectionID: UUID, descriptor: Int32, parentManager: ServerNetworkManager) {
        self.connectionID = connectionID
        self.parentManager = parentManager
        let toolCalls = ConnectionToolCalls()
        self.toolCalls = toolCalls
        self.transport = SocketTransport(descriptor: descriptor, onEnd: { toolCalls.close() })

        // MCP server instance for this connection.
        // The person approves it on the client's first request, whichever revision it uses.
        self.server = MCP.Server.iMCP(gate: approvalGate)
    }

    /// Starts the server and asks `approvalHandler` to approve the client on its first request.
    /// The handler returns how iMCP admitted the connection, or `nil` to deny it.
    func start(approvalHandler: @escaping (MCP.Implementation) async -> ClientAdmission?) async throws {
        do {
            log.notice("Starting MCP server for connection: \(self.connectionID)")
            // Register handlers only after the user approves the connection.
            // The handlers get the client from the approval, not from anything said before it.
            let publicHost =
                await parentManager.preferredPublicHost()
                ?? DevBootstrap.cloudflareHostname
            await parentManager.serveSkills(on: server, gate: approvalGate)
            try await server.start(
                transport: IdentityTransport(
                    transport,
                    origin: ServerIdentity.origin(forHost: publicHost),
                    fallbackIconDataURI: ServerIdentity.bundledIconDataURI(),
                    gate: approvalGate
                ),
                gate: approvalGate,
                admit: { [weak self] clientInfo -> ToolCallClient? in
                    guard let self = self else { return nil }

                    log.info("Received the first request from client: \(clientInfo.name)")

                    // Request user approval for the connection.
                    let admission = await approvalHandler(clientInfo)
                    log.info(
                        "Approval result for connection \(self.connectionID): \(admission != nil ? "Approved" : "Denied")"
                    )

                    guard let admission else {
                        // The client passed the signature check,
                        // so it gets the error response to `initialize` and then end of file,
                        // which tells it that iMCP is running and didn't approve it.
                        await self.transport.disconnectAfterDenial()
                        let (parentManager, connectionID) = (self.parentManager, self.connectionID)
                        Task {
                            // Close the connection even if the response is never sent.
                            try? await Task.sleep(for: MCPConnectionManager.denialResponseTimeout)
                            await parentManager.removeConnection(connectionID)
                        }
                        return nil
                    }
                    return admission.toolCallClient(for: clientInfo)
                },
                registerHandlers: { [weak self] client in
                    await self?.registerHandlers(client: client)
                }
            )

            log.notice("MCP Server started successfully for connection: \(self.connectionID)")

            // The SDK ends the message loop when the client disconnects,
            // but leaves the socket open. Close it.
            Task { [weak self] in
                guard let self else { return }
                try? await self.server.waitUntilFinished()
                await self.parentManager.removeConnection(self.connectionID)
            }
        } catch {
            log.error("Failed to start MCP server: \(error.localizedDescription)")
            throw error
        }
    }

    private func registerHandlers(client: ToolCallClient) async {
        await parentManager.registerHandlers(
            for: server,
            connectionID: connectionID,
            client: client,
            gate: approvalGate,
            calls: toolCalls
        )
    }

    /// Tells the client that the tool list changed, if the connection is approved.
    func notifyToolListChanged() async {
        do {
            let sent = try await server.notify(ToolListChangedNotification.message(), ifApprovedBy: approvalGate)
            // The engines' prompts and resources follow the same settings as their tools.
            try await server.notify(PromptListChangedNotification.message(), ifApprovedBy: approvalGate)
            try await server.notify(ResourceListChangedNotification.message(), ifApprovedBy: approvalGate)
            if sent {
                log.info("Notified client that tool list changed for connection: \(self.connectionID)")
            }
        } catch {
            log.error("Failed to notify client of tool list change: \(error)")

            // Clean up if the socket is closed.
            if let mcpError = error as? MCPError, case .transportError = mcpError {
                log.debug("Connection appears to be closed")
                await parentManager.removeConnection(connectionID)
            }
        }
    }

    func stop() async {
        // App shutdown and message-loop completion can both stop this connection.
        guard !isStopping else { return }
        isStopping = true
        // The SDK doesn't cancel the handlers that run when the server stops.
        toolCalls.close()
        await server.stop()
        // The server disconnects only a transport that it started.
        await transport.disconnect()
    }
}

/// Listens for `imcp-server` connections on the app's Unix domain socket.
final class LocalSocketListener: @unchecked Sendable {
    let path: String
    private let source: DispatchSourceRead
    /// The socket file that this listener bound.
    let fileStatus: LocalSocket.PathStatus

    /// Binds the socket at `path` and calls `onConnection` with each accepted descriptor.
    ///
    /// - Throws: ``LocalSocket/Error/addressInUse(_:)`` if another copy of iMCP listens at `path`.
    init(path: String, onConnection: @escaping @Sendable (Int32) -> Void) throws {
        let descriptor = try LocalSocket.listen(at: path) { occupant in
            LocalSocket.isOtherServer(occupant, requirement: CodeRequirement.server)
        }
        let flags = fcntl(descriptor, F_GETFL)
        _ = fcntl(descriptor, F_SETFL, flags | O_NONBLOCK)

        self.path = path
        self.fileStatus = LocalSocket.status(at: path)

        let source = DispatchSource.makeReadSource(
            fileDescriptor: descriptor,
            queue: DispatchQueue(label: "me.mattt.iMCP.socket-listener")
        )
        source.setEventHandler {
            while true {
                do {
                    onConnection(try LocalSocket.accept(descriptor))
                } catch {
                    if (error as? LocalSocket.Error)?.code != EAGAIN {
                        log.error("Failed to accept a connection: \(String(describing: error), privacy: .public)")
                    }
                    break
                }
            }
        }
        source.setCancelHandler {
            close(descriptor)
        }
        self.source = source
        source.resume()

        log.info("Listening at \(path, privacy: .public)")
    }

    /// Whether the socket file that this listener bound is still at its path.
    var isAtPath: Bool {
        LocalSocket.status(at: path) == fileStatus
    }

    /// Stops listening and removes the socket file if no other listener replaced it.
    func cancel() {
        source.cancel()
        if isAtPath {
            unlink(path)
        }
        log.info("Stopped listening at \(self.path, privacy: .public)")
    }

    deinit {
        if !source.isCancelled {
            cancel()
        }
    }
}

actor ServerNetworkManager {
    private var isRunningState: Bool = false
    private var isEnabledState: Bool = true
    private var listener: LocalSocketListener?
    private var listenerRetryTask: Task<Void, Never>?
    /// The last reason that listening failed, so that each reason is reported once.
    private var listenerFailure: String?
    private var connections: [UUID: MCPConnectionManager] = [:]
    private var connectionTasks: [UUID: Task<Void, Never>] = [:]
    /// Timers that close connections that aren't approved in time, keyed by connection.
    /// The handshake gets ``setupTimeout``.
    /// While the person decides on the approval dialog,
    /// the connection gets ``approvalTimeout`` instead,
    /// so deliberation doesn't count as a stalled handshake (#193)
    /// but an unanswered dialog doesn't hold the connection open forever.
    private var setupTimeoutTasks: [UUID: Task<Void, Never>] = [:]
    /// Connections that are accepted but not yet approved.
    private var unapprovedConnections: Set<UUID> = []
    /// Connections that wait for the approval handler.
    private var awaitingApproval: Set<UUID> = []
    private var removedConnections: Set<UUID> = []

    /// How long a connection has to send its hello and initialize request.
    static let setupTimeout: Duration = .seconds(10)
    /// How long a connection can wait for the person to decide.
    /// The approval dialog expires first; this is a backstop.
    static let approvalTimeout: Duration = ApprovalPolicy.default.expiry + .seconds(5)

    /// Decides whether to approve a connection,
    /// given the client's reported info, the credential it presented, if any,
    /// its pairing offer, if any, what iMCP verified about its code signature,
    /// and the app that started it, for the dialog's icon.
    /// The handler returns how iMCP admitted the connection, or `nil` to deny it.
    /// The last argument is whether the app can ask the person.
    typealias ConnectionApprovalHandler =
        @Sendable (UUID, MCP.Implementation, String?, PairingOffer?, ClientVerification, URL?, Bool) async ->
        ClientAdmission?
    private var connectionApprovalHandler: ConnectionApprovalHandler?

    /// Asks the person to approve the command-line client for a connection that sent a login.
    /// The second argument sends the code to `imcp`, the third is whether the login asks for access that only reads,
    /// and the fourth tells whether `imcp` still waits for the answer.
    typealias LoginHandler =
        @Sendable (
            UUID,
            _ sendCode: @escaping @Sendable (LoginCode) -> Bool,
            _ isReadOnly: Bool,
            _ isPeerWaiting: @escaping @Sendable () -> Bool
        ) async -> CommandLineClient.LoginOutcome
    private var loginHandler: LoginHandler?

    /// Removes earlier logins after `imcp` saved the credential of a new one.
    typealias CompleteLoginHandler = @Sendable (String) async -> LocalSocketReply
    private var completeLoginHandler: CompleteLoginHandler?
    /// The connection whose login is open. There is one at a time.
    private var loginConnection: UUID?

    /// Removes the record for the credential that a logout presented.
    typealias LogoutHandler = @Sendable (String?) async -> LocalSocketReply
    private var logoutHandler: LogoutHandler?

    /// Called when a connection closes,
    /// so that its approval dialog and its record of the credential it used are released.
    typealias ConnectionClosedHandler = @Sendable (UUID) async -> Void
    private var connectionClosedHandler: ConnectionClosedHandler?

    /// Called when a local connection invokes a tool, to update the client's last-used time.
    typealias ConnectionUsedHandler = @Sendable (UUID) async -> Void
    private var connectionUsedHandler: ConnectionUsedHandler?

    /// What to tell a remote client about the Mac that answered, given whether the call made a change
    /// and whether it failed.
    private var answerNote: (@Sendable (Bool, Bool) async -> String?)?

    private let services = ServiceRegistry.services
    /// Static services build their tools once per `(serviceID, writesEnabled)` state (Notes & Reminders bake
    /// writesEnabled into their tool schemas and closures); dynamic services (such as Terminal) are read fresh.
    private struct StaticToolCacheKey: Hashable {
        let serviceID: String
        let writesEnabled: Bool
    }
    private var cachedStaticServiceTools: [StaticToolCacheKey: [Tool]] = [:]
    private var cachedStaticToolsByName:
        (writesStates: [String: Bool], byName: [String: [(service: any Service, tool: Tool)]])?
    private var serviceBindings: [String: Binding<Bool>] = [:]
    private var disabledTools = DisabledTools()
    private var disabledToolsLastGeneration = -1

    private var remoteAccessIfStarted: RemoteAccessServer?
    /// The primary public host if remote access has started, without eagerly creating the server.
    func preferredPublicHost() async -> String? {
        await remoteAccessIfStarted?.preferredPublicHost
    }

    func outdatedToolLists() async -> Set<UUID> {
        await remoteAccessIfStarted?.outdatedToolLists() ?? []
    }

    /// The HTTP server for clients on other devices, created when first needed.
    var remoteAccess: RemoteAccessServer {
        if let remoteAccessIfStarted { return remoteAccessIfStarted }
        let server = RemoteAccessServer(tokenStore: .shared, networkManager: self)
        remoteAccessIfStarted = server
        return server
    }

    /// The server for a paired phone that dialed in as an MCP client to run its Siri tool calls.
    ///
    /// The phone's pairing admits the connection, so it doesn't ask the user.
    /// The phone gets tools that read; with "Siri can make changes" on for the device,
    /// it also gets tools that change things, and each change needs the confirmation the
    /// phone signs after Siri asks. iMCP's settings still decide which tools exist.
    func siriToolServer(device: MobileDevice) async -> MCP.Server {
        let server = MCP.Server(
            name: Bundle.main.name ?? "iMCP",
            version: Bundle.main.serverVersion,
            instructions: """
                These are the tools on the user's Mac, served live. \
                When the user asks which tools the Mac has or what it can do, answer from this list, not from any other list of actions. \
                Only the services the user turns on in iMCP have tools.
                """,
            capabilities: .init(tools: .init(listChanged: true))
        )
        let gate = ConnectionApprovalGate()
        try? await gate.approve { true }
        await registerHandlers(
            for: server,
            connectionID: UUID(),
            client: ToolCallClient(name: "Siri on \(device.name)", isVerified: false, isPairedPhone: true),
            gate: gate,
            isRemote: true,
            confirmWrite: { tool, arguments, meta in
                await SiriWrites.verify(
                    tool: tool.name,
                    arguments: arguments,
                    meta: meta,
                    device: device.id,
                    key: await MobileService.shared.pairingKey(for: device.id)
                )
            },
            isToolAllowed: { tool in
                SiriToolPolicy.allows(tool, writes: SiriWrites.isAllowed(for: device.id))
            },
            notAllowedMessage: { tool in
                SiriWrites.isAllowed(for: device.id)
                    ? "Siri on this iPhone can't run \(tool)."
                    : "Siri on this iPhone only reads from the Mac, so it can't run \(tool). "
                        + "To let Siri make changes, turn on \"Siri can make changes\" for this iPhone in iMCP+'s iPhone & iPad settings on the Mac."
            }
        )
        return server
    }

    func localSiriToolServer(confirmed: Bool) async -> MCP.Server {
        let server = MCP.Server(
            name: Bundle.main.name ?? "iMCP",
            version: Bundle.main.serverVersion,
            instructions: """
                These are the tools on this Mac, served live by iMCP+. \
                Only the services turned on in iMCP+ have tools.
                """,
            capabilities: .init(tools: .init(listChanged: true))
        )
        let gate = ConnectionApprovalGate()
        try? await gate.approve { true }
        await registerHandlers(
            for: server,
            connectionID: UUID(),
            client: ToolCallClient(name: "Siri on this Mac", isVerified: true, isPairedPhone: false),
            gate: gate,
            isRemote: false,
            confirmWrite: { _, _, _ in confirmed },
            isToolAllowed: { tool in
                SiriToolPolicy.allows(tool, writes: true)
            },
            notAllowedMessage: { tool in
                "Siri on this Mac can't run \(tool)."
            }
        )
        return server
    }

    func setConnectionClosedHandler(_ handler: @escaping ConnectionClosedHandler) {
        self.connectionClosedHandler = handler
    }

    func setConnectionUsedHandler(_ handler: @escaping ConnectionUsedHandler) {
        self.connectionUsedHandler = handler
    }

    func setAnswerNote(_ note: @escaping @Sendable (Bool, Bool) async -> String?) {
        answerNote = note
    }

    func setCommandLineClientHandlers(
        login: @escaping LoginHandler,
        completeLogin: @escaping CompleteLoginHandler,
        logout: @escaping LogoutHandler
    ) {
        loginHandler = login
        completeLoginHandler = completeLogin
        logoutHandler = logout
    }

    func setConnectionApprovalHandler(_ handler: @escaping ConnectionApprovalHandler) {
        log.debug("Setting connection approval handler")
        self.connectionApprovalHandler = handler
    }

    func start() async {
        log.info("Starting network manager")
        isRunningState = true

        // Keep trying while another copy of iMCP holds the socket,
        // and listen again if the socket file is removed or replaced.
        listenerRetryTask?.cancel()
        listenerRetryTask = Task {
            while !Task.isCancelled, self.isRunningState {
                self.checkListener()
                try? await Task.sleep(for: .seconds(10))
            }
        }
    }

    /// Listens if the app doesn't, or if its socket file is no longer at its path.
    ///
    /// Clients connect by path, so a listener whose file was removed or replaced
    /// gets no connections. Listening again replaces a file that another process put there,
    /// unless a copy of iMCP listens on it.
    private func checkListener() {
        if let listener {
            guard !listener.isAtPath else { return }
            log.notice(
                "The socket file at \(listener.path, privacy: .public) was removed or replaced. Listening again."
            )
            listener.cancel()
            self.listener = nil
        }
        startListening()
    }

    private func startListening() {
        let path = LocalSocket.serverPath(isSandboxed: LocalSocket.isSandboxed)
        do {
            listener = try LocalSocketListener(path: path) { [weak self] descriptor in
                guard let self else {
                    close(descriptor)
                    return
                }
                Task {
                    await self.handleNewConnection(descriptor)
                }
            }
            listenerFailure = nil
        } catch {
            // Report each reason once, not on every retry.
            let failure = String(describing: error)
            guard failure != listenerFailure else { return }
            listenerFailure = failure
            if case .notASocket = error as? LocalSocket.Error {
                log.fault(
                    "Clients can't connect: a file that isn't a socket is at \(path, privacy: .public). iMCP+ listens there again after the file is removed."
                )
            } else {
                log.error("Failed to listen at \(path, privacy: .public): \(failure, privacy: .public)")
            }
        }
    }

    func stop() async {
        log.info("Stopping network manager")
        isRunningState = false

        for (id, connectionManager) in connections {
            log.debug("Stopping connection: \(id)")
            await connectionManager.stop()
            connectionTasks[id]?.cancel()
        }

        for id in awaitingApproval.union(connections.keys) {
            await connectionClosedHandler?(id)
        }
        for task in setupTimeoutTasks.values {
            task.cancel()
        }

        connections.removeAll()
        connectionTasks.removeAll()
        setupTimeoutTasks.removeAll()
        unapprovedConnections.removeAll()
        awaitingApproval.removeAll()
        removedConnections.removeAll()

        listenerRetryTask?.cancel()
        listenerRetryTask = nil
        listener?.cancel()
        listener = nil
        listenerFailure = nil

        await remoteAccessIfStarted?.stop()
    }

    func removeConnection(_ id: UUID) async {
        // Guard against redundant removal — calling stop() on an already-stopped
        // connection can trigger a double-resume in the SDK's transport continuation.
        guard !removedConnections.contains(id) else {
            log.debug("Connection \(id) already removed, skipping")
            return
        }
        let connectionManager = connections.removeValue(forKey: id)
        let task = connectionTasks.removeValue(forKey: id)
        let hadUnapproved = unapprovedConnections.remove(id) != nil
        let hadAwaiting = awaitingApproval.remove(id) != nil
        let hadTimeout = setupTimeoutTasks.removeValue(forKey: id)
        guard connectionManager != nil || task != nil || hadUnapproved || hadAwaiting || hadTimeout != nil else {
            return
        }
        removedConnections.insert(id)
        defer { removedConnections.remove(id) }

        log.debug("Removing connection: \(id)")

        hadTimeout?.cancel()
        if let connectionManager {
            await connectionManager.stop()
        }
        task?.cancel()

        // Release the connection's approval dialog, if no other connection waits on it,
        // and its place in the record of credential sessions.
        await connectionClosedHandler?(id)
    }

    // Handle new incoming connections.
    private func handleNewConnection(_ descriptor: Int32) async {
        let connectionID = UUID()
        log.info("Handling new connection: \(connectionID)")

        switch ConnectionAdmission.decide(isEnabled: isEnabledState, unapprovedCount: unapprovedConnections.count) {
        case .accept:
            unapprovedConnections.insert(connectionID)
        case .reject(.disabled):
            log.notice("Rejected connection \(connectionID): iMCP is disabled")
            close(descriptor)
            return
        case .reject(.tooManyUnapproved):
            log.notice("Rejected connection \(connectionID): too many connections are waiting for approval")
            close(descriptor)
            return
        }

        // Check the client's code signature before reading anything from it.
        let hello: LocalSocketHello
        let verification: ClientVerification
        let clientApplicationURL: URL?
        do {
            (hello, verification, clientApplicationURL) = try await Self.admit(descriptor)
        } catch {
            log.error(
                "Rejected connection \(connectionID): \(String(describing: error), privacy: .public)"
            )
            unapprovedConnections.remove(connectionID)
            close(descriptor)
            return
        }
        log.debug(
            "Connection \(connectionID) sent hello version \(hello.version), credential: \(hello.credential != nil), pairing: \(hello.pairing != nil)"
        )
        Self.logVerification(verification, hello: hello, connectionID: connectionID)

        // The server can stop while the hello is read.
        guard isRunningState else {
            unapprovedConnections.remove(connectionID)
            close(descriptor)
            return
        }

        // A login or a logout gets lines of its own in answer, and no MCP session.
        let prompts: Bool
        switch hello.purpose {
        case .session(let sessionPrompts):
            prompts = sessionPrompts
        case .login(showsCode: true):
            await login(connectionID, isReadOnly: hello.readOnly == true, descriptor: descriptor)
            return
        case .login(showsCode: false):
            // The end of the connection makes such an `imcp` say to check that iMCP is up to date.
            // It would misread a line that it doesn't know.
            log.error("Rejected connection \(connectionID): its login can't show a code")
            unapprovedConnections.remove(connectionID)
            close(descriptor)
            return
        case .logout:
            let reply = await logoutHandler?(hello.credential) ?? LocalSocketReply(error: LocalSocketReply.failed)
            _ = await Self.finish(descriptor, with: reply)
            unapprovedConnections.remove(connectionID)
            return
        case nil:
            log.error("Rejected connection \(connectionID): its hello asks for both a login and a logout")
            unapprovedConnections.remove(connectionID)
            close(descriptor)
            return
        }

        let connectionManager = MCPConnectionManager(
            connectionID: connectionID,
            descriptor: descriptor,
            parentManager: self
        )

        connections[connectionID] = connectionManager

        // Drive the MCP handshake and approval flow.
        // `start` returns once the server's message loop runs;
        // the approval handler runs later, when the initialize request arrives.
        let task = Task {
            defer {
                self.connectionTasks.removeValue(forKey: connectionID)
            }

            do {
                guard let approvalHandler = self.connectionApprovalHandler else {
                    log.error("No connection approval handler set, rejecting connection")
                    await removeConnection(connectionID)
                    return
                }

                try await connectionManager.start { clientInfo in
                    await self.awaitApproval(for: connectionID) {
                        await approvalHandler(
                            connectionID,
                            clientInfo,
                            hello.credential,
                            hello.pairing,
                            verification,
                            clientApplicationURL,
                            prompts
                        )
                    }
                }

                log.notice("Connection \(connectionID) started")
            } catch {
                log.error("Failed to establish connection \(connectionID): \(error)")
                await removeConnection(connectionID)
            }
        }

        connectionTasks[connectionID] = task

        // Time out stalled setups to avoid orphaned connections.
        scheduleSetupTimeout(for: connectionID, after: Self.setupTimeout)
    }

    /// Whether a client's connection is still open.
    func isConnected(_ id: UUID) -> Bool { connections[id] != nil }

    /// Runs a login on a connection and closes it.
    ///
    /// The new credential counts only when `imcp` says that it saved it.
    /// Until then the earlier login stays, and after a failure the new record is removed.
    private func login(_ connectionID: UUID, isReadOnly: Bool, descriptor: Int32) async {
        let outcome = await loginOutcome(connectionID, isReadOnly: isReadOnly, descriptor: descriptor)
        guard case .approved(let credential) = outcome else {
            log.notice("Login on connection \(connectionID) ended: \(outcome.reply.error ?? "", privacy: .public)")
            unapprovedConnections.remove(connectionID)
            _ = await Self.finish(descriptor, with: outcome.reply)
            return
        }

        let isSaved = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(
                    returning: CommandLineClient.deliver(credential, isReadOnly: isReadOnly, to: descriptor)
                )
            }
        }
        loginConnection = nil
        unapprovedConnections.remove(connectionID)
        log.notice("Login on connection \(connectionID) approved, saved: \(isSaved)")
        guard isSaved else {
            _ = await logoutHandler?(credential)
            close(descriptor)
            return
        }
        let reply = await completeLoginHandler?(credential) ?? LocalSocketReply(error: LocalSocketReply.failed)
        _ = await Self.finish(descriptor, with: reply)
    }

    /// Asks the person about a login. After an approval, ``loginConnection`` stays set.
    private func loginOutcome(
        _ connectionID: UUID,
        isReadOnly: Bool,
        descriptor: Int32
    ) async -> CommandLineClient.LoginOutcome {
        // iMCP can be turned off while the hello is read.
        guard isEnabledState, let loginHandler else { return .disabled }
        guard loginConnection == nil else { return .busy }
        loginConnection = connectionID

        // Close the dialog if `imcp` quits, or if the server stops.
        awaitingApproval.insert(connectionID)
        let closedHandler = connectionClosedHandler
        let monitor = SocketPeerMonitor(descriptor: descriptor) {
            Task { await closedHandler?(connectionID) }
        }
        var outcome = await loginHandler(
            connectionID,
            { LocalSocketReply(code: $0.digits).write(to: descriptor) },
            isReadOnly,
            { LocalSocket.isPeerWaiting(on: descriptor) }
        )
        await monitor.stop()
        awaitingApproval.remove(connectionID)

        // The person can turn iMCP off while the dialog is open.
        if !isEnabledState || !isRunningState {
            if case .approved(let credential) = outcome {
                _ = await logoutHandler?(credential)
            }
            outcome = .disabled
        }
        if case .approved = outcome { return outcome }
        loginConnection = nil
        return outcome
    }

    /// Writes `reply` to a connection that asked for a login or a logout, and closes it.
    ///
    /// - Returns: Whether the whole reply was written.
    private nonisolated static func finish(_ descriptor: Int32, with reply: LocalSocketReply) async -> Bool {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let isDelivered = reply.write(to: descriptor)
                close(descriptor)
                continuation.resume(returning: isDelivered)
            }
        }
    }

    /// Runs the approval handler for a connection under the approval timeout.
    /// Returns how iMCP admitted the connection, or `nil` if it's denied.
    private func awaitApproval(
        for connectionID: UUID,
        _ handler: () async -> ClientAdmission?
    ) async -> ClientAdmission? {
        guard isConnected(connectionID) else { return nil }
        guard isEnabledState else {
            log.notice("Denied connection \(connectionID): iMCP is disabled")
            return nil
        }

        // From here the wait is on a person, not the client.
        scheduleSetupTimeout(for: connectionID, after: Self.approvalTimeout)
        awaitingApproval.insert(connectionID)
        let admission = await handler()
        awaitingApproval.remove(connectionID)

        guard let admission, isConnected(connectionID) else { return nil }
        cancelSetupTimeout(for: connectionID)
        unapprovedConnections.remove(connectionID)
        log.notice("Connection \(connectionID) approved")
        return admission
    }

    /// Checks that `imcp-server` is on the other end of `descriptor`, reads its hello,
    /// and checks the evidence in the hello about the client that started `imcp-server`.
    ///
    /// The checks block, so they run off the actor.
    /// The evidence is checked on every connection, not only at approval.
    private nonisolated static func admit(
        _ descriptor: Int32
    ) async throws -> (hello: LocalSocketHello, verification: ClientVerification, clientApplicationURL: URL?) {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(
                    with: Result {
                        let token = try LocalSocket.peerAuditToken(of: descriptor)
                        try CodeRequirement.check(
                            auditToken: token,
                            against: CodeRequirement.client,
                            usesDynamicCode: true
                        )
                        let line = try LocalSocket.readLine(
                            from: descriptor,
                            maximumLength: LocalSocketHello.maximumLength,
                            timeout: .seconds(5)
                        )
                        let hello = try LocalSocketHello.decode(line)
                        // `imcp-server` passed the signature check, so the app trusts its report.
                        // The app checks the process tree itself,
                        // and the tokens through the signature service outside App Sandbox.
                        let serverProcessID = LocalSocket.processID(of: token)
                        let verification = ClientVerification.verify(
                            hello.evidence,
                            serverProcessID: serverProcessID,
                            using: SignatureServiceVerifier()
                        )
                        return (hello, verification, clientApplication(serverProcessID: serverProcessID))
                    }
                )
            }
        }
    }

    /// Fork-only: the nearest running app above `imcp-server` in the process tree, such as Claude
    /// or the terminal that runs Claude Code, for the approval dialog's icon.
    ///
    /// The app reads the parents itself, so a client can't choose the icon by what it reports.
    private nonisolated static func clientApplication(serverProcessID: pid_t) -> URL? {
        var pid = serverProcessID
        for _ in 0 ..< 8 {
            guard let parent = ProcessInspection.parentProcessID(of: pid), parent > 1 else { return nil }
            // `NSRunningApplication` is safe to use off the main thread.
            if let app = NSRunningApplication(processIdentifier: parent), app.activationPolicy != .prohibited,
                let url = app.bundleURL
            {
                return url
            }
            pid = parent
        }
        return nil
    }

    /// Logs the signing facts of a connection's client, without paths, arguments, or environment.
    ///
    /// A client that isn't verified gets the approval dialog for an unverified app,
    /// so the log names the failed check at a level that `log show` includes by default.
    private nonisolated static func logVerification(
        _ verification: ClientVerification,
        hello: LocalSocketHello,
        connectionID: UUID
    ) {
        let description = verification.logDescription(
            evidence: hello.evidence,
            unidentifiedReason: hello.unidentifiedReason
        )
        if verification.verifiedClient != nil {
            log.info("Connection \(connectionID) \(description, privacy: .public)")
        } else {
            log.notice("Connection \(connectionID) \(description, privacy: .public)")
        }
    }

    /// Closes the connection after `timeout` unless it's approved by then.
    /// Any previous timer for it is replaced.
    private func scheduleSetupTimeout(for connectionID: UUID, after timeout: Duration) {
        setupTimeoutTasks[connectionID]?.cancel()
        setupTimeoutTasks[connectionID] = Task {
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled else { return }
            self.setupTimeoutTasks.removeValue(forKey: connectionID)

            if self.unapprovedConnections.contains(connectionID) {
                log.warning("Connection \(connectionID) wasn't approved in time, closing it")
                await removeConnection(connectionID)
            }
        }
    }

    private func cancelSetupTimeout(for connectionID: UUID) {
        setupTimeoutTasks.removeValue(forKey: connectionID)?.cancel()
    }

    /// Serves the skills about the tools that the client is offered. Call it before `server` starts.
    /// `gate` and `isToolAllowed` are as in ``registerHandlers(for:connectionID:client:gate:clientNameProvider:isRemote:confirmWrite:isToolAllowed:notAllowedMessage:)``.
    func serveSkills(
        on server: MCP.Server,
        gate: ConnectionApprovalGate,
        isToolAllowed: (@Sendable (Tool) async -> Bool)? = nil
    ) async {
        await server.serveSkills(
            from: ServerSkillCatalog(skills: ServerSkills.bundled, gate: gate) { [weak self] in
                await self?.offeredNativeToolNames(isToolAllowed: isToolAllowed) ?? []
            }
        )
    }

    /// Registers the handlers for an approved connection.
    /// Each handler checks `gate` again,
    /// so that no request reaches a tool before approval.
    /// `isToolAllowed` narrows the tools that iMCP's settings allow,
    /// such as for a remote client's access token.
    /// `isRemote` marks a client connected from another device, which can't name files on this Mac.
    func registerHandlers(
        for server: MCP.Server,
        connectionID: UUID,
        client: ToolCallClient,
        gate: ConnectionApprovalGate,
        calls: ConnectionToolCalls? = nil,
        clientNameProvider: (@Sendable () -> String)? = nil,
        isRemote: Bool = false,
        confirmWrite: (@Sendable (Tool, [String: Value], Metadata?) async -> Bool)? = nil,
        isToolAllowed: (@Sendable (Tool) async -> Bool)? = nil,
        notAllowedMessage: (@Sendable (String) -> String)? = nil
    ) async {
        let clientLabel = client.logLabel
        let clientName = client.privateLogName
        let loggableToolNames = LoggableToolNames(services: services)
        let originalIsToolAllowed = isToolAllowed
        let isToolAllowed: (@Sendable (Tool) async -> Bool)? =
            client.isReadOnly
            ? { @Sendable tool in
                guard !tool.isWrite else { return false }
                if let originalIsToolAllowed { return await originalIsToolAllowed(tool) }
                return true
            }
            : originalIsToolAllowed

        // The engines' prompts, resources, and completions go to a client
        // only while it may call the engine's tools, under the same settings and token permissions.
        // Reminders, Notes, and Mail prompts, resources, and completions follow each client's offered native tools.
        await server.setApprovedHandler(for: ListPrompts.self, gate: gate) { [weak self] _, _ in
            log.debug("Handling ListPrompts request for \(connectionID)")
            let availableNative = await self?.offeredNativeToolNames(isToolAllowed: isToolAllowed) ?? []
            var prompts: [Prompt] = []
            for offer in RemindersOffers.prompts where offer.needs.allSatisfy({ availableNative.contains($0) }) {
                prompts.append(offer.prompt)
            }
            for offer in NotesOffers.prompts where offer.needs.allSatisfy({ availableNative.contains($0) }) {
                prompts.append(offer.prompt)
            }
            for offer in MailOffers.prompts where offer.needs.allSatisfy({ availableNative.contains($0) }) {
                prompts.append(offer.prompt)
            }
            return ListPrompts.Result(prompts: prompts)
        }

        await server.setApprovedHandler(for: GetPrompt.self, gate: gate) { [weak self] params, _ in
            log.notice("Prompt request from \(connectionID): \(params.name)")
            if let needs = RemindersOffers.promptNeeds(params.name) {
                guard await self?.offeredNativeAllowed(needs, isToolAllowed: isToolAllowed) ?? false,
                    let result = RemindersOffers.promptResult(
                        name: params.name,
                        arguments: params.arguments ?? [:]
                    )
                else { throw MCPError.invalidParams("Prompt not found: \(params.name)") }
                return result
            }
            if let needs = NotesOffers.promptNeeds(params.name) {
                guard await self?.offeredNativeAllowed(needs, isToolAllowed: isToolAllowed) ?? false,
                    let result = NotesOffers.promptResult(
                        name: params.name,
                        arguments: params.arguments ?? [:]
                    )
                else { throw MCPError.invalidParams("Prompt not found: \(params.name)") }
                return result
            }
            if let needs = MailOffers.promptNeeds(params.name) {
                guard await self?.offeredNativeAllowed(needs, isToolAllowed: isToolAllowed) ?? false,
                    let result = MailOffers.promptResult(
                        name: params.name,
                        arguments: params.arguments ?? [:]
                    )
                else { throw MCPError.invalidParams("Prompt not found: \(params.name)") }
                return result
            }
            throw MCPError.invalidParams("Prompt not found: \(params.name)")
        }

        await server.setApprovedHandler(for: ListResources.self, gate: gate) { [weak self] _, _ in
            log.debug("Handling ListResources request for \(connectionID)")
            let availableNative = await self?.offeredNativeToolNames(isToolAllowed: isToolAllowed) ?? []
            // iMCP's own widgets hold no data of the person's, so every client may read them.
            var resources = AppWidget.allCases.filter { $0.html != nil }.map(\.resource)
            for offer in NotesOffers.resources where availableNative.contains(offer.needs) {
                resources.append(offer.resource)
            }
            for offer in MailOffers.resources where availableNative.contains(offer.needs) {
                resources.append(offer.resource)
            }
            return ListResources.Result(resources: resources)
        }

        await server.setApprovedHandler(for: ListResourceTemplates.self, gate: gate) { [weak self] _, _ in
            log.debug("Handling ListResourceTemplates request for \(connectionID)")
            let availableNative = await self?.offeredNativeToolNames(isToolAllowed: isToolAllowed) ?? []
            var templates: [Resource.Template] = []
            for offer in RemindersOffers.resourceTemplates where availableNative.contains(offer.needs) {
                templates.append(offer.template)
            }
            for offer in NotesOffers.resourceTemplates where availableNative.contains(offer.needs) {
                templates.append(offer.template)
            }
            for offer in MailOffers.resourceTemplates where availableNative.contains(offer.needs) {
                templates.append(offer.template)
            }
            return ListResourceTemplates.Result(templates: templates)
        }

        await server.setApprovedHandler(for: ReadResource.self, gate: gate) { [weak self] params, _ in
            log.notice("Resource request from \(connectionID): \(params.uri, privacy: .private)")
            if let widget = AppWidget(uri: params.uri), let contents = widget.contents(for: params.uri) {
                return contents
            }
            if let kind = RemindersOffers.resourceKind(for: params.uri) {
                return try await self?.nativeRemindersResource(
                    kind,
                    uri: params.uri,
                    isToolAllowed: isToolAllowed
                ) ?? ReadResource.Result(contents: [])
            }
            if let kind = NotesOffers.resourceKind(for: params.uri) {
                return try await self?.nativeToolResource(
                    toolName: kind.requiredTool,
                    arguments: kind.toolArguments,
                    uri: params.uri,
                    isToolAllowed: isToolAllowed
                ) ?? ReadResource.Result(contents: [])
            }
            if let kind = MailOffers.resourceKind(for: params.uri) {
                return try await self?.nativeToolResource(
                    toolName: kind.requiredTool,
                    arguments: kind.toolArguments,
                    uri: params.uri,
                    isToolAllowed: isToolAllowed
                ) ?? ReadResource.Result(contents: [])
            }
            throw MCPError.invalidParams("Resource not found: \(params.uri)")
        }

        await server.setApprovedHandler(for: Complete.self, gate: gate) { [weak self] params, _ in
            let toolNames = NotesOffers.completionTools(for: params.reference, argumentName: params.argument.name)
            if !toolNames.isEmpty {
                return await self?.nativeNotesCompletion(
                    toolNames: toolNames,
                    argumentName: params.argument.name,
                    prefix: params.argument.value,
                    isToolAllowed: isToolAllowed
                ) ?? Complete.Result(completion: .init(values: []))
            }
            return Complete.Result(completion: .init(values: []))
        }

        await server.setApprovedHandler(for: ListTools.self, gate: gate) { [weak self] _, _ in
            guard let self = self else {
                return ListTools.Result(tools: [])
            }

            log.debug("Handling ListTools request for \(connectionID)")

            let offered = await self.offeredTools { tool in
                if client.isReadOnly, tool.isWrite { return false }
                if let isToolAllowed { return await isToolAllowed(tool) }
                return true
            }
            let tools = try offered.map { try AppWidget.listing(of: $0) }

            log.info("Returning \(tools.count) available tools for \(connectionID)")
            // A phone that dialed in as a client asked for the live list to show its person. The hint
            // travels with the list itself, which is where Siri reads it, not only in initialize.
            let isPhoneClient = client.isPairedPhone
            return ListTools.Result(
                tools: tools,
                meta: isPhoneClient
                    ? Metadata(fields: [
                        "imcp.note": .string(
                            "This is the live list of tools on the user's Mac. When the person asks which tools the Mac has, or what it can do, answer from this list and its count, never from any other list of actions."
                        )
                    ])
                    : nil
            )
        }

        await server.setApprovedHandler(for: CallTool.self, gate: gate) { [weak self] params, _ in
            let run: @Sendable () async throws -> CallTool.Result = { [weak self] in
                guard let self = self else {
                    return CallTool.Result(
                        content: [.text("Server unavailable")],
                        isError: true
                    )
                }

                // The handler needs the main actor, which an open alert can hold for as long as it's on screen,
                // so the call doesn't wait for it.
                if !isRemote, let connectionUsedHandler = await self.connectionUsedHandler {
                    Task { await connectionUsedHandler(connectionID) }
                }

                let start = ContinuousClock.now
                let resolvedClient = clientNameProvider?() ?? client.name ?? "Unknown client"
                let matches = await self.matchingTools(named: params.name)
                let matchedService = matches.first?.service
                let matchedTool = matches.first?.tool
                // What the call is classified, confirmed and run with: the arguments as the tool's schema reads them.
                let callArguments =
                    matchedTool?.decodingJSONText(in: params.arguments ?? [:]) ?? params.arguments ?? [:]
                let defaultServiceName = matchedService.map(Self.serviceDisplayName) ?? "Unknown"
                // A Siri call the arguments make a read (a dry run, a workspace preview) is a read
                // even though the tool can change things, so it needs no Siri-writes allowance and
                // no signed confirmation: the client's policy is asked about it as a reader.
                let effectiveIsWrite =
                    matchedTool.map { workspaceCallIsWrite($0, arguments: callArguments) } ?? false
                // What Activity records and a card shows as a change.
                let changed = matchedTool.map { callMakesChange($0, arguments: callArguments) } ?? false
                let effectiveAllowed: (@Sendable (Tool) async -> Bool)?
                if confirmWrite != nil, !effectiveIsWrite, let allowed = isToolAllowed {
                    effectiveAllowed = { tool in
                        if await allowed(tool) { return true }
                        return await allowed(ToolCallApproval.reading(tool))
                    }
                } else {
                    effectiveAllowed = isToolAllowed
                }

                func record(
                    _ outcome: MobileActivityEvent.Outcome,
                    serviceName: String = defaultServiceName,
                    detail: String? = nil
                ) async {
                    let ms = max(0, start.duration(to: .now).loggedMilliseconds)
                    let event = MobileActivityEvent(
                        timestamp: Date(),
                        clientName: resolvedClient,
                        serviceName: serviceName,
                        toolName: params.name,
                        toolTitle: matchedTool?.annotations.title,
                        isWrite: changed,
                        outcome: outcome,
                        detail: detail,
                        durationMs: ms
                    )
                    await MobileService.shared.recordActivity(event)
                }

                let toolName = loggableToolNames.label(for: params.name)
                log.notice(
                    "Tool call received from \(connectionID), client \(clientLabel, privacy: .public) \(clientName, privacy: .private(mask: .hash)): \(toolName, privacy: .public)"
                )
                // People read the title; a model may also need the name to call or turn on.
                let toolTitle = matchedTool?.annotations.title
                let toolLabel = toolTitle.map { "\"\($0)\" (\(params.name))" } ?? params.name

                guard RunningCalls.shared.begin() else {
                    log.notice("Tool call rejected: iMCP is quitting")
                    await record(.denied, detail: "iMCP+ is quitting")
                    return CallTool.Result(
                        content: [.text(RunningCalls.refusal)],
                        isError: true
                    )
                }
                defer { RunningCalls.shared.end() }

                guard await self.isEnabledState else {
                    log.notice(
                        "Tool call rejected: \(toolName, privacy: .public) for client \(clientLabel, privacy: .public) \(clientName, privacy: .private(mask: .hash)), iMCP is disabled"
                    )
                    await record(.denied, detail: "iMCP+ is disabled")
                    return CallTool.Result(
                        refusal: .disabled,
                        text: "iMCP+ is currently disabled. Please enable it to use tools."
                    )
                }

                if let refusal = EngineCatalog.shared.retirementRefusal(for: params.name) {
                    log.notice("Tool call rejected: \(params.name) is retired")
                    await record(.denied, detail: "Retired tool")
                    return CallTool.Result(
                        content: [.text(refusal)],
                        isError: true
                    )
                }

                if await self.disabledTools.contains(params.name) {
                    log.notice(
                        "Tool call rejected: \(toolName, privacy: .public) for client \(clientLabel, privacy: .public) \(clientName, privacy: .private(mask: .hash)), the tool is disabled"
                    )
                    await record(.denied, detail: "Tool disabled in settings")
                    return CallTool.Result(
                        refusal: .toolDisabled,
                        text: "\(toolLabel) is turned off in iMCP+ settings."
                    )
                }

                if isRemote,
                    let refusal = EngineCatalog.shared.remoteRefusal(of: callArguments, tool: params.name)
                {
                    log.notice("Tool call rejected: \(params.name) is local only")
                    await record(.denied, detail: "Local-only tool from a remote client")
                    return CallTool.Result(
                        content: [.text(refusal)],
                        isError: true
                    )
                }

                if client.isReadOnly,
                    let tool = matchedTool,
                    let refusal = CommandLineClient.refusal(of: tool, for: client)
                {
                    log.notice(
                        "Tool call rejected: \(toolName, privacy: .public) for client \(clientLabel, privacy: .public) \(clientName, privacy: .private(mask: .hash)), the client only reads"
                    )
                    await record(.denied, detail: "Read-only client")
                    return refusal
                }

                if let effectiveAllowed {
                    guard let matchedTool, await effectiveAllowed(matchedTool) else {
                        log.notice("Tool call rejected: \(params.name) isn't allowed for this client")
                        await record(
                            .denied,
                            detail: notAllowedMessage == nil
                                ? "Not allowed by access token" : "Not allowed for this client"
                        )
                        return CallTool.Result(
                            content: [
                                .text(
                                    notAllowedMessage?(toolTitle ?? params.name)
                                        ?? "The iMCP+ access token for this client doesn't allow \(toolLabel)."
                                )
                            ],
                            isError: true
                        )
                    }
                }

                // A change from Siri runs only with explicit confirmation for this call,
                // which also stands in for the Mac's own confirmation window.
                var siriConfirmed = false
                if let confirmWrite, let tool = matchedTool, effectiveIsWrite {
                    guard await confirmWrite(tool, callArguments, params.meta) else {
                        log.notice("Tool call rejected: \(params.name) has no valid Siri confirmation")
                        let detail =
                            client.isPairedPhone ? "No confirmation from the iPhone" : "No confirmation from Siri"
                        let message =
                            client.isPairedPhone
                            ? "The Mac didn't get a confirmation for this change from the iPhone, so it didn't run \(toolTitle ?? params.name). Ask Siri again and confirm it."
                            : "iMCP+ didn't get a confirmation for this change, so it didn't run \(toolTitle ?? params.name). Ask Siri again and confirm it."
                        await record(.denied, detail: detail)
                        return CallTool.Result(
                            content: [
                                .text(
                                    message
                                )
                            ],
                            isError: true
                        )
                    }
                    siriConfirmed = true
                }

                // A reference is a file on this Mac, which a remote client can't read,
                // and nothing removes the files that a remote session leaves behind.
                if isRemote, matchedService is PhotosService,
                    params.arguments?["output"]?.stringValue == "reference"
                {
                    log.notice("Tool call rejected: \(params.name) can't return a file reference to a remote client")
                    await record(.denied, detail: "File references are only for clients on this Mac")
                    return CallTool.Result(
                        content: [
                            .text(
                                "A reference is a file on this Mac. Remote clients must set output to image."
                            )
                        ],
                        isError: true
                    )
                }

                // The workspace dispatcher runs its native tool directly, bypassing this gate, so it
                // is told the tools this client is offered (asked about as reads, so a preview change
                // is not refused for the write annotation of its inner tool) and gates on them itself.
                let dispatcherOffered: Set<String>?
                if params.name == NotesWorkspaceMutateTools.toolName {
                    let policy = isToolAllowed
                    let offered = await self.offeredTools { tool in
                        if client.isReadOnly, tool.isWrite { return false }
                        guard let policy else { return true }
                        return await policy(tool.isWrite ? ToolCallApproval.reading(tool) : tool)
                    }
                    dispatcherOffered = Set(offered.map(\.name))
                } else if params.name == "messages_draft" {
                    // Its card's Send button calls another tool, which this client may not have.
                    let policy = isToolAllowed
                    dispatcherOffered = await self.offeredNativeToolNames { tool in
                        if client.isReadOnly, tool.isWrite { return false }
                        guard let policy else { return true }
                        return await policy(tool)
                    }
                } else {
                    dispatcherOffered = nil
                }

                for (service, tool) in matches {
                    let serviceId = String(describing: type(of: service))
                    let serviceName = Self.serviceDisplayName(service)

                    // Read binding on the actor for consistency.
                    if let isServiceEnabled = await self.serviceBindings[serviceId]?.wrappedValue,
                        isServiceEnabled
                    {
                        // A routed tool runs on the paired phone instead, when the phone serves its domain.
                        let routingStart = ContinuousClock.now
                        let routedTool = await MobileService.shared.routedTool(tool)
                        let effectiveTool = routedTool ?? tool
                        let routingTime = routingStart.duration(to: .now).loggedMilliseconds
                        if routedTool != nil || routingTime >= 1000 {
                            log.notice(
                                "Tool \(toolName, privacy: .public) runs on \(routedTool == nil ? "this Mac" : "the iPhone or iPad", privacy: .public), chosen in \(routingTime) ms"
                            )
                        }

                        let viewData = ToolViewDataBox()
                        do {
                            try Task.checkCancellation()
                            let value = try await ToolCallContext.$viewData.withValue(viewData) {
                                try await ToolCallContext.withCall(
                                    connectionID: connectionID,
                                    client: ToolCallClient(
                                        name: resolvedClient,
                                        isVerified: clientNameProvider == nil && client.isVerified,
                                        team: client.team,
                                        claimedName: client.claimedName,
                                        isReadOnly: client.isReadOnly
                                    ),
                                    siriConfirmed: siriConfirmed,
                                    isRemote: isRemote,
                                    operation: {
                                        try await ToolCallContext.$offeredToolNames.withValue(dispatcherOffered) {
                                            try await ToolCallApproval.execute(
                                                tool: effectiveTool,
                                                in: service,
                                                arguments: callArguments,
                                                clientName: resolvedClient,
                                                isToolAllowed: effectiveAllowed,
                                                effectiveIsWrite: effectiveIsWrite
                                            )
                                        }
                                    }
                                )
                            }
                            log.notice(
                                "Tool \(toolName, privacy: .public) executed successfully in \(start.duration(to: .now).loggedMilliseconds) ms for \(connectionID), client \(clientLabel, privacy: .public) \(clientName, privacy: .private(mask: .hash))"
                            )
                            await record(.succeeded, serviceName: serviceName)
                            switch value.binaryValue {
                            case (let mimeType, let data)? where mimeType.hasPrefix("audio/"):
                                return CallTool.Result(
                                    content: [
                                        .audio(
                                            data,
                                            mimeType: mimeType
                                        )
                                    ],
                                    isError: false
                                )
                            case (let mimeType, let data)? where mimeType.hasPrefix("image/"):
                                return CallTool.Result(
                                    content: [
                                        .image(
                                            data,
                                            mimeType: mimeType
                                        )
                                    ],
                                    isError: false
                                )
                            default:
                                let encoder = JSONEncoder()
                                encoder.userInfo[Ontology.DateTime.timeZoneOverrideKey] =
                                    TimeZone.current
                                encoder.userInfo[JSONLD.omitsNestedTypesKey] = true
                                encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]

                                let data = try encoder.encode(value)
                                let text = String(decoding: data, as: UTF8.self)

                                var content: [MCP.Tool.Content] = [.text(text)]
                                // After the result, which stays the first text for cards and scripts to read.
                                if isRemote, !client.isPairedPhone,
                                    let note = await self.answerNote?(effectiveIsWrite && changed, false)
                                {
                                    content.append(.text(note))
                                }
                                return CallTool.Result(
                                    content: content,
                                    isError: false,
                                    meta: AppWidget.resultMeta(
                                        for: tool,
                                        viewData: viewData.data,
                                        changed: changed
                                    )
                                )
                            }
                        } catch {
                            if error is CancellationError, Task.isCancelled {
                                log.notice(
                                    "Tool \(toolName, privacy: .public) was cancelled for \(connectionID), client \(clientLabel, privacy: .public) \(clientName, privacy: .private(mask: .hash))"
                                )
                                throw error
                            }
                            log.error(
                                "Error executing tool \(toolName, privacy: .public) after \(start.duration(to: .now).loggedMilliseconds) ms for \(connectionID), client \(clientLabel, privacy: .public) \(clientName, privacy: .private(mask: .hash)): \(error.localizedDescription, privacy: .private)"
                            )
                            let refusal = (error as? any ToolRefusalError)?.refusal
                            let outcome: MobileActivityEvent.Outcome =
                                (error is WritesDisabledError || error is OutboundConfirmationError
                                    || error is ToolNotAllowedError || refusal == .writesDisabled
                                    || refusal == .toolDisabled) ? .denied : .failed
                            await record(
                                outcome,
                                serviceName: serviceName,
                                detail: error.localizedDescription
                            )
                            var message = "Error: \(ToolErrorText.message(for: error))"
                            if isRemote, !client.isPairedPhone, let note = await self.answerNote?(false, true) {
                                message += "\n" + note
                            }
                            let failureMeta = AppWidget.failureMeta(for: tool)
                            if let refusal = (error as? any ToolRefusalError)?.refusal {
                                var fields = failureMeta?.fields ?? [:]
                                fields[ToolRefusal.metadataKey] = .string(refusal.rawValue)
                                return CallTool.Result(
                                    content: [.text(message)],
                                    isError: true,
                                    meta: Metadata(fields: fields)
                                )
                            }
                            return CallTool.Result(
                                content: [.text(message)],
                                isError: true,
                                meta: failureMeta
                            )
                        }
                    }
                }

                // Say why no service answered, so that an intermittent failure can be traced.
                if let owner = matchedService {
                    let serviceId = String(describing: type(of: owner))
                    let binding = await self.serviceBindings[serviceId]
                    let state = binding.map { $0.wrappedValue ? "on" : "off" } ?? "missing"
                    log.error(
                        "Tool \(params.name, privacy: .public) belongs to \(serviceId, privacy: .public), whose binding is \(state, privacy: .public)"
                    )
                    await record(.denied, detail: "Service \(defaultServiceName) is disabled")
                } else {
                    await record(.failed, detail: "Tool not found")
                }
                log.error(
                    "Tool not found or service not enabled: \(toolName, privacy: .public) for client \(clientLabel, privacy: .public) \(clientName, privacy: .private(mask: .hash))"
                )
                return CallTool.Result(
                    refusal: matchedService == nil ? .notFound : .serviceOff,
                    text: "Tool not found or service not enabled: \(params.name)"
                )
            }
            if let calls {
                return try await calls.run(run)
            }
            return try await run()
        }
    }

    /// A digest of the tool list a client is offered now, as `tools/list` would return it.
    func toolListDigest(_ isToolAllowed: (@Sendable (Tool) async -> Bool)?) async -> String? {
        let offered = await offeredTools(isToolAllowed)
        guard let tools = try? offered.map({ try AppWidget.listing(of: $0) }) else { return nil }
        return AppWidget.digest(of: tools)
    }

    private func cachedTools(for service: any Service) -> [Tool] {
        if service.hasDynamicTools { return service.tools }
        let key = StaticToolCacheKey(
            serviceID: String(describing: type(of: service)),
            writesEnabled: service.areWritesEnabled()
        )
        if let cached = cachedStaticServiceTools[key] { return cached }
        let built = service.tools
        cachedStaticServiceTools[key] = built
        return built
    }

    private func staticToolsByName() -> [String: [(service: any Service, tool: Tool)]] {
        var states: [String: Bool] = [:]
        for service in services where !service.hasDynamicTools {
            states[String(describing: type(of: service))] = service.areWritesEnabled()
        }
        if let cached = cachedStaticToolsByName, cached.writesStates == states {
            return cached.byName
        }
        var byName: [String: [(service: any Service, tool: Tool)]] = [:]
        for service in services where !service.hasDynamicTools {
            for tool in cachedTools(for: service) {
                byName[tool.name, default: []].append((service: service, tool: tool))
            }
        }
        cachedStaticToolsByName = (writesStates: states, byName: byName)
        return byName
    }

    /// Returns every service offering a tool named `name`, in registry order, using the cached static tool map
    /// so normal MCP calls never rebuild ~200+ `Tool` and `JSONSchema` trees.
    private func matchingTools(named name: String) -> [(service: any Service, tool: Tool)] {
        let staticMatches = staticToolsByName()[name] ?? []
        let dynamicMatches = services.filter(\.hasDynamicTools).compactMap { service in
            service.tools.first { $0.name == name }.map { (service: service, tool: $0) }
        }
        if dynamicMatches.isEmpty { return staticMatches }
        if staticMatches.isEmpty { return dynamicMatches }
        // Preserve registry order if a tool name ever appears in both static and dynamic services.
        let byServiceID = Dictionary(
            (staticMatches + dynamicMatches).map { (String(describing: type(of: $0.service)), $0) },
            uniquingKeysWith: { first, _ in first }
        )
        return services.compactMap { byServiceID[String(describing: type(of: $0))] }
    }

    /// The tools that a client is offered now, each once.
    /// A service must be on, its writes allowed for a tool that changes things,
    /// the tool switched on, and `isToolAllowed` must allow it, such as for an access token.
    private func offeredTools(_ isToolAllowed: (@Sendable (Tool) async -> Bool)?) async -> [Tool] {
        guard isEnabledState else { return [] }
        var offered: [Tool] = []
        // Services can share a tool, such as mobile_status; list it once.
        var names = Set<String>()
        for service in services {
            let serviceId = String(describing: type(of: service))
            guard serviceBindings[serviceId]?.wrappedValue == true else { continue }
            let writesAllowed = service.areWritesEnabled()
            for tool in cachedTools(for: service) {
                if !writesAllowed, tool.isWrite { continue }
                if disabledTools.contains(tool.name) {
                    log.debug("Skipping disabled tool: \(tool.name)")
                    continue
                }
                guard names.insert(tool.name).inserted else { continue }
                if let isToolAllowed, await !isToolAllowed(tool) {
                    continue
                }
                offered.append(tool)
            }
        }
        return offered
    }

    /// The names of native tools currently offered to this client.
    private func offeredNativeToolNames(
        isToolAllowed: (@Sendable (Tool) async -> Bool)?
    ) async -> Set<String> {
        Set(await offeredTools(isToolAllowed).map(\.name))
    }

    /// Whether every native tool named in `needs` is currently offered to this client
    /// (respects master enabled state, per-service toggle, `disabledTools`, private-feature
    /// gating, and per-client `isToolAllowed`).
    private func offeredNativeAllowed(
        _ needs: [String],
        isToolAllowed: (@Sendable (Tool) async -> Bool)?
    ) async -> Bool {
        let available = await offeredNativeToolNames(isToolAllowed: isToolAllowed)
        return needs.allSatisfy { available.contains($0) }
    }

    /// Reads one native JSON resource by invoking its backing native tool under the client's access.
    private func nativeToolResource(
        toolName: String,
        arguments: [String: Value],
        uri: String,
        isToolAllowed: (@Sendable (Tool) async -> Bool)?
    ) async throws -> ReadResource.Result {
        guard
            let tool = await offeredTools(isToolAllowed).first(where: { $0.name == toolName })
        else {
            throw MCPError.invalidParams("Resource not found: \(uri)")
        }
        let value = try await tool(arguments)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(value)
        let text = String(decoding: data, as: UTF8.self)
        return ReadResource.Result(contents: [.text(text, uri: uri, mimeType: "application/json")])
    }

    /// Completes a Notes prompt/resource argument from its backing native Notes tool.
    private func nativeNotesCompletion(
        toolNames: [String],
        argumentName: String,
        prefix: String,
        isToolAllowed: (@Sendable (Tool) async -> Bool)?
    ) async -> Complete.Result {
        let tools = await offeredTools(isToolAllowed)
        var values: [Value] = []
        for toolName in toolNames {
            if let tool = tools.first(where: { $0.name == toolName }), let value = try? await tool([:]) {
                values.append(value)
            }
        }
        return NotesOffers.extractCompletions(from: values, for: argumentName, prefix: prefix)
    }

    /// One native Reminders resource's contents, or the usual not-found error.
    private func nativeRemindersResource(
        _ kind: RemindersOffers.ResourceKind,
        uri: String,
        isToolAllowed: (@Sendable (Tool) async -> Bool)?
    ) async throws -> ReadResource.Result {
        func notFound() -> MCPError { MCPError.invalidParams("Resource not found: \(uri)") }
        switch kind {
        case .reminder(let identifier):
            guard await offeredNativeAllowed(["reminders_get"], isToolAllowed: isToolAllowed),
                let text = try await RemindersService.shared.reminderResource(identifier: identifier)
            else { throw notFound() }
            return ReadResource.Result(contents: [.text(text, uri: uri, mimeType: "application/json")])
        case .list(let identifier):
            guard await offeredNativeAllowed(["reminders_fetch"], isToolAllowed: isToolAllowed),
                let text = try await RemindersService.shared.listResource(identifier: identifier)
            else { throw notFound() }
            return ReadResource.Result(contents: [.text(text, uri: uri, mimeType: "application/json")])
        case .reminderAttachment(let identifier, let index):
            guard await offeredNativeAllowed(["reminders_attachments"], isToolAllowed: isToolAllowed) else {
                throw notFound()
            }
            let reply = try await RemindersPrivate.run(
                tool: "reminders_attachments",
                arguments: ["action": "get", "id": identifier, "index": index]
            )
            guard let base64 = reply["dataBase64"] as? String, let data = Data(base64Encoded: base64) else {
                throw notFound()
            }
            return ReadResource.Result(contents: [
                .binary(data, uri: uri, mimeType: reply["mimeType"] as? String)
            ])
        case .reminderLink(let identifier, let index):
            guard await offeredNativeAllowed(["reminders_get"], isToolAllowed: isToolAllowed),
                let text = try await RemindersService.shared.reminderResource(identifier: identifier),
                let data = text.data(using: .utf8),
                let record = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                let links = record["links"] as? [String], links.indices.contains(index)
            else { throw notFound() }
            let linkData = try JSONSerialization.data(
                withJSONObject: ["url": links[index]],
                options: [.sortedKeys]
            )
            return ReadResource.Result(contents: [
                .text(String(decoding: linkData, as: UTF8.self), uri: uri, mimeType: "application/json")
            ])
        }
    }

    private static func serviceDisplayName(_ service: any Service) -> String {
        ServiceRegistry.displayName(for: service)
    }

    // Update the enabled state and notify clients.
    func setEnabled(_ enabled: Bool) async {
        // Only act on changes.
        guard isEnabledState != enabled else { return }

        isEnabledState = enabled
        log.info("iMCP enabled state changed to: \(enabled)")

        // Close the dialog of an open login, which can't be allowed now.
        if !enabled, let loginConnection {
            await connectionClosedHandler?(loginConnection)
        }

        // Notify all connected clients that the tool list has changed.
        for (_, connectionManager) in connections {
            Task {
                await connectionManager.notifyToolListChanged()
            }
        }
        await remoteAccessIfStarted?.notifyToolListChanged()
    }

    // Update service bindings.
    func updateServiceBindings(_ newBindings: [String: Binding<Bool>]) async {
        self.serviceBindings = newBindings
        let enabled = newBindings.filter { $0.value.wrappedValue }.keys.sorted()
        log.notice(
            "Updated service bindings: \(newBindings.count) services, on: \(enabled.joined(separator: ", "), privacy: .public)"
        )

        // This runs at launch and after each change to a service's switch.
        PhotosService.shared.warmVisionModelsIfNeeded()

        announceToolList()
    }

    // Update the disabled tool set, discarding out-of-order deliveries.
    func updateDisabledTools(_ newDisabledTools: DisabledTools, generation: Int) async {
        guard generation > disabledToolsLastGeneration else { return }
        disabledToolsLastGeneration = generation

        guard disabledTools != newDisabledTools else { return }
        self.disabledTools = newDisabledTools

        announceToolList()
    }

    /// Tells every client that tool availability may have changed. Each is told on its own, so that one that
    /// stopped reading doesn't keep the news from the others.
    private func announceToolList() {
        for connectionManager in connections.values {
            Task { await connectionManager.notifyToolListChanged() }
        }
        Task { await remoteAccessIfStarted?.notifyToolListChanged() }
    }
}

#if DEBUG
    extension ServerController {
        /// Screenshots only: shows a Tailscale state without starting the node or joining any network.
        func debugShowTailscale(_ scenario: String) {
            var endpoint = RemoteAccessServer.Endpoint(
                url: "http://imcp-mac.example.ts.net:4627/mcp",
                dnsName: "imcp-mac.example.ts.net",
                ipv4Address: "100.64.0.2"
            )
            switch scenario {
            case "connected":
                remoteAccessState = .running(endpoint)
            case "funnelfailed":
                endpoint.funnel = .failed(
                    "Funnel isn't turned on for your tailnet. To turn it on, visit https://login.tailscale.com/f/funnel?node=example"
                )
                remoteAccessState = .running(endpoint)
            case "failed":
                remoteAccessState = .failed("The node couldn't reach the control server at controlplane.tailscale.com.")
            case "starting":
                remoteAccessState = .starting
            default:
                remoteAccessState = .needsLogin(URL(string: "https://login.tailscale.com/a/example"))
            }
        }

        /// Previews only: shows a service that macOS refused.
        func debugShowEnableFailure(_ failure: ServiceEnableFailure) {
            enableFailures[failure.serviceID] = failure
        }
    }
#endif
