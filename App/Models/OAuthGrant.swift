import Foundation
import OSLog
import Security

/// An app that the owner approved to use iMCP through public access, such as a cloud agent.
///
/// A grant lives until the owner revokes it, or until its refresh token goes unused for 90 days.
/// iMCP keeps only hashes of the refresh tokens, like it does for access tokens.
struct OAuthGrant: Codable, Identifiable, Hashable, Sendable {
    let id: UUID
    let clientID: String
    var clientName: String
    /// The host of the redirect URI that the owner approved, shown in Settings.
    var redirectHost: String
    /// The MCP endpoint that the grant's tokens work for, such as `https://mac.example.ts.net/mcp`.
    var resource: String
    /// What the app may call. While ``serviceAccess`` is set it decides instead, and this holds the closest thing
    /// that an iMCP without service choices can enforce (see ``ServiceAccess/fallback(in:)``).
    var permissions: ToolPermissions
    let createdAt: Date
    var lastUsedAt: Date?
    /// The SHA-256 digest of the current refresh token.
    var refreshHash: Data
    /// Digests of refresh tokens that rotation replaced.
    /// A client that presents one has leaked it or lost track of its tokens, so the grant ends.
    var retiredRefreshHashes: [Data] = []
    /// The first bytes of the digests that no longer fit in ``retiredRefreshHashes``, oldest first, joined into one
    /// value. They tell a copy from a Mac that was off for a while from one whose token was reused.
    /// `nil` until a digest is dropped, or in a grant that an older iMCP saved.
    var olderRefreshHashes: Data? = nil
    /// When the refresh token last rotated, so that two Macs that share grants can tell which copy is newer.
    /// `nil` for a grant that never rotated (or was saved before this field existed).
    var rotatedAt: Date? = nil
    /// When the current refresh token was issued because a client presented the one before it a second time
    /// within the grace window (see ``OAuthAuthority/refreshGraceWindow``), or `nil` if a normal refresh issued it.
    /// The grace works once, so while this is set, presenting the previous token again ends the grant.
    var graceRotatedAt: Date? = nil
    /// The scope that the token response reports: `mcp:read` for a read-only grant, `mcp mcp:write` for a full one.
    /// `nil` for a grant saved before scopes existed, which reports `mcp` as it always did.
    var scope: String? = nil
    /// When the owner last changed the grant's access in Settings, or `nil` if it is as approved.
    /// The newer change wins when two Macs share grants.
    var accessChangedAt: Date? = nil
    /// When the grant's refresh token was last issued or used. A refresh token unused for
    /// ``OAuthAuthority/refreshIdleLifetime`` stops working. `nil` for a grant saved before idle expiry existed,
    /// which iMCP treats as used when it loads the grant, so an update never ends a grant at once.
    var refreshUsedAt: Date? = nil
    /// The services that the owner chose for the app, and whether it may only read.
    /// `nil` for a grant saved before iMCP had service choices, which keeps the access that ``permissions`` gives.
    ///
    /// It is a field of its own, not another case of ``ToolPermissions``, because an older iMCP refuses a whole
    /// list of grants, and a peer's whole snapshot, over one case that it doesn't know. It ignores a new field.
    var serviceAccess: ServiceAccess? = nil
    /// The digest of the tool list that the app last fetched, from any Mac that shares the grant.
    /// `nil` until it fetches one, or in a copy that an older iMCP passed on.
    var toolListDigest: String? = nil
    /// When iMCP noted ``toolListDigest``, so that the newer of two Macs' notes wins. The two are set together.
    var toolListFetchedAt: Date? = nil

    var isReadOnly: Bool {
        if let serviceAccess { return serviceAccess.readOnly }
        // Named tools don't say it, and only a Mac with an older iMCP passes them on without the choice.
        if case .custom = permissions { return scope == OAuthScope.read }
        return permissions == .readOnly
    }

