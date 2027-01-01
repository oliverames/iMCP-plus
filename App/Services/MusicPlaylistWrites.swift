import Foundation
import MCP

// Changing playlists, folders and the library, through Music's scripting interface and the Apple Music API.
//
// This file holds the logic that needs no Music app, so that tests can cover it:
// checking a request, the fixed script, and shaping what it returns.
// `Music.swift` connects it to the Music service, and `MusicLibrary.swift` reads the library.
//
// Playlist membership and library membership are independent. Adding a song to a playlist or removing
// it from one never adds it to or removes it from the library, and removing a song from the library
// leaves it in its playlists (Music's "Add & Delete Playlist Songs" setting off). Only
// `music_library_add` and `music_library_remove` change the library.

/// A request that the playlist tools refuse, and the reason.
enum MusicPlaylistWriteError: ToolRefusalError, CustomStringConvertible, Equatable {
    case invalid(String)
    case noSuchPlaylist(String)
    case notEditable(String)
    case automationDenied
    case scriptFailed(String)
    /// A failure whose text is already complete.
    case failed(String)
    /// The person turned off the Music service's write switch while the call was waiting.
    case writesTurnedOff
    /// Apple Music made a playlist or folder that Music hasn't shown yet.
    case notShownYet(String)
    /// Apple Music was asked to make a playlist or folder, and its answer was lost.
    case unconfirmed(String)

    var refusal: ToolRefusal? {
        self == .writesTurnedOff ? .writesDisabled : nil
    }

    var description: String { localizedDescription }

    var errorDescription: String? {
        switch self {
        case .invalid(let message):
            return "Invalid argument: \(message)"
        case .noSuchPlaylist(let id):
            return "No playlist or folder has ID \(id). Use music_playlists_list or music_folders_list to find IDs."
        case .notEditable(let message):
            return message
        case .automationDenied:
            return
                "Not authorized to send Apple events to Music. Enable iMCP+ in System Settings > Privacy & Security > Automation."
        case .scriptFailed(let message):
            return "Music could not complete the request: \(message)"
        case .failed(let message), .notShownYet(let message), .unconfirmed(let message):
            return message
        case .writesTurnedOff:
            return
                "\"Allow tools that make changes\" was turned off in iMCP+'s Music settings, so this change wasn't made."
        }
    }
}

/// Playlist and library changes follow the Music service's "Allow tools that make changes" switch, like playback control.
enum MusicPlaylistWrites {
    static let toolNames: Set<String> = [
        "music_playlist_create", "music_playlist_add_tracks", "music_playlist_remove_tracks",
        "music_playlist_replace_track", "music_playlist_update", "music_playlist_reorder",
        "music_playlist_remove_duplicates", "music_playlist_delete", "music_playlist_move",
        "music_folder_create", "music_library_remove",
    ]

    /// The most tracks or songs that one call changes.
    static let maximumTracks = 500
    static let maximumNameLength = 255
    /// Music silently truncates descriptions set by AppleScript at 255 characters.
    static let maximumDescriptionLength = 255

    /// Checks the name of a playlist or folder.
    static func validatedName(_ name: String) throws -> String {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw MusicPlaylistWriteError.invalid("name can't be empty") }
        guard name.count <= maximumNameLength else {
            throw MusicPlaylistWriteError.invalid("name can have at most \(maximumNameLength) characters")
        }
        guard !name.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) else {
            throw MusicPlaylistWriteError.invalid("name can't contain control characters or line breaks")
        }
        return name
    }

    /// Checks a playlist description. Line breaks are allowed; an empty one clears it.
    static func validatedDescription(_ text: String) throws -> String {
        guard text.count <= maximumDescriptionLength else {
            throw MusicPlaylistWriteError.invalid("description can have at most \(maximumDescriptionLength) characters")
        }
        guard
            !text.unicodeScalars.contains(where: {
                $0.properties.generalCategory == .control && $0 != "\n" && $0 != "\t"
            })
        else { throw MusicPlaylistWriteError.invalid("description can't contain control characters") }
        return text
    }

    /// Checks one persistent ID, as Music and music_playlists_list give them.
    static func validatedID(_ value: Value?, name: String) throws -> String {
        guard let id = value?.stringValue?.uppercased(), id.count == 16, id.allSatisfy(\.isHexDigit) else {
            throw MusicPlaylistWriteError.invalid("\(name) must be a 16-digit hexadecimal ID")
        }
        return id
    }

    /// A destructive call goes ahead only with `confirm: true`.
    static func requireConfirmation(_ value: Value?, action: String) throws {
        guard value?.boolValue == true else {
            throw MusicPlaylistWriteError.invalid("set confirm to true to \(action)")
        }
    }

    /// Checks a list of track IDs: one to ``maximumTracks`` persistent IDs, in uppercase, without repeats.
    static func validatedTrackIDs(from value: Value?, name: String = "trackIDs") throws -> [String] {
        guard let value, !value.isNull else { throw MusicPlaylistWriteError.invalid("\(name) is required") }
        guard let items = value.arrayValue else {
            throw MusicPlaylistWriteError.invalid("\(name) must be an array of track IDs")
        }
        guard !items.isEmpty else { throw MusicPlaylistWriteError.invalid("\(name) can't be empty") }
        var ids: [String] = []
        for item in items {
            guard let id = item.stringValue?.uppercased(), id.count == 16, id.allSatisfy(\.isHexDigit) else {
                throw MusicPlaylistWriteError.invalid(
                    "each track ID must be a 16-digit hexadecimal ID, as music_playlist_tracks lists them"
                )
            }
            if !ids.contains(id) { ids.append(id) }
        }
        guard ids.count <= maximumTracks else {
            throw MusicPlaylistWriteError.invalid("\(name) can have at most \(maximumTracks) different IDs")
        }
        return ids
    }

    /// Checks a list of Apple Music catalog song IDs, as music_catalog_search returns them:
    /// up to ``maximumTracks`` IDs made of digits, counting repeats, which are merged. Absent or null is no IDs.
    static func validatedCatalogIDs(from value: Value?) throws -> [String] {
        try MusicLibraryQuery.catalogIDs(from: value)
    }

    static func isCatalogID(_ id: String) -> Bool { MusicLibraryQuery.isCatalogID(id) }

    /// The track IDs and catalog IDs of one add: at least one of either, and no more than ``maximumTracks`` together.
    static func validatedAddition(
        trackIDs: Value?,
        catalogIDs: Value?
    ) throws -> (tracks: [String], catalog: [String]) {
        var catalog = try validatedCatalogIDs(from: catalogIDs)
        // A catalog ID is all digits and shorter than a persistent ID's 16 hexadecimal digits, so one
        // given in trackIDs is still a catalog song: a client with an older tool list has no other place for it.
        var libraryItems: [Value] = []
        for item in trackIDs?.arrayValue ?? [] {
            if let id = item.stringValue, id.count < 16, !id.isEmpty, id.allSatisfy({ $0.isASCII && $0.isNumber }) {
                if !catalog.contains(id) { catalog.append(id) }
            } else {
                libraryItems.append(item)
            }
        }
        let hasTracks = trackIDs.map { !$0.isNull && ($0.arrayValue == nil || !libraryItems.isEmpty) } ?? false
        guard hasTracks || !catalog.isEmpty else {
            throw MusicPlaylistWriteError.invalid("give trackIDs, catalogIDs, or both")
        }
        let tracks =
            hasTracks ? try validatedTrackIDs(from: trackIDs?.arrayValue == nil ? trackIDs : .array(libraryItems)) : []
        guard tracks.count + catalog.count <= maximumTracks else {
            throw MusicPlaylistWriteError.invalid(
                "trackIDs and catalogIDs can have at most \(maximumTracks) IDs together"
            )
        }
        return (tracks, catalog)
    }

    /// The AppleScript error numbers that the script uses.
    static let noSuchPlaylistNumber = 1003
    static let notEditableNumber = 1004
}

