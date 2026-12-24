import Foundation
import os
import MCP
import MusicKit
import iTunesLibrary

// Reading the Music library through the iTunesLibrary framework, and the Apple Music API calls
// that put catalog songs in a playlist.
//
// Music's scripting interface has no catalog ID, explicit flag, or songs that are only in playlists.
// iTunesLibrary has all three, and lists the playlists in folders that scripting leaves out.
// Playlist and library membership are independent: a catalog song goes into a playlist through the
// API's playlist endpoint, which never adds it to the library, and only `music_library_add` adds to the library.

/// One read of the Music library.
struct MusicLibrarySnapshot: Sendable {
    struct Track: Sendable, Equatable {
        /// The kinds of item that the library holds. Only songs are in `music_library_tracks`.
        enum MediaKind: Sendable, Equatable {
            case song
            case musicVideo
            case other
        }

        let id: String
        let name: String
        let artist: String
        let album: String
        let genre: String
        let dateAdded: Date?
        /// The Apple Music catalog (store) ID, when the track has one.
        let catalogID: String?
        /// `explicit`, `clean`, or nil.
        let contentRating: String?
        /// False for a song that is only in playlists.
        let inLibrary: Bool
        var mediaKind: MediaKind = .song
        var duration: Double? = nil
    }

    struct Playlist: Sendable, Equatable {
        let id: String
        let name: String
        /// `user`, `smart`, `folder`, or `system`.
        let kind: String
        let parentID: String?
        /// Track IDs in playlist order. A folder's are empty.
        let trackIDs: [String]
        var dateAdded: Date? = nil
        var globalID: String? = nil
    }

    let tracks: [String: Track]
    let playlists: [Playlist]

    /// How many songs are in the library itself, without those that are only in playlists.
    var songCount: Int { tracks.values.count { $0.mediaKind == .song && $0.inLibrary } }

    func playlist(_ id: String) -> Playlist? { playlists.first { $0.id == id } }

    var hasFolders: Bool { playlists.contains { $0.kind == "folder" } }

    /// The playlists the user filled that hold each track. Smart playlists are left out: they follow
    /// the library by their rules, and lag behind a change.
    var memberships: [String: [Playlist]] {
        var result: [String: [Playlist]] = [:]
        for playlist in playlists where playlist.kind == "user" {
            for id in Set(playlist.trackIDs) { result[id, default: []].append(playlist) }
        }
        return result
    }
}

/// Why a library read failed.
enum MusicLibraryError: ClientReadableError, CustomStringConvertible, Equatable {
    case invalid(String)
    /// The user denied iMCP+ access to the Music library, or a policy restricts it.
    case denied
    case unreadable(String)

    var errorDescription: String? {
        switch self {
        case .invalid(let message):
            return "Invalid argument: \(message)"
        case .denied:
            return
                "iMCP+ doesn't have access to the Music library. Allow iMCP+ in System Settings > Privacy & Security > Media & Apple Music."
        case .unreadable(let reason):
            return "iMCP+ can't read the Music library: \(reason)"
        }
    }

    /// The text that a client sees in the tool's error result.
    var description: String { errorDescription! }

    /// The error for a library that failed to load, given the app's Apple Music authorization.
    static func loadFailure(_ error: any Error, authorization: MusicAuthorization.Status) -> Self {
        switch authorization {
        case .denied, .restricted: .denied
        default: .unreadable(error.localizedDescription)
        }
    }
}

enum MusicLibraryIndex {
    static func hex(_ number: NSNumber) -> String { String(format: "%016llX", number.uint64Value) }

    /// The value of a property that iTunesLibrary has but doesn't document, or nil where this macOS lacks it.
    private static func value(_ object: NSObject, _ key: String) -> Any? {
        object.responds(to: NSSelectorFromString(key)) ? object.value(forKey: key) : nil
    }

    /// Reads the whole library. It takes about a second for ten thousand tracks.
    static func load() throws -> MusicLibrarySnapshot {
        let library: ITLibrary
        do {
            library = try ITLibrary(apiVersion: "1.1", options: .lazyLoadData)
        } catch {
            throw MusicLibraryError.loadFailure(error, authorization: MusicAuthorization.currentStatus)
        }
        var tracks: [String: MusicLibrarySnapshot.Track] = [:]
        for item in library.allMediaItems {
            let id = hex(item.persistentID)
            let storeID = (value(item, "storeItemID") as? NSNumber)?.int64Value ?? 0
            let adamID = (value(item, "subscriptionAdamID") as? NSNumber)?.int64Value ?? 0
            let catalogID = storeID > 0 ? String(storeID) : adamID > 0 ? String(adamID) : nil
            let rating: String? =
                switch item.lyricsContentRating {
                case .explicit: "explicit"
                case .clean: "clean"
                default: nil
                }
            let mediaKind: MusicLibrarySnapshot.Track.MediaKind =
                switch item.mediaKind {
                case .kindSong: .song
                case .kindMusicVideo: .musicVideo
                default: .other
                }
            tracks[id] = .init(
                id: id,
                name: item.title,
                artist: item.artist?.name ?? "",
                album: item.album.title ?? "",
                genre: item.genre,
                dateAdded: item.addedDate,
                catalogID: catalogID,
                contentRating: rating,
                inLibrary: (value(item, "isPlaylistOnly") as? Bool) != true,
                mediaKind: mediaKind,
                duration: item.totalTime > 0 ? Double(item.totalTime) / 1000 : nil
            )
        }
        let playlists = library.allPlaylists.map { playlist in
            let kind: String
            if playlist.kind == .folder {
                kind = "folder"
            } else if playlist.isPrimary || playlist.distinguishedKind != .kindNone {
                kind = "system"
            } else if playlist.kind == .smart || playlist.kind == .genius || playlist.kind == .geniusMix {
                kind = "smart"
            } else {
                kind = "user"
            }
            return MusicLibrarySnapshot.Playlist(
                id: hex(playlist.persistentID),
                name: playlist.name,
                kind: kind,
                parentID: playlist.parentID.map(hex),
                trackIDs: kind == "folder" ? [] : playlist.items.map { hex($0.persistentID) },
                dateAdded: value(playlist, "addedDate") as? Date,
                globalID: value(playlist, "globalID") as? String
            )
        }
        return .init(tracks: tracks, playlists: playlists)
    }