    /// Whether the app may call `tool`, which may also be a copy that stands for a change
    /// (see ``ToolCallApproval/changing(_:)``).
    func allows(_ tool: Tool, in services: ServiceToolIndex) -> Bool {
        guard let access = serviceAccess else { return permissions.allows(tool) }
        guard !access.readOnly || ToolPermissions.readOnly.allows(tool) else { return false }
        guard let chosen = access.services else { return true }
        return !chosen.isDisjoint(with: services.services(offering: tool.name))
    }

    /// The grant's services in a few words, for Settings. `known` holds the IDs that Settings lists.
    func servicesSummary(known: Set<String>) -> String {
        guard let access = serviceAccess else {
            if case .custom = permissions { return "Some tools" }
            return "All services"
        }
        guard let services = access.services else { return "All services" }
        let count = services.intersection(known).count
        return count == 0 ? "No services" : "\(count) of \(known.count) services"
    }

    /// Changes the access, and what an iMCP without service choices makes of it.
    mutating func setAccess(_ access: ServiceAccess, in services: ServiceToolIndex) {
        serviceAccess = access
        permissions = access.fallback(in: services)
    }

    /// The access to start a change from. A grant without a service choice whose tools are named, which a Mac with
    /// an older iMCP can pass on, counts as the services that those tools belong to, so a change never widens it.
    func currentAccess(in services: ServiceToolIndex) -> ServiceAccess {
        if let serviceAccess { return serviceAccess }
        guard case .custom(let names) = permissions else { return ServiceAccess(readOnly: isReadOnly) }
        return ServiceAccess(readOnly: isReadOnly, services: services.services(owning: names))
    }

    /// The bytes of a digest that ``olderRefreshHashes`` keeps, and how many digests it holds:
    /// with one refresh an hour, about six weeks.
    static let olderHashLength = 8
    static let maximumOlderRefreshHashes = 1024

    /// Keeps the newest `limit` retired digests whole, and only the first bytes of the ones before them.
    mutating func trimRetiredRefreshHashes(to limit: Int) {
        let excess = retiredRefreshHashes.count - limit
        guard excess > 0 else { return }
        var older = olderRefreshHashes ?? Data()
        for hash in retiredRefreshHashes.prefix(excess) where hash.count >= Self.olderHashLength {
            older.append(hash.prefix(Self.olderHashLength))
        }
        retiredRefreshHashes.removeFirst(excess)
        olderRefreshHashes = Data(older.suffix(Self.maximumOlderRefreshHashes * Self.olderHashLength))
    }

    /// Whether `hash` is the digest of a refresh token that this copy of the grant replaced.
    func replacedRefreshHash(_ hash: Data) -> Bool {
        if retiredRefreshHashes.contains(hash) { return true }
        guard let older = olderRefreshHashes, hash.count >= Self.olderHashLength else { return false }
        let bytes = [UInt8](older)
        let wanted = [UInt8](hash.prefix(Self.olderHashLength))
        return stride(from: 0, through: bytes.count - wanted.count, by: wanted.count).contains { start in
            bytes[start ..< start + wanted.count].elementsEqual(wanted)
        }
    }
}

/// What the owner lets one app use: which services, and whether it may change anything.
///
/// The choice is of services, not of tools. A tool that a later iMCP adds to a chosen service is included, and a
/// service that a later iMCP adds is not, unless the choice is every service. It only narrows what iMCP allows:
/// a service that is off stays off, whatever is chosen here.
struct ServiceAccess: Codable, Hashable, Sendable {
    var readOnly: Bool
    /// The chosen services' IDs, or `nil` for every service, including ones that later versions add.
    /// An ID that this iMCP doesn't know stays, because the other Mac may have that service.
    var services: Set<String>? = nil

    /// The closest permissions that an iMCP without service choices can enforce.
    /// With services chosen they are the names of today's tools, so such an iMCP never allows more than was chosen.
    func fallback(in index: ServiceToolIndex) -> ToolPermissions {
        guard let services else { return readOnly ? .readOnly : .allTools }
        return .custom(index.toolNames(in: services, readOnly: readOnly))
    }
}