/// Working out a new track order. Positions are 1-based, as Music counts tracks.
enum MusicPlaylistOrder {
    /// The positions to copy, in their new order, to put a playlist's tracks in the order `wanted` lists them.
    /// `wanted` must hold the same tracks as `current`, each as often.
    static func positions(current: [String], wanted: [String]) throws -> [Int] {
        guard current.count == wanted.count, current.sorted() == wanted.sorted() else {
            throw MusicPlaylistWriteError.invalid(
                "trackIDs must list every track of the playlist exactly as often as it appears (\(current.count) entries); read it with music_playlist_tracks"
            )
        }
        var free: [String: [Int]] = [:]
        for (index, id) in current.enumerated() { free[id, default: []].append(index + 1) }
        return wanted.map { free[$0]!.removeFirst() }
    }

    enum SortKey: String, CaseIterable {
        case name, artist, album, dateAdded, duration
    }

    /// The positions in sorted order. Ties keep their current order.
    static func sorted(
        current: [String],
        by key: SortKey,
        descending: Bool,
        tracks: [String: MusicLibrarySnapshot.Track]
    ) -> [Int] {
        func compare(_ a: String, _ b: String) -> ComparisonResult {
            let left = tracks[a]
            let right = tracks[b]
            switch key {
            case .name: return (left?.name ?? "").localizedStandardCompare(right?.name ?? "")
            case .artist: return (left?.artist ?? "").localizedStandardCompare(right?.artist ?? "")
            case .album: return (left?.album ?? "").localizedStandardCompare(right?.album ?? "")
            case .dateAdded:
                let x = left?.dateAdded ?? .distantPast
                let y = right?.dateAdded ?? .distantPast
                return x == y ? .orderedSame : x < y ? .orderedAscending : .orderedDescending
            case .duration:
                let x = left?.duration ?? 0
                let y = right?.duration ?? 0
                return x == y ? .orderedSame : x < y ? .orderedAscending : .orderedDescending
            }
        }
        return current.enumerated()
            .sorted { first, second in
                let result = compare(first.element, second.element)
                if result == .orderedSame { return first.offset < second.offset }
                return descending ? result == .orderedDescending : result == .orderedAscending
            }
            .map { $0.offset + 1 }
    }

    /// The positions of the later copies of each track: the same track ID, or with `sameCatalogSong`,
    /// another track with the same catalog ID. The first copy stays.
    static func duplicatePositions(
        current: [String],
        sameCatalogSong: Bool,
        tracks: [String: MusicLibrarySnapshot.Track]
    ) -> [Int] {
        var seen = Set<String>()
        var result: [Int] = []
        for (index, id) in current.enumerated() {
            let key = sameCatalogSong ? (tracks[id]?.catalogID.map { "c" + $0 } ?? id) : id
            if seen.contains(key) { result.append(index + 1) } else { seen.insert(key) }
        }
        return result
    }
}

