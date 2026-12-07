import Foundation

/// The waveform dictation draws in the hint bar: a microphone level as one of eight block characters, and the
/// last `width` of them scrolling left with the newest on the right.
public struct LevelMeter: Equatable, Sendable {
    /// The eight heights, lowest first. Silence draws the first.
    public static let glyphs: [Character] = ["▁", "▂", "▃", "▄", "▅", "▆", "▇", "█"]
    /// Columns drawn.
    public static let width = 20
    /// Seconds between two columns: about 16 a second, whatever size of audio buffer the microphone delivers.
    public static let interval: TimeInterval = 1.0 / 16

    /// The level (dBFS) drawn as the lowest bar and as the highest. Room noise sits below the floor and
    /// speech close to a laptop's microphone reaches the middle bars and above.
    static let floorDecibels: Float = -50
    static let ceilingDecibels: Float = -10

    /// The glyph for a buffer's root-mean-square level, 0 to 1 where 1 is full scale. Nothing, or a level that is
    /// not a number, is silence.
    public static func glyph(forRMS rms: Float) -> Character {
        guard !rms.isNaN, rms > 0 else { return glyphs[0] }
        let fraction = (20 * log10(rms) - floorDecibels) / (ceilingDecibels - floorDecibels)
        let top = Float(glyphs.count - 1)
        return glyphs[Int(min(max(fraction * Float(glyphs.count), 0), top).rounded(.down))]
    }

    /// The columns, oldest first.
    public private(set) var columns = [Character](repeating: glyphs[0], count: width)
    /// When the column last drawn was due; a new meter draws its first buffer at once.
    private var drawnAt = -TimeInterval.infinity
    /// The loudest buffer since then.
    private var peak: Float = 0

    public init() {}

    /// The columns as a string.
    public var text: String { String(columns) }

    /// Takes one buffer's level, heard at `time` (seconds, any steady clock). The loudest level of each
    /// `interval` becomes one column. Returns whether a column went in, so a caller redraws only then.
    @discardableResult
    public mutating func feed(rms: Float, at time: TimeInterval) -> Bool {
        if rms > peak { peak = rms }
        guard time - drawnAt >= Self.interval else { return false }
        columns.removeFirst()
        columns.append(Self.glyph(forRMS: peak))
        // Columns keep to the interval's beat, so buffers that do not divide it still make 16 a second; after a
        // gap longer than a beat the beat starts again here.
        drawnAt = time - drawnAt < 2 * Self.interval ? drawnAt + Self.interval : time
        peak = 0
        return true
    }

    /// Back to silence, for the next dictation.
    public mutating func reset() {
        self = LevelMeter()
    }
}

/// The pause after someone speaks. A recognizer's results only settle when its audio ends, so dictation cuts
/// the audio at each pause and the words so far are typed.
public struct PauseDetector: Equatable, Sendable {
    /// The level (RMS, about -40 dBFS) above which a buffer is speech rather than room noise.
    public static let speechRMS: Float = 0.01
    /// Seconds of quiet after speech that make a pause.
    public static let pause: TimeInterval = 1

    /// When the last speech was heard since the last pause, if any.
    private var lastSpeech: TimeInterval?

    public init() {}

    /// Takes one buffer's level, heard at `time`. Returns true once at the end of each pause, and not again
    /// until someone speaks.
    public mutating func feed(rms: Float, at time: TimeInterval) -> Bool {
        if rms >= Self.speechRMS {
            lastSpeech = time
            return false
        }
        guard let lastSpeech, time - lastSpeech >= Self.pause else { return false }
        self.lastSpeech = nil
        return true
    }

    /// Forgets who was speaking, for the next dictation.
    public mutating func reset() {
        lastSpeech = nil
    }
}
