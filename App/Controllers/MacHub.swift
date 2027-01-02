import AppKit
import Combine
import CryptoKit
import EventKit
import Foundation
import OSLog
import Security
import os

private let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "me.mattt.iMCP", category: "hub")

// The hub is a Cloudflare Worker at the shared address (kept outside this repository). It forwards every
// connector, OAuth and iPhone request to whichever Mac answers, preferring the primary, so the address never moves.
// Each Mac keeps its own tunnel at `<node>.<domain>` and talks only to the hub: one signed-in sync call every
// few seconds carries its heartbeat, the settings that changed here, and its OAuth grants, and brings back the
// shared settings and the other Macs' grants. There is nothing to set up: a Mac with the hub key joins. The hub key
// alone isn't trusted, though: each Mac signs its grants and setting changes with its own key, and the other Macs
// take them only from a Mac whose key they pinned (see ``HubSigning`` and ``HubTrustStore``).

// MARK: - Identity

/// Which Mac the hub sends requests to first while both answer.
enum HubRole: String, Codable, Sendable {
    case primary
    case fallback
}

/// How the hub knows this Mac. Per-Mac, never synced.
struct HubIdentity: Equatable, Sendable {
    var node: String
    var domain: String
    var role: HubRole

    /// The shared address, where the hub answers.
    var hubHost: String { domain }
    /// This Mac's own address, which only the hub uses.
    var nodeHost: String { "\(node).\(domain)" }

    /// The keys keep their failover-era names, so Macs that were set up for failover keep their names.
    enum DefaultsKey {
        static let role = "failoverRole"
        static let ownNode = "failoverOwnNode"
        static let nodeDomain = "failoverNodeDomain"
    }

    /// This Mac's identity if it joined a hub, which stores the hub's domain (the bootstrap seeds it).
    /// The rest of the app asks this, so that every place agrees on whether the hub is in use.
    static func joined(defaults: UserDefaults = .standard) -> HubIdentity? {
        guard defaults.string(forKey: DefaultsKey.nodeDomain) != nil else { return nil }
        return resolve(defaults: defaults, computerName: LocalHostName.localizedName)
    }

    /// This Mac's identity: its stored name or its computer name, the stored or bootstrapped domain, and its role.
    /// Without a domain there is no hub, and the Mac serves on its own as before.
    static func resolve(defaults: UserDefaults, computerName: String?) -> HubIdentity? {
        let name = defaults.string(forKey: DefaultsKey.ownNode) ?? computerName ?? ""
        guard let node = RemoteAccessServer.sanitizedHostname(name), !node.isEmpty else { return nil }
        let domain = FunnelPolicy.normalizedHost(
            defaults.string(forKey: DefaultsKey.nodeDomain) ?? DevBootstrap.cloudflareNodeDomain ?? ""
        )
        guard !domain.isEmpty else { return nil }
        let role = HubRole(rawValue: defaults.string(forKey: DefaultsKey.role) ?? "") ?? .fallback
        return HubIdentity(node: node, domain: domain, role: role)
    }

    /// A code that joins another Mac to this hub: the hub's domain and its key, as `imcp-hub://<domain>/<token>`.
    static func joinCode(domain: String, token: Data) -> String {
        "imcp-hub://\(FunnelPolicy.normalizedHost(domain))/\(token.base64EncodedString())"
    }

    /// The domain and hub key in a join code, or `nil` if the code is malformed.
    static func parseJoinCode(_ code: String) -> (domain: String, token: Data)? {
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("imcp-hub://") else { return nil }
        let rest = trimmed.dropFirst("imcp-hub://".count)
        guard let slash = rest.firstIndex(of: "/") else { return nil }
        let tokenText = String(rest[rest.index(after: slash)...])
        guard !tokenText.isEmpty,
            tokenText.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "+" || $0 == "/" || $0 == "=") }),
            let token = HubKeyStore.key(fromBase64: tokenText)
        else { return nil }
        let domain = FunnelPolicy.normalizedHost(String(rest[..<slash]))
        guard isValidJoinDomain(domain) else { return nil }
        return (domain, token)
    }

    private static func isValidJoinDomain(_ domain: String) -> Bool {
        guard !domain.isEmpty, domain.count <= 253 else { return false }
        for label in domain.split(separator: ".", omittingEmptySubsequences: false) {
            let startsRight = label.first.map { $0.isASCII && ($0.isLetter || $0.isNumber) } ?? false
            let endsRight = label.last.map { $0.isASCII && ($0.isLetter || $0.isNumber) } ?? false
            guard !label.isEmpty, label.count <= 63, startsRight, endsRight,
                label.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") })
            else { return false }
        }
        return true
    }
}

// MARK: - Key

/// The key that a Mac presents to the hub, kept in the Keychain. The Worker holds the same value as `HUB_TOKEN`.
enum HubKeyStore {
    private static var query: [CFString: Any] {
        // The item keeps its failover-era name, so a Mac that already has the key keeps it.
        var query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: "\(Bundle.main.bundleIdentifier ?? LocalSocket.appBundleIdentifier).failover",
            kSecAttrAccount: "peer-key",
        ]
        if KeychainClientRecordStorage.usesDataProtectionKeychain {
            query[kSecUseDataProtectionKeychain] = true
        }
        return query
    }

    /// A key needs at least 16 bytes.
    static func key(fromBase64 text: String) -> Data? {
        guard let data = Data(base64Encoded: text.trimmingCharacters(in: .whitespacesAndNewlines)), data.count >= 16
        else { return nil }
        return data
    }

    /// The key as the hub expects it in the `Authorization` header.
    static func token(for key: Data) -> String { key.base64EncodedString() }

    static func load() -> Data? {
        var request = query
        request[kSecMatchLimit] = kSecMatchLimitOne
        request[kSecReturnData] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(request as CFDictionary, &result) == errSecSuccess, let data = result as? Data,
            data.count >= 16
        else { return nil }
        return data
    }

    static func save(_ key: Data) throws {
        let attributes: [CFString: Any] = [kSecValueData: key]
        var item = query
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

    /// Removes the stored hub key.
    @discardableResult
    static func delete() -> Bool {
        SecItemDelete(query as CFDictionary) == errSecSuccess
    }
}

// MARK: - Signing

/// This Mac's own Curve25519 signing key, kept in the Keychain beside the hub key and made on first use.
///
/// The hub key only lets a Mac talk to the hub; anyone holding it could post a made-up Mac. So each Mac signs its
/// grants and its setting changes, and the other Macs take them only from a Mac whose public key they pinned.
enum HubSigningKeyStore {
    private static var query: [CFString: Any] {
        var query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: "\(Bundle.main.bundleIdentifier ?? LocalSocket.appBundleIdentifier).failover",
            kSecAttrAccount: "signing-key",
        ]
        if KeychainClientRecordStorage.usesDataProtectionKeychain {
            query[kSecUseDataProtectionKeychain] = true
        }
        return query
    }

    /// The stored key, or a new one saved for next time if there is none. `nil` if the Keychain can't be read or
    /// written: a key that exists but can't be read now is never replaced, since the other Macs pinned it.
    static func loadOrCreate() -> Curve25519.Signing.PrivateKey? {
        var request = query
        request[kSecMatchLimit] = kSecMatchLimitOne
        request[kSecReturnData] = true
        var result: CFTypeRef?
        let found = SecItemCopyMatching(request as CFDictionary, &result)
        if found == errSecSuccess, let data = result as? Data,
            let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: data)
        {
            return key
        }
        guard found == errSecItemNotFound else {
            log.error("Couldn't read the hub signing key: \(found, privacy: .public)")
            return nil
        }
        let key = Curve25519.Signing.PrivateKey()
        var item = query
        item[kSecValueData] = key.rawRepresentation
        if KeychainClientRecordStorage.usesDataProtectionKeychain {
            item[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        }
        let status = SecItemAdd(item as CFDictionary, nil)
        guard status == errSecSuccess else {
            log.error("Couldn't save the hub signing key: \(status, privacy: .public)")
            return nil
        }
        return key
    }
}

/// The phone pairings that the owner's Macs share, so that a phone paired with one Mac is known to all of them.
struct HubPairings: Codable, Equatable, Sendable {
    static let maximumDevices = 32

    struct Device: Codable, Equatable, Sendable {
        var id: String
        var name: String
        var pairedAt: Date
        var key: Data
    }

    var devices: [Device] = []
    /// When each unpaired device was unpaired, so that another Mac doesn't bring it back.
    var removed: [String: Date] = [:]
    /// Fingerprints of the built-in keys that were unpaired. Missing from builds that don't know them.
    var unpairedKeys: [String]? = nil
}

/// Seals pairings from one Mac to another. They travel in the signed grant snapshot through the hub, which can read
/// everything else in it, so each copy is encrypted with a key that only the two Macs can derive.
enum HubPairingSeal {
    /// A Mac's key agreement key, derived from its signing key, so there is no second secret to keep.
    static func privateKey(for signing: Curve25519.Signing.PrivateKey) -> Curve25519.KeyAgreement.PrivateKey? {
        let raw = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: signing.rawRepresentation),
            info: Data("imcp-hub-pairing-agreement-v1".utf8),
            outputByteCount: 32
        )
        return try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: raw.withUnsafeBytes { Data($0) })
    }

    static func publicKey(of key: Curve25519.KeyAgreement.PrivateKey) -> String {
        key.publicKey.rawRepresentation.base64EncodedString()
    }

    /// The same pairings always seal to the same text, so an unchanged snapshot keeps its hash and isn't sent again.
    /// The nonce comes from the contents under a key of its own, so no nonce repeats for different contents.
    static func seal(
        _ pairings: HubPairings,
        from sender: String,
        to recipient: String,
        with key: Curve25519.KeyAgreement.PrivateKey,
        publicKey: String
    ) -> String? {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = .sortedKeys
        guard let keys = keys(from: sender, to: recipient, with: key, publicKey: publicKey),
            let text = try? encoder.encode(pairings),
            let nonce = try? ChaChaPoly.Nonce(
                data: Data(HMAC<SHA256>.authenticationCode(for: text, using: keys.nonce)).prefix(12)
            )
        else { return nil }
        return try? ChaChaPoly.seal(text, using: keys.seal, nonce: nonce).combined.base64EncodedString()
    }

    static func open(
        _ sealed: String,
        from sender: String,
        to recipient: String,
        with key: Curve25519.KeyAgreement.PrivateKey,
        publicKey: String
    ) -> HubPairings? {
        guard let keys = keys(from: sender, to: recipient, with: key, publicKey: publicKey),
            let data = Data(base64Encoded: sealed), let box = try? ChaChaPoly.SealedBox(combined: data),
            let text = try? ChaChaPoly.open(box, using: keys.seal)
        else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return try? decoder.decode(HubPairings.self, from: text)
    }

    private static func keys(
        from sender: String,
        to recipient: String,
        with key: Curve25519.KeyAgreement.PrivateKey,
        publicKey: String
    ) -> (seal: SymmetricKey, nonce: SymmetricKey)? {
        guard let raw = Data(base64Encoded: publicKey),
            let theirs = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: raw),
            let secret = try? key.sharedSecretFromKeyAgreement(with: theirs)
        else { return nil }
        // The names give each direction its own keys.
        func derive(_ use: String) -> SymmetricKey {
            secret.hkdfDerivedSymmetricKey(
                using: SHA256.self,
                salt: Data("imcp-hub-pairings-v1".utf8),
                sharedInfo: Data("\(use)|\(sender.utf8.count):\(sender)|\(recipient)".utf8),
                outputByteCount: 32
            )
        }
        return (derive("seal"), derive("nonce"))
    }
}