/// The script, and the calls to its handlers.
///
/// The script is fixed text. Names, IDs and positions reach it as arguments of a handler,
/// never as part of its source.
enum MusicPlaylistScripts {
    static let source = """
        on findplaylist(playlistID)
            tell application id "com.apple.Music"
                set matchingPlaylists to (every playlist whose persistent ID is playlistID)
                if (count of matchingPlaylists) is 0 then error "No playlist has that ID." number \(MusicPlaylistWrites.noSuchPlaylistNumber)
                return item 1 of matchingPlaylists
            end tell
        end findplaylist

        on requireplain(thePlaylist)
            tell application id "com.apple.Music"
                if (class of thePlaylist) is not user playlist then
                    error "That playlist can't be changed through iMCP+." number \(MusicPlaylistWrites.notEditableNumber)
                end if
                if smart of thePlaylist then
                    error "That is a smart playlist, which Music fills by its rules. Only playlists that you filled yourself can be changed." number \(MusicPlaylistWrites.notEditableNumber)
                end if
                if (special kind of thePlaylist) is not none then
                    error "That is a folder or a playlist that Music manages itself. Only playlists that you filled yourself can be changed." number \(MusicPlaylistWrites.notEditableNumber)
                end if
            end tell
        end requireplain

        on requirefolder(theFolder)
            tell application id "com.apple.Music"
                if (special kind of theFolder) is not folder then
                    error "That ID is not a folder." number \(MusicPlaylistWrites.notEditableNumber)
                end if
            end tell
        end requirefolder

        on createplaylist(playlistName, playlistDescription, folderID)
            tell application id "com.apple.Music"
                set newPlaylist to make new user playlist with properties {name:playlistName}
                if playlistDescription is not "" then set description of newPlaylist to playlistDescription
                if folderID is not "" then
                    set theFolder to my findplaylist(folderID)
                    my requirefolder(theFolder)
                    move newPlaylist to theFolder
                end if
                return {(persistent ID of newPlaylist) as text, (name of newPlaylist) as text}
            end tell
        end createplaylist

        on addtracks(playlistID, trackIDs, sourceIDs)
            tell application id "com.apple.Music"
                set thePlaylist to my findplaylist(playlistID)
                my requireplain(thePlaylist)
                set countBefore to count of tracks of thePlaylist
                set addedIDs to {}
                set missingIDs to {}
                set presentIDs to {}
                repeat with i from 1 to (count of trackIDs)
                    set theID to (item i of trackIDs) as text
                    set sourceID to (item i of sourceIDs) as text
                    if sourceID is "" then
                        set matchingTracks to (every track of library playlist 1 whose persistent ID is theID)
                    else
                        set matchingTracks to (every track of (my findplaylist(sourceID)) whose persistent ID is theID)
                    end if
                    if (count of matchingTracks) is 0 then
                        set end of missingIDs to theID
                    else
                        -- Music can drop a song that the playlist already has, without an error.
                        set hadIt to (count of (every track of thePlaylist whose persistent ID is theID)) > 0
                        set countNow to count of tracks of thePlaylist
                        duplicate (item 1 of matchingTracks) to thePlaylist
                        if hadIt and (count of tracks of thePlaylist) is countNow then
                            set end of presentIDs to theID
                        else
                            set end of addedIDs to theID
                        end if
                    end if
                end repeat
                return {(name of thePlaylist) as text, countBefore, count of tracks of thePlaylist, addedIDs, missingIDs, presentIDs}
            end tell
        end addtracks

        on removetracks(playlistID, trackIDs)
            tell application id "com.apple.Music"
                set thePlaylist to my findplaylist(playlistID)
                my requireplain(thePlaylist)
                set countBefore to count of tracks of thePlaylist
                set takenOutIDs to {}
                set missingIDs to {}
                repeat with oneID in trackIDs
                    set theID to contents of oneID
                    if (count of (every track of thePlaylist whose persistent ID is theID)) is 0 then
                        set end of missingIDs to theID
                    else
                        delete (every track of thePlaylist whose persistent ID is theID)
                        set end of takenOutIDs to theID
                    end if
                end repeat
                return {(name of thePlaylist) as text, countBefore, count of tracks of thePlaylist, takenOutIDs, missingIDs}
            end tell
        end removetracks

        on trackids(playlistID)
            tell application id "com.apple.Music"
                set thePlaylist to my findplaylist(playlistID)
                if (count of tracks of thePlaylist) is 0 then return {(name of thePlaylist) as text, {}}
                return {(name of thePlaylist) as text, (persistent ID of every track of thePlaylist) as list}
            end tell
        end trackids

        on tracktitles(playlistID)
            tell application id "com.apple.Music"
                set thePlaylist to my findplaylist(playlistID)
                if (count of tracks of thePlaylist) is 0 then return {(name of thePlaylist) as text, {}}
                return {(name of thePlaylist) as text, (name of every track of thePlaylist) as list}
            end tell
        end tracktitles

        on samelist(someIDs, otherIDs)
            if (count of someIDs) is not (count of otherIDs) then return false
            repeat with i from 1 to count of someIDs
                if ((item i of someIDs) as text) is not ((item i of otherIDs) as text) then return false
            end repeat
            return true
        end samelist

        on requireorder(thePlaylist, expectedIDs)
            -- Positions are only good for the order they were read from: refuse if the playlist changed since.
            tell application id "com.apple.Music"
                set currentIDs to {}
                if (count of tracks of thePlaylist) > 0 then set currentIDs to persistent ID of every track of thePlaylist
            end tell
            if not my samelist(currentIDs, expectedIDs) then error "The playlist changed since it was read, so nothing was changed. Read it again and retry." number \(MusicPlaylistWrites.notEditableNumber)
        end requireorder

        on entryidsinorder(thePlaylist, expectedIDs)
            -- The playlist's own ID for each entry, once its tracks are known to be the expected ones. An entry keeps
            -- its ID when a song that syncs in moves it, which a position doesn't.
            tell application id "com.apple.Music"
                set entryIDs to id of every track of thePlaylist
                my requireorder(thePlaylist, expectedIDs)
                set entryIDsAfter to id of every track of thePlaylist
            end tell
            if not my samelist(entryIDs, entryIDsAfter) then error "The playlist changed while it was being read, so nothing was changed. Read it again and retry." number \(MusicPlaylistWrites.notEditableNumber)
            return entryIDs
        end entryidsinorder

        on deleteentry(thePlaylist, entryID, trackID)
            tell application id "com.apple.Music"
                if ((persistent ID of track id entryID of thePlaylist) as text) is not (trackID as text) then error "The playlist changed while songs were being taken out, so iMCP+ stopped." number \(MusicPlaylistWrites.notEditableNumber)
                delete track id entryID of thePlaylist
            end tell
        end deleteentry

        on startswith(currentIDs, expectedIDs)
            if (count of currentIDs) < (count of expectedIDs) then return false
            if (count of expectedIDs) is 0 then return true
            return my samelist(items 1 thru (count of expectedIDs) of currentIDs, expectedIDs)
        end startswith

        on copiedpositions(currentIDs, expectedIDs, copiedIDs)
            -- The positions that hold copies, highest first. Another track past the original ones was added by someone
            -- else, on another device for one, and stays. When the original tracks aren't all where they were, one of
            -- them could pass for a copy, so nothing counts as one.
            if not my startswith(currentIDs, expectedIDs) then return {}
            copy copiedIDs to remainingIDs
            set foundPositions to {}
            repeat with p from (count of currentIDs) to ((count of expectedIDs) + 1) by -1
                set theID to (item p of currentIDs) as text
                repeat with i from (count of remainingIDs) to 1 by -1
                    if ((item i of remainingIDs) as text) is theID then
                        set item i of remainingIDs to ""
                        set end of foundPositions to p
                        exit repeat
                    end if
                end repeat
            end repeat
            return foundPositions
        end copiedpositions

        on rebuild(playlistID, fromPosition, positions, expectedIDs)
            -- Replaces the tracks from fromPosition to the end with copies of the tracks at positions, in order.
            -- A position left out is dropped, as a replaced track is.
            tell application id "com.apple.Music"
                with timeout of 900 seconds
                    set thePlaylist to my findplaylist(playlistID)
                    my requireplain(thePlaylist)
                    set entryIDs to my entryidsinorder(thePlaylist, expectedIDs)
                    set countBefore to count of expectedIDs
                    set firstPosition to fromPosition as integer
                    set replacedCount to countBefore - firstPosition + 1
                    if firstPosition < 1 or replacedCount < 1 or (count of positions) > replacedCount then error "The positions don't match the playlist." number \(MusicPlaylistWrites.notEditableNumber)
                    set wantedIDs to {}
                    repeat with onePosition in positions
                        set p to (contents of onePosition) as integer
                        if p < firstPosition or p > countBefore then error "A position is outside the playlist." number \(MusicPlaylistWrites.notEditableNumber)
                        set end of wantedIDs to (item p of expectedIDs) as text
                    end repeat
                    -- Copies go to the end. Any failure here shows in the check below.
                    set copiedIDs to {}
                    try
                        repeat with onePosition in positions
                            set p to (contents of onePosition) as integer
                            set countNow to count of tracks of thePlaylist
                            duplicate (track id (item p of entryIDs) of thePlaylist) to thePlaylist
                            -- Music can drop a copy without an error, and then a song added by someone else isn't one.
                            if (count of tracks of thePlaylist) > countNow then set end of copiedIDs to (item p of expectedIDs) as text
                        end repeat
                    end try
                    set isCopied to true
                    try
                        set entryIDs to my entryidsinorder(thePlaylist, expectedIDs & wantedIDs)
                    on error
                        set isCopied to false
                    end try
                    if not isCopied then
                        -- Take back only the copies made here, never an original or a track that arrived meanwhile.
                        set isTakenBack to false
                        try
                            set currentIDs to persistent ID of every track of thePlaylist
                            set entryIDs to my entryidsinorder(thePlaylist, currentIDs)
                            if my startswith(currentIDs, expectedIDs) then
                                repeat with onePosition in my copiedpositions(currentIDs, expectedIDs, copiedIDs)
                                    set p to contents of onePosition
                                    my deleteentry(thePlaylist, item p of entryIDs, item p of currentIDs)
                                end repeat
                                set isTakenBack to true
                            end if
                        end try
                        if isTakenBack then error "The playlist changed while its tracks were being copied, or Music didn't copy every track. The copies were taken back and the original tracks left in place. Read it again and retry." number \(MusicPlaylistWrites.notEditableNumber)
                        error "The playlist changed while its tracks were being copied, so iMCP+ stopped. No original track was removed, but some tracks can now be in it twice, with the copies near the end. Read it, and ask the user before you take any out." number \(MusicPlaylistWrites.notEditableNumber)
                    end if
                    try
                        repeat with p from countBefore to firstPosition by -1
                            my deleteentry(thePlaylist, item p of entryIDs, item p of expectedIDs)
                        end repeat
                    on error
                        error "The new order was copied to the end of the playlist, but iMCP+ stopped while taking out the old entries, because the playlist changed or Music didn't answer. No song is lost, but some are in it twice. Read it, and ask the user before you take any out." number \(MusicPlaylistWrites.notEditableNumber)
                    end try
                    return {(name of thePlaylist) as text, countBefore, count of tracks of thePlaylist}
                end timeout
            end tell
        end rebuild

        on deletepositions(playlistID, positions, expectedIDs)
            tell application id "com.apple.Music"
                set thePlaylist to my findplaylist(playlistID)
                my requireplain(thePlaylist)
                set entryIDs to my entryidsinorder(thePlaylist, expectedIDs)
                set countBefore to count of expectedIDs
                repeat with onePosition in positions
                    set p to (contents of onePosition) as integer
                    my deleteentry(thePlaylist, item p of entryIDs, item p of expectedIDs)
                end repeat
                return {(name of thePlaylist) as text, countBefore, count of tracks of thePlaylist}
            end tell
        end deletepositions

        on updateplaylist(playlistID, newName, newDescription, setDescription)
            tell application id "com.apple.Music"
                set thePlaylist to my findplaylist(playlistID)
                if (special kind of thePlaylist) is not folder then my requireplain(thePlaylist)
                if newName is not "" then set name of thePlaylist to newName
                if setDescription then set description of thePlaylist to newDescription
                set folderFlag to ((special kind of thePlaylist) is folder)
                set theCount to 0
                if not folderFlag then set theCount to count of tracks of thePlaylist
                set theText to description of thePlaylist
                if theText is missing value then set theText to ""
                return {(name of thePlaylist) as text, theText as text, theCount}
            end tell
        end updateplaylist

        on sametext(someText, otherText)
            if someText is missing value then return false
            considering case
                return (someText as text) is (otherText as text)
            end considering
        end sametext

        -- Makes a change that iCloud gets and takes it back, so that it is the one lost if the connection died.
        -- A name or description that someone changed in between stays as they left it.
        on wakecloud(playlistID)
            tell application id "com.apple.Music"
                set thePlaylist to my findplaylist(playlistID)
                if (special kind of thePlaylist) is folder then
                    set theName to (name of thePlaylist) as text
                    set name of thePlaylist to theName & " "
                    delay 2
                    if my sametext(name of thePlaylist, theName & " ") then set name of thePlaylist to theName
                else if (class of thePlaylist) is user playlist and (special kind of thePlaylist) is none and not (smart of thePlaylist) then
                    set theText to description of thePlaylist
                    if theText is missing value then set theText to ""
                    set description of thePlaylist to theText & " "
                    delay 2
                    if my sametext(description of thePlaylist, theText & " ") then set description of thePlaylist to theText
                end if
            end tell
        end wakecloud

        on moveintofolder(playlistID, folderID)
            tell application id "com.apple.Music"
                set thePlaylist to my findplaylist(playlistID)
                if (special kind of thePlaylist) is not folder then
                    -- A playlist someone else made, added to the library, is a subscription playlist.
                    if ((class of thePlaylist) is not user playlist and (class of thePlaylist) is not subscription playlist) or (special kind of thePlaylist) is not none then
                        error "Music manages that playlist itself, so it can't be moved." number \(MusicPlaylistWrites.notEditableNumber)
                    end if
                end if
                set theFolder to my findplaylist(folderID)
                my requirefolder(theFolder)
                move thePlaylist to theFolder
                return {(persistent ID of thePlaylist) as text, (name of thePlaylist) as text, (persistent ID of parent of thePlaylist) as text}
            end tell
        end moveintofolder

        on deleteplaylist(playlistID, isCopied, expectedIDs)
            tell application id "com.apple.Music"
                set thePlaylist to my findplaylist(playlistID)
                if isCopied then my requireorder(thePlaylist, expectedIDs)
                if (special kind of thePlaylist) is not folder then
                    if (class of thePlaylist) is not user playlist or (special kind of thePlaylist) is not none then
                        error "Only your own playlists and folders can be deleted." number \(MusicPlaylistWrites.notEditableNumber)
                    end if
                else
                    -- Deleting a folder deletes what is in it, and iMCP's own view of the library can be behind Music's.
                    set hasContents to false
                    repeat with onePlaylist in (every playlist)
                        try
                            if (persistent ID of parent of onePlaylist) is playlistID then set hasContents to true
                        end try
                        if hasContents then exit repeat
                    end repeat
                    if hasContents then error "That folder has playlists in it. Move or delete them first, then delete the folder." number \(MusicPlaylistWrites.notEditableNumber)
                end if
                set theName to (name of thePlaylist) as text
                delete thePlaylist
                return theName
            end tell
        end deleteplaylist

        on removefromlibrary(trackIDs)
            tell application id "com.apple.Music"
                set removedIDs to {}
                set missingIDs to {}
                repeat with oneID in trackIDs
                    set theID to contents of oneID
                    set matchingTracks to (every track of library playlist 1 whose persistent ID is theID)
                    if (count of matchingTracks) is 0 then
                        set end of missingIDs to theID
                    else
                        delete (item 1 of matchingTracks)
                        set end of removedIDs to theID
                    end if
                end repeat
                return {removedIDs, missingIDs, count of tracks of library playlist 1}
            end tell
        end removefromlibrary
        """