/// Which services offer each tool, by service ID.
///
/// The names are kept once read, because every call and every tool list asks, and building all the tools is slow.
/// A tool never moves to another service while iMCP runs, so only a name that isn't known yet reads them again.
final class ServiceToolIndex: @unchecked Sendable {
    /// Knows no tools, so a choice of services allows none.
    static let empty = ServiceToolIndex { [] }

    private let load: @Sendable () -> [(service: String, tools: [Tool])]
    private let lock = NSLock()
    private var owners: [String: Set<String>] = [:]
    private var hasLoaded = false

    init(_ load: @escaping @Sendable () -> [(service: String, tools: [Tool])]) {
        self.load = load
    }

    /// The services that offer the tool. The name may carry ``ToolCallApproval/changingSuffix``.
    func services(offering name: String) -> Set<String> {
        let suffix = ToolCallApproval.changingSuffix
        let name = name.hasSuffix(suffix) ? String(name.dropLast(suffix.count)) : name
        let (known, loaded) = lock.withLock { (owners[name], hasLoaded) }
        if let known { return known }
        // Only dynamic Terminal tools can appear after initial load; unknown non-Terminal names skip full rebuild.
        if loaded, !name.hasPrefix("terminal_") { return [] }
        return read()[name] ?? []
    }

    /// The names of the tools that the services offer now.
    func toolNames(in services: Set<String>, readOnly: Bool) -> Set<String> {
        Set(
            load().filter { services.contains($0.service) }.flatMap(\.tools)
                .filter { !readOnly || ToolPermissions.readOnly.allows($0) }.map(\.name)
        )
    }

    /// The services that the named tools show were chosen. A tool that several services share shows nothing.
    func services(owning names: Set<String>) -> Set<String> {
        let owners = read()
        return names.reduce(into: []) { result, name in
            if let services = owners[name], services.count == 1 { result.formUnion(services) }
        }
    }

    private func read() -> [String: Set<String>] {
        var found: [String: Set<String>] = [:]
        for (service, tools) in load() {
            for tool in tools { found[tool.name, default: []].insert(service) }
        }
        lock.withLock {
            hasLoaded = true
            owners.merge(found) { $1 }
        }
        return found
    }
}

/// A client that registered itself through RFC 7591, as iMCP keeps it beside the grants.
/// A client holds no secret, only the redirect URIs that it may be sent back to.
struct OAuthClientRecord: Codable, Equatable, Identifiable, Sendable {
    let id: String
    var name: String
    var redirectURIs: [String]
    var registeredAt: Date
}

/// What two Macs that share a public hostname exchange, so that each one honors the grants the other made.
struct OAuthPeerSnapshot: Codable, Equatable, Sendable {
    var grants: [OAuthGrant]
    var tombstones: [UUID: Date]
    /// The clients that registered with the sending Mac, so that an app can start a new authorization on either one.
    /// Absent from a snapshot that an older iMCP made, and ignored by an older iMCP that receives it.
    var clients: [OAuthClientRecord]? = nil
    /// The sending Mac's live access tokens, by hash, so that a client keeps working on the other Mac without
    /// refreshing first. Absent from an older iMCP's snapshot.
    var accessTokens: [OAuthPeerAccessToken]? = nil
    /// The sending Mac's public key for sealing phone pairings to it. Its signature on the snapshot vouches for it.
    var pairingKey: String? = nil
    /// The sending Mac's phone pairings, sealed to each Mac it trusts, by node.
    var pairings: [String: String]? = nil
}

extension OAuthPeerSnapshot {
    /// Takes the grants that it can read, so that one from a newer iMCP can't stop the others, or the revocations.
    init(from decoder: any Decoder) throws {
        struct Readable: Decodable {
            let grant: OAuthGrant?
            init(from decoder: any Decoder) { grant = try? OAuthGrant(from: decoder) }
        }
        let container = try decoder.container(keyedBy: CodingKeys.self)
        grants = try container.decode([Readable].self, forKey: .grants).compactMap(\.grant)
        tombstones = try container.decode([UUID: Date].self, forKey: .tombstones)
        clients = try container.decodeIfPresent([OAuthClientRecord].self, forKey: .clients)
        accessTokens = try container.decodeIfPresent([OAuthPeerAccessToken].self, forKey: .accessTokens)
        pairingKey = try container.decodeIfPresent(String.self, forKey: .pairingKey)
        pairings = try container.decodeIfPresent([String: String].self, forKey: .pairings)
    }
}