    /// Reads the library off the calling task's thread.
    static func read() async throws -> MusicLibrarySnapshot {
        try await Task.detached(priority: .userInitiated) { try load() }.value
    }
}

/// Playlists and folders being made, or made in the last few minutes (#116).
///
/// Music can take over a minute to show what Apple Music made, longer than some connections last, and a client whose
/// answer was lost sees nothing new in the library and asks again. So an answer doesn't wait for Music for long, the
/// work goes on without its caller, and asking again returns the first one instead of making a second.
actor MusicCreations {
    struct Request: Hashable, Codable, Sendable {
        var kind: String
        var name: String
        var folderID: String?
    }

    static let shared = MusicCreations(exists: { request, id in
        // When the library can't be read, what was made is taken to be there, so that no second one is made.
        guard let snapshot = try? await MusicLibraryIndex.read() else { return true }
        return snapshot.playlist(id)?.name == request.name
    })
    static let lifetime: TimeInterval = 600
    static let toolNote =
        "If Music takes more than about 20 seconds to show it, the status is pending and it arrives by itself; the same call again returns it. If Apple Music hasn't confirmed it, the note says so: look for it before calling again. Within 10 minutes, the same name in the same place returns the one already made (alreadyCreated) unless allowDuplicate is true."

    private struct Entry {
        var started: Date
        var work: Task<Value, any Error>
        var id: String?
    }

    /// A creation as it is kept across a restart, without its work.
    private struct Record: Codable {
        var request: Request
        var started: Date
        var id: String?
        /// Its ID in Apple Music, once Apple Music confirmed it.
        var cloudID: String?
        /// Apple Music made it, though Music hadn't shown it when its work ended.
        var isMade: Bool?
    }

    /// What Music shows of a creation whose work is gone.
    enum Found: Equatable, Sendable {
        case nothing
        /// Something new has the name and place, but it can be another device's.
        case unverified
        /// The ID of the one that Apple Music made.
        case verified(String)
    }

    private static let defaultsKey = "musicRecentCreations"

    private let patience: Duration
    private let defaults: UserDefaults
    private let find: @Sendable (Request, Date, String?) async throws -> Found
    private let exists: @Sendable (Request, String) async -> Bool
    private var entries: [Request: Entry] = [:]

    init(
        patience: Duration = .seconds(20),
        defaults: UserDefaults = .standard,
        find: @escaping @Sendable (Request, Date, String?) async throws -> Found = {
            try await MusicCreations.findInLibrary($0, since: $1, cloudID: $2)
        },
        exists: @escaping @Sendable (Request, String) async -> Bool = { _, _ in true }
    ) {
        self.exists = exists
        self.patience = patience
        self.defaults = defaults
        self.find = find
    }

    /// The playlist or folder with the request's name and place that Music got since `started`,
    /// checked against `cloudID`, because another device can make one like it.
    private static func findInLibrary(
        _ request: Request,
        since started: Date,
        cloudID: String?
    ) async throws -> Found {
        let snapshot = try await MusicLibraryIndex.read()
        let candidates = snapshot.playlists.filter {
            $0.kind == (request.kind == "folder" ? "folder" : "user") && $0.name == request.name
                && $0.parentID == request.folderID
                && $0.dateAdded.map { $0 >= started.addingTimeInterval(-5) } ?? false
        }
        guard !candidates.isEmpty else { return .nothing }
        guard let cloudID,
            let id = try? await MusicCloudLibrary.verifiedID(of: cloudID, among: candidates, in: snapshot)
        else { return .unverified }
        return .verified(id)
    }

    /// Keeps the ID that Apple Music gave what it made, so that it can be told from others after a restart.
    func confirmed(_ request: Request, cloudID: String) {
        update(request) {
            $0.cloudID = cloudID
            $0.isMade = true
        }
    }

    private func records(now: Date) -> [Record] {
        guard let data = defaults.data(forKey: Self.defaultsKey),
            let records = try? JSONDecoder().decode([Record].self, from: data)
        else { return [] }
        return records.filter { now.timeIntervalSince($0.started) < Self.lifetime }
    }

    private func save(_ records: [Record]) {
        defaults.set(try? JSONEncoder().encode(records), forKey: Self.defaultsKey)
    }

    private static func note(_ request: Request) -> String {
        "This \(request.kind) was made by an earlier call with the same name and place, so no other was made."
    }

    /// With `isConfirmed` false, nothing says that Apple Music made it, so a later call can make it again.
    private static func pending(_ request: Request, isConfirmed: Bool = true) -> Value {
        let list = request.kind == "folder" ? "music_folders_list" : "music_playlists_list"
        return [
            "name": .string(request.name), "kind": .string(request.kind), "status": "pending",
            "note": .string(
                isConfirmed
                    ? "Music hasn't shown the new \(request.kind) yet, or shows one that iMCP+ can't verify as the new one. It will arrive by itself. Make the same call again in a minute for its ID; that won't make a second one."
                    : "Apple Music hasn't confirmed that it made this \(request.kind), so iMCP+ can't tell whether one that Music shows is it. Look for it with \(list) in a minute or two, and make the same call again only if it isn't there. If it arrives after that, there are two."
            ),
        ]
    }

    func create(
        _ request: Request,
        again: Bool = false,
        now: Date = Date(),
        make: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        entries = entries.filter { now.timeIntervalSince($0.value.started) < Self.lifetime }
        // The person can have deleted or renamed it in Music since.
        if !again, let entry = entries[request], let id = entry.id, await !exists(request, id),
            entries[request]?.work == entry.work
        {
            forget(id)
        }
        let earlier = again ? nil : entries[request]
        // The work is gone, because iMCP+ restarted or Music never showed its result, but what it made may be there.
        if earlier == nil, !again, let record = records(now: now).first(where: { $0.request == request }) {
            let found = try await find(request, record.started, record.cloudID)
            if case .verified(let id) = found {
                update(request) { $0.id = id }
                return [
                    "id": .string(id), "name": .string(request.name), "kind": .string(request.kind),
                    "parentID": request.folderID.map(Value.string) ?? .null, "alreadyCreated": true,
                    "note": .string(Self.note(request)),
                ] as Value
            }
            // Music takes up to a minute or two to show it. After that, unless Apple Music said that it made it, it was
            // never made or is gone.
            if record.id == nil,
                record.isMade == true || found == .unverified || now.timeIntervalSince(record.started) < 120
            {
                return Self.pending(request, isConfirmed: record.isMade == true)
            }
        }
        let work: Task<Value, any Error>
        if let earlier {
            work = earlier.work
        } else {
            save(
                records(now: now).filter { $0.request != request }
                    + [Record(request: request, started: now, id: nil)]
            )
            work = Task.detached(priority: .userInitiated) {
                // Quitting waits for it, as it does for a call.
                let isCounted = RunningCalls.shared.begin()
                defer { if isCounted { RunningCalls.shared.end() } }
                return try await make()
            }
            entries[request] = Entry(started: now, work: work)
            Task { await self.settle(request, work) }
        }
        let value: Value?
        do {
            value = try await Self.value(of: work, within: patience)
        } catch MusicPlaylistWriteError.notShownYet {
            value = nil
        }
        guard var object = value?.objectValue else { return Self.pending(request) }
        if earlier != nil {
            object["alreadyCreated"] = true
            object["note"] = .string(
                [object["note"]?.stringValue, Self.note(request)].compactMap { $0 }.joined(separator: " ")
            )
        }
        return .object(object)
    }

    /// Forgets a playlist or folder that was deleted, renamed or moved, so the same name can be made again.
    func forget(_ id: String) {
        entries = entries.filter { $0.value.id != id }
        save(records(now: Date()).filter { $0.id != id })
    }

    private func update(_ request: Request, _ change: (inout Record) -> Void) {
        var records = records(now: Date())
        for index in records.indices where records[index].request == request { change(&records[index]) }
        save(records)
    }

    /// Keeps the new ID, or drops a creation that failed so that it can be tried again. The record of one that Apple
    /// Music made, or may have made, stays, so that the same call looks for it instead of making a second one.
    private func settle(_ request: Request, _ work: Task<Value, any Error>) async {
        let result = await work.result
        guard entries[request]?.work == work else { return }
        switch result {
        case .success(let value):
            let id = value.objectValue?["id"]?.stringValue
            entries[request]?.id = id
            update(request) { $0.id = id }
        case .failure(MusicPlaylistWriteError.notShownYet):
            entries[request] = nil
            update(request) { $0.isMade = true }
        case .failure(MusicPlaylistWriteError.unconfirmed):
            entries[request] = nil
        case .failure:
            entries[request] = nil
            save(records(now: Date()).filter { $0.request != request })
        }
    }

    /// The work's value, or nil when it takes longer than `limit`. The work goes on either way.
    private static func value(of work: Task<Value, any Error>, within limit: Duration) async throws -> Value? {
        let (stream, continuation) = AsyncThrowingStream<Value?, any Error>.makeStream()
        let waiter = Task {
            do { continuation.yield(try await work.value) } catch { continuation.finish(throwing: error) }
        }
        let timer = Task {
            try await Task.sleep(for: limit)
            continuation.yield(nil)
        }
        defer {
            waiter.cancel()
            timer.cancel()
        }
        for try await value in stream { return value }
        throw CancellationError()
    }
}