/// What a Mac signs for the hub, and the checks on what the other Macs signed.
///
/// Wire format: a Mac sends its public key as `signingKey` (base64 of the 32-byte raw key), the signature of its
/// grant snapshot as `grantsSignature`, and each setting change's signature as `sig` (base64 of the 64-byte
/// signature). The signed bytes name the Mac, so the hub can't relay one Mac's snapshot or setting as another's.
enum HubSigning {
    /// A shared setting stamped further ahead of this Mac's clock than this (milliseconds) is ignored.
    static let maximumClockLead: Double = 60_000

    /// A field whose length comes first, so that no two different sets of fields sign the same bytes.
    private static func field(_ text: String) -> String { "\(text.utf8.count):\(text)" }

    /// The bytes signed for a grant snapshot: the whole snapshot JSON (grants, tombstones, clients and access
    /// tokens) as uploaded, the Mac's name, and the snapshot's issue stamp, which only ever grows, so an older
    /// snapshot can't be replayed in place of a newer one.
    static func grantsMessage(node: String, issuedAt: Int64, json: String) -> Data {
        Data("imcp-hub-grants-v2\n\(field(node))\(field(String(issuedAt)))\(json)".utf8)
    }

    /// The bytes signed for the Macs' arrangement: the signing Mac's public key, its stamp in whole milliseconds,
    /// the serving order, the paused Macs, and the nicknames by node. The hub carries `signer` (the public key) and
    /// `sig` through raw, so the Macs can check the arrangement against their pinned keys.
    static func arrangementMessage(
        signer: String,
        updatedAt: Int64,
        order: [String],
        paused: [String],
        nicknames: [String: String],
        sources: [String] = []
    ) -> Data {
        let canonical = nicknames.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }
            .joined(separator: "\n")
        let orderPart = order.joined(separator: ",")
        let pausedPart = paused.joined(separator: ",")
        // v1 signs no sources, so arrangements stamped before sources existed still verify.
        // v2 adds the server order (Mac nodes and "ios") the owner chose.
        guard !sources.isEmpty else {
            let text =
                "imcp-hub-arrangement-v1\n\(field(signer))\(field(String(updatedAt)))"
                + "\(field(orderPart))\(field(pausedPart))\(field(canonical))"
            return Data(text.utf8)
        }
        let sourcesPart = sources.joined(separator: ",")
        let text =
            "imcp-hub-arrangement-v2\n\(field(signer))\(field(String(updatedAt)))"
            + "\(field(orderPart))\(field(pausedPart))\(field(canonical))\(field(sourcesPart))"
        return Data(text.utf8)
    }

    /// The bytes signed for one setting change: the Mac, the key, the value or its removal, and the exact stamp.
    static func settingMessage(node: String, key: String, value: String?, updatedAt: Double) -> Data {
        let valuePart = value.map { "v" + field($0) } ?? "n"
        return Data(
            "imcp-hub-setting-v1\n\(field(node))\(field(key))\(valuePart)\(updatedAt.bitPattern)".utf8
        )
    }

    static func publicKey(of key: Curve25519.Signing.PrivateKey) -> String {
        key.publicKey.rawRepresentation.base64EncodedString()
    }

    static func isPublicKey(_ text: String) -> Bool {
        guard let data = Data(base64Encoded: text) else { return false }
        return (try? Curve25519.Signing.PublicKey(rawRepresentation: data)) != nil
    }

    static func sign(_ message: Data, with key: Curve25519.Signing.PrivateKey) -> String? {
        (try? key.signature(for: message))?.base64EncodedString()
    }

    static func verify(_ signature: String?, message: Data, publicKey: String) -> Bool {
        guard let signature, let signatureData = Data(base64Encoded: signature),
            let keyData = Data(base64Encoded: publicKey),
            let key = try? Curve25519.Signing.PublicKey(rawRepresentation: keyData)
        else { return false }
        return key.isValidSignature(signatureData, for: message)
    }

    /// A short form of a public key for people to compare between Macs: the first 8 bytes of its SHA-256.
    static func fingerprint(_ publicKey: String) -> String {
        let digest = SHA256.hash(data: Data(base64Encoded: publicKey) ?? Data(publicKey.utf8))
        let hex = digest.prefix(8).map { String(format: "%02x", $0) }.joined()
        return stride(from: 0, to: hex.count, by: 4).map { offset in
            let start = hex.index(hex.startIndex, offsetBy: offset)
            return String(hex[start ..< hex.index(start, offsetBy: 4)])
        }
        .joined(separator: " ")
    }

    /// The shared settings that a trusted Mac signed and that aren't stamped more than a minute ahead of `now`.
    /// `keyFor` gives the key to check a Mac's signatures with, or `nil` for a Mac that isn't trusted.
    static func verifiedSettings(
        _ remote: [String: HubSettingEntry],
        now: Double,
        keyFor: (String) -> String?
    ) -> [String: HubSettingEntry] {
        remote.filter { key, entry in
            guard entry.updatedAt <= now + maximumClockLead, let node = entry.node, let publicKey = keyFor(node)
            else { return false }
            let message = settingMessage(node: node, key: key, value: entry.value, updatedAt: entry.updatedAt)
            return verify(entry.sig, message: message, publicKey: publicKey)
        }
    }

    /// Whether this arrangement was signed by a trusted Mac and isn't stamped more than a minute ahead of `now`.
    /// `keyFor` gives the key to check `signer`'s signature with, or `nil` for a signer that isn't trusted.
    static func verifiedArrangement(
        _ macs: HubMacs,
        now: Double,
        keyFor: (String) -> String?
    ) -> Bool {
        guard let signer = macs.signer, !signer.isEmpty, let sig = macs.sig, !sig.isEmpty,
            let updatedAt = macs.updatedAt, Double(updatedAt) <= now + maximumClockLead,
            let publicKey = keyFor(signer)
        else { return false }
        let message = arrangementMessage(
            signer: signer,
            updatedAt: updatedAt,
            order: macs.order,
            paused: macs.paused,
            nicknames: macs.nicknames,
            sources: macs.sources
        )
        return verify(sig, message: message, publicKey: publicKey)
    }
}

/// Whether this Mac takes another Mac's grants and settings.
enum HubPeerTrust: Equatable, Sendable {
    case trusted
    /// The Mac presents a key that nobody trusted yet.
    case notTrusted(fingerprint: String)
    /// The Mac presents a key other than the one pinned for it. Refused until the owner trusts the new key.
    case keyChanged(fingerprint: String)
    /// The Mac presents no key (a build from before signing), so nothing from it can be checked.
    case noKey
}

/// How a Mac's key came to be pinned.
enum HubTrustOrigin: String, Codable, Sendable {
    /// Trusted on first use, as one of the owner's Macs that the dev bootstrap names.
    case automatic
    /// Trusted by the owner in Settings.
    case owner
}

/// The newest grant snapshot this Mac took from another Mac.
struct HubAcceptedGrants: Codable, Equatable, Sendable {
    var issuedAt: Int64
    var hash: String
}

/// The public signing key pinned for each other Mac, kept on this Mac (not synced). It holds public keys only.
///
/// A Mac gets a pin in two ways: on first use, only for a Mac that the dev bootstrap names as the owner's and only if
/// no key was ever pinned for that name on this Mac; or when the owner presses Trust in Settings. A pin never changes
/// on its own, and after Forget or a key change only the owner pins again.
struct HubTrustStore: Codable, Equatable, Sendable {
    var pins: [String: String] = [:]
    /// Every name that ever had a pin here, so first-use pinning happens at most once per name.
    var everPinned: Set<String> = []
    var origins: [String: HubTrustOrigin] = [:]
    /// The newest grant snapshot taken from each Mac, so an older one can't be replayed.
    var acceptedGrants: [String: HubAcceptedGrants] = [:]

    static let defaultsKey = "hubTrustedSigningKeys"

    init() {}

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        pins = try container.decodeIfPresent([String: String].self, forKey: .pins) ?? [:]
        everPinned = try container.decodeIfPresent(Set<String>.self, forKey: .everPinned) ?? []
        everPinned.formUnion(pins.keys)
        origins = try container.decodeIfPresent([String: HubTrustOrigin].self, forKey: .origins) ?? [:]
        acceptedGrants =
            try container.decodeIfPresent([String: HubAcceptedGrants].self, forKey: .acceptedGrants) ?? [:]
    }

    static func load(from defaults: UserDefaults) -> HubTrustStore {
        defaults.data(forKey: defaultsKey).flatMap { try? JSONDecoder().decode(HubTrustStore.self, from: $0) }
            ?? HubTrustStore()
    }

    func save(to defaults: UserDefaults) {
        if let data = try? JSONEncoder().encode(self) { defaults.set(data, forKey: Self.defaultsKey) }
    }

    /// The key to check `node`'s signatures with: its pinned key, unless the Mac now presents a different one.
    func verifyingKey(for node: String, presented: String?) -> String? {
        guard let pinned = pins[node] else { return nil }
        if let presented, presented != pinned { return nil }
        return pinned
    }

    func trust(of node: String, presented: String?) -> HubPeerTrust {
        switch (pins[node], presented) {
        case (nil, nil): .noKey
        case (nil, let key?): .notTrusted(fingerprint: HubSigning.fingerprint(key))
        case (let pinned?, let key?) where key != pinned: .keyChanged(fingerprint: HubSigning.fingerprint(key))
        default: .trusted
        }
    }

    /// Pins `key` for `node` on first use if `node` is one of `allowed` and never had a pin here. Returns whether it
    /// did.
    mutating func pinOnFirstUse(_ node: String, key: String, allowed: Set<String>) -> Bool {
        guard allowed.contains(node), pins[node] == nil, !everPinned.contains(node), HubSigning.isPublicKey(key)
        else { return false }
        pin(node, key: key, origin: .automatic)
        return true
    }

    mutating func pin(_ node: String, key: String, origin: HubTrustOrigin) {
        pins[node] = key
        everPinned.insert(node)
        origins[node] = origin
    }

    /// Drops the pin. The name stays in ``everPinned``, so it is never pinned again on first use.
    @discardableResult
    mutating func unpin(_ node: String) -> Bool {
        origins[node] = nil
        return pins.removeValue(forKey: node) != nil
    }
}

// MARK: - Synced settings

/// The settings that every Mac shares through the hub.
///
/// In: services on or off, tool switches, each service's "Allow tools that make changes", Approve automatically,
/// Show cards only for changes, connection notifications and muted apps, Approve on iPhone and its full-access choice,
/// the iPhone's activity history, and the calendar and reminder list choices.
/// Out (per Mac): the hub identity, the tunnel, shared Files folders, and Terminal.
enum SyncedSettings {
    /// The owner's server order (Mac node names and "ios"), shared like the other preferences.
    static let serverOrderKey = "serverSourceOrder"