/// An access token as Macs share it: only its hash, the grant it belongs to, and when it ends.
struct OAuthPeerAccessToken: Codable, Equatable, Sendable {
    var hash: Data
    var grantID: UUID
    var expires: Date
}

/// Storage for the complete list of grants.
protocol OAuthGrantStorage {
    func load() throws -> [OAuthGrant]
    func save(_ grants: [OAuthGrant]) throws
    /// Grants that ended, by ID, with when they ended, so that a Mac that shares grants doesn't bring them back.
    func loadTombstones() throws -> [UUID: Date]
    func saveTombstones(_ tombstones: [UUID: Date]) throws
    /// Clients that registered themselves, so that a restart doesn't make every app register again.
    func loadClients() throws -> [OAuthClientRecord]
    func saveClients(_ clients: [OAuthClientRecord]) throws
    /// Live access token hashes, so that a restart doesn't force clients with unexpired tokens into a 401.
    func loadAccessTokens() throws -> [OAuthPeerAccessToken]
    func saveAccessTokens(_ tokens: [OAuthPeerAccessToken]) throws
}

extension OAuthGrantStorage {
    func loadTombstones() throws -> [UUID: Date] { [:] }
    func saveTombstones(_ tombstones: [UUID: Date]) throws {}
    func loadClients() throws -> [OAuthClientRecord] { [] }
    func saveClients(_ clients: [OAuthClientRecord]) throws {}
    func loadAccessTokens() throws -> [OAuthPeerAccessToken] { [] }
    func saveAccessTokens(_ tokens: [OAuthPeerAccessToken]) throws {}
}

/// Stores grants in memory, for tests.
final class InMemoryOAuthGrantStorage: OAuthGrantStorage {
    var grants: [OAuthGrant] = []
    var failsToSave = false

    func load() throws -> [OAuthGrant] { grants }

    private let counter = NSLock()
    private var _saveCount = 0
    /// How many times the list was saved, for tests.
    var saveCount: Int { counter.withLock { _saveCount } }

    func save(_ grants: [OAuthGrant]) throws {
        if failsToSave { throw KeychainClientRecordStorage.Error.status(errSecIO) }
        counter.withLock { _saveCount += 1 }
        self.grants = grants
    }

    var tombstones: [UUID: Date] = [:]
    func loadTombstones() throws -> [UUID: Date] { tombstones }
    func saveTombstones(_ tombstones: [UUID: Date]) throws { self.tombstones = tombstones }

    var clients: [OAuthClientRecord] = []
    var failsToLoadClients = false
    var failsToSaveClients = false
    func loadClients() throws -> [OAuthClientRecord] {
        if failsToLoadClients { throw KeychainClientRecordStorage.Error.status(errSecIO) }
        return clients
    }
    func saveClients(_ clients: [OAuthClientRecord]) throws {
        if failsToSaveClients { throw KeychainClientRecordStorage.Error.status(errSecIO) }
        self.clients = clients
    }

    var accessTokens: [OAuthPeerAccessToken] = []
    var failsToLoadAccessTokens = false
    var failsToSaveAccessTokens = false
    func loadAccessTokens() throws -> [OAuthPeerAccessToken] {
        if failsToLoadAccessTokens { throw KeychainClientRecordStorage.Error.status(errSecIO) }
        return accessTokens
    }
    func saveAccessTokens(_ tokens: [OAuthPeerAccessToken]) throws {
        if failsToSaveAccessTokens { throw KeychainClientRecordStorage.Error.status(errSecIO) }
        self.accessTokens = tokens
    }
}

/// Stores the grant list as password data in its own Keychain item,
/// with the same protection as the access token list.
struct KeychainOAuthGrantStorage: OAuthGrantStorage {
    private var baseQuery: [CFString: Any] { query(account: "remote-access-oauth-grants") }