/// Finding the playlist or folder that Apple Music just made among others with the same name.
///
/// Apple Music gives its own ID for what it made, and Music shows it later under another, so the new ones of its
/// name are checked against that ID. Creations with the same name run one at a time, so that two of them never wait
/// for each other's.
actor MusicNewItems {
    private struct Key: Hashable {
        var kind: String
        var name: String
    }

    static let shared = MusicNewItems()

    private var running: Set<Key> = []
    private var waiting: [Key: [CheckedContinuation<Void, Never>]] = [:]

    /// Runs `work` once no other creation of this kind and name is running.
    func oneAtATime(kind: String, name: String, _ work: @Sendable () async throws -> Value) async throws -> Value {
        let key = Key(kind: kind, name: name)
        if !running.insert(key).inserted {
            await withCheckedContinuation { waiting[key, default: []].append($0) }
        }
        defer {
            if var next = waiting[key], !next.isEmpty {
                next.removeFirst().resume()
                waiting[key] = next.isEmpty ? nil : next
            } else {
                running.remove(key)
            }
        }
        return try await work()
    }

    /// The playlists or folders that can be the new one. Another device can make one with the same name,
    /// so even a single one still has to be checked against the ID that Apple Music gave.
    ///
    /// Music can show an item at the top level before it puts it in its folder, so those count too.
    static func candidates(
        kind: String,
        name: String,
        folderID: String?,
        before: Set<String>,
        in playlists: [MusicLibrarySnapshot.Playlist]
    ) -> [MusicLibrarySnapshot.Playlist] {
        playlists.filter {
            !before.contains($0.id) && $0.kind == kind && $0.name == name
                && ($0.parentID == folderID || $0.parentID == nil)
        }
    }
}