    static let serviceKeys: [String] = [
        "alarmsEnabled", "calendarEnabled", "captureEnabled", "contactsEnabled", "deviceEnabled", "filesEnabled",
        "healthEnabled",
        "homeEnabled", "locationEnabled", "mapsEnabled", "mailEnabled", "messagesEnabled", "musicEnabled",
        "notesEnabled", "phoneEnabled", "photosEnabled", "remindersEnabled", "safariEnabled", "shortcutsEnabled",
        "utilitiesEnabled", "voiceMemosEnabled", "voicemailEnabled", "weatherEnabled",
    ]

    /// Calendar and reminder list choices name calendars by identifier, which differs between Macs,
    /// so they travel by account and title instead (see ``CalendarPortability``).
    static let calendarKeys: Set<String> = [CalendarSelectionStore.key, CalendarSelectionStore.reminderListsKey]

    static let keys: Set<String> = Set(serviceKeys).union([
        "notesPrivateEnabled",
        "remindersPrivateEnabled",
        "disabledTools",
        Unattended.defaultsKey,
        MessageDrafts.sendsFromCardKey,
        ConnectionNotificationMode.defaultsKey,
        MutedConnectionApps.defaultsKey,
        RemoteApprovals.defaultsKey,
        RemoteApprovals.fullAccessDefaultsKey,
        MobileService.activityHistoryKey,
        AppWidget.cardModeKey,
        SiriWrites.defaultsKey,
        NotesWorkspaceSettings.key,
    ]).union(calendarKeys)
        .union(Set(MobileDomain.allCases.map(\.preferenceKey)))
        .union(Set(MobileDomain.allCases.map(\.preferenceTimeKey)))
        .union([serverOrderKey])

    static let prefixes = [ServiceWrites.settingKey(forService: "")]
    /// Terminal's settings stay on each Mac, including its "Allow tools that make changes".
    static let excluded: Set<String> = [ServiceWrites.settingKey(forService: String(describing: TerminalService.self))]

    static func isSynced(_ key: String) -> Bool {
        guard !excluded.contains(key) else { return false }
        return keys.contains(key) || prefixes.contains { key.hasPrefix($0) && key.count > $0.count }
    }

    /// The synced keys that `defaults` holds a value for, plus the fixed ones.
    static func candidateKeys(in defaults: UserDefaults) -> Set<String> {
        keys.union(defaults.dictionaryRepresentation().keys.filter(isSynced))
    }

    /// A value as the hub carries it: a base64 binary property list, so every property-list type survives.
    static func encode(_ object: Any?) -> String? {
        guard let object,
            let data = try? PropertyListSerialization.data(fromPropertyList: ["v": object], format: .binary, options: 0)
        else { return nil }
        return data.base64EncodedString()
    }

    static func decode(_ text: String) -> Any? {
        guard let data = Data(base64Encoded: text),
            let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { return nil }
        return plist["v"]
    }
}

/// Calendars and reminder lists named by account and title, which match across Macs, in place of identifiers.
struct CalendarNames: Equatable, Sendable {
    var nameForID: [String: String] = [:]
    var idForName: [String: String] = [:]

    init(_ pairs: [(id: String, name: String)]) {
        for pair in pairs {
            nameForID[pair.id] = pair.name
            if idForName[pair.name] == nil { idForName[pair.name] = pair.id }
        }
    }

    static func name(account: String, title: String) -> String { "\(account)\u{1F}\(title)" }
}

enum CalendarPortability {
    private struct Portable: Codable {
        var showsNewCalendars: Bool
        var selected: [String]
        var deselected: [String]
    }

    /// The stored selection with names in place of identifiers. A calendar this Mac no longer has is left out.
    static func portable(_ data: Data, names: CalendarNames) -> Data? {
        guard let selection = try? JSONDecoder().decode(CalendarSelection.self, from: data) else { return nil }
        let portable = Portable(
            showsNewCalendars: selection.showsNewCalendars,
            selected: selection.selected.compactMap { names.nameForID[$0] }.sorted(),
            deselected: selection.deselected.compactMap { names.nameForID[$0] }.sorted()
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try? encoder.encode(portable)
    }

    /// A selection from another Mac with this Mac's identifiers. A calendar this Mac doesn't have is left out.
    static func local(_ data: Data, names: CalendarNames) -> Data? {
        guard let portable = try? JSONDecoder().decode(Portable.self, from: data) else { return nil }
        let selection = CalendarSelection(
            showsNewCalendars: portable.showsNewCalendars,
            selected: Set(portable.selected.compactMap { names.idForName[$0] }),
            deselected: Set(portable.deselected.compactMap { names.idForName[$0] })
        )
        return try? JSONEncoder().encode(selection)
    }

    private static let sharedStore = EKEventStore()
    private static let cachedNamesLock = OSAllocatedUnfairLock<
        (eventAuth: EKAuthorizationStatus, reminderAuth: EKAuthorizationStatus, names: [String: CalendarNames])?
    >(initialState: nil)
    private static let eventStoreObserver: any NSObjectProtocol = NotificationCenter.default.addObserver(
        forName: .EKEventStoreChanged,
        object: sharedStore,
        queue: nil
    ) { _ in
        cachedNamesLock.withLock { $0 = nil }
    }

    /// This Mac's calendars and reminder lists, or `nil` for a kind iMCP can't read, whose choice then isn't synced.
    static func currentNames(store: EKEventStore? = nil) -> [String: CalendarNames] {
        let eventAuth = EKEventStore.authorizationStatus(for: .event)
        let reminderAuth = EKEventStore.authorizationStatus(for: .reminder)
        if store == nil {
            _ = eventStoreObserver
            if let cached = cachedNamesLock.withLock({ $0 }),
                cached.eventAuth == eventAuth, cached.reminderAuth == reminderAuth
            {
                return cached.names
            }
        }
        let activeStore = store ?? sharedStore
        var result: [String: CalendarNames] = [:]
        let kinds: [(String, EKEntityType, EKAuthorizationStatus)] = [
            (CalendarSelectionStore.key, .event, eventAuth),
            (CalendarSelectionStore.reminderListsKey, .reminder, reminderAuth),
        ]
        for (key, type, auth) in kinds where auth == .fullAccess {
            result[key] = CalendarNames(
                activeStore.calendars(for: type).map {
                    (id: $0.calendarIdentifier, name: CalendarNames.name(account: $0.source.title, title: $0.title))
                }
            )
        }
        if store == nil {
            let snapshot = result
            cachedNamesLock.withLock { $0 = (eventAuth, reminderAuth, snapshot) }
        }
        return result
    }
}

/// One setting as this Mac reports it: its encoded value, or `nil` once it was removed.
struct HubSettingChange: Codable, Equatable, Sendable {
    var key: String
    var value: String?
    /// Milliseconds since 1970.
    var updatedAt: Double
    /// This Mac's signature over the change (see ``HubSigning/settingMessage(node:key:value:updatedAt:)``).
    var sig: String? = nil

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(key, forKey: .key)
        try container.encode(value, forKey: .value)  // null, not left out: the hub reads null as a removal
        try container.encode(updatedAt, forKey: .updatedAt)
        try container.encodeIfPresent(sig, forKey: .sig)
    }
}

/// One setting as the hub holds it.
struct HubSettingEntry: Codable, Equatable, Sendable {
    var value: String?
    var updatedAt: Double
    var node: String?
    /// The signature of the Mac named by `node`. An entry without one that verifies is never taken.
    var sig: String? = nil
}

/// What this Mac knows about the shared settings, kept between launches (not synced).
///
/// Each synced key has the value this Mac last reported or took, and the time of that change.
/// The latest change wins, here and in the hub.
struct HubSettingsState: Codable, Equatable, Sendable {
    var values: [String: String?] = [:]
    var stamps: [String: Double] = [:]
    /// Keys changed here that the hub hasn't acknowledged.
    var unsent: Set<String> = []
    var hasSynced = false

    static let defaultsKey = "hubSettingsState"

    /// Records the keys whose local value changed since the last look.
    ///
    /// On a Mac's first sync its existing values get an old stamp (`firstStamp`), so the values that the other
    /// Macs already share win over a Mac that just joined.
    mutating func recordLocal(_ local: [String: String?], now: Double, firstStamp: Double) {
        for key in Set(local.keys).union(values.keys) {
            let current = local[key] ?? nil
            if let known = values[key] {
                guard known != current else { continue }
                values[key] = .some(current)
                stamps[key] = now
                unsent.insert(key)
            } else if current != nil {
                values[key] = .some(current)
                stamps[key] = hasSynced ? now : firstStamp
                unsent.insert(key)
            }
        }
    }

    /// The changes to send.
    var pendingChanges: [HubSettingChange] {
        unsent.sorted().map { HubSettingChange(key: $0, value: values[$0] ?? nil, updatedAt: stamps[$0] ?? 0) }
    }

    mutating func markSent(_ keys: [String]) {
        unsent.subtract(keys)
        hasSynced = true
    }

    /// Takes each shared value that is newer than this Mac's. Returns the values to write here, `nil` to remove.
    mutating func takeRemote(_ remote: [String: HubSettingEntry], isSynced: (String) -> Bool) -> [String: String?] {
        var writes: [String: String?] = [:]
        for (key, entry) in remote where isSynced(key) {
            guard entry.updatedAt > (stamps[key] ?? -1) else { continue }
            stamps[key] = entry.updatedAt
            unsent.remove(key)
            let known = values[key] ?? nil
            if values[key] == nil || known != entry.value {
                values[key] = .some(entry.value)
                writes[key] = .some(entry.value)
            }
        }
        return writes
    }

    /// After shared values were written, notes what the keys read back as here, so that a value that reads back
    /// differently (a calendar this Mac doesn't have, say) isn't mistaken for a change made here.
    mutating func settle(_ local: [String: String?], keys: some Sequence<String>) {
        for key in keys { values[key] = .some(local[key] ?? nil) }
    }
}

// MARK: - Hub protocol

struct HubSyncRequest: Encodable, Sendable {
    var node: String
    var role: HubRole
    var build: String
    var settings: [HubSettingChange]
    /// This Mac's OAuth snapshot as JSON, only when it changed since the hub last took it.
    var grants: String?
    var grantsHash: String?
    /// This Mac's signature over `grants` (see ``HubSigning/grantsMessage(node:issuedAt:json:)``).
    var grantsSignature: String?
    /// When this Mac issued `grants`, in whole milliseconds since 1970; signed with them and always growing.
    var grantsIssuedAt: Int64?
    /// The grant hash of each other Mac that this Mac already merged, so the hub leaves those out.
    var knownGrants: [String: String]
    /// This Mac's public signing key, which the hub relays to the other Macs.
    var signingKey: String?
    /// The mobile domains this Mac's paired phone serves, for the hub's routing. Omitted when there are none.
    var mobileDomains: [String]? = nil
    /// False while this Mac's `cloudflared` isn't connected, so its sessions may move. Omitted when unknown, which
    /// counts as ready.
    var tunnelReady: Bool? = nil
    /// True once this Mac is going to sleep, so the hub counts it as gone at once.
    var leaving: Bool? = nil
}

