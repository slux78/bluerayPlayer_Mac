import Foundation
import AVFoundation

/// Native macOS audio output powered by AVAudioEngine + AVAudioPlayerNode + AVAudioUnitTimePitch.
///
/// Key design details:
/// 1. **PCM Chunk Coalescing (`targetChunkFrames = 2048`, ~42.7ms)**:
///    Blu-ray Dolby TrueHD decodes into tiny 40-sample (0.83ms) frames (~1,200 frames/sec).
///    Scheduling 1,200 tiny AVAudioPCMBuffer objects/sec into AVAudioPlayerNode + AVAudioUnitTimePitch
///    causes severe stuttering and slow-motion playback. Coalescing into 2,048-sample (~42.7ms) buffers
///    reduces CoreAudio scheduling calls by 50x and delivers rock-solid, glitch-free lossless audio.
/// 2. **Lock Separation**:
///    `stateLock` ONLY protects lightweight scalar/staging state and is NEVER held across AVFAudio calls,
///    preventing synchronous completion-handler deadlocks on `stop()`/`flush()`.
public final class AudioOutputEngine: @unchecked Sendable {
    private let engine = AVAudioEngine()
    private let playerNode = AVAudioPlayerNode()
    private let timePitch = AVAudioUnitTimePitch()
    private let format: AVAudioFormat

    private let targetChunkFrames: Int = 2048 // 42.67ms @ 48kHz (~23.4 buffers/sec)

    // Protects ONLY lightweight scalar/staging state (never held across AVFAudio calls!)
    private let stateLock = NSLock()
    // Serializes AVAudioEngine / AVAudioPlayerNode lifecycle calls (never acquired inside completion handlers!)
    private let nodeLock = NSLock()

    private var baseMediaPTS: TimeInterval = 0.0
    private var hasScheduledFirstBuffer = false
    private var queuedSampleFrames: Int64 = 0
    private var flushGeneration: UInt64 = 0
    private var isPausedByUser = false
    private var isPlaybackRequested = false

    // Speaker-locked media clock anchored directly by CoreAudio `.dataPlayedBack` callbacks.
    // Immune to AVAudioPlayerNode.sampleTime drift during optical drive spin-up, seeks, or underruns!
    private var anchorMediaPTS: TimeInterval = 0.0
    private var anchorHostTime: CFAbsoluteTime = 0.0
    private var hasClockAnchor: Bool = false
    private var pausedMediaPTS: TimeInterval = 0.0
    private var currentPlaybackRate: Double = 1.0

    // Coalescing staging buffers for small frames (e.g. 40-sample Dolby TrueHD frames)
    private var stagingLeft: [Float] = []
    private var stagingRight: [Float] = []
    private var stagingFirstPTS: TimeInterval?

    public var volume: Float {
        get { playerNode.volume }
        set { playerNode.volume = max(0.0, min(1.0, newValue)) }
    }

    public var playbackRate: Float {
        get { timePitch.rate }
        set {
            let clamped = max(0.5, min(2.0, newValue))
            timePitch.rate = clamped
            timePitch.bypass = abs(clamped - 1.0) < 0.001
            stateLock.lock()
            currentPlaybackRate = Double(clamped)
            stateLock.unlock()
        }
    }

    public init(sampleRate: Double = 48000, channels: AVAudioChannelCount = 2) {
        self.format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: channels,
            interleaved: false
        )!

        stagingLeft.reserveCapacity(targetChunkFrames * 2)
        stagingRight.reserveCapacity(targetChunkFrames * 2)