/// When iMCP last had Music change the cloud library.
///
/// Music keeps one connection to iCloud for its changes. After a minute or two without use it can be dead, and
/// Music then loses the first change it sends and doesn't send it again: a deleted playlist stays in iCloud and
/// comes back, and a new folder exists only on this Mac.
actor MusicCloudEdits {
    static let shared = MusicCloudEdits()
    /// Connections were still good after 73 idle seconds and lost after 130.
    static let idleLimit: Duration = .seconds(45)
    private var last: ContinuousClock.Instant?

    func mayHaveLostConnection(now: ContinuousClock.Instant = .now) -> Bool {
        guard let last else { return true }
        return last.duration(to: now) > Self.idleLimit
    }

    func edited(at time: ContinuousClock.Instant = .now) { last = time }
}

/// The Apple Music API calls on the user's cloud library.
enum MusicCloudLibrary {
    /// Library playlist IDs (`p.…`) by persistent ID, for this run of the app. Only verified matches go in.
    actor IDs {
        static let shared = IDs()
        private(set) var ids: [String: String] = [:]
        func id(for persistentID: String) -> String? { ids[persistentID] }
        func set(_ id: String, for persistentID: String) { ids[persistentID] = id }
    }

    struct CloudPlaylist: Equatable, CloudItem {
        let id: String
        let name: String
        let dateAdded: Date?
        let canEdit: Bool
        let globalID: String?
    }

    protocol CloudItem {
        var id: String { get }
        var name: String { get }
        var dateAdded: Date? { get }
    }

    struct CloudFolder: Equatable, CloudItem {
        let id: String
        let name: String
        let dateAdded: Date?
    }

    /// Returns the cloud playlist that is certain to be the local one: the only one with its global ID, or the
    /// only one with its name that was added within ten minutes of it. Nil when none is certain (#137).
    ///
    /// A name alone is never enough, because either side can lack a playlist that hasn't synced yet.
    /// `candidates` must be every playlist that Apple Music has, and `locals` every one that Music has here.
    static func match(
        _ playlist: MusicLibrarySnapshot.Playlist,
        in candidates: [CloudPlaylist],
        beside locals: [MusicLibrarySnapshot.Playlist]
    ) -> CloudPlaylist? {
        if let globalID = playlist.globalID {
            let same = candidates.filter { $0.globalID == globalID }
            // Apple Music can list a shared copy that can't be edited beside the user's own (#109).
            let editable = same.filter(\.canEdit)
            let best = editable.isEmpty ? same : editable
            if !best.isEmpty { return best.count == 1 ? best[0] : nil }
        }
        let possible = candidates.filter {
            $0.globalID == nil || playlist.globalID == nil || $0.globalID == playlist.globalID
        }
        return onlyClose(to: playlist, in: possible, beside: locals.filter { $0.kind != "folder" })
    }

    /// Returns the cloud folder that is certain to be the local one, by its name and date added, as for a playlist.
    static func match(
        _ folder: MusicLibrarySnapshot.Playlist,
        in candidates: [CloudFolder],
        beside locals: [MusicLibrarySnapshot.Playlist]
    ) -> CloudFolder? {
        onlyClose(to: folder, in: candidates, beside: locals.filter { $0.kind == "folder" })
    }

    private static func onlyClose<Item: CloudItem>(
        to playlist: MusicLibrarySnapshot.Playlist,
        in candidates: [Item],
        beside locals: [MusicLibrarySnapshot.Playlist]
    ) -> Item? {
        guard let added = playlist.dateAdded else { return nil }
        func isClose(_ date: Date, to other: Date) -> Bool { abs(date.timeIntervalSince(other)) < 600 }
        // One without a date can't be ruled out, but it can't be verified either.
        let possible = candidates.filter {
            $0.name == playlist.name && ($0.dateAdded.map { isClose($0, to: added) } ?? true)
        }
        guard possible.count == 1, let date = possible[0].dateAdded else { return nil }
        // Another one here with the name can be the one that Apple Music lists, unless its date rules it out.
        let isAmbiguous = locals.contains {
            $0.id != playlist.id && $0.name == playlist.name && isClose($0.dateAdded ?? date, to: date)
        }
        return isAmbiguous ? nil : possible[0]
    }