    static func createPlaylist(name: String, description: String = "", folderID: String = "")
        -> NSAppleScript.Subroutine
    {
        .init("createplaylist", [.string(name), .string(description), .string(folderID)])
    }

    static func addTracks(playlistID: String, trackIDs: [String], sourceIDs: [String]? = nil)
        -> NSAppleScript.Subroutine
    {
        .init(
            "addtracks",
            [.string(playlistID), .strings(trackIDs), .strings(sourceIDs ?? trackIDs.map { _ in "" })]
        )
    }

    static func removeTracks(playlistID: String, trackIDs: [String]) -> NSAppleScript.Subroutine {
        .init("removetracks", [.string(playlistID), .strings(trackIDs)])
    }

    static func trackTitles(playlistID: String) -> NSAppleScript.Subroutine {
        .init("tracktitles", [.string(playlistID)])
    }

    static func trackIDs(playlistID: String) -> NSAppleScript.Subroutine {
        .init("trackids", [.string(playlistID)])
    }

    /// Replaces the tracks from `fromPosition` on with copies of the tracks at `positions`, in that order.
    /// `expected` is the playlist's track IDs in the order the positions were read from; the script refuses
    /// to change a playlist that no longer has them.
    static func rebuild(playlistID: String, fromPosition: Int, positions: [Int], expected: [String])
        -> NSAppleScript.Subroutine
    {
        .init(
            "rebuild",
            [
                .string(playlistID), .string(String(fromPosition)), .strings(positions.map(String.init)),
                .strings(expected),
            ]
        )
    }