/// How long a Mac has been awake without a break. macOS wakes a sleeping Mac for some seconds at a time, up to dozens
/// of times an hour, and tells apps nothing about it. Awake time alone would add those up.
struct AwakeStreak {
    private(set) var length: Duration = .zero

    /// Adds a stretch of `elapsed` time, of which the Mac was awake for `awake`.
    mutating func add(elapsed: Duration, awake: Duration) {
        length = elapsed - awake > .seconds(1) ? .zero : length + awake
    }
}

struct HubPeer: Decodable, Equatable, Sendable {
    var node: String
    var role: String?
    /// Milliseconds since 1970.
    var lastSeen: Double?
    var grantsHash: String?
    var grants: String?
    var grantsSignature: String?
    var grantsIssuedAt: Int64?
    /// The public signing key the Mac sent with its last sync.
    var signingKey: String?
    /// The mobile domains the Mac's paired phone serves, when it advertised any with its last sync.
    var mobileDomains: [String]?
}

struct HubSyncResponse: Decodable, Sendable {
    var now: Double
    var settings: [String: HubSettingEntry]
    var peers: [HubPeer]
    /// The Mac that the hub sends requests to now.
    var serving: String?
    /// The Macs the hub tries for a request, best first.
    var order: [String]?
    /// The Macs' arrangement from Settings.
    var macs: HubMacs?
    /// True when the hub skipped storing this sync's grants snapshot (e.g. stamped too far ahead).
    var grantsSkipped: Bool? = nil
}

/// How the Macs are arranged in Settings, kept by the hub and shared by every Mac: the order they serve in,
/// the ones paused (in the hub for settings, sent no requests), and their nicknames.
struct HubMacs: Codable, Equatable, Sendable {
    var order: [String] = []
    /// The owner's server order: Mac node names and "ios" for the iOS app, best first.
    /// Empty in arrangements from before server ordering existed.
    var sources: [String] = []
    var paused: [String] = []
    var nicknames: [String: String] = [:]
    /// The signing Mac's public key, when the arrangement was signed (see ``HubSigning/arrangementMessage``).
    var signer: String? = nil
    /// The arrangement's signature: base64 of the 64-byte signature over the signed bytes.
    var sig: String? = nil
    /// When the signing Mac stamped the arrangement, in whole milliseconds since 1970.
    var updatedAt: Int64? = nil

    enum CodingKeys: String, CodingKey {
        case order, sources, paused, nicknames, signer, sig, updatedAt
    }

    static let maximumNicknameLength = 60

    /// The name to show for `node`: its nickname, or the node name.
    func name(for node: String) -> String {
        nicknames[node].flatMap { $0.isEmpty ? nil : $0 } ?? node
    }

    func isPaused(_ node: String) -> Bool { paused.contains(node) }

    /// `nodes` in the order set here, the ones it doesn't name after them in the order given.
    func arranged(_ nodes: [String]) -> [String] {
        let known = order.filter(nodes.contains)
        return known + nodes.filter { !known.contains($0) }
    }

    /// What a remote client is told about the Mac that answered, when there are others: which Mac made a change
    /// or couldn't do what was asked, and for any call, that this Mac stands in for the one that comes first.
    func answerNote(from node: String, among others: [String], isWrite: Bool, failed: Bool = false) -> String? {
        let nodes = [node] + others.filter { $0 != node }
        guard nodes.count > 1, let first = arranged(nodes).first(where: { !isPaused($0) }) else { return nil }
        if !order.isEmpty, first != node {
            return
                "Answered by \(name(for: node)), which is standing in because \(name(for: first)) couldn't be reached. Its files, permissions and recent changes can differ. Tell the user before you change anything on it."
        }
        if failed { return "This came from \(name(for: node))." }
        return isWrite ? "Done on \(name(for: node))." : nil
    }

    /// A nickname as the hub keeps it: one line, without control characters, at most 60 characters.
    static func cleanNickname(_ text: String) -> String {
        var kept = String.UnicodeScalarView()
        kept.append(contentsOf: text.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) })
        return String(String(kept).trimmingCharacters(in: .whitespaces).prefix(maximumNicknameLength))
    }
}

extension HubMacs {
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        order = try container.decodeIfPresent([String].self, forKey: .order) ?? []
        sources = try container.decodeIfPresent([String].self, forKey: .sources) ?? []
        paused = try container.decodeIfPresent([String].self, forKey: .paused) ?? []
        nicknames = try container.decodeIfPresent([String: String].self, forKey: .nicknames) ?? [:]
        signer = try container.decodeIfPresent(String.self, forKey: .signer)
        sig = try container.decodeIfPresent(String.self, forKey: .sig)
        updatedAt = try container.decodeIfPresent(Int64.self, forKey: .updatedAt)
    }
}

struct HubClient: Sendable {
    typealias Transport = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    enum HubError: LocalizedError, Equatable {
        case badStatus(Int)
        case tooLarge

        var errorDescription: String? {
            switch self {
            case .badStatus(401), .badStatus(404): "The hub didn't accept this Mac's key."
            case .badStatus(let code): "The hub answered with HTTP \(code)."
            case .tooLarge: "The hub's answer was larger than iMCP+ reads."
            }
        }
    }

    static let path = "/.well-known/imcp-hub/sync"
    static let timeout: TimeInterval = 10
    static let maximumResponseBytes = 8 * 1024 * 1024

    var host: String
    var token: String
    var transport: Transport

    static func defaultTransport() -> Transport {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout * 2
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        let session = URLSession(configuration: configuration)
        let limit = maximumResponseBytes
        return { request in
            final class BoundedDataDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
                private let limit: Int
                private let lock = NSLock()
                private var data = Data()
                private var response: URLResponse?
                private var overflowed = false
                private var continuation: CheckedContinuation<(Data, URLResponse), Error>?

                init(limit: Int, continuation: CheckedContinuation<(Data, URLResponse), Error>) {
                    self.limit = limit
                    self.continuation = continuation
                }

                func finish(_ result: Result<(Data, URLResponse), Error>) {
                    let cont = lock.withLock { () -> CheckedContinuation<(Data, URLResponse), Error>? in
                        defer { continuation = nil }
                        return continuation
                    }
                    cont?.resume(with: result)
                }

                func urlSession(
                    _ session: URLSession,
                    dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
                ) {
                    if response.expectedContentLength > Int64(limit) {
                        lock.withLock { overflowed = true }
                        completionHandler(.cancel)
                        finish(.failure(HubError.tooLarge))
                        return
                    }
                    lock.withLock {
                        self.response = response
                        if response.expectedContentLength > 0 {
                            data.reserveCapacity(Int(response.expectedContentLength))
                        }
                    }
                    completionHandler(.allow)
                }

                func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
                    let exceeded = lock.withLock { () -> Bool in
                        if data.count + chunk.count > limit {
                            overflowed = true
                            return true
                        }
                        data.append(chunk)
                        return false
                    }
                    if exceeded {
                        dataTask.cancel()
                        finish(.failure(HubError.tooLarge))
                    }
                }

                func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
                    let (didOverflow, payload, resp) = lock.withLock { (overflowed, data, response) }
                    if didOverflow {
                        finish(.failure(HubError.tooLarge))
                    } else if let error {
                        finish(.failure(error))
                    } else if let resp {
                        finish(.success((payload, resp)))
                    } else {
                        finish(.failure(URLError(.badServerResponse)))
                    }
                }
            }

            final class ActiveTaskBox: @unchecked Sendable {
                private let lock = NSLock()
                private var task: URLSessionDataTask?
                private var cancelled = false
                func set(_ task: URLSessionDataTask) -> Bool {
                    lock.withLock {
                        if cancelled { return false }
                        self.task = task
                        return true
                    }
                }
                func cancel() {
                    let taskToCancel = lock.withLock { () -> URLSessionDataTask? in
                        cancelled = true
                        return task
                    }
                    taskToCancel?.cancel()
                }
            }
            let taskBox = ActiveTaskBox()
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    let delegate = BoundedDataDelegate(limit: limit, continuation: continuation)
                    let task = session.dataTask(with: request)
                    task.delegate = delegate
                    if taskBox.set(task) {
                        task.resume()
                    } else {
                        task.delegate = nil
                        task.cancel()
                        delegate.finish(.failure(CancellationError()))
                    }
                }
            } onCancel: {
                taskBox.cancel()
            }
        }
    }

    func sync(_ body: HubSyncRequest) async throws -> HubSyncResponse {
        try JSONDecoder().decode(HubSyncResponse.self, from: try await post(Self.path, body))
    }

    /// Replaces the Macs' arrangement. Returns it as the hub stored it.
    func setMacs(_ macs: HubMacs) async throws -> HubMacs {
        struct Reply: Decodable { var macs: HubMacs }
        return try JSONDecoder().decode(Reply.self, from: try await post("/.well-known/imcp-hub/macs", macs)).macs
    }

    /// Drops a Mac from the hub: its heartbeat, grants and place in the arrangement.
    func forget(_ node: String) async throws {
        _ = try await post("/.well-known/imcp-hub/forget", ["node": node])
    }

    private func post(_ path: String, _ body: some Encodable) async throws -> Data {
        guard let url = URL(string: "https://\(host)\(path)") else { throw URLError(.badURL) }
        var request = URLRequest(url: url, timeoutInterval: Self.timeout)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.httpBody = try JSONEncoder().encode(body)
        let (data, response) = try await transport(request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        guard http.statusCode == 200 else { throw HubError.badStatus(http.statusCode) }
        return data
    }
}

// MARK: - Controller

/// Keeps this Mac in the hub: heartbeats, shared settings and shared OAuth grants. Always on; it needs only the key.
@MainActor
final class HubController: ObservableObject {
    struct PeerStatus: Equatable, Identifiable {
        var node: String
        var lastSeen: Date?
        /// The public signing key the Mac presents.
        var signingKey: String?
        var trust: HubPeerTrust = .noKey
        /// The mobile domains the Mac's paired phone serves.
        var mobileDomains: [String] = []
        var id: String { node }
    }

    /// Set once this Mac has re-sent its settings signed, after updating from a build that didn't sign them.
    static let resignedDefaultsKey = "hubSettingsResigned"

    /// Whether this Mac has applied a signed arrangement (kept here only, never synced). An unsigned arrangement
    /// is taken only until then, so nothing unverified can replace a signed one afterwards.
    static let appliedSignedArrangementDefaultsKey = "hubAppliedSignedArrangement"
    static let acceptedArrangementUpdatedAtDefaultsKey = "hubAcceptedArrangementUpdatedAt"

    var hasAppliedSignedArrangement: Bool {
        get { defaults.bool(forKey: Self.appliedSignedArrangementDefaultsKey) }
        set { defaults.set(newValue, forKey: Self.appliedSignedArrangementDefaultsKey) }
    }

    var lastAcceptedArrangementUpdatedAt: Int64 {
        get { Int64(defaults.integer(forKey: Self.acceptedArrangementUpdatedAtDefaultsKey)) }
        set { defaults.set(Int(newValue), forKey: Self.acceptedArrangementUpdatedAtDefaultsKey) }
    }

