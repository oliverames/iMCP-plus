import Foundation
import MediaPlayer

/// Controls playback in the Music app through MediaPlayer's system player, which native macOS apps don't have.
///
/// The player gives no error when a command has no effect, so play and pause are checked. A request that wasn't
/// carried out says so, and the app then controls Music with Apple events.
/// The app reads what is playing from Music itself: on macOS this player reports a playing song's length as its position,
/// and right after it connects it can report a stale state and no song.
@MainActor
enum MusicPlayback {
    static func perform(_ request: MusicPlaybackRequest) async -> MusicPlaybackResponse {
        // Asking here could leave a prompt on a Mac that nobody is at.
        guard MPMediaLibrary.authorizationStatus() == .authorized else {
            return .init(performed: false, reason: "iMCP+ Helper has no Apple Music access")
        }
        let player = MPMusicPlayerController.systemMusicPlayer
        switch request.command {
        case .play:
            player.play()
            return await reached(.playing, player)
        case .pause:
            player.pause()
            return await reached(.paused, player)
        case .next:
            player.skipToNextItem()
        case .previous:
            player.skipToPreviousItem()
        case .seek:
            guard let position = request.position, position.isFinite, position >= 0 else {
                return .init(performed: false, reason: "no position")
            }
            let duration = player.nowPlayingItem?.playbackDuration ?? 0
            player.currentPlaybackTime = duration > 0 ? min(position, duration) : position
        }
        return .init(performed: true, reason: nil)
    }

    private static func reached(
        _ state: MPMusicPlaybackState,
        _ player: MPMusicPlayerController
    ) async -> MusicPlaybackResponse {
        for _ in 0 ..< 12 {
            try? await Task.sleep(for: .milliseconds(250))
            if player.playbackState == state { return .init(performed: true, reason: nil) }
        }
        return .init(performed: false, reason: "Music didn't change its state")
    }
}
