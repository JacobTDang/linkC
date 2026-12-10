import AVFoundation
import LinkCKit
import SwiftUI

/// A mod's `Audio`: one line, `[▶] title  0:12/1:40  ████░░░░░░`. It plays only when clicked; a click on the
/// bar seeks there. One audio element plays at a time across linkC: starting one pauses the one before.
///
/// A redraw keeps the place: the player belongs to the file (`ModMediaFile`, its path and the version of it),
/// not to the view. A file that is rewritten is a new file, and starts from the beginning.
struct ModAudio: View {
    let path: String
    let title: String?
    let source: ModMediaSource

    @State private var playback: ModAudioPlayback?

    private var name: String { title ?? (path as NSString).lastPathComponent }
    private static let barCells = 16

    private var file: ModMediaFile? {
        if case .file(let file) = source { return file }
        return nil
    }

    var body: some View {
        Group {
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
                        line(playback)
                    }
                } else {
                    Text("loading " + name).foregroundStyle(Theme.textTertiary)
                }
            }
        }
        .font(Theme.mono())
        .lineLimit(1)
        .frame(maxWidth: .infinity, alignment: .leading)
        // Held while the view shows: the task ends when it goes, or when the file changes.
        .task(id: file) {
            guard let file else {
                playback = nil
                return
            }
            let held = ModAudioPlayers.shared.acquire(file)
            playback = held
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3600))
            }
            ModAudioPlayers.shared.release(held)
        }
    }

    private func line(_ playback: ModAudioPlayback) -> some View {
        HStack(spacing: Theme.cellWidth) {
            TUITextButton(label: playback.playing ? "[❚❚]" : "[▶]", tone: Theme.ui,
                          help: playback.playing ? "Pause \(name)" : "Play \(name)") { playback.toggle() }
                .fixedSize()
            Text(name).foregroundStyle(Theme.textSecondary).truncationMode(.middle)
                .layoutPriority(-1)
            Text(ModAudioClock.text(elapsed: playback.elapsed, length: playback.length))
                .foregroundStyle(Theme.textTertiary).monospacedDigit().fixedSize()
            TUIMeter(percent: ModAudioClock.percent(elapsed: playback.elapsed, length: playback.length), cells: Self.barCells)
                .overlay {
                    GeometryReader { geometry in
                        Color.clear.contentShape(Rectangle())
                            .gesture(SpatialTapGesture().onEnded { tap in
                                if let time = ModAudioClock.seek(x: tap.location.x, width: geometry.size.width, length: playback.length) {
                                    playback.seek(to: time)
                                }
                            })
                    }
                }
                .help("Click to seek")
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(name)
        .accessibilityAddTraits(.startsMediaSession)
    }

    private func problemLine(_ text: String) -> some View {
        Text("× " + text).foregroundStyle(Theme.error).truncationMode(.middle)
    }
}

/// One audio file, loaded and paused until clicked. Kept by `ModAudioPlayers` while a view shows it.
@MainActor @Observable
final class ModAudioPlayback {
    let file: ModMediaFile
    @ObservationIgnored let player: AVPlayer
    private(set) var playing = false
    /// Seconds heard, kept current while it plays.
    private(set) var elapsed: Double = 0
    /// Seconds long, once the file has been read.
    private(set) var length: Double?
    /// Why AVFoundation will not play it.
    private(set) var failure: String?

    @ObservationIgnored fileprivate var users = 0
    @ObservationIgnored fileprivate var ending: Task<Void, Never>?
    @ObservationIgnored private var ticker: Any?
    @ObservationIgnored private var watch: NSKeyValueObservation?
    @ObservationIgnored private var ended: NSObjectProtocol?