    struct SyncTiming: Sendable {
        var interval: Duration = .seconds(10)
        /// After it was told that the Mac goes to sleep, the loop starts again by itself once the Mac has been awake
        /// this long without a break, in case the notice of a wake never came.
        var awakeBeforeResuming: Duration = .seconds(300)
    }

    /// What to tell a remote client about this Mac's answer, or nil when there is nothing to tell.
    func answerNote(isWrite: Bool, failed: Bool) -> String? {
        guard let node = identity?.node else { return nil }
        return macs.answerNote(from: node, among: peers.map(\.node), isWrite: isWrite, failed: failed)
    }

    @Published private(set) var identity: HubIdentity?
    @Published private(set) var hasKey: Bool
    @Published private(set) var lastSync: Date?
    @Published private(set) var serving: String?
    @Published private(set) var peers: [PeerStatus] = []
    @Published private(set) var lastError: String?
    /// The Macs' arrangement as the hub last gave it.
    @Published private(set) var macs = HubMacs() {
        // Mirrored so MobileService routing can read the paused sources from defaults.
        didSet { defaults.set(macs.paused, forKey: MobileService.sourcePausedKey) }
    }
    /// The signing keys this Mac pinned for the other Macs.
    @Published private(set) var trustStore: HubTrustStore

    /// The Macs that the owner wants to hear about when they go offline. Kept on this Mac only.
    @Published private(set) var macsReportedOffline: Set<String>
    /// Called with the title and text of a notification about another Mac, and that Mac's name in the hub.
    var onMacNotification: ((_ title: String, _ text: String, _ node: String) -> Void)?
    private var offlineWatch = MacOfflineWatch()

    /// Fires for what Settings shows outside its hub section, which watches this controller itself. When this Mac
    /// last synced and when each other Mac was last seen change with every sync, so they aren't part of it.
    var settingsWillChange: AnyPublisher<Void, Never> {
        let peers = $peers.map { peers in
            peers.map { peer in
                var peer = peer
                peer.lastSeen = nil
                return peer
            }
        }
        return Publishers.MergeMany(
            $identity.removeDuplicates().dropFirst().map { _ in }.eraseToAnyPublisher(),
            $hasKey.removeDuplicates().dropFirst().map { _ in }.eraseToAnyPublisher(),
            $serving.removeDuplicates().dropFirst().map { _ in }.eraseToAnyPublisher(),
            peers.removeDuplicates().dropFirst().map { _ in }.eraseToAnyPublisher(),
            $lastError.removeDuplicates().dropFirst().map { _ in }.eraseToAnyPublisher(),
            $macs.removeDuplicates().dropFirst().map { _ in }.eraseToAnyPublisher(),
            $trustStore.removeDuplicates().dropFirst().map { _ in }.eraseToAnyPublisher()
        )
        .eraseToAnyPublisher()
    }

    /// Publishes a value only if it changed, because most syncs bring back what is already here.
    private func update<Value: Equatable>(_ path: ReferenceWritableKeyPath<HubController, Value>, to value: Value) {
        if self[keyPath: path] != value { self[keyPath: path] = value }
    }

    /// Called with the keys of shared settings that were written here, so that the server picks them up.
    var onSettingsApplied: ((Set<String>) -> Void)?

    /// The mobile domains this Mac's paired phone serves now, advertised to the hub with each sync.
    var mobileDomainsProvider: (@MainActor () async -> [String])?

    /// This Mac's phone pairings, to share with the Macs it trusts.
    var pairingsProvider: (@MainActor () async -> HubPairings)?
    /// Called with the pairings that another trusted Mac shared.
    var onPairings: (@MainActor (HubPairings) async -> Void)?
    /// Pairings opened during a sync, to hand over once it has merged everything.
    private var receivedPairings: [HubPairings] = []
    /// The key agreement keys that trusted Macs sent in their signed snapshots, by node.
    private static let pairingKeysDefaultsKey = "hubPairingKeys"

    private let defaults: UserDefaults
    private let tunnel: CloudflareTunnelController
    private let oauth: OAuthAuthority
    private let transport: HubClient.Transport
    private let calendarNames: @MainActor () -> [String: CalendarNames]
    private let computerName: String?
    private let publicResources: (@MainActor () -> Set<String>)?
    private var key: Data?
    private var state: HubSettingsState
    /// What `state` was when it was last written to the defaults.
    private var savedState: HubSettingsState?
    private var lastUploadedGrantsHash: String?
    private var knownGrants: [String: String] = [:]
    private var loop: Task<Void, Never>?
    private let syncTiming: SyncTiming
    private let workspaceNotifications: NotificationCenter
    private var sleepObservers: [any NSObjectProtocol] = []
    /// Set from the notice that the Mac goes to sleep until it is awake for good.
    private var isGoingToSleep = false
    /// Set once the hub has answered a sync that said this Mac is leaving, until the next one is sent.
    private var hubKnowsLeaving = false
    private var isSyncing = false
    private var startedSyncs = 0
    private var finishedSyncs = 0
    private var signingKey: Curve25519.Signing.PrivateKey?
    /// The Macs that are trusted on first use: the owner's Macs as the dev bootstrap names them.
    private let autoTrustedNodes: Set<String>
    /// The last issue stamp this Mac gave its grants, so the next is always later even if the clock steps back.
    private var lastGrantsIssuedAt: Int64 = 0
    /// How many syncs in a row each setting change didn't take at the hub.
    private var settingRetries: [String: Int] = [:]
    /// Syncs to keep re-sending a change that didn't take, restamped each time. Ten syncs outlast the 60 s that a
    /// planted entry can be stamped ahead.
    static let maximumSettingRetries = 10
    /// Skipped settings and grant snapshots already logged, so a refused one isn't logged every sync.
    private var reportedSkips: Set<String> = []
    /// The signer of the hub's arrangement when this Mac didn't take it.
    private var refusedArranger: String?
    /// Cached sealed pairings so steady-state 10s syncs skip redundant Curve25519 + ChaChaPoly sealing.
    private var cachedSealedPairings:
        (node: String, pairings: HubPairings, trusted: [String: String], sealed: [String: String])?
    /// Cached Ed25519 verification result for unchanged remote settings + verifying keys.
    private var cachedVerifiedSettings:
        (
            remote: [String: HubSettingEntry], keys: [String: String], verified: [String: HubSettingEntry]
        )?

    init(
        tunnel: CloudflareTunnelController,
        defaults: UserDefaults = .standard,
        oauth: OAuthAuthority = .shared,
        transport: @escaping HubClient.Transport = HubClient.defaultTransport(),
        computerName: String? = LocalHostName.localizedName,
        calendarNames: @escaping @MainActor () -> [String: CalendarNames] = { CalendarPortability.currentNames() },
        publicResources: (@MainActor () -> Set<String>)? = nil,
        autoTrustedNodes: Set<String>? = nil,
        syncTiming: SyncTiming = SyncTiming(),
        workspaceNotifications: NotificationCenter = NSWorkspace.shared.notificationCenter
    ) {
        self.syncTiming = syncTiming
        self.workspaceNotifications = workspaceNotifications
        self.autoTrustedNodes = autoTrustedNodes ?? HubController.bootstrapNodes
        self.publicResources = publicResources
        self.tunnel = tunnel
        self.defaults = defaults
        self.oauth = oauth
        self.transport = transport
        self.calendarNames = calendarNames
        self.computerName = computerName

        var storedKey = defaults === UserDefaults.standard ? HubKeyStore.load() : nil
        if defaults === UserDefaults.standard {
            DevBootstrap.seedHubIfNeeded(defaults: defaults, computerName: computerName) { secret in
                if storedKey == nil, let key = HubKeyStore.key(fromBase64: secret) {
                    try? HubKeyStore.save(key)
                    storedKey = key
                }
            }
            // The bootstrap is the only source of the hub key, so a build that carries a different key replaces
            // the stored one. That is how the key is rotated: update the bootstrap and install the build.
            if DevBootstrap.isConfigured, let secret = DevBootstrap.failoverSecretBase64,
                let key = HubKeyStore.key(fromBase64: secret), let existing = storedKey, existing != key
            {
                try? HubKeyStore.save(key)
                storedKey = key
                log.notice("Took a new hub key from the bootstrap")
            }
        }
        // Tests run with their own defaults and a key that lives only as long as the controller.
        self.signingKey =
            defaults === UserDefaults.standard ? HubSigningKeyStore.loadOrCreate() : Curve25519.Signing.PrivateKey()
        self.trustStore = HubTrustStore.load(from: defaults)
        self.macsReportedOffline = Set(defaults.stringArray(forKey: MacOfflineWatch.defaultsKey) ?? [])
        self.key = storedKey
        self.hasKey = storedKey != nil
        self.identity = HubIdentity.resolve(defaults: defaults, computerName: computerName)
        self.savedState =
            defaults.data(forKey: HubSettingsState.defaultsKey)
            .flatMap { try? JSONDecoder().decode(HubSettingsState.self, from: $0) }
        self.state = savedState ?? HubSettingsState()
        tunnel.configureHub(nodeHostname: identity?.nodeHost)
        observeSleep()
    }

    deinit {
        for observer in sleepObservers { workspaceNotifications.removeObserver(observer) }
    }

    /// For tests: a key that isn't in the Keychain.
    func useKey(_ key: Data) {
        self.key = key
        hasKey = true
    }

    /// For tests: a signing key that isn't in the Keychain.
    func useSigningKey(_ key: Curve25519.Signing.PrivateKey) {
        signingKey = key
    }

    /// The owner's Macs as the dev bootstrap names them, which are trusted on first use.
    static var bootstrapNodes: Set<String> {
        guard DevBootstrap.isEnabled else { return [] }
        return Set([DevBootstrap.failoverPrimary, DevBootstrap.failoverFallback].compactMap { $0 })
    }

    /// This Mac's public signing key, as the other Macs see it.
    var signingPublicKey: String? { signingKey.map(HubSigning.publicKey(of:)) }

    /// A join code for another Mac to join this hub, when this Mac joined one and has its key.
    var joinCode: String? {
        guard let identity else { return nil }
        guard let stored = key ?? (defaults === UserDefaults.standard ? HubKeyStore.load() : nil) else { return nil }
        return HubIdentity.joinCode(domain: identity.domain, token: stored)
    }

    /// Writes the join defaults for `domain` (and `name`, sanitized, when it gives one). Split from the Keychain
    /// write so tests can check this half with their own defaults.
    nonisolated static func writeJoinDefaults(domain: String, name: String?, defaults: UserDefaults) {
        defaults.set(FunnelPolicy.normalizedHost(domain), forKey: HubIdentity.DefaultsKey.nodeDomain)
        if let name, let sanitized = RemoteAccessServer.sanitizedHostname(name), !sanitized.isEmpty {
            defaults.set(sanitized, forKey: HubIdentity.DefaultsKey.ownNode)
        }
    }

    /// Clears the join defaults `join` wrote.
    nonisolated static func clearJoinDefaults(defaults: UserDefaults) {
        defaults.removeObject(forKey: HubIdentity.DefaultsKey.nodeDomain)
        defaults.removeObject(forKey: HubIdentity.DefaultsKey.ownNode)
    }

