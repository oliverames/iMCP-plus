import Foundation
import MCP
import OSLog

// The Music tools that change playlists and folders; `MusicLibraryReads.swift` has the ones that read them.
// Playlist and library membership stay independent; see `MusicPlaylistWrites.swift`.

private let log = Logger.service("music")
private let writesNote =
    "Allowed only while \"Allow tools that make changes\" is on in iMCP+'s Music settings."

private func iso(_ date: Date?) -> Value {
    date.map { .string(ISO8601DateFormatter().string(from: $0)) } ?? .null
}

extension MusicService {
    @ToolBuilder var musicLibraryWriteTools: [Tool] {
        Tool(
            name: "music_playlist_create",
            description:
                "Create an empty playlist in the user's Music library, at the top level or in a folder, with an optional description. It is made through Apple Music, so it is in the cloud library at once and can take catalog songs and be reordered right away. Music allows several playlists with the same name, so check music_playlists_list first to avoid a second one. \(MusicCreations.toolNote) \(writesNote)",
            inputSchema: .object(
                properties: [
                    "name": .string(
                        description:
                            "The playlist's name, up to \(MusicPlaylistWrites.maximumNameLength) characters"
                    ),
                    "description": .string(description: "The playlist's description"),
                    "folderID": .string(description: "The folder to create it in, from music_folders_list"),
                    "allowDuplicate": .boolean(
                        description: "Make another playlist even if one with this name was just made in the same place"
                    ),
                ],
                required: ["name"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Create Playlist",
                readOnlyHint: false,
                destructiveHint: false,
                openWorldHint: false
            )
        ) { arguments in
            guard let name = arguments["name"]?.stringValue else {
                throw MusicPlaylistWriteError.invalid("name is required")
            }
            let description = try arguments["description"]?.stringValue.map(MusicPlaylistWrites.validatedDescription)
            let folderID = try Self.optionalID(arguments["folderID"], name: "folderID")
            let validName = try MusicPlaylistWrites.validatedName(name)
            return try await MusicCreations.shared.create(
                .init(kind: "playlist", name: validName, folderID: folderID),
                again: arguments["allowDuplicate"]?.boolValue == true
            ) {
                try await MusicNewItems.shared.oneAtATime(kind: "user", name: validName) {
                    try await self.createPlaylist(name: validName, description: description, folderID: folderID)
                }
            }
        }

        Tool(
            name: "music_folder_create",
            description:
                "Create a playlist folder in the user's Music library, at the top level or inside another folder. It is made through Apple Music, so it stays when the library syncs. Move playlists into it with music_playlist_move; rename it with music_playlist_update. \(MusicCreations.toolNote) \(writesNote)",
            inputSchema: .object(
                properties: [
                    "name": .string(description: "The folder's name"),
                    "parentID": .string(description: "A folder to create it in, from music_folders_list"),
                    "allowDuplicate": .boolean(
                        description: "Make another folder even if one with this name was just made in the same place"
                    ),
                ],
                required: ["name"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Create Playlist Folder",
                readOnlyHint: false,
                destructiveHint: false,
                openWorldHint: false
            )
        ) { arguments in
            guard let name = arguments["name"]?.stringValue else {
                throw MusicPlaylistWriteError.invalid("name is required")
            }
            let parentID = try Self.optionalID(arguments["parentID"], name: "parentID")
            let validName = try MusicPlaylistWrites.validatedName(name)
            return try await MusicCreations.shared.create(
                .init(kind: "folder", name: validName, folderID: parentID),
                again: arguments["allowDuplicate"]?.boolValue == true
            ) {
                try await MusicNewItems.shared.oneAtATime(kind: "folder", name: validName) {
                    try await self.createFolder(name: validName, parentID: parentID)
                }
            }
        }

        Tool(
            name: "music_playlist_update",
            description:
                "Rename a playlist or folder, or set or clear a playlist's description (up to \(MusicPlaylistWrites.maximumDescriptionLength) characters). Give name, description, or both. The result has the playlist's name, description and track count. \(writesNote)",
            inputSchema: .object(
                properties: [
                    "id": .string(description: "The playlist's or folder's ID"),
                    "name": .string(description: "The new name"),
                    "description": .string(description: "The new description; an empty string clears it"),
                ],
                required: ["id"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Update Playlist",
                readOnlyHint: false,
                destructiveHint: false,
                openWorldHint: false
            )
        ) { arguments in
            let id = try Self.playlistID(from: arguments["id"])
            let name = try arguments["name"]?.stringValue.map(MusicPlaylistWrites.validatedName)
            let description = try arguments["description"]?.stringValue.map(MusicPlaylistWrites.validatedDescription)
            guard name != nil || description != nil else {
                throw MusicPlaylistWriteError.invalid("give name, description, or both")
            }
            let result = try await self.runPlaylistScript(
                MusicPlaylistScripts.update(playlistID: id, name: name ?? "", description: description)
            )
            guard result.numberOfItems >= 3 else {
                throw MusicPlaylistWriteError.scriptFailed("Music returned an unexpected answer")
            }
            if name != nil { await MusicCreations.shared.forget(id) }
            return [
                "id": .string(id),
                "name": .string(result.atIndex(1)?.stringValue ?? ""),
                "description": .string(result.atIndex(2)?.stringValue ?? ""),
                "trackCount": .int(Int(result.atIndex(3)?.int32Value ?? 0)),
            ] as Value
        }

        Tool(
            name: "music_playlist_move",
            description:
                "Move playlists or folders into a folder, ones someone else made and the user added included, or a playlist out of its folder to the top level (folderID omitted or empty). Music can't move a playlist out of a folder in place, so that makes a copy at the top level with the same tracks, name and description, deletes the original once the copy holds every track, and reports the new ID; a shared playlist's link doesn't carry over. Because of that delete, moving to the top level requires confirm: true. Each playlist gets its own result. \(writesNote)",
            inputSchema: .object(
                properties: [
                    "ids": .array(
                        description: "The playlists and folders to move",
                        items: .string(),
                        minItems: 1,
                        maxItems: 100
                    ),
                    "folderID": .string(
                        description: "The folder to move them into; omit or leave empty for the top level"
                    ),
                    "confirm": .boolean(
                        description: "Must be true to move out of a folder, which deletes the original playlist"
                    ),
                ],
                required: ["ids"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Move Playlists",
                readOnlyHint: false,
                destructiveHint: true,
                openWorldHint: false
            )
        ) { arguments in
            let ids = try MusicPlaylistWrites.validatedTrackIDs(from: arguments["ids"], name: "ids")
            let folderID = try Self.optionalID(arguments["folderID"], name: "folderID")
            if folderID == nil {
                try MusicPlaylistWrites.requireConfirmation(
                    arguments["confirm"],
                    action: "move a playlist out of its folder, which replaces it with a copy and deletes the original"
                )
            }
            return try await self.movePlaylists(ids, to: folderID)
        }

        Tool(
            name: "music_playlist_add_tracks",
            description:
                "Add tracks to a playlist that the user filled themselves. Adding to a playlist never adds a song to the library. trackIDs are tracks Music already has, in the library or only in playlists, from music_playlist_tracks or music_library_tracks; IDs Music doesn't have are reported in notFound. catalogIDs are Apple Music catalog songs from music_catalog_search: each is added to the playlist by its exact catalog ID, through Apple Music (this needs an Apple Music subscription with Sync Library on), in the order given, and stays out of the library unless it was already there. Each song's result has its status (added, pending or failed), trackID, and inLibrary; libraryChanged marks a song that Music put in the library anyway. Up to \(MusicCatalogAdd.inlineLimit) catalog songs are handled before the call answers, waiting up to \(Int(MusicCatalogAdd.inlineWait.components.seconds)) seconds for Music to show them. More (up to \(MusicPlaylistWrites.maximumTracks)) or background: true starts a job and answers at once with a jobID; call again with only jobID to read its status. A job is forgotten when iMCP+ restarts. The result has the playlist's trackCount. A song the playlist already has is added again when Music allows it, and reported as alreadyInPlaylist when it doesn't. A catalog song sent in the last few minutes that Music hasn't shown yet isn't sent twice: it is reported as pending with notSentAgain. Smart playlists, folders, and playlists that Music manages can't be changed. \(writesNote)",
            inputSchema: .object(
                properties: [
                    "id": .string(description: "The playlist's ID, from music_playlists_list"),
                    "trackIDs": .array(
                        description:
                            "The persistent IDs of tracks Music has, from music_playlist_tracks or music_library_tracks. A catalog song ID given here is treated as one of catalogIDs",
                        items: .string(),
                        minItems: 1,
                        maxItems: MusicPlaylistWrites.maximumTracks
                    ),
                    "catalogIDs": .array(
                        description:
                            "The IDs of Apple Music catalog songs, from music_catalog_search results of type song. Give trackIDs, catalogIDs, or both",
                        items: .string(),
                        minItems: 1,
                        maxItems: MusicPlaylistWrites.maximumTracks
                    ),
                    "background": .boolean(
                        description:
                            "Answer at once with a jobID and add the catalog songs in the background. On by default above \(MusicCatalogAdd.inlineLimit) catalog songs"
                    ),
                    "jobID": .string(
                        description:
                            "Read the status of a job this tool started. Pass it alone, with no songs; nothing is added. A client that can only send id may pass the job's ID there"
                    ),
                ],
                required: [],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Add Tracks to Playlist",
                readOnlyHint: false,
                destructiveHint: false,
                openWorldHint: false
            )
        ) { arguments in
            if let status = try await Self.jobStatus(arguments) { return status }
            let id = try Self.playlistID(from: arguments["id"])
            let wanted = try MusicPlaylistWrites.validatedAddition(
                trackIDs: arguments["trackIDs"],
                catalogIDs: arguments["catalogIDs"]
            )
            return try await self.addToPlaylist(
                id,
                trackIDs: wanted.tracks,
                catalogIDs: wanted.catalog,
                background: arguments["background"]?.boolValue
            )
        }

        Tool(
            name: "music_playlist_remove_tracks",
            description:
                "Remove tracks from a playlist that the user filled themselves, by track ID, as music_playlist_tracks lists them for that playlist. It removes every copy of each track from the playlist and never changes whether a song is in the library; a song that is only in this playlist is gone from Music once it is removed. IDs that aren't in the playlist are reported in notFound. The result has the playlist's trackCount. Smart playlists, folders, and playlists that Music manages can't be changed. \(writesNote)",
            inputSchema: .object(
                properties: [
                    "id": .string(description: "The playlist's ID, from music_playlists_list"),
                    "trackIDs": .array(
                        description:
                            "The persistent IDs of the tracks to remove, from music_playlist_tracks of this playlist",
                        items: .string(),
                        minItems: 1,
                        maxItems: MusicPlaylistWrites.maximumTracks
                    ),
                ],
                required: ["id", "trackIDs"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Remove Tracks from Playlist",
                readOnlyHint: false,
                destructiveHint: true,
                openWorldHint: false
            )
        ) { arguments in
            let id = try Self.playlistID(from: arguments["id"])
            let trackIDs = try MusicPlaylistWrites.validatedTrackIDs(from: arguments["trackIDs"])
            let result = try await self.runPlaylistEdit(
                MusicPlaylistScripts.removeTracks(playlistID: id, trackIDs: trackIDs),
                playlistID: id
            )
            return try MusicPlaylistResults.changed(from: result, playlistID: id, changedKey: "removed")
        }

        Tool(
            name: "music_playlist_replace_track",
            description:
                "Replace one track of a playlist with another, in the same position: a catalog song by its exact catalog ID, or a track Music already has. Give the track to replace by trackID, and position (1-based) as well if it is in the playlist more than once. The library is left as it was. Music has no way to put a track at a position, so the tracks after it are copied back in order, and Music records them as added to the playlist now. When Music is slow to show a catalog song, the result says pending and iMCP+ finishes the swap when the song arrives. The result has the new trackID, inLibrary, and the playlist's trackCount. \(writesNote)",
            inputSchema: .object(
                properties: [
                    "id": .string(description: "The playlist's ID"),
                    "trackID": .string(description: "The track to replace, from music_playlist_tracks"),
                    "position": .integer(description: "The 1-based position of the track to replace", minimum: 1),
                    "catalogID": .string(
                        description: "The catalog song to put in its place, from music_catalog_search"
                    ),
                    "newTrackID": .string(description: "A track Music has to put in its place"),
                ],
                required: ["id"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Replace Playlist Track",
                readOnlyHint: false,
                destructiveHint: true,
                openWorldHint: false
            )
        ) { arguments in
            try await self.replaceTrack(arguments)
        }

        Tool(
            name: "music_playlist_reorder",
            description:
                "Put a playlist's tracks in a new order: give trackIDs, every track of the playlist in the order wanted (a track that appears twice is listed twice), or sortBy. Tracks before the first one that moves stay put; the rest are copied back in the new order, and Music records them as added to the playlist now. The library is left as it was. The result has the playlist's trackCount. \(writesNote)",
            inputSchema: .object(
                properties: [
                    "id": .string(description: "The playlist's ID"),
                    "trackIDs": .array(
                        description: "Every track ID of the playlist, in the new order",
                        items: .string(),
                        minItems: 1
                    ),
                    "sortBy": .string(
                        description: "Sort by this instead of giving trackIDs",
                        enum: MusicPlaylistOrder.SortKey.allCases.map { .string($0.rawValue) }
                    ),
                    "descending": .boolean(description: "Sort from highest to lowest", default: false),
                ],
                required: ["id"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Reorder Playlist",
                readOnlyHint: false,
                destructiveHint: false,
                openWorldHint: false
            )
        ) { arguments in
            try await self.reorderPlaylist(arguments)
        }

        Tool(
            name: "music_playlist_remove_duplicates",
            description:
                "Remove the later copies of tracks that appear more than once in a playlist, keeping the first. With sameCatalogSong (on by default), two different tracks of the same catalog song count as copies. The library is left as it was. The result lists each copy removed, with its position, and the playlist's trackCount. \(writesNote)",
            inputSchema: .object(
                properties: [
                    "id": .string(description: "The playlist's ID"),
                    "sameCatalogSong": .boolean(
                        description: "Also treat different tracks with the same catalog ID as copies",
                        default: true
                    ),
                ],
                required: ["id"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Remove Duplicate Tracks",
                readOnlyHint: false,
                destructiveHint: true,
                openWorldHint: false
            )
        ) { arguments in
            try await self.removeDuplicates(arguments)
        }

        Tool(
            name: "music_playlist_delete",
            description:
                "Delete a playlist, or an empty folder. Requires confirm: true. Songs in the library stay there; a song that was only in this playlist is gone from Music, and the result lists those under tracksGoneFromMusic. Smart playlists, folders with playlists in them, and playlists that Music manages can't be deleted. \(writesNote)",
            inputSchema: .object(
                properties: [
                    "id": .string(description: "The playlist's or empty folder's ID"),
                    "confirm": .boolean(description: "Must be true"),
                ],
                required: ["id", "confirm"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Delete Playlist",
                readOnlyHint: false,
                destructiveHint: true,
                openWorldHint: false
            )
        ) { arguments in
            try MusicPlaylistWrites.requireConfirmation(arguments["confirm"], action: "delete the playlist")
            return try await self.deletePlaylist(try Self.playlistID(from: arguments["id"]))
        }

        Tool(
            name: "music_library_remove",
            description:
                "Remove songs from the user's library, by trackIDs from music_library_tracks or by the date they were added (addedAfter, addedBefore). Removing a song from the library leaves it in its playlists. Run it first with dryRun: true, which changes nothing and lists what would go, how many are in playlists the user filled, and the songs on no playlist (often the user's own adds, kept when onlyInPlaylists is on). Show the user that count, then apply with only confirm: true and the dry run's dryRunToken, which removes exactly the songs it listed (up to \(MusicLibraryRemoval.maximumTracks); moreMatched counts the rest, which need another dry run). A token works once, for \(MusicLibraryRemoval.Tokens.lifetimeMinutes) minutes, and the call refuses if any of those songs changed since. onlyInPlaylists (on by default when selecting by date) keeps every song that isn't in one of the user's playlists. The result reports, for each song, every playlist it was in and whether it is still there, with each playlist's trackCount. \(writesNote)",
            inputSchema: .object(
                properties: [
                    "trackIDs": .array(
                        description: "The library tracks to remove",
                        items: .string(),
                        minItems: 1,
                        maxItems: MusicPlaylistWrites.maximumTracks
                    ),
                    "addedAfter": .string(description: "Select songs added at or after this time, ISO 8601"),
                    "addedBefore": .string(description: "Select songs added before this time, ISO 8601"),
                    "onlyInPlaylists": .boolean(
                        description:
                            "Remove only songs that are in at least one playlist the user filled. On by default when selecting by date"
                    ),
                    "dryRun": .boolean(description: "List what would be removed and change nothing", default: false),
                    "dryRunToken": .string(
                        description:
                            "The token the dry run returned. Required to remove anything; pass no selection with it"
                    ),
                    "confirm": .boolean(description: "Must be true to remove anything"),
                ],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Remove Songs from Library",
                readOnlyHint: false,
                destructiveHint: true,
                openWorldHint: false
            )
        ) { arguments in
            try await self.removeFromLibrary(arguments)
        }
    }
}

// MARK: - Work

extension MusicService {
    static func optionalID(_ value: Value?, name: String) throws -> String? {
        guard let value, !value.isNull, value.stringValue?.isEmpty == false else { return nil }
        return try MusicPlaylistWrites.validatedID(value, name: name)
    }

    /// Stops a change that was cancelled, or whose permission was turned off, since its call began.
    /// A change can wait minutes for iCloud or for Music, so this runs right before each step that changes something.
    private func requireWritesAllowed() throws {
        try Task.checkCancellation()
        guard areWritesEnabled() else { throw MusicPlaylistWriteError.writesTurnedOff }
    }

    func runPlaylistScript(_ call: NSAppleScript.Subroutine) async throws -> NSAppleEventDescriptor {
        if MusicPlaylistScripts.changesMusic(call) { try requireWritesAllowed() }
        guard let target = MusicPlaylistScripts.wakeTarget(of: call) else {
            return try await executeAppleScript(MusicPlaylistScripts.source, calling: call)
        }
        // Waking iCloud edits the playlist's description, which makes Music fetch a shared playlist again and
        // can undo a song edit made meanwhile (#119).
        if await MusicCloudEdits.shared.mayHaveLostConnection(), await !MusicCloudLibrary.isShared(target) {
            // The change itself reports what is wrong with the playlist, if anything is.
            _ = try? await executeAppleScript(
                MusicPlaylistScripts.source,
                calling: MusicPlaylistScripts.wakeCloud(playlistID: target)
            )
            try requireWritesAllowed()
        }
        let result = try await executeAppleScript(MusicPlaylistScripts.source, calling: call)
        await MusicCloudEdits.shared.edited()
        return result
    }

    /// How long the steps after a change wait for the scripts before them: longer than the longest script may run.
    static let followUpWait: TimeInterval = 1000

    /// Runs the steps that follow a change already made in the same call. Giving up on them would leave it half done,
    /// so they wait long for their turn, and one that still gets none doesn't tell the caller that nothing changed.
    func afterChange<T: Sendable>(_ made: String, _ steps: @Sendable () async throws -> T) async throws -> T {
        do {
            return try await NSAppleScript.$queueWaitLimit.withValue(Self.followUpWait) { try await steps() }
        } catch is NSAppleScript.QueueBusyError {
            throw MusicPlaylistWriteError.failed(
                "\(made), but Music was busy with other requests for too long, so iMCP+ couldn't finish or check it. Don't repeat the call before you read the playlist with music_playlist_tracks."
            )
        }
    }

    /// Runs a script that changes which tracks a playlist holds, and notes when, so that catalog songs sent to the
    /// playlist through Apple Music wait for the change to reach iCloud. Music syncs script edits up and Apple Music
    /// adds down; when one of each reaches the same playlist within the sync window, one of them is lost (#84).
    /// So an edit is refused while catalog songs sent to the playlist are still on their way.
    /// With `changesTracks` false the script only checks the playlist, so it isn't an edit to wait for.
    func runPlaylistEdit(
        _ call: NSAppleScript.Subroutine,
        playlistID: String,
        changesTracks: Bool = true
    ) async throws -> NSAppleEventDescriptor {
        let waiting = await MusicCatalogAdd.InFlightSongs.shared.pendingCount(playlistID: playlistID)
        guard waiting == 0 else {
            throw MusicPlaylistWriteError.failed(
                "Apple Music is still adding \(waiting) catalog song\(waiting == 1 ? "" : "s") to this playlist, and a change made before they arrive can be lost. Try again once music_playlist_tracks shows them, or after a few minutes."
            )
        }
        let result = try await runPlaylistScript(call)
        if changesTracks {
            await MusicCatalogAdd.PlaylistEdits.shared.edited(playlistID)
            if await MusicCloudLibrary.isShared(playlistID) {
                try await afterChange("The playlist was changed") { try await requireKept(playlistID) }
            }
        }
        return result
    }

    /// Watches a shared playlist through the sync that follows an edit. When Music's copy of the playlist is out of
    /// date, it takes the edit, sends Apple nothing and puts the old songs back seconds later (#119).
    private func requireKept(_ playlistID: String) async throws {
        let edited = try await playlistTitles(playlistID)
        for _ in 0 ..< 5 {
            try await Task.sleep(for: .seconds(2))
            let now = try await playlistTitles(playlistID).titles
            guard now == edited.titles else {
                throw MusicPlaylistWriteError.failed(
                    "\"\(edited.name)\" is a shared playlist, and its songs changed again when Music synced: it had \(edited.titles.count) after the edit and has \(now.count) now. Music may have undone the edit, which happens when its copy of a shared playlist is out of date. Read the playlist to see what it has. If the edit is gone, ask the user to quit and reopen Music, then try again."
                )
            }
        }
        // Music can also make a change on this Mac only, when it has no record of the one song, and say nothing.
        guard let playlist = try? await MusicLibraryIndex.read().playlist(playlistID),
            let cloudID = try? await MusicCloudLibrary.cloudPlaylist(for: playlist, wait: .zero).id
        else { return }
        var counts: (here: Int, apple: Int)?
        for attempt in 0 ..< 6 {
            if attempt > 0 { try await Task.sleep(for: .seconds(5)) }
            let order = try await playlistOrder(playlistID).ids
            let tracks = try await MusicLibraryIndex.read().tracks
            guard let apple = try? await MusicCloudLibrary.trackCatalogIDs(cloudPlaylistID: cloudID).count
            else { return }
            // Songs that aren't from the catalog have no ID in either list.
            let here = order.count { tracks[$0]?.catalogID != nil }
            if here == apple { return }
            counts = (here, apple)
        }
        if let counts {
            throw MusicPlaylistWriteError.failed(
                "Music made the change to the shared playlist \"\(edited.name)\" on this Mac, but Apple's copy doesn't match yet: it has \(counts.apple) catalog songs and this Mac has \(counts.here). Don't repeat the change, which could apply it twice. Read the playlist again in a few minutes. If a song came back, the user can remove it in Music's own window."
            )
        }
    }

    /// A playlist's songs by title. Apple can swap a song for its own edition after an edit, which changes the
    /// track ID and the album but not the title.
    private func playlistTitles(_ id: String) async throws -> (name: String, titles: [String]) {
        let read = try MusicPlaylistResults.trackIDs(
            from: try await runPlaylistScript(MusicPlaylistScripts.trackTitles(playlistID: id))
        )
        return (read.name, read.ids)
    }

    /// A playlist's track IDs in order, as Music's scripting numbers positions.
    func playlistOrder(_ id: String) async throws -> (name: String, ids: [String]) {
        try MusicPlaylistResults.trackIDs(
            from: try await runPlaylistScript(MusicPlaylistScripts.trackIDs(playlistID: id))
        )
    }

    /// The status of a job, when the call asks only for that.
    static func jobStatus(_ arguments: [String: Value]) async throws -> Value? {
        // A client holding an older tool list can only send id, so a job's ID is taken there too.
        let asked =
            arguments["jobID"]?.stringValue
            ?? arguments["id"]?.stringValue.flatMap { $0.count == 8 ? $0 : nil }
        guard let jobID = asked, !jobID.isEmpty else { return nil }
        guard let job = await MusicCatalogAdd.Jobs.shared.job(jobID) else {
            throw MusicPlaylistWriteError.invalid(
                "no job has the ID \(jobID). Jobs are forgotten when iMCP+ restarts; read the playlist or library to see what was added"
            )
        }
        // A status read changes nothing, so its card doesn't say it did.
        ToolCallContext.viewData?.set(AppWidget.unchangedKey, .bool(true))
        return job.value()
    }

    // MARK: Library

    func removeFromLibrary(_ arguments: [String: Value]) async throws -> Value {
        func date(_ key: String) throws -> Date? {
            guard let raw = arguments[key]?.stringValue, !raw.isEmpty else { return nil }
            guard let date = MusicLibraryQuery.date(fromISO8601String: raw) else {
                throw MusicPlaylistWriteError.invalid("\(key) must be an ISO 8601 date or time")
            }
            return date
        }
        guard arguments["dryRun"]?.boolValue == true else { return try await removeListedSongs(arguments) }
        var ids: [String]?
        if let value = arguments["trackIDs"], !value.isNull {
            ids = try MusicPlaylistWrites.validatedTrackIDs(from: value)
        }
        let selection = try MusicLibraryRemoval.Selection(
            trackIDs: ids,
            addedAfter: date("addedAfter"),
            addedBefore: date("addedBefore"),
            onlyInPlaylists: arguments["onlyInPlaylists"]?.boolValue
        )
        let snapshot = try await MusicLibraryIndex.read()
        let plan = MusicLibraryRemoval.plan(selection, in: snapshot)
        let memberships = snapshot.memberships
        func entry(_ track: MusicLibrarySnapshot.Track) -> Value {
            [
                "id": .string(track.id), "name": .string(track.name), "artist": .string(track.artist),
                "album": .string(track.album), "dateAdded": iso(track.dateAdded),
                "catalogID": track.catalogID.map(Value.string) ?? .null,
                "playlists": .array((memberships[track.id] ?? []).map { .string($0.name) }),
            ]
        }
        ToolCallContext.viewData?.set(AppWidget.unchangedKey, .bool(true))
        var token: String?
        if !plan.remove.isEmpty {
            token = await MusicLibraryRemoval.Tokens.shared.issue(
                .init(trackIDs: plan.remove.map(\.id), onlyInPlaylists: selection.onlyInPlaylists)
            )
        }
        return [
            "dryRun": true,
            "count": .int(plan.remove.count),
            "dryRunToken": token.map(Value.string) ?? .null,
            "moreMatched": .int(plan.moreMatched),
            "inPlaylists": .int(plan.remove.filter { memberships[$0.id] != nil }.count),
            "onNoPlaylist": .int(plan.remove.filter { memberships[$0.id] == nil }.count),
            "keptOnNoPlaylist": .array(plan.keptOnNoPlaylist.map(entry)),
            "notInLibrary": .array(plan.notInLibrary.map(Value.string)),
            "libraryTrackCount": .int(snapshot.songCount),
            "tracks": .array(plan.remove.map(entry)),
            "note": .string(
                token == nil
                    ? "Nothing matched, so there is nothing to remove."
                    : "Nothing was changed. To remove exactly these songs, call again with only confirm: true and this dryRunToken."
            ),
        ] as Value
    }

    /// Removes exactly the songs that a dry run listed, and refuses when any of them changed since.
    private func removeListedSongs(_ arguments: [String: Value]) async throws -> Value {
        try MusicPlaylistWrites.requireConfirmation(arguments["confirm"], action: "remove songs from the library")
        guard let token = arguments["dryRunToken"]?.stringValue, !token.isEmpty else {
            throw MusicPlaylistWriteError.invalid(
                "dryRunToken is required: run with dryRun: true first, show the person what it lists, then pass its dryRunToken"
            )
        }
        let selecting = ["trackIDs", "addedAfter", "addedBefore", "onlyInPlaylists"].filter {
            arguments[$0].map { !$0.isNull } ?? false
        }
        guard selecting.isEmpty else {
            throw MusicPlaylistWriteError.invalid(
                "pass dryRunToken without \(selecting.joined(separator: ", ")); the token already names the songs"
            )
        }
        guard let listed = await MusicLibraryRemoval.Tokens.shared.take(token) else {
            throw MusicPlaylistWriteError.invalid(
                "that dryRunToken isn't valid: each works once, for \(MusicLibraryRemoval.Tokens.lifetimeMinutes) minutes. Run the dry run again"
            )
        }
        let changed = MusicLibraryRemoval.changed(listed, in: try await MusicLibraryIndex.read())
        guard changed.isEmpty else {
            throw MusicPlaylistWriteError.invalid(
                "\(changed.count) of the \(listed.trackIDs.count) songs changed since the dry run, so nothing was removed. Run the dry run again and check it"
            )
        }
        var results: [Value] = []
        var last: Value = .null
        var failure: String?
        let removeIDs = listed.trackIDs
        for start in stride(from: 0, to: removeIDs.count, by: MusicPlaylistWrites.maximumTracks) {
            do {
                last = try await removeFromLibrary(
                    Array(removeIDs[start ..< min(start + MusicPlaylistWrites.maximumTracks, removeIDs.count)])
                )
            } catch  where !results.isEmpty {
                // The songs before these are gone, which the caller has to hear.
                failure =
                    "Music stopped after the songs in results (\(error.localizedDescription)). Check the other \(removeIDs.count - results.count) with music_library_tracks, then run a new dry run for the ones still there."
                break
            }
            results += last.objectValue?["results"]?.arrayValue ?? []
        }
        let lost = results.flatMap { result in
            (result.objectValue?["playlists"]?.arrayValue ?? []).filter {
                $0.objectValue?["stillInPlaylist"] == false
            }
        }
        var object: [String: Value] = [
            "removed": .int(results.filter { $0.objectValue?["status"] == "removed" }.count),
            "playlistEntriesLost": .int(lost.count),
            "libraryTrackCount": last.objectValue?["libraryTrackCount"] ?? .null,
            "results": .array(results),
        ]
        if let failure { object["error"] = .string(failure) }
        return .object(object)
    }

    func removeFromLibrary(_ ids: [String]) async throws -> Value {
        let before = try await MusicLibraryIndex.read()
        let memberships = before.memberships
        let answer = try await runPlaylistScript(MusicPlaylistScripts.removeFromLibrary(trackIDs: ids))
        guard answer.numberOfItems >= 3, let removedList = answer.atIndex(1), let missingList = answer.atIndex(2)
        else { throw MusicPlaylistWriteError.scriptFailed("Music returned an unexpected answer") }
        let removed = Set(MusicPlaylistResults.strings(ofList: removedList))
        let missing = Set(MusicPlaylistResults.strings(ofList: missingList))

        // Music shows the change some moments later.
        var after = try await MusicLibraryIndex.read()
        let deadline = ContinuousClock.now + .seconds(15)
        while ContinuousClock.now < deadline,
            removed.contains(where: { after.tracks[$0]?.inLibrary == true })
        {
            try await Task.sleep(for: .seconds(1))
            after = try await MusicLibraryIndex.read()
        }

        let results: [Value] = ids.map { id in
            let track = before.tracks[id]
            var object: [String: Value] = ["trackID": .string(id)]
            if let track {
                object["name"] = .string(track.name)
                object["artist"] = .string(track.artist)
                object["catalogID"] = track.catalogID.map(Value.string) ?? .null
            }
            if missing.contains(id) || !removed.contains(id) {
                object["status"] = "notInLibrary"
                return .object(object)
            }
            let gone = after.tracks[id]?.inLibrary != true
            object["status"] = gone ? "removed" : "pending"
            object["playlists"] = .array(
                (memberships[id] ?? []).map { playlist in
                    let now = after.playlist(playlist.id)
                    let stillByID = now?.trackIDs.contains(id) ?? false
                    // A playlist entry can come back under a new track ID for the same catalog song.
                    let sameSong = now?.trackIDs.first { entry in
                        track?.catalogID != nil && after.tracks[entry]?.catalogID == track?.catalogID
                    }
                    var entry: [String: Value] = [
                        "id": .string(playlist.id),
                        "name": .string(playlist.name),
                        "stillInPlaylist": .bool(stillByID || sameSong != nil),
                        "trackCount": .int(now?.trackIDs.count ?? 0),
                    ]
                    if !stillByID, let sameSong { entry["trackIDNow"] = .string(sameSong) }
                    return .object(entry)
                }
            )
            return .object(object)
        }
        return [
            "removed": .int(results.filter { $0.objectValue?["status"] == "removed" }.count),
            "libraryTrackCount": .int(after.songCount),
            "results": .array(results),
        ] as Value
    }

    // MARK: Adding to a playlist

    func addToPlaylist(_ id: String, trackIDs: [String], catalogIDs: [String], background: Bool?) async throws
        -> Value
    {
        // Tracks that are only in playlists aren't in the library playlist, so the script copies them
        // from a playlist that holds them.
        var sources: [String] = trackIDs.map { _ in "" }
        if !trackIDs.isEmpty, let snapshot = try? await MusicLibraryIndex.read() {
            let memberships = snapshot.memberships
            sources = trackIDs.map { trackID in
                guard snapshot.tracks[trackID]?.inLibrary == false else { return "" }
                return memberships[trackID]?.first { $0.kind == "user" }?.id ?? ""
            }
        }
        // This also refuses a playlist that is missing or can't be changed before any catalog song is sent.
        let result = try await runPlaylistEdit(
            MusicPlaylistScripts.addTracks(playlistID: id, trackIDs: trackIDs, sourceIDs: sources),
            playlistID: id,
            changesTracks: !trackIDs.isEmpty
        )
        var changed = try MusicPlaylistResults.changed(from: result, playlistID: id, changedKey: "added")
        if let present = result.atIndex(6).map(MusicPlaylistResults.strings(ofList:)), !present.isEmpty,
            var object = changed.objectValue
        {
            object["alreadyInPlaylist"] = .array(present.map(Value.string))
            object["note"] =
                "The playlist already has the songs in alreadyInPlaylist, and Music didn't add a second copy."
            changed = .object(object)
        }
        guard !catalogIDs.isEmpty else { return changed }
        do {
            return try await addCatalogSongs(
                catalogIDs,
                to: id,
                after: changed,
                addedTracks: !trackIDs.isEmpty,
                background: background
            )
        } catch  where !(changed.objectValue?["added"]?.arrayValue ?? []).isEmpty {
            // The library tracks are in the playlist, so a plain failure would have them added twice.
            var object = changed.objectValue ?? [:]
            object["error"] = .string(
                "The tracks in added are in the playlist, but the catalog songs weren't confirmed: \(error.localizedDescription) Check music_playlist_tracks, then send only the missing catalogIDs."
            )
            return .object(object)
        }
    }

    /// Adds catalog songs to a playlist. `changed` is the result of the library tracks added just before.
    private func addCatalogSongs(
        _ catalogIDs: [String],
        to id: String,
        after changed: Value,
        addedTracks: Bool,
        background: Bool?
    ) async throws -> Value {
        try await authorizeCatalogAccess()

        // A song sent moments ago that Music hasn't shown yet isn't sent again.
        let snapshot = try await MusicLibraryIndex.read()
        var counts: [String: Int] = [:]
        for trackID in snapshot.playlist(id)?.trackIDs ?? [] {
            if let catalogID = snapshot.tracks[trackID]?.catalogID { counts[catalogID, default: 0] += 1 }
        }
        let jobID = MusicCatalogAdd.Jobs.newID()
        let (sending, waiting) = await MusicCatalogAdd.InFlightSongs.shared.reserve(
            catalogIDs,
            playlistID: id,
            counts: counts,
            jobID: jobID
        )
        let notSentAgain = waiting.map { MusicCatalogAdd.InFlight.value(catalogID: $0.0, entry: $0.1) }
        guard !sending.isEmpty else {
            var object = changed.objectValue ?? [:]
            object["catalog"] = .array(notSentAgain)
            return .object(object)
        }

        let job = await MusicCatalogAdd.Jobs.shared.start(
            id: jobID,
            playlistID: id,
            songs: sending.map { MusicCatalogAdd.Song(catalogID: $0) }
        )
        // Songs sent right after a script edit wait for iCloud to have the edit, which can take minutes,
        // so they go out as a job.
        let waitsForSync = await MusicCatalogAdd.PlaylistEdits.shared.recentEdit(id) != nil
        if waitsForSync || (background ?? (sending.count > MusicCatalogAdd.inlineLimit)) {
            Task.detached(priority: .userInitiated) {
                await self.runPlaylistAdd(job: job.id, wait: MusicCatalogAdd.jobWait)
            }
            var object = job.value().objectValue ?? [:]
            object["name"] = changed.objectValue?["name"]
            object["trackCount"] = changed.objectValue?["trackCount"]
            if addedTracks {
                object["added"] = changed.objectValue?["added"]
                object["notFound"] = changed.objectValue?["notFound"]
                object["alreadyInPlaylist"] = changed.objectValue?["alreadyInPlaylist"]
            }
            if !notSentAgain.isEmpty { object["notSentAgain"] = .array(notSentAgain) }
            if waitsForSync {
                object["note"] =
                    "This playlist was changed a moment ago, so the catalog songs wait until iCloud has that change before Apple Music adds them; otherwise one of the two changes can be lost. Check with jobID."
            }
            return Value.object(object)
        }
        await runPlaylistAdd(job: job.id, wait: MusicCatalogAdd.inlineWait)
        guard let finished = await MusicCatalogAdd.Jobs.shared.job(job.id), var object = changed.objectValue
        else { return changed }
        if let failure = finished.failure { throw MusicPlaylistWriteError.failed(failure) }
        let addedHere = finished.songs.filter(\.addedToPlaylist).compactMap(\.trackID)
        object["added"] = .array((changed.objectValue?["added"]?.arrayValue ?? []) + addedHere.map(Value.string))
        if let count = finished.trackCount {
            object["trackCountAfter"] = .int(count)
            object["trackCount"] = .int(count)
        }
        object["catalog"] = .array(finished.songs.map { $0.value(finished: true) } + notSentAgain)
        object["timing"] = .object(finished.timing.mapValues { .double(($0 * 10).rounded() / 10) })
        return Value.object(object)
    }

    private func runPlaylistAdd(job jobID: String, wait: Duration) async {
        guard let playlistID = await MusicCatalogAdd.Jobs.shared.job(jobID)?.playlistID else { return }
        await runJob(jobID) { progress in
            let clock = ContinuousClock()
            var mark = clock.now
            progress.songs = try await self.withCatalogDetails(progress.songs)
            progress.timing["catalogSeconds"] = mark.seconds

            mark = clock.now
            var snapshot = try await MusicLibraryIndex.read()
            guard let playlist = snapshot.playlist(playlistID) else {
                throw MusicPlaylistWriteError.noSuchPlaylist(playlistID)
            }
            let (cloudID, canEdit) = try await MusicCloudLibrary.cloudPlaylist(for: playlist)
            progress.timing["lookupSeconds"] = mark.seconds

            mark = clock.now
            try await self.waitForCloudSync(playlistID: playlistID, cloudID: cloudID)
            progress.timing["cloudSyncSeconds"] = mark.seconds

            // Read after the wait, so tracks that a script edit just added aren't taken for arriving songs.
            snapshot = try await MusicLibraryIndex.read()
            let before = snapshot.playlist(playlistID)?.trackIDs ?? playlist.trackIDs
            // Whether each track Music links a song to was in the library before the add, so a song that
            // joins an existing library copy isn't reported as a library change.
            let libraryBefore = snapshot.tracks.mapValues(\.inLibrary)

            mark = clock.now
            let sending = progress.songs.filter { $0.error == nil }.map(\.catalogID)
            do {
                try await MusicCloudLibrary.appendToPlaylist(sending, cloudPlaylistID: cloudID) { songs in
                    try progress.requests.willSend(songs) { try self.requireWritesAllowed() }
                }
                progress.requests.finished()
            } catch {
                let refused = MusicCloudLibrary.isRefusal(error, canEdit: canEdit)
                progress.requests.stop(
                    &progress.songs,
                    error: "Not added: \(ToolErrorText.message(for: error))",
                    refused: refused
                )
                // Some are on their way, or may be, so the job goes on to report those.
                if !progress.songs.contains(where: \.isAwaited) {
                    guard refused, !canEdit else { throw error }
                    throw MusicPlaylistWriteError.notEditable(
                        "\(MusicCloudLibrary.notEditableMessage(playlist.name)) Apple Music's answer: \(ToolErrorText.message(for: error))"
                    )
                }
            }
            progress.timing["sendSeconds"] = mark.seconds
            await progress.save(nil)

            mark = clock.now
            let deadline = clock.now + wait
            // Apple Music takes a song that the playlist already has and can then add nothing. Once the others
            // are here, such a song gets a short while more, not the whole wait.
            let present = Set(before.compactMap { snapshot.tracks[$0]?.catalogID })
            var othersArrived: ContinuousClock.Instant?
            let awaitedCount = progress.songs.count(where: \.isAwaited)
            while true {
                try await Task.sleep(for: .seconds(2))
                snapshot = try await MusicLibraryIndex.read()
                let after = snapshot.playlist(playlistID)?.trackIDs ?? []
                let entries = MusicCatalogAdd.newEntries(before: before, after: after)
                let final = entries.count >= awaitedCount || clock.now >= deadline
                MusicCatalogAdd.assign(
                    &progress.songs,
                    entries: entries,
                    catalogID: { snapshot.tracks[$0]?.catalogID },
                    final: final
                )
                for index in progress.songs.indices {
                    if let trackID = progress.songs[index].trackID {
                        progress.songs[index].inLibraryBefore = libraryBefore[trackID] ?? false
                        progress.songs[index].inLibrary = snapshot.tracks[trackID]?.inLibrary
                    }
                }
                await MusicCatalogAdd.InFlightSongs.shared.arrived(
                    progress.songs.filter { $0.trackID != nil }.map(\.catalogID),
                    playlistID: playlistID
                )
                progress.timing["waitSeconds"] = mark.seconds
                let awaited = progress.songs.filter(\.isAwaited)
                if !awaited.isEmpty, awaited.allSatisfy({ present.contains($0.catalogID) }) {
                    let since = othersArrived ?? clock.now
                    othersArrived = since
                    if final || clock.now - since > .seconds(20) {
                        for index in progress.songs.indices where progress.songs[index].isAwaited {
                            progress.songs[index].alreadyInPlaylist = true
                        }
                        await MusicCatalogAdd.InFlightSongs.shared.arrived(
                            awaited.map(\.catalogID),
                            playlistID: playlistID
                        )
                    }
                }
                await progress.save(after.count)
                if final || !progress.songs.contains(where: \.isAwaited) { break }
            }
        }
        // A song that wasn't sent, or that Apple Music refused, isn't on its way, so adding it again must send it.
        let songs = await MusicCatalogAdd.Jobs.shared.job(jobID)?.songs ?? []
        await MusicCatalogAdd.InFlightSongs.shared.arrived(
            songs.filter { $0.error != nil }.map(\.catalogID),
            playlistID: playlistID
        )
    }

    /// Waits, after a script edit to the playlist, until the cloud copy lists the same songs in the same order as
    /// Music, which means iCloud has the edit, or until the edit is past the settle window.
    private func waitForCloudSync(playlistID: String, cloudID: String) async throws {
        let edits = MusicCatalogAdd.PlaylistEdits.shared
        while await edits.recentEdit(playlistID) != nil {
            // Music's scripting gives the order as it is now; the library index can lag a script edit by seconds.
            let order = try await playlistOrder(playlistID).ids
            let snapshot = try await MusicLibraryIndex.read()
            let local = order.compactMap { snapshot.tracks[$0]?.catalogID }
            let cloud = try? await MusicCloudLibrary.trackCatalogIDs(cloudPlaylistID: cloudID)
            if local == cloud {
                await edits.synced(playlistID)
                return
            }
            try await Task.sleep(for: .seconds(5))
        }
    }

    /// Titles and artists from the catalog, and an error for each ID the catalog doesn't have.
    private func withCatalogDetails(_ songs: [MusicCatalogAdd.Song]) async throws -> [MusicCatalogAdd.Song] {
        var songs = songs
        let catalog = try await MusicCloudLibrary.catalogSongs(songs.map(\.catalogID))
        for index in songs.indices {
            guard let song = catalog[songs[index].catalogID] else {
                songs[index].error = "No song in the Apple Music catalog has this ID."
                continue
            }
            songs[index].title = song.title
            songs[index].artistName = song.artistName
        }
        return songs
    }

    /// A job's songs and timings while its work runs.
    final class JobProgress {
        let jobID: String
        var songs: [MusicCatalogAdd.Song]
        var timing: [String: Double] = [:]
        var requests = MusicCatalogAdd.Requests()

        init(jobID: String, songs: [MusicCatalogAdd.Song]) {
            self.jobID = jobID
            self.songs = songs
        }

        /// Saves the songs so a status call sees them, with the playlist's track count when known.
        func save(_ trackCount: Int?) async {
            let (songs, timing) = (self.songs, self.timing)
            await MusicCatalogAdd.Jobs.shared.update(jobID) { job in
                job.songs = songs
                job.timing = timing
                if let trackCount { job.trackCount = trackCount }
            }
        }
    }

    /// Runs a job's work, saving its songs as they change and marking it finished at the end.
    private func runJob(_ jobID: String, _ work: (JobProgress) async throws -> Void) async {
        let jobs = MusicCatalogAdd.Jobs.shared
        guard let job = await jobs.job(jobID) else { return }
        let progress = JobProgress(jobID: jobID, songs: job.songs)
        let started = ContinuousClock.now
        var failure: String?
        do {
            // Music only brings changes down from iCloud while it's open, so it stays open, hidden if iMCP+
            // opened it, until the job ends. Otherwise it quits after a script's grace period and songs never arrive.
            try await AppLauncher.shared.withApp(Self.bundleID) { try await work(progress) }
        } catch {
            failure = error.localizedDescription
            progress.requests.stop(
                &progress.songs,
                error: "Not added: \(error.localizedDescription)",
                refused: false
            )
        }
        progress.timing["totalSeconds"] = started.seconds
        let (songs, timing) = (progress.songs, progress.timing)
        await jobs.update(jobID) { job in
            job.songs = songs
            job.timing = timing
            job.isFinished = true
            job.finishedAt = Date()
            job.failure = failure
        }
    }

    // MARK: Creating

    func createPlaylist(name: String, description: String?, folderID: String?) async throws -> Value {
        var object: [String: Value] = ["name": .string(name), "trackCount": 0]
        if let description { object["description"] = .string(description) }
        let snapshot = try await MusicLibraryIndex.read()
        // Checked first, so a wrong folder doesn't leave a playlist at the top level.
        let folder = try folderID.map { try Self.folder($0, in: snapshot) }
        let before = Set(snapshot.playlists.map(\.id))
        var notes: [String] = []
        var cloudID: String?
        var parent: String?
        if let folder { parent = try await cloudFolderID(folder, in: snapshot) }
        try requireWritesAllowed()
        var canUseAppleMusic = false
        var isAsked = false
        do {
            try await authorizeCatalogAccess()
            canUseAppleMusic = true
            cloudID = try await MusicCloudLibrary.createPlaylist(
                name: name,
                description: description ?? "",
                parent: parent
            ) {
                try self.requireWritesAllowed()
                isAsked = true
            }
            if let cloudID {
                await MusicCreations.shared.confirmed(
                    .init(kind: "playlist", name: name, folderID: folderID),
                    cloudID: cloudID
                )
            }
        } catch  where isAsked && !MusicCloudLibrary.isRefusal(error) {
            // The answer can be lost after the playlist was made, so making another one here could leave two.
            throw MusicPlaylistWriteError.unconfirmed(
                "Apple Music didn't confirm the new playlist (\(error.localizedDescription)). Look for \"\(name)\" with music_playlists_list in a minute, and create it again only if it isn't there."
            )
        } catch  where canUseAppleMusic {
            guard isAsked else { throw error }
            throw MusicPlaylistWriteError.failed(
                "Apple Music didn't make the playlist, so nothing was created: \(ToolErrorText.message(for: error))"
            )
        } catch {
            notes.append(
                "Apple Music isn't available (\(error.localizedDescription)), so Music made the playlist on this Mac. Catalog songs and reordering need it in the cloud library."
            )
        }
        var id: String?
        if let cloudID {
            guard
                let shown = await waitForNew(
                    kind: "user",
                    name: name,
                    folderID: folderID,
                    before: before,
                    cloudID: cloudID
                )
            else {
                throw MusicPlaylistWriteError.notShownYet(
                    "Apple Music made the playlist \"\(name)\" (cloud ID \(cloudID)), but Music hasn't shown it yet, or shows one that iMCP+ can't verify as the new one. Look for it with music_playlists_list in a minute rather than creating it again."
                )
            }
            id = shown
            object["cloudID"] = .string(cloudID)
        } else {
            let result = try await runPlaylistScript(
                MusicPlaylistScripts.createPlaylist(name: name, description: description ?? "")
            )
            id = result.atIndex(1)?.stringValue
        }
        guard let id else { throw MusicPlaylistWriteError.scriptFailed("Music returned an unexpected answer") }
        object["id"] = .string(id)
        if let folderID {
            // The playlist exists by now, so a folder that didn't take is reported, not thrown: an error would
            // make the caller create it again.
            do {
                try await putInFolder(id, folderID: folderID)
                object["parentID"] = .string(folderID)
            } catch {
                object["parentID"] = .null
                notes.append(
                    "The playlist was made, but it is at the top level: \(error.localizedDescription) Move it with music_playlist_move rather than creating it again."
                )
            }
        }
        if !notes.isEmpty { object["note"] = .string(notes.joined(separator: " ")) }
        return .object(object)
    }

    func createFolder(name: String, parentID: String?) async throws -> Value {
        let snapshot = try await MusicLibraryIndex.read()
        let parentFolder = try parentID.map { try Self.folder($0, in: snapshot) }
        var object: [String: Value] = [
            "name": .string(name), "kind": "folder", "playlistCount": 0,
            "parentID": parentID.map(Value.string) ?? .null,
        ]
        // Music resets a folder that the cloud library doesn't have, so it is made there, as playlists are.
        let cloudID: String
        var isAsked = false
        do {
            try await authorizeCatalogAccess()
            var parent: String?
            if let parentFolder {
                parent = try await cloudFolderID(parentFolder, in: snapshot)
                guard parent != nil else {
                    throw MusicPlaylistWriteError.failed("Apple Music couldn't be asked about the parent folder.")
                }
            }
            cloudID = try await MusicCloudLibrary.createFolder(name: name, parent: parent) {
                try self.requireWritesAllowed()
                isAsked = true
            }
        } catch  where isAsked && !MusicCloudLibrary.isRefusal(error) {
            // The answer can be lost after the folder was made.
            throw MusicPlaylistWriteError.unconfirmed(
                "Apple Music didn't confirm the new folder (\(error.localizedDescription)). Look for \"\(name)\" with music_folders_list in a minute, and create it again only if it isn't there."
            )
        } catch {
            throw MusicPlaylistWriteError.failed(
                "Apple Music couldn't make the folder (\(error.localizedDescription)). Nothing was created. A folder made only on this Mac can disappear when the library syncs, so iMCP+ doesn't make one."
            )
        }
        await MusicCreations.shared.confirmed(
            .init(kind: "folder", name: name, folderID: parentID),
            cloudID: cloudID
        )
        let before = Set(snapshot.playlists.map(\.id))
        guard
            let id = await waitForNew(
                kind: "folder",
                name: name,
                folderID: parentID,
                before: before,
                cloudID: cloudID
            )
        else {
            throw MusicPlaylistWriteError.notShownYet(
                "Apple Music made the folder \"\(name)\" (cloud ID \(cloudID)), but Music hasn't shown it yet, or shows one that iMCP+ can't verify as the new one. Look for it with music_folders_list in a minute rather than creating it again."
            )
        }
        object["id"] = .string(id)
        object["cloudID"] = .string(cloudID)
        return .object(object)
    }

    private static func folder(_ id: String, in snapshot: MusicLibrarySnapshot) throws
        -> MusicLibrarySnapshot.Playlist
    {
        guard let folder = snapshot.playlist(id), folder.kind == "folder" else {
            throw MusicPlaylistWriteError.invalid(
                "\(id) isn't a folder in Music, so nothing was created; see music_folders_list"
            )
        }
        return folder
    }

    /// The folder's ID in Apple Music, or nil when Apple Music can't be asked, such as without a subscription.
    ///
    /// Throws when Apple Music answers and has no folder that is certain to be this one. Music takes everything
    /// out of a folder that Apple Music doesn't have at its next sync, within a minute, so a move into it would
    /// look done and then be undone.
    private func cloudFolderID(
        _ folder: MusicLibrarySnapshot.Playlist,
        in snapshot: MusicLibrarySnapshot
    ) async throws -> String? {
        let id: String?
        do {
            try await authorizeCatalogAccess()
            id = try await MusicCloudLibrary.folderID(for: folder, in: snapshot)
        } catch {
            log.notice("Couldn't look up a folder in Apple Music: \(error.localizedDescription)")
            return nil
        }
        guard let id else {
            throw MusicPlaylistWriteError.failed(
                "iMCP+ can't tell which Apple Music folder is \"\(folder.name)\", so nothing was changed. If another folder has the same name, rename one of them in Music. If this one exists only on this Mac, Music would empty it at the next sync: make a new folder with music_folder_create and use that one."
            )
        }
        return id
    }

    /// Waits for Music to show what Apple Music just made with the ID `cloudID`.
    /// Music only brings it down from iCloud while it's open.
    /// Nil also when something stops the wait, as it is made all the same.
    private func waitForNew(
        kind: String,
        name: String,
        folderID: String?,
        before: Set<String>,
        cloudID: String
    ) async -> String? {
        try? await AppLauncher.shared.withApp(Self.bundleID) {
            let deadline = ContinuousClock.now + .seconds(90)
            while ContinuousClock.now < deadline {
                try await Task.sleep(for: .seconds(2))
                let snapshot = try await MusicLibraryIndex.read()
                let new = MusicNewItems.candidates(
                    kind: kind,
                    name: name,
                    folderID: folderID,
                    before: before,
                    in: snapshot.playlists
                )
                guard !new.isEmpty else { continue }
                if let id = try? await MusicCloudLibrary.verifiedID(of: cloudID, among: new, in: snapshot) {
                    return id
                }
                // Each check reads the whole list from Apple Music.
                try await Task.sleep(for: .seconds(4))
            }
            return nil
        }
    }

    /// Makes sure a playlist or folder is in a folder: it may be there already, or arrive there with the next sync.
    private func putInFolder(_ id: String, folderID: String) async throws {
        for attempt in 0 ..< 5 {
            if try await MusicLibraryIndex.read().playlist(id)?.parentID == folderID { return }
            if attempt < 4 { try await Task.sleep(for: .seconds(2)) }
        }
        try await moveByScript(id, to: folderID)
    }

    /// Moves a playlist or folder into a folder, and checks that Music did it.
    private func moveByScript(_ id: String, to folderID: String) async throws {
        let result = try await runPlaylistScript(
            MusicPlaylistScripts.moveIntoFolder(playlistID: id, folderID: folderID)
        )
        guard result.atIndex(3)?.stringValue?.caseInsensitiveCompare(folderID) == .orderedSame else {
            throw MusicPlaylistWriteError.failed("Music didn't put it in the folder.")
        }
    }

    /// Music resets a playlist that the cloud library doesn't have yet, undoing an order rebuilt in it.
    private func requireInCloud(_ id: String) async throws {
        guard let playlist = try await MusicLibraryIndex.read().playlist(id) else {
            throw MusicPlaylistWriteError.noSuchPlaylist(id)
        }
        // Apple Music gives a global ID only to a playlist it has.
        if playlist.globalID != nil { return }
        do {
            _ = try await MusicCloudLibrary.playlistID(for: playlist, wait: .zero)
        } catch MusicPlaylistWriteError.notEditable {
            // Apple Music has it, which is what matters here. Music's own script decides whether it can change.
            return
        } catch {
            throw MusicPlaylistWriteError.failed(
                "Music would undo a change to \"\(playlist.name)\" when it syncs, so nothing was changed. \(error.localizedDescription)"
            )
        }
    }

    // MARK: Order

    /// Puts the playlist in the order of `positions`, a permutation of 1...count, copying back only the
    /// tracks from the first one that moves.
    private func applyOrder(_ id: String, positions: [Int], expected: [String]) async throws
        -> (name: String, count: Int, moved: Int)
    {
        guard let first = positions.enumerated().first(where: { $0.element != $0.offset + 1 })?.offset else {
            let order = try await playlistOrder(id)
            return (order.name, order.ids.count, 0)
        }
        let tail = Array(positions[first...])
        let result = try MusicPlaylistResults.counts(
            from: try await runPlaylistEdit(
                MusicPlaylistScripts.rebuild(
                    playlistID: id,
                    fromPosition: first + 1,
                    positions: tail,
                    expected: expected
                ),
                playlistID: id
            )
        )
        return (result.name, result.after, tail.count)
    }

    func reorderPlaylist(_ arguments: [String: Value]) async throws -> Value {
        let id = try Self.playlistID(from: arguments["id"])
        try await requireInCloud(id)
        let current = try await playlistOrder(id)
        let positions: [Int]
        if let wanted = arguments["trackIDs"], !wanted.isNull {
            guard let items = wanted.arrayValue else {
                throw MusicPlaylistWriteError.invalid("trackIDs must be an array of track IDs")
            }
            let ids = try items.map { try MusicPlaylistWrites.validatedID($0, name: "each track ID") }
            positions = try MusicPlaylistOrder.positions(current: current.ids, wanted: ids)
        } else if let raw = arguments["sortBy"]?.stringValue {
            guard let key = MusicPlaylistOrder.SortKey(rawValue: raw) else {
                throw MusicPlaylistWriteError.invalid(
                    "sortBy must be one of \(MusicPlaylistOrder.SortKey.allCases.map(\.rawValue).joined(separator: ", "))"
                )
            }
            let snapshot = try await MusicLibraryIndex.read()
            positions = MusicPlaylistOrder.sorted(
                current: current.ids,
                by: key,
                descending: arguments["descending"]?.boolValue ?? false,
                tracks: snapshot.tracks
            )
        } else {
            throw MusicPlaylistWriteError.invalid("give trackIDs or sortBy")
        }
        let result = try await applyOrder(id, positions: positions, expected: current.ids)
        let after = try await afterChange("The playlist was put in the new order") { try await playlistOrder(id) }
        let expected = positions.map { current.ids[$0 - 1] }
        var object: [String: Value] = [
            "id": .string(id), "name": .string(result.name), "trackCount": .int(after.ids.count),
            "tracksCopied": .int(result.moved), "orderConfirmed": .bool(after.ids == expected),
        ]
        if after.ids != expected {
            object["note"] =
                "Music's order doesn't match the one asked for yet. Read the playlist again in a few seconds."
        }
        return .object(object)
    }

    func removeDuplicates(_ arguments: [String: Value]) async throws -> Value {
        let id = try Self.playlistID(from: arguments["id"])
        try await requireInCloud(id)
        let current = try await playlistOrder(id)
        let snapshot = try await MusicLibraryIndex.read()
        let positions = MusicPlaylistOrder.duplicatePositions(
            current: current.ids,
            sameCatalogSong: arguments["sameCatalogSong"]?.boolValue ?? true,
            tracks: snapshot.tracks
        )
        var count = current.ids.count
        if !positions.isEmpty {
            count =
                try MusicPlaylistResults.counts(
                    from: try await runPlaylistEdit(
                        MusicPlaylistScripts.deletePositions(
                            playlistID: id,
                            positions: positions,
                            expected: current.ids
                        ),
                        playlistID: id
                    )
                ).after
        }
        return [
            "id": .string(id), "name": .string(current.name),
            "trackCountBefore": .int(current.ids.count), "trackCount": .int(count),
            "removed": .array(
                positions.map { position in
                    let trackID = current.ids[position - 1]
                    let track = snapshot.tracks[trackID]
                    return [
                        "position": .int(position), "trackID": .string(trackID),
                        "name": .string(track?.name ?? ""), "artist": .string(track?.artist ?? ""),
                        "catalogID": track?.catalogID.map(Value.string) ?? .null,
                    ] as Value
                }
            ),
        ] as Value
    }

    func replaceTrack(_ arguments: [String: Value]) async throws -> Value {
        let id = try Self.playlistID(from: arguments["id"])
        let oldID = try Self.optionalID(arguments["trackID"], name: "trackID")
        let newTrackID = try Self.optionalID(arguments["newTrackID"], name: "newTrackID")
        let catalogID = arguments["catalogID"]?.stringValue?.trimmingCharacters(in: .whitespaces)
        guard (catalogID == nil) != (newTrackID == nil) else {
            throw MusicPlaylistWriteError.invalid("give catalogID or newTrackID, not both")
        }
        if let catalogID, !MusicPlaylistWrites.isCatalogID(catalogID) {
            throw MusicPlaylistWriteError.invalid("catalogID must be a song's numeric catalog ID")
        }
        var position = try arguments["position"].map { value -> Int in
            guard let position = Self.exactInt(from: value), position >= 1 else {
                throw MusicPlaylistWriteError.invalid("position must be a positive integer")
            }
            return position
        }

        try await requireInCloud(id)
        let current = try await playlistOrder(id)
        if let oldID {
            let found = current.ids.indices.filter { current.ids[$0] == oldID }.map { $0 + 1 }
            guard !found.isEmpty else {
                throw MusicPlaylistWriteError.invalid("trackID \(oldID) isn't in the playlist")
            }
            if let given = position {
                guard found.contains(given) else {
                    throw MusicPlaylistWriteError.invalid("trackID \(oldID) isn't at position \(given)")
                }
            } else if found.count > 1 {
                throw MusicPlaylistWriteError.invalid(
                    "trackID \(oldID) is in the playlist \(found.count) times, at positions \(found.map(String.init).joined(separator: ", ")); give position too"
                )
            } else {
                position = found[0]
            }
        }
        guard let position, position <= current.ids.count else {
            throw MusicPlaylistWriteError.invalid("give trackID or a position from 1 to \(current.ids.count)")
        }
        let replaced = current.ids[position - 1]

        // Put the new track at the end, then move it into place.
        var added: [String: Value] = [:]
        if let newTrackID {
            let changed = try MusicPlaylistResults.changed(
                from: try await addToPlaylist(id, trackIDs: [newTrackID], catalogIDs: [], background: false),
                playlistID: id
            )
            guard changed else { throw MusicPlaylistWriteError.invalid("Music has no track with ID \(newTrackID)") }
            added["trackID"] = .string(newTrackID)
        } else if let catalogID {
            let answer = try await addToPlaylist(id, trackIDs: [], catalogIDs: [catalogID], background: false)
            let (song, jobID) = try MusicCatalogAdd.replacement(catalogID, in: answer)
            guard song["trackID"] != nil else {
                // Apple Music took the song, but Music hasn't shown it. Finish the swap when it arrives, so it
                // doesn't stay at the end next to the old track.
                Task.detached(priority: .userInitiated) {
                    await self.finishReplacement(
                        id,
                        position: position,
                        before: current.ids,
                        catalogID: catalogID,
                        jobID: jobID
                    )
                }
                return [
                    "id": .string(id), "position": .int(position), "status": "pending",
                    "added": .object(song), "trackCount": .int(current.ids.count),
                    "note":
                        "Music hasn't shown the new song yet. When it arrives, within about \(Int(MusicCatalogAdd.jobWait.components.seconds / 60)) minutes, iMCP+ puts it at position \(position) and removes \(replaced). Don't replace or add it again; check with music_playlist_tracks.",
                ] as Value
            }
            added = song
        }
        let expectedNew = added["trackID"]?.stringValue
        let (name, confirmed, trackCount) = try await afterChange("The new track was added to the playlist") {
            try await putNewTrackInPlace(id, position: position, before: current.ids, expectedNew: expectedNew)
        }
        return [
            "id": .string(id), "name": .string(name), "position": .int(position),
            "removedTrackID": .string(replaced), "added": .object(added),
            "trackCount": .int(trackCount), "confirmed": .bool(confirmed),
        ] as Value
    }

    /// The steps of a replacement after the new track was added at the end.
    private func putNewTrackInPlace(
        _ id: String,
        position: Int,
        before: [String],
        expectedNew: String?
    ) async throws -> (name: String, confirmed: Bool, trackCount: Int) {
        let withNew = try await playlistOrder(id)
        guard Self.newEntryArrived(before: before, after: withNew.ids),
            expectedNew == nil || withNew.ids.last == expectedNew
        else {
            throw MusicPlaylistWriteError.scriptFailed(
                "the playlist changed while the track was being added, so the old track was left in place. The new one is at the end."
            )
        }
        guard areWritesEnabled() else {
            throw MusicPlaylistWriteError.failed(
                "\"Allow tools that make changes\" was turned off while the track was being added, so the old track was left in place. The new one is at the end."
            )
        }
        let (name, confirmed) = try await moveNewEntry(
            id,
            position: position,
            before: before,
            withNew: withNew.ids
        )
        return (name, confirmed, try await playlistOrder(id).ids.count)
    }

    /// Whether `after` is `before` with one entry added at the end.
    static func newEntryArrived(before: [String], after: [String]) -> Bool {
        after.count == before.count + 1 && Array(after.prefix(before.count)) == before
    }

    /// Puts the playlist's last entry in place of the one at `position`, which is left out.
    private func moveNewEntry(
        _ id: String,
        position: Int,
        before: [String],
        withNew: [String]
    ) async throws -> (name: String, confirmed: Bool) {
        let count = withNew.count
        let tail = [count] + Array((position + 1) ..< count)
        let rebuilt = try MusicPlaylistResults.counts(
            from: try await runPlaylistEdit(
                MusicPlaylistScripts.rebuild(
                    playlistID: id,
                    fromPosition: position,
                    positions: tail,
                    expected: withNew
                ),
                playlistID: id
            )
        )
        let after = try await playlistOrder(id)
        return (rebuilt.name, after.ids.count == before.count && after.ids[position - 1] == withNew.last)
    }

    /// Waits for a replacement song that Music showed late, then moves it into place. Only an entry that is the
    /// requested catalog song counts, and only while Music's writes are still allowed: if the playlist changes in
    /// some other way, or another song arrives, the old track stays.
    private func finishReplacement(
        _ id: String,
        position: Int,
        before: [String],
        catalogID: String,
        jobID: String?
    ) async {
        // The job that sends the song can first wait minutes for iCloud, so the time to arrive starts after it.
        if let jobID {
            while let job = await MusicCatalogAdd.Jobs.shared.job(jobID) {
                if let problem = job.failure ?? job.songs.first(where: { $0.catalogID == catalogID })?.error {
                    log.notice(
                        "The song for a replacement in \(id, privacy: .public) wasn't added: \(problem, privacy: .public)"
                    )
                    return
                }
                if job.songs.contains(where: { $0.catalogID == catalogID && $0.alreadyInPlaylist }) {
                    log.notice("Music playlist \(id, privacy: .public) already has the replacement song; left it")
                    return
                }
                if job.isFinished { break }
                try? await Task.sleep(for: .seconds(3))
            }
        }
        let clock = ContinuousClock()
        let deadline = clock.now + MusicCatalogAdd.jobWait
        while clock.now < deadline {
            try? await Task.sleep(for: .seconds(3))
            guard let now = try? await playlistOrder(id).ids else { continue }
            if now == before { continue }
            guard Self.newEntryArrived(before: before, after: now), let newTrackID = now.last else {
                log.notice("Music playlist \(id, privacy: .public) changed while a replacement was pending; left it")
                return
            }
            // The library index can show a new track a few seconds after the playlist does.
            guard let arrived = try? await MusicLibraryIndex.read().tracks[newTrackID] else { continue }
            guard arrived.catalogID == catalogID else {
                log.notice(
                    "A different song reached Music playlist \(id, privacy: .public) while a replacement was pending; left it"
                )
                return
            }
            guard areWritesEnabled() else {
                log.notice("Music writes were turned off while a replacement was pending; left it")
                return
            }
            do {
                // The song is here, so it no longer holds back edits to the playlist, this one included.
                await MusicCatalogAdd.InFlightSongs.shared.arrived([catalogID], playlistID: id)
                let (_, confirmed) = try await afterChange("The new track was added to the playlist") {
                    try await moveNewEntry(id, position: position, before: before, withNew: now)
                }
                log.notice(
                    "Finished a pending replacement in \(id, privacy: .public): \(confirmed ? "confirmed" : "unconfirmed")"
                )
            } catch {
                log.error(
                    "Couldn't finish a pending replacement in \(id, privacy: .public): \(error.localizedDescription)"
                )
            }
            return
        }
        log.notice("A pending replacement in \(id, privacy: .public) never arrived")
    }

    // MARK: Folders and deletes

    func movePlaylists(_ ids: [String], to folderID: String?) async throws -> Value {
        let snapshot = try await MusicLibraryIndex.read()
        var isCloudKnown = true
        if let folderID {
            guard let folder = snapshot.playlist(folderID), folder.kind == "folder" else {
                throw MusicPlaylistWriteError.invalid("folderID \(folderID) isn't a folder; see music_folders_list")
            }
            isCloudKnown = try await cloudFolderID(folder, in: snapshot) != nil
        }
        func ancestors(of id: String) -> [String] {
            var result: [String] = []
            var next = snapshot.playlist(id)?.parentID
            while let current = next, !result.contains(current) {
                result.append(current)
                next = snapshot.playlist(current)?.parentID
            }
            return result
        }
        var results: [Value] = []
        for id in ids {
            var object: [String: Value] = ["id": .string(id)]
            guard let playlist = snapshot.playlist(id) else {
                object["status"] = "failed"
                object["error"] = "No playlist or folder has this ID."
                results.append(.object(object))
                continue
            }
            object["name"] = .string(playlist.name)
            if playlist.parentID == folderID {
                object["status"] = "alreadyThere"
            } else if let folderID, folderID == id || ancestors(of: folderID).contains(id) {
                object["status"] = "failed"
                object["error"] = "A folder can't go inside itself."
            } else {
                do {
                    if let folderID {
                        try await moveByScript(id, to: folderID)
                        await MusicCreations.shared.forget(id)
                        object["status"] = "moved"
                        if !isCloudKnown {
                            object["note"] =
                                "Apple Music couldn't be asked whether it has this folder. If it doesn't, Music puts this back at the top level when it syncs, so check with music_playlists_list in a minute."
                        }
                    } else {
                        let newID = try await moveToTop(playlist)
                        object["status"] = "moved"
                        object["previousID"] = .string(id)
                        object["id"] = .string(newID)
                        object["note"] =
                            "Music can't take a playlist out of a folder, so a top-level copy with the same tracks, name and description replaced it. It has a new ID."
                    }
                    object["parentID"] = folderID.map(Value.string) ?? .null
                } catch {
                    object["status"] = "failed"
                    object["error"] = .string(error.localizedDescription)
                }
            }
            if playlist.kind != "folder" { object["trackCount"] = .int(playlist.trackIDs.count) }
            results.append(.object(object))
        }
        return ["folderID": folderID.map(Value.string) ?? .null, "results": .array(results)] as Value
    }

    /// Replaces a playlist in a folder with a top-level copy: a new playlist made in the cloud, filled from
    /// the original track by track (which keeps songs that are only in playlists), then the original deleted.
    private func moveToTop(_ playlist: MusicLibrarySnapshot.Playlist) async throws -> String {
        guard playlist.kind == "user" else {
            throw MusicPlaylistWriteError.notEditable("Only your own playlists can be taken out of a folder.")
        }
        // Songs on their way to the original would be lost with it.
        guard await MusicCatalogAdd.InFlightSongs.shared.pendingCount(playlistID: playlist.id) == 0 else {
            throw MusicPlaylistWriteError.failed(
                "Songs added a moment ago haven't arrived in this playlist yet, so it was left in its folder. Try again when music_playlist_tracks shows them."
            )
        }
        let details = try await runPlaylistScript(
            MusicPlaylistScripts.update(playlistID: playlist.id, name: "", description: nil)
        )
        let description = details.atIndex(2)?.stringValue ?? ""
        let order = try await playlistOrder(playlist.id)
        let created = try await createPlaylist(
            name: playlist.name,
            description: description.isEmpty ? nil : description,
            folderID: nil
        )
        guard let newID = created.objectValue?["id"]?.stringValue else {
            throw MusicPlaylistWriteError.failed("Music didn't return the new playlist's ID.")
        }
        try await afterChange("A top-level copy with ID \(newID) was made") {
            try await replace(playlist, holding: order.ids, withCopy: newID)
        }
        await MusicCreations.shared.forget(playlist.id)
        return newID
    }

    /// Fills the new top-level playlist with the original's tracks, then deletes the original. When a step fails, the
    /// error says which of the two playlists are left.
    private func replace(
        _ playlist: MusicLibrarySnapshot.Playlist,
        holding order: [String],
        withCopy newID: String
    ) async throws {
        func stop(_ problem: String) async -> MusicPlaylistWriteError {
            .failed("\(problem) \(await discardCopy(newID, of: order))")
        }
        let copied: [String]
        do {
            if !order.isEmpty {
                _ = try await runPlaylistScript(
                    MusicPlaylistScripts.addTracks(
                        playlistID: newID,
                        trackIDs: order,
                        sourceIDs: order.map { _ in playlist.id }
                    )
                )
            }
            copied = try await playlistOrder(newID).ids
        } catch is NSAppleScript.QueueBusyError {
            throw await stop("Music was busy with other requests, so the songs couldn't be copied.")
        } catch {
            throw await stop("The songs couldn't be copied: \(error.localizedDescription)")
        }
        guard copied == order else {
            throw await stop("The copy has \(copied.count) tracks and the original \(order.count).")
        }
        let isUnchanged = (try? await playlistOrder(playlist.id).ids) == order
        let waiting = await MusicCatalogAdd.InFlightSongs.shared.pendingCount(playlistID: playlist.id)
        guard isUnchanged, waiting == 0 else {
            throw await stop("The playlist changed while it was being copied.")
        }
        do {
            _ = try await runPlaylistScript(
                MusicPlaylistScripts.deletePlaylist(playlistID: playlist.id, copied: order)
            )
        } catch is NSAppleScript.QueueBusyError {
            throw await stop("Music was busy with other requests, so the original couldn't be deleted.")
        } catch let refusal as MusicPlaylistWriteError {
            switch refusal {
            case .notEditable, .writesTurnedOff:
                // These say for certain that the original is still there, so only then can the copy go.
                throw await stop("The original couldn't be deleted: \(refusal.localizedDescription)")
            default:
                throw MusicPlaylistWriteError.failed(
                    "The top-level copy with ID \(newID) has every song, but Music didn't confirm that it deleted the original: \(refusal.localizedDescription) Check with music_playlists_list whether both are there."
                )
            }
        }
    }

    /// Deletes a copy that isn't needed after all, and says which playlists are left. A copy that holds anything else
    /// than what was copied into it, such as a song the person added, stays.
    private func discardCopy(_ id: String, of order: [String]) async -> String {
        if let held = try? await playlistOrder(id).ids, Self.isPart(held, of: order),
            (try? await runPlaylistScript(MusicPlaylistScripts.deletePlaylist(playlistID: id, copied: held))) != nil
        {
            return "The copy was deleted, and the playlist was left in its folder. Try again."
        }
        return
            "The playlist was left in its folder, and the top-level copy with ID \(id) couldn't be deleted safely, so both are there. Look at the copy, and ask the user before you delete it."
    }

    /// Whether `held` is what is left of `order` when Music drops some of the tracks: the same ones, in order.
    static func isPart(_ held: [String], of order: [String]) -> Bool {
        var rest = order[...]
        for id in held {
            guard let index = rest.firstIndex(of: id) else { return false }
            rest = rest[(index + 1)...]
        }
        return true
    }

    func deletePlaylist(_ id: String) async throws -> Value {
        let snapshot = try await MusicLibraryIndex.read()
        guard let playlist = snapshot.playlist(id) else { throw MusicPlaylistWriteError.noSuchPlaylist(id) }
        if playlist.kind == "folder", snapshot.playlists.contains(where: { $0.parentID == id }) {
            throw MusicPlaylistWriteError.notEditable(
                "That folder has playlists in it. Move or delete them first, then delete the folder."
            )
        }
        if playlist.kind == "smart" || playlist.kind == "system" {
            throw MusicPlaylistWriteError.notEditable("Only your own playlists and folders can be deleted.")
        }
        let memberships = snapshot.memberships
        let gone = Array(Set(playlist.trackIDs)).filter { trackID in
            snapshot.tracks[trackID]?.inLibrary == false
                && (memberships[trackID] ?? []).allSatisfy { $0.id == id }
        }
        let name = try await runPlaylistScript(MusicPlaylistScripts.deletePlaylist(playlistID: id)).stringValue
        await MusicCreations.shared.forget(id)
        return [
            "id": .string(id), "name": .string(name ?? playlist.name), "deleted": true,
            "trackCountBefore": .int(playlist.trackIDs.count), "trackCount": 0,
            "tracksGoneFromMusic": .array(
                gone.map { trackID in
                    let track = snapshot.tracks[trackID]
                    return [
                        "trackID": .string(trackID), "name": .string(track?.name ?? ""),
                        "artist": .string(track?.artist ?? ""),
                        "catalogID": track?.catalogID.map(Value.string) ?? .null,
                    ] as Value
                }
            ),
        ] as Value
    }
}

extension MusicPlaylistResults {
    /// Whether an add of library tracks added any.
    fileprivate static func changed(from value: Value, playlistID: String) throws -> Bool {
        !(value.objectValue?["added"]?.arrayValue ?? []).isEmpty
    }
}

extension ContinuousClock.Instant {
    fileprivate var seconds: Double {
        let passed = (ContinuousClock.now - self).components
        return Double(passed.seconds) + Double(passed.attoseconds) / 1e18
    }
}