    /// What is left on each side once the pairs that are already known are taken out, except the one of `id`.
    static func unknown<Item: CloudItem>(
        for id: String,
        _ candidates: [Item],
        _ locals: [MusicLibrarySnapshot.Playlist],
        known: [String: String]
    ) -> (candidates: [Item], locals: [MusicLibrarySnapshot.Playlist]) {
        let others = known.filter { $0.key != id }
        let taken = Set(others.values)
        return (candidates.filter { !taken.contains($0.id) }, locals.filter { others[$0.id] == nil })
    }

    private static func verified(
        _ playlist: MusicLibrarySnapshot.Playlist,
        in candidates: [CloudPlaylist],
        beside locals: [MusicLibrarySnapshot.Playlist]
    ) async -> CloudPlaylist? {
        let rest = unknown(for: playlist.id, candidates, locals, known: await IDs.shared.ids)
        return match(playlist, in: rest.candidates, beside: rest.locals)
    }

    private static func verified(
        _ folder: MusicLibrarySnapshot.Playlist,
        in candidates: [CloudFolder],
        beside locals: [MusicLibrarySnapshot.Playlist]
    ) async -> CloudFolder? {
        let rest = unknown(for: folder.id, candidates, locals, known: await IDs.shared.ids)
        return match(folder, in: rest.candidates, beside: rest.locals)
    }

    /// The persistent ID of the one of `new` that is certain to be what Apple Music made with the ID `cloudID`,
    /// or nil while there is none. All of `new` are playlists, or all are folders.
    static func verifiedID(
        of cloudID: String,
        among new: [MusicLibrarySnapshot.Playlist],
        in snapshot: MusicLibrarySnapshot
    ) async throws -> String? {
        guard let first = new.first else { return nil }
        var found: String?
        if first.kind == "folder" {
            let candidates = try await allFolders(including: cloudID)
            for folder in new where found == nil {
                let match = await verified(folder, in: candidates, beside: snapshot.playlists)
                if match?.id == cloudID { found = folder.id }
            }
        } else {
            let candidates = try await allPlaylists(including: cloudID, hasFolders: snapshot.hasFolders)
            for playlist in new where found == nil {
                let match = await verified(playlist, in: candidates, beside: snapshot.playlists)
                if match?.id == cloudID { found = playlist.id }
            }
        }
        if let found { await IDs.shared.set(cloudID, for: found) }
        return found
    }

    /// Throws for an answer that isn't a page, because a list that lacks a part can make another playlist look like
    /// the only match.
    static func parsePlaylists(_ data: Data) throws -> (playlists: [CloudPlaylist], next: String?) {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
            let items = object["data"] as? [[String: Any]]
        else { throw MusicPlaylistWriteError.failed("Apple Music's answer wasn't a list.") }
        let playlists = items.compactMap { item -> CloudPlaylist? in
            // A folder's children can be folders too.
            guard let id = item["id"] as? String, item["type"] as? String != "library-playlist-folders" else {
                return nil
            }
            let attributes = item["attributes"] as? [String: Any] ?? [:]
            let playParams = attributes["playParams"] as? [String: Any] ?? [:]
            return CloudPlaylist(
                id: id,
                name: attributes["name"] as? String ?? "",
                dateAdded: (attributes["dateAdded"] as? String).flatMap {
                    ISO8601DateFormatter.lenientDate(fromISO8601String: $0)
                },
                canEdit: attributes["canEdit"] as? Bool ?? false,
                globalID: playParams["globalId"] as? String
            )
        }
        return (playlists, object["next"] as? String)
    }

    /// Sends one request and returns the data of its answer.
    typealias Load = (URLRequest) async throws -> Data

    static let load: Load = { try await MusicDataRequest(urlRequest: $0).response().data }