    /// Re-reads this Mac's hub identity after a join or a leave, and gives the tunnel its new address. Identity
    /// is only resolved while a domain is stored, so leaving a hub stops it instead of falling back to the
    /// bootstrap's domain.
    private func reloadIdentity() {
        if defaults.string(forKey: HubIdentity.DefaultsKey.nodeDomain) != nil {
            identity = HubIdentity.resolve(defaults: defaults, computerName: computerName)
        } else {
            identity = nil
        }
        tunnel.configureHub(nodeHostname: identity?.nodeHost)
    }

    /// Joins the hub named by a join code, storing its key and this Mac's name when one is given, then restarts
    /// hub sync. Returns whether this Mac joined.
    @discardableResult
    func join(code: String, name: String? = nil) async -> Bool {
        guard let parsed = HubIdentity.parseJoinCode(code) else {
            lastError = "That join code isn't valid. Copy it again from the other Mac."
            return false
        }
        if defaults === UserDefaults.standard {
            do {
                try HubKeyStore.save(parsed.token)
            } catch {
                lastError = error.localizedDescription
                return false
            }
        }
        key = parsed.token
        hasKey = true
        Self.writeJoinDefaults(domain: parsed.domain, name: name, defaults: defaults)
        reloadIdentity()
        guard identity != nil else {
            lastError = "iMCP+ couldn't use that join code to name this Mac."
            return false
        }
        lastError = nil
        start()
        await syncNow()
        return identity != nil
    }

    /// Leaves the hub this Mac joined manually: forgets its domain, name and hub key, and stops syncing.
    func leaveHub() {
        if defaults === UserDefaults.standard {
            HubKeyStore.delete()
        }
        key = nil
        hasKey = false
        Self.clearJoinDefaults(defaults: defaults)
        reloadIdentity()
        stop()
        peers = []
        serving = nil
        lastSync = nil
        macs = HubMacs()
        lastError = nil
        // What was sent to and taken from this hub says nothing about the next one.
        state = HubSettingsState()
        savedState = nil
        lastUploadedGrantsHash = nil
        knownGrants = [:]
        settingRetries = [:]
        reportedSkips = []
        refusedArranger = nil
        cachedSealedPairings = nil
        cachedVerifiedSettings = nil
        for name in [
            HubSettingsState.defaultsKey, Self.resignedDefaultsKey, Self.appliedSignedArrangementDefaultsKey,
            Self.acceptedArrangementUpdatedAtDefaultsKey,
        ] {
            defaults.removeObject(forKey: name)
        }
    }

    /// Starts the sync loop. Called once the server is up.
    func start() {
        guard loop == nil else { return }
        loop = Task { [weak self, interval = syncTiming.interval] in
            var streak = AwakeStreak()
            var last = (ContinuousClock.now, SuspendingClock.now)
            while !Task.isCancelled {
                let now = (ContinuousClock.now, SuspendingClock.now)
                streak.add(elapsed: now.0 - last.0, awake: now.1 - last.1)
                last = now
                if self?.isGoingToSleep != true { streak = AwakeStreak() }
                await self?.syncUnlessAsleep(awakeFor: streak.length)
                try? await Task.sleep(for: interval)
            }
        }
    }

    private func syncUnlessAsleep(awakeFor: Duration) async {
        if isGoingToSleep {
            guard awakeFor >= syncTiming.awakeBeforeResuming else { return }
            log.notice("The Mac stayed awake without a notice, syncing with the hub again")
            isGoingToSleep = false
        }
        await syncNow()
    }