    private func query(account: String) -> [CFString: Any] {
        var query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: "\(Bundle.main.bundleIdentifier ?? LocalSocket.appBundleIdentifier).oauth-grants",
            kSecAttrAccount: account,
        ]
        if KeychainClientRecordStorage.usesDataProtectionKeychain {
            query[kSecUseDataProtectionKeychain] = true
        }
        return query
    }

    func load() throws -> [OAuthGrant] {
        var query = baseQuery
        query[kSecMatchLimit] = kSecMatchLimitOne
        query[kSecReturnData] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess else { throw KeychainClientRecordStorage.Error.status(status) }
        guard let data = result as? Data else {
            throw KeychainClientRecordStorage.Error.status(errSecDecode)
        }
        return try JSONDecoder().decode([OAuthGrant].self, from: data)
    }

    func save(_ grants: [OAuthGrant]) throws {
        let data = try JSONEncoder().encode(grants)
        let attributes: [CFString: Any] = [kSecValueData: data]
        var item = baseQuery
        var status = SecItemUpdate(item as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            item.merge(attributes) { $1 }
            if KeychainClientRecordStorage.usesDataProtectionKeychain {
                item[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            }
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw KeychainClientRecordStorage.Error.status(status) }
    }

    func loadTombstones() throws -> [UUID: Date] {
        var request = query(account: "remote-access-oauth-tombstones")
        request[kSecMatchLimit] = kSecMatchLimitOne
        request[kSecReturnData] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return [:] }
        guard status == errSecSuccess, let data = result as? Data else {
            throw KeychainClientRecordStorage.Error.status(status == errSecSuccess ? errSecDecode : status)
        }
        return try JSONDecoder().decode([UUID: Date].self, from: data)
    }

    func saveTombstones(_ tombstones: [UUID: Date]) throws {
        let data = try JSONEncoder().encode(tombstones)
        let attributes: [CFString: Any] = [kSecValueData: data]
        var item = query(account: "remote-access-oauth-tombstones")
        var status = SecItemUpdate(item as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            item.merge(attributes) { $1 }
            if KeychainClientRecordStorage.usesDataProtectionKeychain {
                item[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            }
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw KeychainClientRecordStorage.Error.status(status) }
    }

    func loadClients() throws -> [OAuthClientRecord] {
        var request = query(account: "remote-access-oauth-clients")
        request[kSecMatchLimit] = kSecMatchLimitOne
        request[kSecReturnData] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess, let data = result as? Data else {
            throw KeychainClientRecordStorage.Error.status(status == errSecSuccess ? errSecDecode : status)
        }
        return try JSONDecoder().decode([OAuthClientRecord].self, from: data)
    }

    func saveClients(_ clients: [OAuthClientRecord]) throws {
        let data = try JSONEncoder().encode(clients)
        let attributes: [CFString: Any] = [kSecValueData: data]
        var item = query(account: "remote-access-oauth-clients")
        var status = SecItemUpdate(item as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            item.merge(attributes) { $1 }
            if KeychainClientRecordStorage.usesDataProtectionKeychain {
                item[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            }
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw KeychainClientRecordStorage.Error.status(status) }
    }

    func loadAccessTokens() throws -> [OAuthPeerAccessToken] {
        var request = query(account: "remote-access-oauth-access-tokens")
        request[kSecMatchLimit] = kSecMatchLimitOne
        request[kSecReturnData] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess, let data = result as? Data else {
            throw KeychainClientRecordStorage.Error.status(status == errSecSuccess ? errSecDecode : status)
        }
        return try JSONDecoder().decode([OAuthPeerAccessToken].self, from: data)
    }

    func saveAccessTokens(_ tokens: [OAuthPeerAccessToken]) throws {
        let data = try JSONEncoder().encode(tokens)
        let attributes: [CFString: Any] = [kSecValueData: data]
        var item = query(account: "remote-access-oauth-access-tokens")
        var status = SecItemUpdate(item as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            item.merge(attributes) { $1 }
            if KeychainClientRecordStorage.usesDataProtectionKeychain {
                item[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            }
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw KeychainClientRecordStorage.Error.status(status) }
    }
}