    /// `willSend` runs right before a request that changes something goes out, and stops it by throwing.
    private static func request(
        _ path: String,
        method: String = "GET",
        body: Data? = nil,
        willSend: () throws -> Void = {},
        load: Load = load
    ) async throws -> Data {
        guard let url = URL(string: "https://api.music.apple.com" + path) else {
            throw MusicPlaylistWriteError.scriptFailed("bad Apple Music request")
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        if method != "GET" {
            // A connection that sat idle can be dead without either end knowing, on a phone's hotspot for one.
            // The system sends a GET again on a new connection, but not a change, which is lost. So a GET goes first.
            let check = URLRequest(url: URL(string: "https://api.music.apple.com/v1/me/storefront")!)
            _ = try? await load(check)
            // The GET can take a while, so the check comes after it.
            try willSend()
        }
        return try await load(request)
    }

    /// Whether an error means that Apple Music did nothing: it refused the request, or never got it. A playlist that it
    /// marks as not editable is one it won't change, so any error it answers with settles it.
    static func isRefusal(_ error: any Error, canEdit: Bool = true) -> Bool {
        MusicService.libraryAddOutcome(error: error).0 == .failed || (!canEdit && error is MusicDataRequest.Error)
    }

    /// Why a request failed. A connection's error says so in a fixed sentence, such as that the Mac is offline.
    static func reason(_ error: any Error) -> String {
        (error as? URLError)?.localizedDescription ?? ToolErrorText.message(for: error)
    }

    /// Every library playlist, the ones inside folders too: the playlists endpoint lists only the top level,
    /// so each folder's children are read as well. `created` is one that the list can lack at first.
    ///
    /// Throws when any part can't be read, because a missing playlist can make another one look like the only match.
    static func allPlaylists(
        including created: String? = nil,
        hasFolders: Bool,
        load: Load = load
    ) async throws -> [CloudPlaylist] {
        var result: [CloudPlaylist] = []
        var seen = Set<String>()
        func readPages(from start: String) async throws -> [String] {
            var folders: [String] = []
            var path: String? = start
            while let next = path {
                let data = try await request(next, load: load)
                let page = try parsePlaylists(data)
                for playlist in page.playlists where playlist.id.hasPrefix("p.") && seen.insert(playlist.id).inserted {
                    result.append(playlist)
                }
                folders += folderIDs(data)
                path = page.next
            }
            return folders
        }
        _ = try await readPages(from: "/v1/me/library/playlists?limit=100")
        var pending: [String] = []
        do {
            pending = try await readPages(from: "/v1/me/library/playlist-folders/p.playlistsroot/children?limit=100")
        } catch let error as MusicDataRequest.Error where error.status == 404 && !hasFolders {
            // There is no root folder, and this Mac has no folders either.
        }
        var visited = Set<String>()
        while let folder = pending.popLast() {
            guard visited.insert(folder).inserted else { continue }
            pending += try await readPages(from: "/v1/me/library/playlist-folders/\(folder)/children?limit=100")
        }
        if let created, !seen.contains(created) {
            _ = try await readPages(from: "/v1/me/library/playlists/\(created)")
        }
        return result
    }

    /// The folders in a page of library resources.
    static func parseFolders(_ data: Data) -> [CloudFolder] {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
        return (object["data"] as? [[String: Any]] ?? []).compactMap { item in
            guard (item["type"] as? String) == "library-playlist-folders", let id = item["id"] as? String else {
                return nil
            }
            let attributes = item["attributes"] as? [String: Any]
            return CloudFolder(
                id: id,
                name: attributes?["name"] as? String ?? "",
                dateAdded: (attributes?["dateAdded"] as? String).flatMap {
                    ISO8601DateFormatter.lenientDate(fromISO8601String: $0)
                }
            )
        }
    }

    static func folderIDs(_ data: Data) -> [String] { parseFolders(data).map(\.id) }

    /// Every playlist folder, the ones inside folders too. `created` is one that the list can lack at first.
    static func allFolders(including created: String? = nil) async throws -> [CloudFolder] {
        var result: [CloudFolder] = []
        var pending = ["p.playlistsroot"]
        var visited = Set<String>()
        while let folder = pending.popLast() {
            guard visited.insert(folder).inserted else { continue }
            var path: String? = "/v1/me/library/playlist-folders/\(folder)/children?limit=100"
            while let next = path {
                let data = try await request(next)
                let found = parseFolders(data)
                result += found
                pending += found.map(\.id)
                path = try parsePlaylists(data).next
            }
        }
        if let created, !result.contains(where: { $0.id == created }) {
            result += parseFolders(try await request("/v1/me/library/playlist-folders/\(created)"))
        }
        return result
    }

    /// The cloud ID of a library folder, or nil when no folder in Apple Music is certain to be it.
    static func folderID(
        for folder: MusicLibrarySnapshot.Playlist,
        in snapshot: MusicLibrarySnapshot
    ) async throws -> String? {
        if let id = await IDs.shared.id(for: folder.id) { return id }
        guard let found = await verified(folder, in: try await allFolders(), beside: snapshot.playlists) else {
            return nil
        }
        await IDs.shared.set(found.id, for: folder.id)
        return found.id
    }

    /// The body that creates a playlist or a folder, at the top level or in the cloud folder `parent`.
    static func creationBody(name: String, description: String = "", parent: String?) throws -> Data {
        var attributes: [String: Any] = ["name": name]
        if !description.isEmpty { attributes["description"] = description }
        var body: [String: Any] = ["attributes": attributes]
        if let parent {
            body["relationships"] = ["parent": ["data": [["id": parent, "type": "library-playlist-folders"]]]]
        }
        return try JSONSerialization.data(withJSONObject: body)
    }

    /// Creates a folder in the cloud library and returns its cloud ID. Music shows it some seconds later.
    static func createFolder(name: String, parent: String?, willSend: () throws -> Void) async throws -> String {
        let data = try await request(
            "/v1/me/library/playlist-folders",
            method: "POST",
            body: try creationBody(name: name, parent: parent),
            willSend: willSend
        )
        guard let id = parseFolders(data).first?.id else {
            throw MusicPlaylistWriteError.failed("Apple Music didn't return the new folder's ID.")
        }
        return id
    }

    /// Why Apple Music's web service won't add catalog songs to a playlist, and the way that works.
    static func notEditableMessage(_ name: String) -> String {
        "Apple Music's web service doesn't add catalog songs to \"\(name)\", because it's shared or someone else made it. Music itself can change a shared playlist: add the songs to a new playlist by catalogIDs, then add them to this one by the trackIDs they have there, a few at a time."
    }

    /// When each playlist was last looked up, and whether it is shared.
    private static let shared = OSAllocatedUnfairLock<[String: (at: ContinuousClock.Instant, shared: Bool)]>(
        initialState: [:]
    )

    /// Whether other people can have a say in a playlist, which Apple Music reports as one its API can't edit.
    /// Music matches each edit of such a playlist to the copy it last got from Apple, so it needs more care (#119).
    /// False when Apple Music can't be asked.
    static func isShared(_ id: String) async -> Bool {
        if let known = shared.withLock({ $0[id] }), known.at.duration(to: .now) < .seconds(300) { return known.shared }
        guard let snapshot = try? await MusicLibraryIndex.read(), let playlist = snapshot.playlist(id),
            let candidates = try? await allPlaylists(hasFolders: snapshot.hasFolders)
        else { return false }
        guard let found = await verified(playlist, in: candidates, beside: snapshot.playlists) else {
            // Care costs little, so one that can only be a shared playlist gets it without a certain match.
            let named = candidates.filter { $0.name == playlist.name }
            return !named.isEmpty && !named.contains(where: \.canEdit)
        }
        shared.withLock { $0[id] = (.now, !found.canEdit) }
        return !found.canEdit
    }

    /// The cloud ID of a library playlist. A playlist made a moment ago reaches Apple Music after some
    /// seconds, so this keeps looking for up to `wait`.
    static func playlistID(for playlist: MusicLibrarySnapshot.Playlist, wait: Duration = .seconds(45)) async throws
        -> String
    {
        let found = try await cloudPlaylist(for: playlist, wait: wait)
        guard found.canEdit else { throw MusicPlaylistWriteError.notEditable(notEditableMessage(playlist.name)) }
        return found.id
    }

    /// The cloud copy of a library playlist, also one that Apple Music marks as not editable.
    static func cloudPlaylist(
        for playlist: MusicLibrarySnapshot.Playlist,
        wait: Duration = .seconds(45)
    ) async throws -> (id: String, canEdit: Bool) {
        if let id = await IDs.shared.id(for: playlist.id) { return (id, true) }
        let deadline = ContinuousClock.now + wait
        while true {
            // Its date or global ID can arrive while this waits.
            let snapshot = try await MusicLibraryIndex.read()
            let current = snapshot.playlist(playlist.id) ?? playlist
            let reason: String
            do {
                let candidates = try await allPlaylists(hasFolders: snapshot.hasFolders)
                if let found = await verified(current, in: candidates, beside: snapshot.playlists) {
                    if found.canEdit { await IDs.shared.set(found.id, for: playlist.id) }
                    return (found.id, found.canEdit)
                }
                let named = candidates.filter { $0.name == current.name }
                reason =
                    "iMCP+ can't tell which Apple Music playlist is \"\(current.name)\", so catalog songs can't be added to it. If another playlist has the same name, rename one of them in Music. Otherwise check that Sync Library is on, then try again in a minute. (Apple Music lists \(candidates.count) playlists; \(named.count) with this name\(named.isEmpty ? "" : ": " + named.map { "\($0.id) added \($0.dateAdded.map { "\($0)" } ?? "?")" }.joined(separator: ", ")); local date added \(current.dateAdded.map { "\($0)" } ?? "?"), global ID \(current.globalID ?? "none").)"
            } catch {
                try Task.checkCancellation()
                reason =
                    "iMCP+ couldn't read every playlist and folder from Apple Music, so it can't tell which one is \"\(current.name)\", and catalog songs can't be added to it. Try again in a minute. (\(error.localizedDescription))"
            }
            guard ContinuousClock.now < deadline else { throw MusicPlaylistWriteError.failed(reason) }
            try await Task.sleep(for: .seconds(3))
        }
    }

    /// Creates an empty playlist in the cloud library and returns its cloud ID. Music shows it some seconds later.
    static func createPlaylist(
        name: String,
        description: String,
        parent: String?,
        willSend: () throws -> Void
    ) async throws -> String {
        let data = try await request(
            "/v1/me/library/playlists",
            method: "POST",
            body: try creationBody(name: name, description: description, parent: parent),
            willSend: willSend
        )
        guard let id = try parsePlaylists(data).playlists.first?.id else {
            throw MusicPlaylistWriteError.failed("Apple Music didn't return the new playlist's ID.")
        }
        return id
    }

    /// The catalog IDs of the cloud copy of a library playlist's tracks, in order, leaving out tracks without one.
    static func trackCatalogIDs(cloudPlaylistID: String) async throws -> [String] {
        var ids: [String] = []
        var path: String? = "/v1/me/library/playlists/\(cloudPlaylistID)/tracks?limit=100"
        while let next = path {
            let data = try await request(next)
            let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            for item in object?["data"] as? [[String: Any]] ?? [] {
                let attributes = item["attributes"] as? [String: Any]
                let playParams = attributes?["playParams"] as? [String: Any]
                if let id = playParams?["catalogId"] as? String { ids.append(id) }
            }
            path = object?["next"] as? String
        }
        return ids
    }

    /// Appends catalog songs to a library playlist, in order. It doesn't add them to the library.
    ///
    /// The songs go in several requests. `willSend` gets each request's songs just before it, and stops there by throwing.
    static func appendToPlaylist(
        _ catalogIDs: [String],
        cloudPlaylistID: String,
        willSend: ([String]) throws -> Void,
        load: Load = load
    ) async throws {
        for start in stride(from: 0, to: catalogIDs.count, by: 25) {
            let songs = Array(catalogIDs[start ..< min(start + 25, catalogIDs.count)])
            _ = try await request(
                "/v1/me/library/playlists/\(cloudPlaylistID)/tracks",
                method: "POST",
                body: try JSONSerialization.data(withJSONObject: ["data": songs.map { ["id": $0, "type": "songs"] }]),
                willSend: { try willSend(songs) },
                load: load
            )
        }
    }

    /// The catalog's title, artist and album for each song ID that exists.
    static func catalogSongs(_ ids: [String]) async throws -> [String: MusicKit.Song] {
        var catalog: [String: MusicKit.Song] = [:]
        for start in stride(from: 0, to: ids.count, by: 100) {
            let chunk = ids[start ..< min(start + 100, ids.count)]
            let request = MusicCatalogResourceRequest<MusicKit.Song>(
                matching: \.id,
                memberOf: chunk.map { MusicItemID($0) }
            )
            for song in try await request.response().items { catalog[song.id.rawValue] = song }
        }
        return catalog
    }
}

/// Choosing the songs a library removal takes, so a dry run and the removal choose the same ones.
enum MusicLibraryRemoval {
    /// The most songs one dry run lists, and so the most one removal takes.
    static let maximumTracks = 1000

