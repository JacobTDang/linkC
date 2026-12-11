import AppKit
import AVFoundation
import LinkCKit
import SwiftUI

/// A mod's `Video`: the file plays muted and looping as soon as it shows, at most `maxRows` text rows tall, with
/// a `[pause]`/`[play]` and a `[sound off]`/`[sound on]` line under it; a click on the picture pauses or plays.
/// Its sound is one of linkC's, one at a time (`ModSounds`). Where there is no video, the reason is shown in its
/// place, like an image's.
///
/// A redraw never starts the video again: its player belongs to the file (`ModMediaFile`, its path and the
/// version of it), not to the view, so a view made again for the same file keeps the same player and its place.
/// A file that is rewritten is a new file, and starts from the beginning.
struct ModVideo: View {
    let path: String
    let maxRows: Int?
    let source: ModMediaSource

    @State private var playback: ModVideoPlayback?

    private var name: String { (path as NSString).lastPathComponent }

    private var file: ModMediaFile? {
        if case .file(let file) = source { return file }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            switch source {
            case .unloaded:
                problemLine("\(name) has not been read")
            case .problem(let why):
                problemLine(why)
            case .file(let file):
                if let playback, playback.file == file {
                    if let failure = playback.failure {
                        problemLine("\(name) could not be played: \(failure)")
                    } else {
                        ModPlayerLayer(player: playback.player)
                            .aspectRatio(playback.aspect ?? 16 / 9, contentMode: .fit)
                            .frame(maxHeight: maxRows.map { CGFloat($0) * ModVideoPlayers.rowHeight })
                            .contentShape(Rectangle())
                            .onTapGesture { playback.toggle() }
                            .accessibilityLabel(name)
                            .accessibilityAddTraits(.startsMediaSession)
                        HStack(spacing: 0) {
                            TUITextButton(label: playback.paused ? "[▶ play]" : "[❚❚ pause]", tone: Theme.ui,
                                          help: playback.paused ? "Play \(name)" : "Pause \(name)") { playback.toggle() }
                            Text("  ")
                            TUITextButton(label: playback.soundOn ? "[🔊 sound on]" : "[🔇 sound off]", tone: Theme.ui,
                                          help: playback.soundOn ? "Mute \(name)" : "Turn on the sound of \(name)") {
                                playback.toggleSound()
                            }
                            Text(" " + name).foregroundStyle(Theme.textTertiary).lineLimit(1).truncationMode(.middle)
                        }
                        .font(Theme.mono(Theme.smallSize))
                    }
                } else {
                    Text("loading " + name)
                        .font(Theme.mono(Theme.smallSize)).foregroundStyle(Theme.textTertiary)
                }
            }
        }
        // Held while the view shows: the task ends when it goes, or when the file changes.
        .task(id: file) {
            guard let file else {
                playback = nil
                return
            }
            let held = ModVideoPlayers.shared.acquire(file)
            playback = held
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3600))
            }
            ModVideoPlayers.shared.release(held)
        }
    }

    private func problemLine(_ text: String) -> some View {
        Text("× " + text)
            .font(Theme.mono(Theme.smallSize)).foregroundStyle(Theme.error)
    }
}

/// One video file playing: looping, started at once, muted until the user turns its sound on. Kept by `ModVideoPlayers` while a view shows it.
@MainActor @Observable
final class ModVideoPlayback {
    let file: ModMediaFile
    @ObservationIgnored let player = AVQueuePlayer()
    /// The user paused it.
    private(set) var paused = false
    /// The user turned its sound on, and no other sound has started since.
    private(set) var soundOn = false
    /// Why AVFoundation will not play it.
    private(set) var failure: String?
    /// Width over height, once the video track has been read.
    private(set) var aspect: CGFloat?

    @ObservationIgnored fileprivate var users = 0
    @ObservationIgnored fileprivate var ending: Task<Void, Never>?
    @ObservationIgnored private var looper: AVPlayerLooper?
    @ObservationIgnored private var watch: NSKeyValueObservation?