    /// Tells the hub that this Mac goes to sleep, and holds the loop until it wakes for good. In the short wakes
    /// between, a heartbeat would pull sessions back to a Mac that is asleep again seconds later.
    private func observeSleep() {
        func observe(_ name: Notification.Name, _ action: @escaping @MainActor (HubController) -> Void) {
            sleepObservers.append(
                workspaceNotifications.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        if let self { action(self) }
                    }
                }
            )
        }
        observe(NSWorkspace.willSleepNotification) { $0.setGoingToSleep(true) }
        observe(NSWorkspace.didWakeNotification) { $0.setGoingToSleep(false) }
    }

    /// The last sync is best effort: the Mac may be asleep before it is sent.
    private func setGoingToSleep(_ goingToSleep: Bool) {
        guard isGoingToSleep != goingToSleep else { return }
        isGoingToSleep = goingToSleep
        guard loop != nil else { return }
        Task {
            // A sync that was already running when the notice came can have said it.
            if goingToSleep, await waitForRunningSync(), hubKnowsLeaving { return }
            await syncFresh()
        }
    }

    func stop() {
        loop?.cancel()
        loop = nil
    }

    // MARK: Arranging the Macs

    /// Every Mac in the hub, this one included, in the order they serve.
    var arrangedNodes: [String] {
        macs.arranged(([identity?.node].compactMap { $0 } + peers.map(\.node)).sorted())
    }

    func rename(_ node: String, to nickname: String) async {
        var next = macs
        let clean = HubMacs.cleanNickname(nickname)
        next.nicknames[node] = clean.isEmpty || clean == node ? nil : clean
        await save(next)
    }

    func setPaused(_ node: String, _ paused: Bool) async {
        var next = macs
        next.paused.removeAll { $0 == node }
        if paused { next.paused.append(node) }
        await save(next)
    }

    /// Moves `node` up (negative) or down (positive) the serving order.
    func move(_ node: String, by offset: Int) async {
        await moveSource(node, by: offset)
    }

    /// The owner's server order: the Macs in serving order with the iOS app where the
    /// synced preference puts it (last when nobody has ordered yet).
    var sourceOrder: [String] {
        let nodes = arrangedNodes
        let preferred = defaults.stringArray(forKey: SyncedSettings.serverOrderKey) ?? []
        var order = preferred.filter { $0 == "ios" || nodes.contains($0) }
        for node in nodes where !order.contains(node) { order.append(node) }
        if !order.contains("ios") { order.append("ios") }
        return order
    }

    /// Sets the server order everywhere: the synced preference the phone and routing read,
    /// and the arrangement (Macs only) the hub routes requests by.
    func setSourceOrder(_ order: [String]) async {
        if untrustedArranger != nil { return await save(macs) }
        defaults.set(order, forKey: SyncedSettings.serverOrderKey)
        var next = macs
        next.order = order.filter { $0 != "ios" }
        next.sources = order
        await save(next)
    }

    /// Returns `sources` with `source` moved to `target`'s position, or `nil` if nothing changes.
    nonisolated static func reorderedSources(
        _ sources: [String],
        moving source: String,
        to target: String
    ) -> [String]? {
        guard source != target,
            let from = sources.firstIndex(of: source),
            let to = sources.firstIndex(of: target)
        else { return nil }
        var updated = sources
        updated.move(fromOffsets: IndexSet(integer: from), toOffset: to > from ? to + 1 : to)
        return updated
    }

    /// Moves a source (a Mac node, or "ios") up (negative) or down (positive) the server order.
    func moveSource(_ source: String, by offset: Int) async {
        var order = sourceOrder
        guard let from = order.firstIndex(of: source) else { return }
        let to = min(max(from + offset, 0), order.count - 1)
        guard to != from else { return }
        order.remove(at: from)
        order.insert(source, at: to)
        await setSourceOrder(order)
    }

    /// Trusts `expectedKey` for `node`, the key the owner was shown, replacing any key pinned for it. Refused if the
    /// Mac presents another key by now. Only the owner does this. Returns whether the key was pinned.
    @discardableResult
    func trust(_ node: String, expectedKey key: String) async -> Bool {
        guard node != identity?.node, HubSigning.isPublicKey(key) else { return false }
        guard peers.first(where: { $0.node == node })?.signingKey == key else {
            lastError = "\(macs.name(for: node)) shows another key now. Check its key again before trusting it."
            return false
        }
        trustStore.pin(node, key: key, origin: .owner)
        trustStore.save(to: defaults)
        log.notice("Trusted \(node, privacy: .public)'s signing key \(HubSigning.fingerprint(key), privacy: .public)")
        refreshTrust()
        await syncNow()
        return true
    }

    /// Drops another Mac from the hub, and this Mac's trust in its key. If it is still running, its next sync lists
    /// it again, so it stays paused until the owner resumes it: the hub sends it nothing and ends its sessions.
    /// The signed arrangement goes first, so the hub can't relay it back in.
    func forget(_ node: String) async {
        guard node != identity?.node else { return }
        var next = macs
        next.order.removeAll { $0 == node }
        next.sources.removeAll { $0 == node }
        if !next.paused.contains(node) { next.paused.append(node) }
        next.nicknames[node] = nil
        if macsReportedOffline.contains(node) { setReportsOffline(node, false) }
        await save(next)
        if let client {
            do {
                try await client.forget(node)
                peers.removeAll { $0.node == node }
                lastError = nil
            } catch {
                lastError = error.localizedDescription
            }
        }
        if trustStore.unpin(node) {
            trustStore.save(to: defaults)
            refreshTrust()
        }
        await syncNow()
    }

    private var client: HubClient? {
        guard let identity, let key else { return nil }
        return HubClient(host: identity.hubHost, token: HubKeyStore.token(for: key), transport: transport)
    }

    /// The Mac whose arrangement this one refused because its owner hasn't trusted that Mac here.
    /// An edit made without it would replace the order, the pauses and the nicknames that it set.
    var untrustedArranger: PeerStatus? {
        guard let refusedArranger else { return nil }
        return peers.first { $0.signingKey == refusedArranger && $0.trust != .trusted }
    }

    private func save(_ next: HubMacs) async {
        guard let client else { return }
        if let arranger = untrustedArranger {
            lastError = "Trust \(arranger.node) first. It arranged the Macs, and a change here would undo that."
            return
        }
        let before = macs
        var stamped = next
        let updatedAt = Int64((Date().timeIntervalSince1970 * 1000).rounded())
        stamped.updatedAt = updatedAt
        if let signingKey, let signer = signingPublicKey {
            stamped.signer = signer
            stamped.sig = HubSigning.sign(
                HubSigning.arrangementMessage(
                    signer: signer,
                    updatedAt: updatedAt,
                    order: stamped.order,
                    paused: stamped.paused,
                    nicknames: stamped.nicknames,
                    sources: stamped.sources
                ),
                with: signingKey
            )
        } else {
            stamped.signer = nil
            stamped.sig = nil
        }
        macs = stamped
        do {
            let reply = try await client.setMacs(stamped)
            lastError = nil
            applyRemoteMacs(reply)
        } catch {
            macs = before
            lastError = error.localizedDescription
        }
        await syncNow()
    }

    /// One sync with the hub.
    /// Returns once a sync that started after this call has finished, so that it carries what changed just before.
    /// Callers that wait at the same time share one sync.
    func syncFresh() async {
        let wanted = startedSyncs + 1
        guard await waitForRunningSync(), finishedSyncs < wanted else { return }
        await syncNow()
    }

    /// False when the caller was cancelled before the running sync finished.
    private func waitForRunningSync() async -> Bool {
        while isSyncing {
            do { try await Task.sleep(for: .milliseconds(50)) } catch { return false }
        }
        return true
    }

    func syncNow() async {
        guard !isSyncing else { return }
        guard let identity, let key else {
            if self.identity != nil, self.key == nil { lastError = "This Mac has no hub key." }
            return
        }
        isSyncing = true
        startedSyncs += 1
        defer {
            isSyncing = false
            finishedSyncs = startedSyncs
        }

        let names = calendarNames()
        let now = (Date().timeIntervalSince1970 * 1000).rounded()
        state.recordLocal(localValues(names: names), now: now, firstStamp: identity.role == .primary ? 1 : 0)
        let resigns = signingKey != nil && !defaults.bool(forKey: Self.resignedDefaultsKey)
        if resigns {
            // The values at the hub from before signing are unsigned, and the other Macs now ignore them. Send this
            // Mac's values again, signed, with their own stamps: the hub takes a signed copy at the same stamp over
            // an unsigned one, and never over a newer value.
            state.unsent.formUnion(state.values.keys)
        }
        let pendingChanges = state.pendingChanges
        saveState()

        var peerSnapshot = oauth.peerSnapshot()
        await addPairings(to: &peerSnapshot, node: identity.node)
        let priorGrantsHash = lastUploadedGrantsHash
        let priorGrantsIssuedAt = lastGrantsIssuedAt
        let activeSigningKey = signingKey
        let node = identity.node
        let (changes, snapshot, sendsGrants, grantsSignature, grantsIssuedAt) = await Task.detached(priority: .utility)
        {
            let signedChanges = pendingChanges.map { change -> HubSettingChange in
                guard let activeSigningKey else { return change }
                var copy = change
                let message = HubSigning.settingMessage(
                    node: node,
                    key: change.key,
                    value: change.value,
                    updatedAt: change.updatedAt
                )
                copy.sig = HubSigning.sign(message, with: activeSigningKey)
                return copy
            }
            let encoded = HubController.encodedSnapshot(peerSnapshot)
            let shouldSendGrants = encoded != nil && encoded?.hash != priorGrantsHash
            var signature: String?
            var issuedAt: Int64?
            if shouldSendGrants, let encoded, let activeSigningKey {
                let stamp = max(Int64(now), priorGrantsIssuedAt + 1)
                let message = HubSigning.grantsMessage(node: node, issuedAt: stamp, json: encoded.json)
                signature = HubSigning.sign(message, with: activeSigningKey)
                issuedAt = stamp
            }
            return (signedChanges, encoded, shouldSendGrants, signature, issuedAt)
        }.value
        let providedDomains = (await mobileDomainsProvider?() ?? []).filter { !$0.isEmpty }
        let request = HubSyncRequest(
            node: identity.node,
            role: identity.role,
            build: Self.build,
            settings: changes,
            grants: sendsGrants ? snapshot?.json : nil,
            grantsHash: sendsGrants ? snapshot?.hash : nil,
            grantsSignature: grantsSignature,
            grantsIssuedAt: grantsIssuedAt,
            knownGrants: knownGrants,
            signingKey: signingPublicKey,
            mobileDomains: providedDomains.isEmpty ? nil : providedDomains,
            tunnelReady: tunnel.isTunnelReady,
            leaving: isGoingToSleep ? true : nil
        )
        let client = HubClient(host: identity.hubHost, token: HubKeyStore.token(for: key), transport: transport)
        let response: HubSyncResponse
        hubKnowsLeaving = false
        do {
            response = try await client.sync(request)
            hubKnowsLeaving = request.leaving == true
        } catch {
            guard self.identity?.hubHost == identity.hubHost else { return }
            lastError = error.localizedDescription
            log.notice("Hub sync failed: \(error.localizedDescription, privacy: .public)")
            return
        }
        // The owner can leave the hub while it answers.
        guard self.identity?.hubHost == identity.hubHost else { return }
        update(\.lastError, to: nil)
        lastSync = Date()
        update(\.serving, to: response.serving)
        pinOnFirstUse(response.peers)
        if let remoteMacs = response.macs { applyRemoteMacs(remoteMacs) }
        if resigns { defaults.set(true, forKey: Self.resignedDefaultsKey) }
        if sendsGrants {
            if response.grantsSkipped == true {
                // Keep grants eligible for re-upload once the clock settles, and don't pin the stamp ahead of the hub.
                lastGrantsIssuedAt = min(lastGrantsIssuedAt, Int64(response.now))
                log.notice("The hub skipped this Mac's OAuth grants snapshot (clock ahead); will retry on next sync")
            } else {
                lastUploadedGrantsHash = snapshot?.hash
                if let grantsIssuedAt { lastGrantsIssuedAt = grantsIssuedAt }
            }
        }

        let presented = Dictionary(
            response.peers.compactMap { peer in peer.signingKey.map { (peer.node, $0) } },
            uniquingKeysWith: { first, _ in first }
        )
        let received = Date().timeIntervalSince1970 * 1000
        let remoteSettings = response.settings
        let verifyingKeys = Dictionary(
            uniqueKeysWithValues: Set(remoteSettings.values.compactMap(\.node)).compactMap { node in
                verifyingKey(for: node, presented: presented[node]).map { (node, $0) }
            }
        )
        // Only settings that a trusted Mac signed: verify signatures off MainActor when anything changed.
        // Skip caching when any entry had a future timestamp beyond clock lead, so it re-verifies once the clock catches up.
        let hasFutureEntry = remoteSettings.values.contains { $0.updatedAt > received + HubSigning.maximumClockLead }
        let verified: [String: HubSettingEntry]
        if !hasFutureEntry, let cached = cachedVerifiedSettings, cached.remote == remoteSettings,
            cached.keys == verifyingKeys
        {
            verified = cached.verified
        } else {
            let computed = await Task.detached(priority: .utility) {
                HubSigning.verifiedSettings(remoteSettings, now: received) { node in
                    verifyingKeys[node]
                }
            }.value
            cachedVerifiedSettings = hasFutureEntry ? nil : (remoteSettings, verifyingKeys, computed)
            verified = computed
        }
        guard self.identity?.hubHost == identity.hubHost else { return }
        settleSentChanges(changes, response: response.settings, verified: verified, node: identity.node, now: received)
        applySettings(response.settings, verified: verified, names: names)
        mergeGrants(from: response.peers)
        let shared = receivedPairings
        receivedPairings = []
        for pairings in shared { await onPairings?(pairings) }
        let seen = response.peers.map {
            PeerStatus(
                node: $0.node,
                lastSeen: $0.lastSeen.map { Date(timeIntervalSince1970: $0 / 1000) },
                signingKey: $0.signingKey,
                trust: trustStore.trust(of: $0.node, presented: $0.signingKey),
                mobileDomains: $0.mobileDomains ?? []
            )
        }
        .sorted { $0.node < $1.node }
        update(\.peers, to: seen)
        saveState()
        reportOfflineMacs()
    }

    func setReportsOffline(_ node: String, _ reports: Bool) {
        if reports { macsReportedOffline.insert(node) } else { macsReportedOffline.remove(node) }
        defaults.set(macsReportedOffline.sorted(), forKey: MacOfflineWatch.defaultsKey)
    }

    private func reportOfflineMacs() {
        let lastSeen = peers.reduce(into: [String: Date]()) { $0[$1.node] = $1.lastSeen }
        let now = Date()
        for change in offlineWatch.look(
            at: lastSeen,
            chosen: macsReportedOffline,
            paused: Set(macs.paused),
            now: now
        ) {
            switch change {
            case .offline(let node, let since):
                let time = since.formatted(
                    date: Calendar.current.isDate(since, inSameDayAs: now) ? .omitted : .abbreviated,
                    time: .shortened
                )
                onMacNotification?(
                    "\(macs.name(for: node)) is offline",
                    "It hasn't answered since \(time). iMCP+ may be closed there, or the Mac may be asleep.",
                    node
                )
            case .back(let node):
                onMacNotification?("\(macs.name(for: node)) is back", "iMCP+ on that Mac answers again.", node)
            }
        }
    }

    // MARK: Trust

    /// Pins the key of each of the owner's bootstrap Macs that has no pin yet.
    private func pinOnFirstUse(_ peers: [HubPeer]) {
        // On a copy, because a mutating call on the published store publishes it even when nothing changes.
        var store = trustStore
        for peer in peers where peer.node != identity?.node {
            guard let key = peer.signingKey, store.pinOnFirstUse(peer.node, key: key, allowed: autoTrustedNodes)
            else { continue }
            log.notice(
                "Trusted \(peer.node, privacy: .public)'s signing key \(HubSigning.fingerprint(key), privacy: .public) on first use"
            )
        }
        guard store != trustStore else { return }
        trustStore = store
        trustStore.save(to: defaults)
    }

    /// The key to check `node`'s signatures with, or `nil` if this Mac doesn't trust it.
    private func verifyingKey(for node: String, presented: String?) -> String? {
        if node == identity?.node { return signingPublicKey }
        return trustStore.verifyingKey(for: node, presented: presented)
    }

    /// The key to check an arrangement's signature with. `signer` is the signing Mac's public key (the hub keeps
    /// it only as a signing key); a node name is also taken, for an arrangement a build signed that way. The key
    /// is this Mac's own for its echo, and the pinned store key otherwise: a signer Mac may present another key in
    /// this sync, so the presented key is not the one to check with.
    private func arrangementKey(for signer: String) -> String? {
        if signer == identity?.node || signer == signingPublicKey {
            return signingPublicKey
        }
        if let pinned = trustStore.pins[signer] {
            return pinned
        }
        if trustStore.pins.values.contains(signer) {
            return signer
        }
        return nil
    }

    /// Takes the hub's arrangement only when this Mac's key signed it (its echo), when a pinned Mac signed it, or,
    /// until a signed one has been applied, when it is unsigned, for Macs from before signing. Nothing
    /// unverified or older than the newest accepted signed arrangement replaces the arrangement once signed.
    private func applyRemoteMacs(_ remote: HubMacs) {
        let received = Date().timeIntervalSince1970 * 1000
        if HubSigning.verifiedArrangement(remote, now: received, keyFor: { arrangementKey(for: $0) }) {
            let incomingStamp = remote.updatedAt ?? 0
            if hasAppliedSignedArrangement, incomingStamp < lastAcceptedArrangementUpdatedAt {
                if firstReport("macs-stale:\(remote.signer ?? "unknown")@\(incomingStamp)") {
                    log.notice(
                        "Ignored stale signed Mac arrangement from \(remote.signer ?? "unknown", privacy: .public)"
                    )
                }
                return
            }
            refusedArranger = nil
            update(\.macs, to: remote)
            if incomingStamp > lastAcceptedArrangementUpdatedAt {
                lastAcceptedArrangementUpdatedAt = incomingStamp
            }
            if !hasAppliedSignedArrangement { hasAppliedSignedArrangement = true }
            return
        }
        refusedArranger = remote.signer
        if remote.signer == nil, remote.sig == nil, !hasAppliedSignedArrangement {
            update(\.macs, to: remote)
            return
        }
        if firstReport("macs:\(remote.signer ?? "unsigned")@\(remote.updatedAt ?? 0)") {
            log.notice(
                "Ignored the hub's Mac arrangement from \(remote.signer ?? "an unknown Mac", privacy: .public): not signed by a trusted Mac"
            )
        }
    }

    /// Whether `skip` is new, for logging each refusal once. The set is bounded, so a flood only repeats logs.
    private func firstReport(_ skip: String) -> Bool {
        if reportedSkips.count >= 1000 { reportedSkips.removeAll() }
        return reportedSkips.insert(skip).inserted
    }

    private func refreshTrust() {
        peers = peers.map { peer in
            var peer = peer
            peer.trust = trustStore.trust(of: peer.node, presented: peer.signingKey)
            return peer
        }
    }

    static var build: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let number = info?["CFBundleVersion"] as? String ?? "?"
        return "\(version) (\(number))"
    }

    // MARK: Settings

    /// Every synced key's value here, as the hub carries it. A calendar choice that iMCP can't translate is left
    /// out, so it neither goes to the hub nor gets replaced.
    private func localValues(names: [String: CalendarNames]) -> [String: String?] {
        var values: [String: String?] = [:]
        for key in SyncedSettings.candidateKeys(in: defaults) {
            if SyncedSettings.calendarKeys.contains(key) {
                guard let calendarNames = names[key] else { continue }
                let data = defaults.data(forKey: key).flatMap { CalendarPortability.portable($0, names: calendarNames) }
                values[key] = .some(data.flatMap { SyncedSettings.encode($0) })
            } else {
                values[key] = .some(SyncedSettings.encode(defaults.object(forKey: key)))
            }
        }
        return values
    }

    /// Marks the changes the hub took as sent. A change that didn't take, where the hub holds neither this Mac's
    /// value nor one that a trusted Mac signed, is restamped and sent again for a few syncs, so an entry planted at
    /// the hub can't silently swallow it.
    private func settleSentChanges(
        _ changes: [HubSettingChange],
        response: [String: HubSettingEntry],
        verified: [String: HubSettingEntry],
        node: String,
        now: Double
    ) {
        var sent: [String] = []
        for change in changes {
            var took = false
            if let entry = response[change.key] {
                took = entry.node == node && entry.updatedAt == change.updatedAt && entry.value == change.value
            }
            // A value from before this Mac joined never replaces one that another Mac signed, trusted yet or not.
            // Once the owner trusts that Mac, its value is newer than this stamp and is taken.
            let isEarlierChoice = change.updatedAt <= 1 && response[change.key]?.sig != nil
            guard !took, !isEarlierChoice, verified[change.key] == nil, change.sig != nil else {
                settingRetries[change.key] = nil
                reportedSkips.remove("unsent:\(change.key)")
                sent.append(change.key)
                continue
            }
            let attempts = settingRetries[change.key, default: 0] + 1
            if firstReport("unsent:\(change.key)") {
                log.notice("The hub didn't take this Mac's change to \(change.key, privacy: .public); sending it again")
            }
            if attempts > Self.maximumSettingRetries {
                log.error("Gave up re-sending \(change.key, privacy: .public) until it changes here again")
                settingRetries[change.key] = nil
                sent.append(change.key)
            } else {
                settingRetries[change.key] = attempts
                state.stamps[change.key] = max(now.rounded(), change.updatedAt + 1)
            }
        }
        state.markSent(sent)
    }

    private func applySettings(
        _ remote: [String: HubSettingEntry],
        verified: [String: HubSettingEntry],
        names: [String: CalendarNames]
    ) {
        for (key, entry) in remote where verified[key] == nil && entry.updatedAt > (state.stamps[key] ?? -1) {
            guard firstReport("setting:\(key)@\(entry.updatedAt)") else { continue }
            log.notice(
                "Ignored shared setting \(key, privacy: .public) from \(entry.node ?? "?", privacy: .public): not signed by a trusted Mac"
            )
        }
        let writes = state.takeRemote(verified) { key in
            SyncedSettings.isSynced(key) && (!SyncedSettings.calendarKeys.contains(key) || names[key] != nil)
        }
        guard !writes.isEmpty else { return }
        for (key, value) in writes {
            let object = value.flatMap(SyncedSettings.decode)
            if SyncedSettings.calendarKeys.contains(key) {
                guard let names = names[key], let portable = object as? Data,
                    let local = CalendarPortability.local(portable, names: names)
                else { continue }
                defaults.set(local, forKey: key)
            } else if key == ToolNameMigration.disabledToolsKey, let tools = object as? Data {
                // Another Mac's switches can still carry the names engine tools had before
                // their rename, and they arrive after launch, so rename them here like the
                // calendar choices above are translated. Settling below reads back the
                // renamed value, so this Mac doesn't mistake it for a change of its own.
                defaults.set(ToolNameMigration.renamingDisabledTools(tools), forKey: key)
            } else if let object {
                defaults.set(object, forKey: key)
            } else {
                defaults.removeObject(forKey: key)
            }
        }
        state.settle(localValues(names: names), keys: writes.keys)
        log.notice("Took \(writes.count, privacy: .public) shared setting(s) from the hub")
        onSettingsApplied?(Set(writes.keys))
    }

    private func saveState() {
        guard state != savedState else { return }
        do {
            let data = try JSONEncoder().encode(state)
            defaults.set(data, forKey: HubSettingsState.defaultsKey)
            savedState = state
        } catch {
            log.error(
                "Couldn't encode the hub settings state, so sync watermarks won't persist: \(error.localizedDescription, privacy: .private)"
            )
        }
    }

    // MARK: Phone pairings

    /// Seals this Mac's phone pairings to each Mac it trusts.
    private func addPairings(to snapshot: inout OAuthPeerSnapshot, node: String) async {
        guard let pairingsProvider, let own = signingKey.flatMap(HubPairingSeal.privateKey(for:)) else { return }
        snapshot.pairingKey = HubPairingSeal.publicKey(of: own)
        let keys = defaults.dictionary(forKey: Self.pairingKeysDefaultsKey) as? [String: String] ?? [:]
        let trusted = keys.filter { $0.key != node && trustStore.pins[$0.key] != nil }
        guard !trusted.isEmpty else { return }
        let pairings = await pairingsProvider()
        guard !pairings.devices.isEmpty || !pairings.removed.isEmpty || pairings.unpairedKeys != nil
        else {
            cachedSealedPairings = nil
            return
        }
        if let cached = cachedSealedPairings,
            cached.node == node,
            cached.pairings == pairings,
            cached.trusted == trusted
        {
            snapshot.pairings = cached.sealed
            return
        }
        let sealed = Dictionary(
            uniqueKeysWithValues: trusted.compactMap { peer, key in
                HubPairingSeal.seal(pairings, from: node, to: peer, with: own, publicKey: key).map { (peer, $0) }
            }
        )
        cachedSealedPairings = (node, pairings, trusted, sealed)
        snapshot.pairings = sealed
    }

    /// Reads a snapshot whose signature by a trusted Mac has been checked.
    private func takePairings(from snapshot: OAuthPeerSnapshot, node: String) {
        guard let theirs = snapshot.pairingKey, let identity else { return }
        var keys = defaults.dictionary(forKey: Self.pairingKeysDefaultsKey) as? [String: String] ?? [:]
        if keys[node] != theirs {
            keys[node] = theirs
            defaults.set(keys, forKey: Self.pairingKeysDefaultsKey)
        }
        guard let sealed = snapshot.pairings?[identity.node],
            let own = signingKey.flatMap(HubPairingSeal.privateKey(for:))
        else { return }
        guard let pairings = HubPairingSeal.open(sealed, from: node, to: identity.node, with: own, publicKey: theirs)
        else {
            log.notice("Couldn't open the phone pairings that \(node, privacy: .public) shared")
            return
        }
        receivedPairings.append(pairings)
    }

    // MARK: Grants

    nonisolated static func encodedSnapshot(_ snapshot: OAuthPeerSnapshot) -> (json: String, hash: String)? {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = .sortedKeys
        guard let data = try? encoder.encode(snapshot), let json = String(data: data, encoding: .utf8) else {
            return nil
        }
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return (json, hash)
    }

    /// The MCP addresses whose grants this Mac takes from the others: the hub's own, even before the tunnel is up,
    /// and whatever else the tunnel serves.
    func grantResources() -> Set<String> {
        if let publicResources { return publicResources() }
        var hosts = [tunnel.activeHostname].compactMap { $0 } + tunnel.activeAliasHostnames
        if let identity { hosts.append(identity.hubHost) }
        return Set(hosts.map(FunnelPolicy.publicURL(host:)))
    }

    private func mergeGrants(from peers: [HubPeer]) {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        let resources = grantResources()
        // With nothing to accept, a merge would drop every grant and still count the snapshot as seen.
        guard !resources.isEmpty else { return }
        let now = Date().timeIntervalSince1970 * 1000
        for peer in peers {
            guard let json = peer.grants, let hash = peer.grantsHash else { continue }
            // Only a snapshot that a trusted Mac signed under its own name. A refused one isn't counted as seen, so
            // it is checked again once the Mac is trusted.
            guard let publicKey = verifyingKey(for: peer.node, presented: peer.signingKey),
                let issuedAt = peer.grantsIssuedAt,
                HubSigning.verify(
                    peer.grantsSignature,
                    message: HubSigning.grantsMessage(node: peer.node, issuedAt: issuedAt, json: json),
                    publicKey: publicKey
                )
            else {
                if firstReport("grants:\(peer.node)@\(hash)") {
                    log.notice("Skipped \(peer.node, privacy: .public)'s grants: not signed by a trusted Mac")
                }
                continue
            }
            // Only a snapshot newer than the last one taken from that Mac, and not from the future. The same
            // snapshot sent again is harmless.
            let last = trustStore.acceptedGrants[peer.node]
            if let last, issuedAt == last.issuedAt, hash == last.hash {
                // Its pairings are read once more after a launch: the build that took the snapshot may have
                // skipped some.
                if knownGrants[peer.node] == nil,
                    let snapshot = try? decoder.decode(OAuthPeerSnapshot.self, from: Data(json.utf8))
                {
                    takePairings(from: snapshot, node: peer.node)
                }
                knownGrants[peer.node] = hash
                continue
            }
            guard Double(issuedAt) <= now + HubSigning.maximumClockLead, last.map({ issuedAt > $0.issuedAt }) ?? true
            else {
                if firstReport("stale-grants:\(peer.node)@\(issuedAt)") {
                    log.notice("Skipped \(peer.node, privacy: .public)'s grants: an older or future-dated snapshot")
                }
                continue
            }
            do {
                let snapshot = try decoder.decode(OAuthPeerSnapshot.self, from: Data(json.utf8))
                try oauth.mergePeerSnapshot(snapshot, publicResources: resources)
                takePairings(from: snapshot, node: peer.node)
                knownGrants[peer.node] = hash
                trustStore.acceptedGrants[peer.node] = HubAcceptedGrants(issuedAt: issuedAt, hash: hash)
                trustStore.save(to: defaults)
            } catch {
                log.error(
                    "Merging \(peer.node, privacy: .public)'s grants failed: \(error.localizedDescription, privacy: .public)"
                )
            }
        }
    }
}
