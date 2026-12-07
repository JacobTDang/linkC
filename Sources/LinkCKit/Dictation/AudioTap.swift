import AVFoundation

/// A microphone tap that is safe to install from the main actor.
///
/// A tap's block runs on an audio thread. A closure formed inside a main-actor method is main-actor isolated, and
/// Swift 6 checks that on entry: the first buffer trips `_dispatch_assert_queue_fail` and kills the app, the
/// moment dictation starts. So the block is formed here, in a function that belongs to no actor, and marked
/// `@Sendable`; everything that needs the main actor goes through `onBuffer`. `AudioTapTests` drives this with
/// an offline engine, no microphone needed.
public enum AudioTap {
    /// Installs a tap on `bus` of `node`. Each buffer reaches `onBuffer` on the main actor.
    public static func install(on node: AVAudioNode, bus: AVAudioNodeBus = 0, bufferSize: AVAudioFrameCount = 1024,
                               format: AVAudioFormat?,
                               onBuffer: @escaping @MainActor (AVAudioPCMBuffer) -> Void) {
        node.installTap(onBus: bus, bufferSize: bufferSize, format: format) { @Sendable buffer, _ in
            let heard = HeardBuffer(buffer: buffer)
            DispatchQueue.main.async { MainActor.assumeIsolated { onBuffer(heard.buffer) } }
        }
    }

    /// A buffer on its way from the audio thread to the main actor.
    private struct HeardBuffer: @unchecked Sendable { let buffer: AVAudioPCMBuffer }
}