    init(file: ModMediaFile) {
        self.file = file
        let url = URL(fileURLWithPath: file.path)
        soundOn = ModSounds.shared.soundOn(video: file)
        player.isMuted = !soundOn
        player.preventsDisplaySleepDuringVideoPlayback = false
        let looper = AVPlayerLooper(player: player, templateItem: AVPlayerItem(url: url))
        self.looper = looper
        watch = looper.observe(\.status, options: [.initial, .new]) { [weak self] looper, _ in
            guard looper.status == .failed else { return }
            let why = looper.error?.localizedDescription ?? "AVFoundation could not loop it"
            Task { @MainActor in self?.fail(why) }
        }
        player.play()
        Task { [weak self] in
            let measured = await Self.measure(url)
            guard let self else { return }
            switch measured {
            case .success(let aspect): self.aspect = aspect
            case .failure(let failure): self.fail(failure.why)
            }
        }
    }

    func toggle() {
        paused.toggle()
        if paused { player.pause() } else { player.play() }
    }

    func toggleSound() {
        if soundOn {
            mute()
            ModSounds.shared.stopped(.video(file))
        } else {
            ModSounds.shared.start(.video(file))
            soundOn = true
            player.isMuted = false
        }
    }

    /// Silences it and goes on playing: the user muted it, or another sound started.
    fileprivate func mute() {
        soundOn = false
        player.isMuted = true
    }

    fileprivate func stop() {
        watch?.invalidate()
        watch = nil
        looper?.disableLooping()
        looper = nil
        player.pause()
        player.removeAllItems()
    }

    private func fail(_ why: String) {
        guard failure == nil else { return }
        failure = why
        if soundOn {
            mute()
            ModSounds.shared.stopped(.video(file))
        }
        stop()
    }

    private struct Unplayable: Error {
        let why: String
    }

    /// The shape of the video's picture, read from a copy of the asset of its own, off the main actor: a file
    /// AVFoundation cannot read, or one with no video track, is the reason it will not play.
    private nonisolated static func measure(_ url: URL) async -> Result<CGFloat, Unplayable> {
        let asset = AVURLAsset(url: url)
        do {
            guard let track = try await asset.loadTracks(withMediaType: .video).first else {
                return .failure(Unplayable(why: "it has no video track"))
            }
            let (size, transform) = try await track.load(.naturalSize, .preferredTransform)
            let shown = size.applying(transform)
            guard abs(shown.height) > 0, abs(shown.width) > 0 else { return .failure(Unplayable(why: "its picture has no size")) }
            return .success(abs(shown.width) / abs(shown.height))
        } catch {
            return .failure(Unplayable(why: error.localizedDescription))
        }
    }
}

/// The players of the videos on screen, one per file. A view takes one when it shows and gives it back when it
/// goes; the player stops a few seconds after the last view gave it back, so a view that is made again (a
/// redraw that moved the element, a pane that was rebuilt) takes the same player and the video does not jump
/// back to its start.
@MainActor
final class ModVideoPlayers {
    static let shared = ModVideoPlayers()
    static let rowHeight: CGFloat = 16
    /// How long a player no view holds keeps playing before it stops.
    static let grace: Duration = .seconds(3)

    private var playing: [ModMediaFile: ModVideoPlayback] = [:]

    func acquire(_ file: ModMediaFile) -> ModVideoPlayback {
        let playback = playing[file] ?? ModVideoPlayback(file: file)
        playing[file] = playback
        playback.users += 1
        playback.ending?.cancel()
        playback.ending = nil
        return playback
    }

    /// Mutes the video of `file`, if it is on screen: another sound started.
    func mute(_ file: ModMediaFile) {
        playing[file]?.mute()
    }

    func release(_ playback: ModVideoPlayback) {
        playback.users -= 1
        guard playback.users <= 0 else { return }
        playback.ending?.cancel()
        playback.ending = Task { [weak self] in
            try? await Task.sleep(for: Self.grace)
            guard !Task.isCancelled, playback.users <= 0 else { return }
            playback.stop()
            if self?.playing[playback.file] === playback { self?.playing[playback.file] = nil }
        }
    }
}

/// An `AVPlayerLayer` as a view: the picture, fitted inside the frame, on the panel's own background.
private struct ModPlayerLayer: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> PlayerLayerView {
        let view = PlayerLayerView()
        view.playerLayer.player = player
        return view
    }

    func updateNSView(_ view: PlayerLayerView, context: Context) {
        if view.playerLayer.player !== player { view.playerLayer.player = player }
    }

    final class PlayerLayerView: NSView {
        let playerLayer = AVPlayerLayer()

        override init(frame: NSRect) {
            super.init(frame: frame)
            playerLayer.videoGravity = .resizeAspect
            layer = playerLayer
            wantsLayer = true
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("not from a nib") }
    }
}