    static func deletePositions(playlistID: String, positions: [Int], expected: [String]) -> NSAppleScript.Subroutine {
        .init(
            "deletepositions",
            [.string(playlistID), .strings(positions.sorted(by: >).map(String.init)), .strings(expected)]
        )
    }

    /// An empty name keeps the name; `description` nil keeps the description.
    static func update(playlistID: String, name: String, description: String?) -> NSAppleScript.Subroutine {
        .init(
            "updateplaylist",
            [.string(playlistID), .string(name), .string(description ?? ""), .boolean(description != nil)]
        )
    }

    static func moveIntoFolder(playlistID: String, folderID: String) -> NSAppleScript.Subroutine {
        .init("moveintofolder", [.string(playlistID), .string(folderID)])
    }

    static func wakeCloud(playlistID: String) -> NSAppleScript.Subroutine {
        .init("wakecloud", [.string(playlistID)])
    }

    /// Whether a call changes anything, rather than only read a playlist.
    static func changesMusic(_ call: NSAppleScript.Subroutine) -> Bool {
        !["trackids", "tracktitles"].contains(call.name)
    }

    /// The playlist or folder to wake iCloud with before a call that changes it, or nil for a call that changes
    /// nothing, or that has no playlist to begin with.
    static func wakeTarget(of call: NSAppleScript.Subroutine) -> String? {
        let changes = [
            "addtracks", "removetracks", "rebuild", "deletepositions", "updateplaylist", "moveintofolder",
            "deleteplaylist",
        ]
        guard changes.contains(call.name), case .string(let id)? = call.parameters.first else { return nil }
        // An add without library tracks only checks the playlist before Apple Music gets the catalog songs.
        if call.name == "addtracks", call.parameters.dropFirst().first == .strings([]) { return nil }
        return id
    }

    /// `copied` is the track IDs that another playlist now holds in place of this one; the script refuses to delete
    /// a playlist that no longer has just those.
    static func deletePlaylist(playlistID: String, copied: [String]? = nil) -> NSAppleScript.Subroutine {
        .init("deleteplaylist", [.string(playlistID), .boolean(copied != nil), .strings(copied ?? [])])
    }

    static func removeFromLibrary(trackIDs: [String]) -> NSAppleScript.Subroutine {
        .init("removefromlibrary", [.strings(trackIDs)])
    }
}