    struct Selection: Equatable {
        let trackIDs: [String]?
        let addedAfter: Date?
        let addedBefore: Date?
        let onlyInPlaylists: Bool

        init(trackIDs: [String]?, addedAfter: Date?, addedBefore: Date?, onlyInPlaylists: Bool?) throws {
            guard trackIDs != nil || addedAfter != nil || addedBefore != nil else {
                throw MusicPlaylistWriteError.invalid("give trackIDs, addedAfter, addedBefore, or a combination")
            }
            self.trackIDs = trackIDs
            self.addedAfter = addedAfter
            self.addedBefore = addedBefore
            // Selecting by date can sweep up songs the user added themselves, so by default it takes only
            // songs that some playlist holds.
            self.onlyInPlaylists = onlyInPlaylists ?? (trackIDs == nil)
        }
    }

    struct Plan: Equatable {
        /// Newest first.
        var remove: [MusicLibrarySnapshot.Track] = []
        /// Songs that matched but are on no playlist the user filled, kept because of onlyInPlaylists.
        var keptOnNoPlaylist: [MusicLibrarySnapshot.Track] = []
        /// Asked-for IDs that aren't library songs.
        var notInLibrary: [String] = []
        /// Songs that matched beyond ``maximumTracks``, which need another dry run.
        var moreMatched = 0
    }

