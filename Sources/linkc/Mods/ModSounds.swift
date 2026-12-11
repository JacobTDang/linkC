import LinkCKit

/// The one rule `Audio` and `Video` share: one sound at a time across linkC. Starting an `Audio` pauses the one
/// before and mutes a video whose sound is on; turning a video's sound on pauses the `Audio` and mutes the other
/// video.
@MainActor
final class ModSounds {
    static let shared = ModSounds()

    private var solo = ModSoundSolo<ModMediaFile>()

    func start(_ sound: ModSound<ModMediaFile>) {
        for other in solo.start(sound) {
            switch other {
            case .audio(let file): ModAudioPlayers.shared.pause(file)
            case .video(let file): ModVideoPlayers.shared.mute(file)
            }
        }
    }

    func stopped(_ sound: ModSound<ModMediaFile>) {
        solo.stopped(sound)
    }

    func soundOn(video file: ModMediaFile) -> Bool {
        solo.soundOn(video: file)
    }
}