        timePitch.bypass = true
        engine.attach(playerNode)
        engine.attach(timePitch)
        engine.connect(playerNode, to: timePitch, format: format)
        engine.connect(timePitch, to: engine.mainMixerNode, format: format)
    }

    deinit {
        stop()
    }

    public func startIfNeeded() {
        stateLock.lock()
        isPausedByUser = false
        isPlaybackRequested = true
        let hasBuffered = hasScheduledFirstBuffer
        stateLock.unlock()

        nodeLock.lock()
        if !engine.isRunning {
            try? engine.start()
        }
        // Only start playerNode once a buffer is actually scheduled so sampleTime never
        // runs ahead during optical drive spin-up or seek latency!
        if hasBuffered && !playerNode.isPlaying {
            playerNode.play()
        }
        nodeLock.unlock()
    }

    public func ensureRunningIfUnpaused() {
        stateLock.lock()
        let shouldPlay = !isPausedByUser && isPlaybackRequested && hasScheduledFirstBuffer
        stateLock.unlock()
        guard shouldPlay else { return }

        nodeLock.lock()
        if !engine.isRunning {
            try? engine.start()
        }
        if !playerNode.isPlaying {
            playerNode.play()
        }
        nodeLock.unlock()
    }

    public func pause() {
        let nowPTS = currentMediaTime()
        stateLock.lock()
        isPausedByUser = true
        if let nowPTS {
            pausedMediaPTS = nowPTS
            anchorMediaPTS = nowPTS
        }
        stateLock.unlock()

        nodeLock.lock()
        if playerNode.isPlaying {
            playerNode.pause()
        }
        nodeLock.unlock()
    }

    public func resume() {
        stateLock.lock()
        isPausedByUser = false
        isPlaybackRequested = true
        let hasBuffered = hasScheduledFirstBuffer
        if hasClockAnchor {
            anchorMediaPTS = pausedMediaPTS
            anchorHostTime = CFAbsoluteTimeGetCurrent()
        }
        stateLock.unlock()

        nodeLock.lock()
        if !engine.isRunning {
            try? engine.start()
        }
        if hasBuffered && !playerNode.isPlaying {
            playerNode.play()
        }
        nodeLock.unlock()
    }

    public func flush(newBasePTS: TimeInterval = 0.0) {
        stateLock.lock()
        flushGeneration &+= 1
        baseMediaPTS = newBasePTS
        hasScheduledFirstBuffer = false
        hasClockAnchor = false
        anchorMediaPTS = newBasePTS
        anchorHostTime = CFAbsoluteTimeGetCurrent()
        pausedMediaPTS = newBasePTS
        queuedSampleFrames = 0
        stagingLeft.removeAll(keepingCapacity: true)
        stagingRight.removeAll(keepingCapacity: true)
        stagingFirstPTS = nil
        stateLock.unlock()

        nodeLock.lock()
        playerNode.stop()
        playerNode.reset()
        // Do NOT call playerNode.play() here; enqueueInterleavedFloat will start playback
        // the instant the first real post-flush buffer is scheduled!
        nodeLock.unlock()
    }

    public func stop() {
        stateLock.lock()
        flushGeneration &+= 1
        isPausedByUser = true
        isPlaybackRequested = false
        hasScheduledFirstBuffer = false
        hasClockAnchor = false
        queuedSampleFrames = 0
        stagingLeft.removeAll(keepingCapacity: true)
        stagingRight.removeAll(keepingCapacity: true)
        stagingFirstPTS = nil
        stateLock.unlock()

        nodeLock.lock()
        playerNode.stop()
        if engine.isRunning {
            engine.stop()
        }
        nodeLock.unlock()
    }

    /// Exact duration of audio currently buffered in the player node + staging buffer (in seconds).
    public var queuedDurationSeconds: TimeInterval {
        stateLock.lock()
        let frames = queuedSampleFrames + Int64(stagingLeft.count)
        stateLock.unlock()
        return Double(max(0, frames)) / format.sampleRate
    }

    /// Enqueues interleaved float32 PCM samples from FFmpeg, coalescing tiny frames (e.g. TrueHD 40-sample frames)
    /// into smooth 2,048-sample (~42.7ms) AVAudioPCMBuffer chunks.
    public func enqueueInterleavedFloat(
        samples: [Float],
        frameCount: Int,
        channels: Int,
        pts: TimeInterval
    ) {
        guard frameCount > 0, channels == 2, samples.count >= frameCount * 2 else { return }

        var readyChunks: [(left: [Float], right: [Float], pts: TimeInterval, gen: UInt64, paused: Bool)] = []

        stateLock.lock()
        if stagingFirstPTS == nil {
            stagingFirstPTS = pts
        }
        samples.withUnsafeBufferPointer { src in
            guard let base = src.baseAddress else { return }
            for i in 0..<frameCount {
                stagingLeft.append(base[i * 2])
                stagingRight.append(base[i * 2 + 1])
            }
        }

        while stagingLeft.count >= targetChunkFrames {
            let chunkL = Array(stagingLeft.prefix(targetChunkFrames))
            let chunkR = Array(stagingRight.prefix(targetChunkFrames))
            stagingLeft.removeFirst(targetChunkFrames)
            stagingRight.removeFirst(targetChunkFrames)

            let chunkPTS = stagingFirstPTS ?? pts
            stagingFirstPTS = stagingLeft.isEmpty ? nil : (chunkPTS + Double(targetChunkFrames) / format.sampleRate)

            let wasIdle = !hasScheduledFirstBuffer || queuedSampleFrames == 0
            if !hasScheduledFirstBuffer {
                baseMediaPTS = chunkPTS
                hasScheduledFirstBuffer = true
            }
            if wasIdle {
                anchorMediaPTS = chunkPTS
                anchorHostTime = CFAbsoluteTimeGetCurrent()
                pausedMediaPTS = chunkPTS
                hasClockAnchor = true
            }
            queuedSampleFrames += Int64(targetChunkFrames)
            readyChunks.append((chunkL, chunkR, chunkPTS, flushGeneration, isPausedByUser))
        }
        stateLock.unlock()

        guard !readyChunks.isEmpty else { return }

        let chunkDuration = Double(targetChunkFrames) / format.sampleRate

        for chunk in readyChunks {
            let count = chunk.left.count
            guard let pcmBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)) else {
                continue
            }
            pcmBuffer.frameLength = AVAudioFrameCount(count)
            guard let dstL = pcmBuffer.floatChannelData?[0],
                  let dstR = pcmBuffer.floatChannelData?[1] else { continue }

            chunk.left.withUnsafeBufferPointer { src in
                if let ptr = src.baseAddress { dstL.update(from: ptr, count: count) }
            }
            chunk.right.withUnsafeBufferPointer { src in
                if let ptr = src.baseAddress { dstR.update(from: ptr, count: count) }
            }

            let count64 = Int64(count)
            let gen = chunk.gen
            let chunkEndPTS = chunk.pts + chunkDuration

            nodeLock.lock()
            playerNode.scheduleBuffer(pcmBuffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
                guard let self else { return }
                let now = CFAbsoluteTimeGetCurrent()
                self.stateLock.lock()
                if self.flushGeneration == gen {
                    self.queuedSampleFrames = max(0, self.queuedSampleFrames - count64)
                    self.anchorMediaPTS = chunkEndPTS
                    self.anchorHostTime = now
                    self.hasClockAnchor = true
                }
                self.stateLock.unlock()
            }
            if !chunk.paused {
                if !engine.isRunning { try? engine.start() }
                if !playerNode.isPlaying { playerNode.play() }
            }
            nodeLock.unlock()
        }
    }

    /// Current playback timestamp in media seconds locked directly to played audio buffers.
    /// Re-anchored every ~42.7ms by CoreAudio `.dataPlayedBack` so optical drive spin-up,
    /// seeks, audio stream switches, and transient underruns NEVER cause clock drift!
    public func currentMediaTime() -> TimeInterval? {
        stateLock.lock()
        let anchored = hasClockAnchor
        let paused = isPausedByUser
        let basePTS = anchorMediaPTS
        let baseHost = anchorHostTime
        let pausedPTS = pausedMediaPTS
        let queued = queuedSampleFrames
        let rate = currentPlaybackRate
        stateLock.unlock()

        guard anchored else { return nil }
        if paused {
            return max(0.0, pausedPTS)
        }
        guard queued > 0 else {
            return max(0.0, basePTS)
        }
        // Smooth sub-buffer interpolation between 42.7ms `.dataPlayedBack` callbacks,
        // capped at 80ms so a transient stall never runs the clock ahead of real audio!
        let elapsed = max(0.0, CFAbsoluteTimeGetCurrent() - baseHost) * rate
        let clampedElapsed = min(elapsed, 0.08)
        return max(0.0, basePTS + clampedElapsed)
    }
}