/// Adding Apple Music catalog songs to a playlist or the library: the songs of one call and how far each has got.
///
/// Catalog songs go into a playlist through the Apple Music API's playlist endpoint, by their exact
/// catalog ID, which leaves the library alone. Music shows a new playlist entry some seconds later, so
/// a call waits for its songs together, and a large call does that as a job that the caller checks on.
enum MusicCatalogAdd {
    /// The most catalog songs a call handles before it answers; a larger call becomes a job.
    static let inlineLimit = 8
    /// How long a call that answers itself waits for Music to show its songs.
    static let inlineWait: Duration = .seconds(30)
    /// How long a job keeps looking for songs Music hasn't shown yet.
    static let jobWait: Duration = .seconds(600)

    struct Song: Equatable, Sendable {
        let catalogID: String
        var title = ""
        var artistName = ""
        /// The track's persistent ID once Music shows it.
        var trackID: String?
        /// The playlist entry's catalog ID when Music shows an equivalent version in place of the one asked for.
        var shownCatalogID: String?
        /// The entry was given to the song by its place, not by its catalog ID, so it may be another song.
        var isMatchedByPlace = false
        var inLibraryBefore: Bool?
        var inLibrary: Bool?
        var addedToPlaylist = false
        var addedToLibrary = false
        var alreadyInLibrary = false
        /// The playlist had the song, and Music didn't add a second copy.
        var alreadyInPlaylist = false
        /// Apple Music was asked to add the song, and its answer was lost.
        var isUnconfirmed = false
        var error: String?

        /// Whether the song still has to appear in Music.
        var isAwaited: Bool { trackID == nil && error == nil && !alreadyInLibrary && !alreadyInPlaylist }

        func value(finished: Bool) -> Value {
            var object: [String: Value] = ["catalogID": .string(catalogID)]
            if !title.isEmpty { object["title"] = .string(title) }
            if !artistName.isEmpty { object["artistName"] = .string(artistName) }
            if let trackID { object["trackID"] = .string(trackID) }
            if let shownCatalogID {
                object["shownCatalogID"] = .string(shownCatalogID)
                object["note"] = "Music shows this entry under another catalog ID, an equivalent version of the song."
            }
            if isMatchedByPlace { object["matchedByPlace"] = true }
            if let inLibrary { object["inLibrary"] = .bool(inLibrary) }
            if let before = inLibraryBefore, let after = inLibrary, before != after {
                object["libraryChanged"] = true
                object["note"] =
                    "Music added this song to the library along with the playlist. Turn off \"Add & Delete Playlist Songs\" in Music's settings to keep playlist adds out of the library."
            }
            if let error {
                object["error"] = .string(error)
                object["status"] = "failed"
            } else if alreadyInLibrary {
                object["status"] = "alreadyInLibrary"
            } else if alreadyInPlaylist {
                object["status"] = "alreadyInPlaylist"
                object["note"] = "The playlist already has this song, and Music didn't add a second copy."
            } else if isAwaited {
                object["status"] = "pending"
                object["pending"] = true
                if isUnconfirmed {
                    object["note"] =
                        "Apple Music didn't confirm that it took this song, and Music hasn't shown it. It may still arrive, so read the playlist in a few minutes before you add it again."
                } else if finished {
                    object["note"] = "Apple Music took the song, but Music hasn't shown it yet. Read again later."
                }
            } else {
                object["status"] = "added"
            }
            return .object(object)
        }
    }

    /// The song that a one-song add reports, and the job still adding it, if any. A job's answer leaves out songs
    /// on their way, so one that says nothing about the song means it is pending. A track that was only matched by its
    /// place isn't known to be the song, so it never takes the old track's place.
    static func replacement(_ catalogID: String, in answer: Value) throws -> (song: [String: Value], jobID: String?) {
        let object = answer.objectValue ?? [:]
        let song = object["catalog"]?.arrayValue?.compactMap(\.objectValue)
            .first { $0["catalogID"]?.stringValue == catalogID }
        let jobID = object["jobID"]?.stringValue ?? song?["jobID"]?.stringValue
        if let problem = song?["error"]?.stringValue ?? object["error"]?.stringValue {
            throw MusicPlaylistWriteError.failed(problem)
        }
        if song?["status"] == "alreadyInPlaylist" {
            throw MusicPlaylistWriteError.failed(
                "The playlist already has that song, and Music didn't add a second copy. Nothing was replaced."
            )
        }
        if song?["matchedByPlace"] == true {
            let shown = song?["shownCatalogID"]?.stringValue.map { "catalog ID \($0)" } ?? "no catalog ID"
            throw MusicPlaylistWriteError.failed(
                "A new track reached the end of the playlist with \(shown), not \(catalogID), so it may be another song. The old track was left in place. Read the playlist to see both."
            )
        }
        if let song { return (song, jobID) }
        guard jobID != nil else {
            throw MusicPlaylistWriteError.failed(
                "Music didn't say whether the new song was added. Nothing was replaced."
            )
        }
        return (["catalogID": .string(catalogID), "status": "pending", "pending": true], jobID)
    }

    /// The new entries of a playlist, in order: what `after` holds beyond `before`.
    static func newEntries(before: [String], after: [String]) -> [String] {
        if after.count >= before.count, Array(after.prefix(before.count)) == before {
            return Array(after.dropFirst(before.count))
        }
        var left: [String: Int] = [:]
        for id in before { left[id, default: 0] += 1 }
        return after.filter { id in
            if let count = left[id], count > 0 {
                left[id] = count - 1
                return false
            }
            return true
        }
    }

    /// Matches new playlist entries to the songs sent, by exact catalog ID. With `final`, entries left over
    /// go to songs still unmatched in order, as Music can show an equivalent version under another ID.
    static func assign(
        _ songs: inout [Song],
        entries: [String],
        catalogID: (String) -> String?,
        final: Bool
    ) {
        var unused = entries.filter { entry in !songs.contains { $0.trackID == entry } }
        for index in songs.indices where songs[index].isAwaited {
            if let found = unused.firstIndex(where: { catalogID($0) == songs[index].catalogID }) {
                songs[index].trackID = unused.remove(at: found)
                songs[index].addedToPlaylist = true
            }
        }
        guard final else { return }
        for index in songs.indices where songs[index].isAwaited && !unused.isEmpty {
            let entry = unused.removeFirst()
            songs[index].trackID = entry
            songs[index].shownCatalogID = catalogID(entry)
            songs[index].isMatchedByPlace = true
            songs[index].addedToPlaylist = true
        }
    }