    init(file: ModMediaFile, from start: Double) {
        self.file = file
        let url = URL(fileURLWithPath: file.path)
        let item = AVPlayerItem(url: url)
        player = AVPlayer(playerItem: item)
        player.actionAtItemEnd = .pause
        player.preventsDisplaySleepDuringVideoPlayback = false
        elapsed = start
        if start > 0 { player.seek(to: CMTime(seconds: start, preferredTimescale: 600)) }
        ticker = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 4), queue: .main) { [weak self] time in
            MainActor.assumeIsolated { self?.elapsed = time.seconds }
        }
        watch = item.observe(\.status, options: [.new]) { [weak self] item, _ in
            guard item.status == .failed else { return }
            let why = item.error?.localizedDescription ?? "AVFoundation could not open it"
            Task { @MainActor in self?.fail(why) }
        }
        ended = NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main) {
            [weak self] _ in
            MainActor.assumeIsolated { self?.finish() }
        }
        Task { [weak self] in
            let measured = await Self.measure(url)
            guard let self else { return }
            switch measured {
            case .success(let length): self.length = length
            case .failure(let failure): self.fail(failure.why)
            }
        }
    }

    func toggle() {
        playing ? pause() : play()
    }

    func play() {
        guard failure == nil, !playing else { return }
        ModAudioPlayers.shared.started(self)
        if let length, elapsed >= length - 0.05 { seek(to: 0) }
        playing = true
        player.play()
    }

    func pause() {
        guard playing else { return }
        playing = false
        player.pause()
        ModAudioPlayers.shared.stopped(self)
    }

    func seek(to seconds: Double) {
        elapsed = seconds
        player.seek(to: CMTime(seconds: seconds, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    private func finish() {
        pause()
        if let length { elapsed = length }
    }

    fileprivate func stop() {
        pause()
        if let ticker { player.removeTimeObserver(ticker) }
        ticker = nil
        watch?.invalidate()
        watch = nil
        if let ended { NotificationCenter.default.removeObserver(ended) }
        ended = nil
        player.replaceCurrentItem(with: nil)
    }

    private func fail(_ why: String) {
        guard failure == nil else { return }
        failure = why
        stop()
    }

    private struct Unplayable: Error {
        let why: String
    }

    /// The length of the sound, read from a copy of the asset of its own, off the main actor: a file
    /// AVFoundation cannot read, or one with no audio track, is the reason it will not play.
    private nonisolated static func measure(_ url: URL) async -> Result<Double, Unplayable> {
        let asset = AVURLAsset(url: url)
        do {
            guard try await !asset.loadTracks(withMediaType: .audio).isEmpty else {
                return .failure(Unplayable(why: "it has no audio track"))
            }
            let seconds = try await asset.load(.duration).seconds
            guard seconds.isFinite, seconds > 0 else { return .failure(Unplayable(why: "it has no length")) }
            return .success(seconds)
        } catch {
            return .failure(Unplayable(why: error.localizedDescription))
        }
    }
}

/// The audio players on screen, one per file, and the one rule they share: one plays at a time. A view takes a
/// player when it shows and gives it back when it goes; the player is let go a few seconds after the last view
/// gave it back (a redraw that rebuilt the view takes the same one), and where it was is remembered, so the file
/// shown again starts from there.
@MainActor
final class ModAudioPlayers {
    static let shared = ModAudioPlayers()
    /// How long a player no view holds is kept before it stops.
    static let grace: Duration = .seconds(3)
    /// How many let-go files' places are remembered.
    static let remembered = 64

    private var players: [ModMediaFile: ModAudioPlayback] = [:]
    private var places: [ModMediaFile: Double] = [:]
    private var solo = ModAudioSolo<ModMediaFile>()

    func acquire(_ file: ModMediaFile) -> ModAudioPlayback {
        let playback = players[file] ?? ModAudioPlayback(file: file, from: places[file] ?? 0)
        players[file] = playback
        playback.users += 1
        playback.ending?.cancel()
        playback.ending = nil
        return playback
    }

    func release(_ playback: ModAudioPlayback) {
        playback.users -= 1
        guard playback.users <= 0 else { return }
        playback.ending?.cancel()
        playback.ending = Task { [weak self] in
            try? await Task.sleep(for: Self.grace)
            guard let self, !Task.isCancelled, playback.users <= 0 else { return }
            self.letGo(playback)
        }
    }

    fileprivate func started(_ playback: ModAudioPlayback) {
        for other in solo.start(playback.file) { players[other]?.pause() }
    }

    fileprivate func stopped(_ playback: ModAudioPlayback) {
        solo.stopped(playback.file)
    }

    private func letGo(_ playback: ModAudioPlayback) {
        if playback.failure == nil {
            if places.count >= Self.remembered, let any = places.keys.first { places[any] = nil }
            places[playback.file] = playback.elapsed
        }
        playback.stop()
        if players[playback.file] === playback { players[playback.file] = nil }
    }
}