    /// The exact songs a dry run listed.
    struct Listed: Equatable, Sendable {
        var trackIDs: [String]
        /// Whether the dry run left out songs that are on no playlist.
        var onlyInPlaylists: Bool
    }

    /// The listed songs that a removal may no longer take: gone from the library, or, when the dry run kept songs
    /// on no playlist, taken out of their last one.
    static func changed(_ listed: Listed, in snapshot: MusicLibrarySnapshot) -> [String] {
        let memberships = snapshot.memberships
        return listed.trackIDs.filter { id in
            snapshot.tracks[id]?.inLibrary != true || (listed.onlyInPlaylists && memberships[id] == nil)
        }
    }

    /// The dry runs that can still be applied. They are kept in memory, so a restart forgets them.
    actor Tokens {
        static let shared = Tokens()
        static let lifetimeMinutes = 30
        private static let maximumCount = 20

        private var entries: [(token: String, listed: Listed, issued: Date)] = []

        func issue(_ listed: Listed, now: Date = Date()) -> String {
            prune(now)
            let token = UUID().uuidString
            entries.append((token, listed, now))
            if entries.count > Self.maximumCount { entries.removeFirst() }
            return token
        }

        /// The songs behind a token, which is used up.
        func take(_ token: String, now: Date = Date()) -> Listed? {
            prune(now)
            guard let index = entries.firstIndex(where: { $0.token == token }) else { return nil }
            return entries.remove(at: index).listed
        }

        private func prune(_ now: Date) {
            entries.removeAll { now.timeIntervalSince($0.issued) >= Double(Self.lifetimeMinutes) * 60 }
        }
    }

    static func plan(_ selection: Selection, in snapshot: MusicLibrarySnapshot) -> Plan {
        let memberships = snapshot.memberships
        var plan = Plan()
        var candidates: [MusicLibrarySnapshot.Track]
        if let ids = selection.trackIDs {
            candidates = []
            for id in ids {
                if let track = snapshot.tracks[id], track.inLibrary {
                    candidates.append(track)
                } else {
                    plan.notInLibrary.append(id)
                }
            }
        } else {
            candidates = snapshot.tracks.values.filter { $0.mediaKind == .song && $0.inLibrary }
        }
        candidates = candidates.filter { track in
            selection.addedAfter.map { (track.dateAdded ?? .distantPast) >= $0 } ?? true
                && selection.addedBefore.map { (track.dateAdded ?? .distantFuture) < $0 } ?? true
        }
        .sorted { ($0.dateAdded ?? .distantPast, $0.id) > ($1.dateAdded ?? .distantPast, $1.id) }
        for track in candidates {
            if selection.onlyInPlaylists, memberships[track.id] == nil {
                plan.keptOnNoPlaylist.append(track)
            } else {
                plan.remove.append(track)
            }
        }
        if plan.remove.count > maximumTracks {
            plan.moreMatched = plan.remove.count - maximumTracks
            plan.remove = Array(plan.remove.prefix(maximumTracks))
        }
        return plan
    }
}