    /// What became of the requests of one add, which go one after the other.
    struct Requests {
        /// Songs in requests that Apple Music answered.
        private(set) var taken = Set<String>()
        /// The songs of the last request, until it is answered.
        private(set) var unanswered = Set<String>()

        /// Notes that the last request was answered, then the next one if `check` lets it go.
        mutating func willSend(_ songs: [String], check: () throws -> Void) rethrows {
            finished()
            try check()
            unanswered = Set(songs)
        }

        mutating func finished() {
            taken.formUnion(unanswered)
            unanswered = []
        }

        /// Marks the songs of an add that `error` stopped: those that never went out have failed, and so have those
        /// of the last request when Apple Music `refused` it. Without an answer, they can still arrive.
        func stop(_ songs: inout [Song], error: String, refused: Bool) {
            for index in songs.indices where songs[index].isAwaited && !taken.contains(songs[index].catalogID) {
                if refused || !unanswered.contains(songs[index].catalogID) {
                    songs[index].error = error
                } else {
                    songs[index].isUnconfirmed = true
                }
            }
        }
    }

    /// One job: a large call's songs, kept while the app runs.
    struct Job: Sendable {
        let id: String
        /// The playlist, or nil for songs added to the library.
        let playlistID: String?
        var songs: [Song]
        var isFinished = false
        var failure: String?
        var trackCount: Int?
        let startedAt: Date
        var finishedAt: Date?
        var timing: [String: Double] = [:]

        func value(now: Date = Date()) -> Value {
            let done = songs.filter {
                $0.addedToPlaylist || $0.addedToLibrary || $0.alreadyInLibrary || $0.alreadyInPlaylist
            }
            .count
            let failed = songs.filter { $0.error != nil }.count
            var object: [String: Value] = [
                "jobID": .string(id),
                "status": .string(isFinished ? "finished" : "running"),
                "total": .int(songs.count),
                "failed": .int(failed),
                "pending": .int(songs.count - done - failed),
                "secondsElapsed": .double(((finishedAt ?? now).timeIntervalSince(startedAt) * 10).rounded() / 10),
                "timing": .object(timing.mapValues { .double(($0 * 10).rounded() / 10) }),
                // Only the songs that need attention get a line: the failed ones, the ones that changed the
                // library when they shouldn't have, and at the end the ones Music never showed.
                "catalog": .array(
                    songs.filter {
                        $0.error != nil || $0.shownCatalogID != nil || $0.alreadyInPlaylist
                            || ($0.isUnconfirmed && $0.isAwaited)
                            || ($0.inLibraryBefore != nil && $0.inLibrary != nil && $0.inLibraryBefore != $0.inLibrary
                                && playlistID != nil)
                            || (isFinished && $0.isAwaited)
                    }
                    .map { $0.value(finished: isFinished) }
                ),
            ]
            if let playlistID {
                object["id"] = .string(playlistID)
                object["addedToPlaylist"] = .int(songs.filter(\.addedToPlaylist).count)
                object["alreadyInPlaylist"] = .int(songs.filter(\.alreadyInPlaylist).count)
            } else {
                object["addedToLibrary"] = .int(songs.filter(\.addedToLibrary).count)
                object["alreadyInLibrary"] = .int(songs.filter(\.alreadyInLibrary).count)
            }
            if let trackCount { object["trackCount"] = .int(trackCount) }
            if let failure { object["error"] = .string(failure) }
            if !isFinished {
                object["note"] =
                    "Still working. Call the same tool again with only jobID to see how far it is."
            } else if songs.contains(where: { $0.isAwaited && $0.isUnconfirmed }) {
                object["note"] =
                    "Music hasn't shown the pending songs yet, and Apple Music didn't confirm all of them; see catalog. Read the playlist in a few minutes before you add any of them again."
            } else if songs.contains(where: \.isAwaited) {
                object["note"] =
                    "Apple Music took the pending songs, but Music hasn't shown them yet. Read again later."
            }
            return .object(object)
        }
    }

    /// Catalog songs sent to a playlist that Music hasn't shown yet. Apple Music takes a song at once, but Music
    /// can show it minutes later, so a caller who adds it again on seeing `pending` would end up with two copies.
    struct InFlight: Equatable, Sendable {
        struct Entry: Equatable, Sendable {
            let jobID: String
            /// How many entries of the song the playlist had when it was sent.
            let countBefore: Int
            let sentAt: Date
        }

        /// How long a sent song is expected to arrive; after that a repeat add sends it again.
        static let lifetime: TimeInterval = 600
        private var entries: [String: Entry] = [:]

        private static func key(_ playlistID: String, _ catalogID: String) -> String { "\(playlistID)/\(catalogID)" }

        /// The earlier send of a song that still hasn't arrived, given how many entries of it the playlist
        /// has now. A send that has arrived or expired is forgotten.
        mutating func pending(playlistID: String, catalogID: String, countNow: Int, now: Date = Date()) -> Entry? {
            let key = Self.key(playlistID, catalogID)
            guard let entry = entries[key] else { return nil }
            if countNow > entry.countBefore || now.timeIntervalSince(entry.sentAt) > Self.lifetime {
                entries[key] = nil
                return nil
            }
            return entry
        }

        mutating func sent(playlistID: String, catalogID: String, countBefore: Int, jobID: String, now: Date = Date()) {
            entries[Self.key(playlistID, catalogID)] = Entry(jobID: jobID, countBefore: countBefore, sentAt: now)
        }

        mutating func arrived(playlistID: String, catalogID: String) {
            entries[Self.key(playlistID, catalogID)] = nil
        }

        /// How many songs sent to a playlist are still expected, leaving out sends past their lifetime.
        func pendingCount(playlistID: String, now: Date = Date()) -> Int {
            entries.filter { key, entry in
                key.hasPrefix(playlistID + "/") && now.timeIntervalSince(entry.sentAt) <= Self.lifetime
            }.count
        }

        /// The value a call reports for a song it didn't send again.
        static func value(catalogID: String, entry: Entry) -> Value {
            [
                "catalogID": .string(catalogID), "status": "pending", "pending": true, "notSentAgain": true,
                "jobID": .string(entry.jobID),
                "note":
                    "This song was sent to the playlist moments ago and Music hasn't shown it yet, so it wasn't sent again. It will arrive on its own; check with music_playlist_tracks.",
            ]
        }
    }

    actor InFlightSongs {
        static let shared = InFlightSongs()
        private var ledger = InFlight()

        /// Splits catalog IDs into those for this job to send and the earlier sends still on their way, and marks the
        /// first as sent in the same step, so that two calls at once can't both send a song.
        func reserve(_ catalogIDs: [String], playlistID: String, counts: [String: Int], jobID: String) -> (
            send: [String], waiting: [(String, InFlight.Entry)]
        ) {
            var send: [String] = []
            var waiting: [(String, InFlight.Entry)] = []
            for catalogID in catalogIDs {
                if let entry = ledger.pending(
                    playlistID: playlistID,
                    catalogID: catalogID,
                    countNow: counts[catalogID] ?? 0
                ) {
                    waiting.append((catalogID, entry))
                } else {
                    send.append(catalogID)
                }
            }
            for catalogID in send {
                ledger.sent(
                    playlistID: playlistID,
                    catalogID: catalogID,
                    countBefore: counts[catalogID] ?? 0,
                    jobID: jobID
                )
            }
            return (send, waiting)
        }

        /// Forgets songs that arrived, or that were never sent.
        func arrived(_ catalogIDs: [String], playlistID: String) {
            for catalogID in catalogIDs { ledger.arrived(playlistID: playlistID, catalogID: catalogID) }
        }

        func pendingCount(playlistID: String) -> Int { ledger.pendingCount(playlistID: playlistID) }
    }

    /// When iMCP+ last changed each playlist's tracks by script. Catalog songs sent through Apple Music to a
    /// playlist changed a moment ago wait until iCloud has the change, or until `settle` has passed (#84).
    actor PlaylistEdits {
        static let shared = PlaylistEdits()
        /// How long after a script edit an Apple Music add can still race it. Edits that had several minutes
        /// to sync survived on 2026-12-13; one a minute old did not.
        static let settle: TimeInterval = 240
        private var edits: [String: Date] = [:]

        func edited(_ playlistID: String, at date: Date = Date()) { edits[playlistID] = date }

        /// Forgets an edit that iCloud has.
        func synced(_ playlistID: String) { edits[playlistID] = nil }

        /// The time of an edit still inside the settle window, or nil.
        func recentEdit(_ playlistID: String, now: Date = Date()) -> Date? {
            guard let date = edits[playlistID] else { return nil }
            guard now.timeIntervalSince(date) < Self.settle else {
                edits[playlistID] = nil
                return nil
            }
            return date
        }
    }

    /// The jobs of this run of the app. A job is gone when iMCP+ quits; its songs stay where they were added.
    actor Jobs {
        static let shared = Jobs()
        private var jobs: [String: Job] = [:]
        private var order: [String] = []
        private let limit = 50

        static func newID() -> String { String(UUID().uuidString.prefix(8)).lowercased() }

        func start(id: String = newID(), playlistID: String?, songs: [Song]) -> Job {
            let job = Job(
                id: id,
                playlistID: playlistID,
                songs: songs,
                startedAt: Date()
            )
            jobs[job.id] = job
            order.append(job.id)
            while order.count > limit { jobs[order.removeFirst()] = nil }
            return job
        }

        func update(_ id: String, _ change: (inout Job) -> Void) {
            guard var job = jobs[id] else { return }
            change(&job)
            jobs[id] = job
        }

        func job(_ id: String) -> Job? { jobs[id.lowercased()] }
    }
}

/// What a script returns, as values.
enum MusicPlaylistResults {
    /// The strings of a list a script returned, in order, keeping empty ones.
    static func strings(ofList descriptor: NSAppleEventDescriptor) -> [String] {
        guard descriptor.descriptorType == typeAEList, descriptor.numberOfItems > 0 else { return [] }
        return (1 ... descriptor.numberOfItems).map { descriptor.atIndex($0)?.stringValue ?? "" }
    }

    private static func strings(of descriptor: NSAppleEventDescriptor) -> [String] {
        guard descriptor.descriptorType == typeAEList, descriptor.numberOfItems > 0 else { return [] }
        return (1 ... descriptor.numberOfItems).compactMap { descriptor.atIndex($0)?.stringValue }
    }

    /// The answer of `addtracks` and `removetracks`: the playlist's name,
    /// its track counts before and after, the IDs that were changed, and the IDs that weren't found.
    static func changed(
        from descriptor: NSAppleEventDescriptor,
        playlistID: String,
        changedKey: String
    ) throws -> Value {
        guard descriptor.numberOfItems >= 5,
            let name = descriptor.atIndex(1)?.stringValue,
            let descriptorBefore = descriptor.atIndex(2),
            let descriptorAfter = descriptor.atIndex(3),
            let changed = descriptor.atIndex(4),
            let missing = descriptor.atIndex(5)
        else { throw MusicPlaylistWriteError.scriptFailed("Music returned an unexpected answer") }
        let after = Int(descriptorAfter.int32Value)
        return [
            "id": .string(playlistID),
            "name": .string(name),
            "trackCountBefore": .int(Int(descriptorBefore.int32Value)),
            "trackCountAfter": .int(after),
            "trackCount": .int(after),
            changedKey: .array(strings(of: changed).map(Value.string)),
            "notFound": .array(strings(of: missing).map(Value.string)),
        ]
    }

    /// The name and track counts that `rebuild` and `deletepositions` return.
    static func counts(from descriptor: NSAppleEventDescriptor) throws -> (name: String, before: Int, after: Int) {
        guard descriptor.numberOfItems >= 3, let name = descriptor.atIndex(1)?.stringValue,
            let before = descriptor.atIndex(2), let after = descriptor.atIndex(3)
        else { throw MusicPlaylistWriteError.scriptFailed("Music returned an unexpected answer") }
        return (name, Int(before.int32Value), Int(after.int32Value))
    }

    /// The name and track IDs that `trackids` returns.
    static func trackIDs(from descriptor: NSAppleEventDescriptor) throws -> (name: String, ids: [String]) {
        guard descriptor.numberOfItems >= 2, let name = descriptor.atIndex(1)?.stringValue,
            let list = descriptor.atIndex(2)
        else { throw MusicPlaylistWriteError.scriptFailed("Music returned an unexpected answer") }
        return (name, strings(ofList: list))
    }
}
