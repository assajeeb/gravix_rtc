// Copyright (c) 2024-2026 Gravity Compile. MIT License; see LICENSE.

#if os(iOS)
import AVFoundation
import Foundation
import gxns
import WebRTC

/// Room music mixed AFTER noise suppression and the voice effect (gravix_rtc
/// 0.12.0, the default; `postMix: false` keeps the 0.11 input-mixer path).
///
/// The 0.11 path played the music into WebRTC's input mixer, before the APM,
/// so the voice effect had to be bypassed while a song played (a reverb or a
/// pitch change would have hit the song too) and mic volume / ducking could
/// not be done. Here, as on Android's POST route:
///
///  - a feeder (`queue`) decodes the file with AVAudioFile + AVAudioConverter
///    to mono float at the capture rate and fills the `gx_music_post` ring;
///  - `process` (WebRTC capture thread, from GxNoiseProcessor after GxVoiceFx)
///    adds the music to the processed voice: mic gain, ducking, a delay line
///    of the NS + effect latency so voice and music stay aligned, fades;
///  - the host's monitor is an AVAudioSourceNode on the playout destination
///    reading the same ring (one decoder, no drift), not ducked;
///  - position = frames the capture thread consumed (what listeners hear),
///    with the consume time for `positionAgeUs`.
@available(iOS 13.0, *)
final class GxMusicPost {
    static let shared = GxMusicPost()

    /// The C core (2 s at 48 kHz; delays up to 8192 frames).
    let core: OpaquePointer = gxmp_new(96000, 8192)!
    /// The capture rate the last `process` call saw (0 = none yet).
    private let captureRate: OpaquePointer = gxns_flag_new(0)!
    private let queue = DispatchQueue(label: "gravix.music.post", qos: .userInitiated)

    // ---- session (queue only) ----
    private var file: AVAudioFile?
    private var converter: AVAudioConverter?
    private var outFormat: AVAudioFormat?
    private var inBuffer: AVAudioPCMBuffer?
    private var outBuffer: AVAudioPCMBuffer?
    private var convRate = 0
    /// File frame at the last flush; position = base + consumed (file rate).
    private var baseFrame: AVAudioFramePosition = 0
    private var loop = false
    private var paused = false
    private var eofSet = false
    private var completedFired = false
    private var timer: DispatchSourceTimer?
    private var ticks = 0
    private var generation = 0
    private(set) var monitorWanted = false

    /// Main-thread callbacks set by GravixMusicMixer.
    var onCompleted: (() -> Void)?
    var onMonitorRateChanged: ((Int) -> Void)?
    private var monitorRateAsked = 0

    private static let outChunk: AVAudioFrameCount = 1024
    private static let int16Scale: Float = 32768

    private init() {}

    // MARK: - Capture thread

    /// WebRTC capture post-processing, after the voice effect. Never
    /// allocates or locks (gxmp_process is lock-free).
    func process(_ audioBuffer: RTCAudioBuffer) {
        let frames = audioBuffer.frames
        let channels = audioBuffer.channels
        guard frames > 0, channels > 0 else { return }
        let rate = Int32(frames * 100)
        if gxns_flag_get(captureRate) != rate { gxns_flag_set(captureRate, rate) }
        guard gxmp_active(core) != 0 else { return } // no session: the voice passes untouched
        let ch0 = audioBuffer.rawBuffer(forChannel: 0)
        gxmp_process(core, ch0, Int32(frames), rate)
        if channels > 1 { for c in 1 ..< channels { audioBuffer.rawBuffer(forChannel: c).update(from: ch0, count: frames) } }
    }

    // MARK: - Control (any thread)

    var isActive: Bool { queue.sync { file != nil } }
    var rate: Int { Int(gxns_flag_get(captureRate)) }

    /// Opens [url] and starts mixing. Throws when the file is unreadable.
    func start(url: URL, musicGain: Float, micGain: Float, ducking: Bool, duckLevel: Float, monitor: Bool, loop: Bool) throws -> Int {
        let f = try AVAudioFile(forReading: url)
        guard f.processingFormat.sampleRate > 0, f.processingFormat.channelCount > 0, f.length > 0 else {
            throw NSError(domain: "GxMusicPost", code: 1, userInfo: [NSLocalizedDescriptionKey: "unsupported or empty audio file"])
        }
        return queue.sync {
            stopLocked(fade: false)
            generation += 1
            file = f
            self.loop = loop
            paused = false
            eofSet = false
            completedFired = false
            baseFrame = 0
            convRate = 0
            converter = nil
            monitorWanted = monitor
            gxmp_set_music_gain(core, musicGain)
            gxmp_set_mic_gain(core, micGain)
            gxmp_set_ducking(core, ducking ? 1 : 0, duckLevel)
            gxmp_flush(core)
            gxmp_set_running(core, 1)
            gxmp_set_active(core, 1)
            refreshDelayLocked()
            startTimerLocked()
            fillLocked()
            GxLog.i("[GravixMusic] step=post_start rate=\(rate) loop=\(loop) monitor=\(monitor) file=\(Int(f.processingFormat.sampleRate))Hz/\(f.processingFormat.channelCount)ch")
            return Int(Double(f.length) / f.processingFormat.sampleRate * 1000)
        }
    }

    func stop() { queue.sync { stopLocked(fade: true) } }

    func pause() {
        queue.sync {
            guard file != nil, !paused else { return }
            paused = true
            gxmp_set_running(core, 0)
        }
    }

    func resume() {
        queue.sync {
            guard file != nil, paused else { return }
            paused = false
            gxmp_set_running(core, 1)
        }
    }

    func setLoop(_ on: Bool) { queue.sync { loop = on } }
    func setMusicGain(_ g: Float) { gxmp_set_music_gain(core, g) }
    func setMicGain(_ g: Float) { gxmp_set_mic_gain(core, g) }
    func setDucking(_ on: Bool, level: Float) { gxmp_set_ducking(core, on ? 1 : 0, level) }

    func seek(toMs ms: Int) {
        queue.sync {
            guard let file else { return }
            let target = min(AVAudioFramePosition(Double(max(ms, 0)) / 1000 * file.processingFormat.sampleRate),
                             max(file.length - 1, 0))
            reseekLocked(to: target)
        }
    }

    func state() -> [String: Any] {
        queue.sync {
            let r = rate
            guard let file else {
                return ["active": false, "paused": false, "positionMs": 0, "durationMs": -1,
                        "captureReady": r > 0, "captureLive": r > 0, "installed": true, "mixRoute": "post"]
            }
            let fileRate = file.processingFormat.sampleRate
            return [
                "active": true,
                "paused": paused,
                "positionMs": Int(Double(positionFramesLocked()) / fileRate * 1000),
                "positionAgeUs": positionAgeUsLocked(),
                "durationMs": Int(Double(file.length) / fileRate * 1000),
                "captureReady": r > 0,
                "captureLive": r > 0,
                "installed": true,
                "mixRoute": "post",
                "delayFrames": Int(lastDelay),
                "duck": Double(gxmp_duck(core)),
                "voiceRms": Double(gxmp_last_voice_rms(core)),
            ]
        }
    }

    // MARK: - Monitor (output render thread)

    /// The host's monitor node: mono float at the capture rate, reading the ring.
    func makeMonitorNode(rate: Int) -> AVAudioSourceNode? {
        guard rate > 0,
              let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(rate), channels: 1, interleaved: false)
        else { return nil }
        let core = self.core
        let scale = 1 / Self.int16Scale
        return AVAudioSourceNode(format: format) { _, _, frameCount, audioBufferList -> OSStatus in
            let list = UnsafeMutableAudioBufferListPointer(audioBufferList)
            guard let first = list.first, let data = first.mData?.assumingMemoryBound(to: Float.self) else { return noErr }
            let n = Int(frameCount)
            gxmp_monitor_read(core, data, Int32(n))
            for i in 0 ..< n { data[i] *= scale }
            if list.count > 1 {
                for b in 1 ..< list.count {
                    if let d = list[b].mData?.assumingMemoryBound(to: Float.self) { d.update(from: data, count: n) }
                }
            }
            return noErr
        }
    }

    // MARK: - Feeder (queue)

    private var lastDelay: Int32 = 0

    private func startTimerLocked() {
        timer?.cancel()
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + .milliseconds(20), repeating: .milliseconds(20))
        let gen = generation
        t.setEventHandler { [weak self] in
            guard let self, self.generation == gen else { return }
            self.tickLocked()
        }
        timer = t
        t.resume()
    }

    private func tickLocked() {
        guard file != nil else { return }
        ticks += 1
        if ticks % 25 == 0 { refreshDelayLocked() } // every 500 ms, as Android
        let r = rate
        if monitorWanted, r > 0, r != monitorRateAsked {
            monitorRateAsked = r
            let cb = onMonitorRateChanged
            DispatchQueue.main.async { cb?(r) }
        }
        if gxmp_drained(core) != 0, !completedFired {
            completedFired = true
            GxLog.i("[GravixMusic] step=post_completed")
            stopLocked(fade: false)
            let cb = onCompleted
            DispatchQueue.main.async { cb?() }
            return
        }
        fillLocked()
    }

    /// Converter at the capture rate; a rate change mid-song (Bluetooth HFP,
    /// a route change) re-seeks to the current position at the new rate.
    private func ensureConverterLocked(rate r: Int) -> Bool {
        guard let file, r > 0 else { return false }
        if converter != nil, convRate == r { return true }
        let wasRunning = convRate != 0
        guard let out = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(r), channels: 1, interleaved: false),
              let conv = AVAudioConverter(from: file.processingFormat, to: out),
              let inBuf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 4096),
              let outBuf = AVAudioPCMBuffer(pcmFormat: out, frameCapacity: Self.outChunk)
        else { return false }
        conv.downmix = true
        let resumeAt = wasRunning ? positionFramesLocked() : baseFrame
        converter = conv
        outFormat = out
        inBuffer = inBuf
        outBuffer = outBuf
        convRate = r
        if wasRunning {
            GxLog.i("[GravixMusic] step=post_rate_change rate=\(r)")
            reseekLocked(to: resumeAt)
        } else {
            file.framePosition = baseFrame
        }
        return true
    }

    private func fillLocked() {
        guard let file, !eofSet else { return }
        let r = rate
        guard ensureConverterLocked(rate: r), let converter, let inBuffer, let outBuffer else { return }
        var guardIterations = 0
        while gxmp_space(core) >= Int32(Self.outChunk), guardIterations < 64 {
            guardIterations += 1
            outBuffer.frameLength = 0
            var hitEnd = false
            var error: NSError?
            let status = converter.convert(to: outBuffer, error: &error) { [weak self] _, outStatus in
                guard let self else { outStatus.pointee = .endOfStream; return nil }
                if file.framePosition >= file.length {
                    if self.loop {
                        file.framePosition = 0
                    } else {
                        hitEnd = true
                        outStatus.pointee = .endOfStream
                        return nil
                    }
                }
                inBuffer.frameLength = 0
                do { try file.read(into: inBuffer, frameCount: inBuffer.frameCapacity) } catch {
                    hitEnd = true
                    outStatus.pointee = .endOfStream
                    return nil
                }
                if inBuffer.frameLength == 0 { hitEnd = true; outStatus.pointee = .endOfStream; return nil }
                outStatus.pointee = .haveData
                return inBuffer
            }
            if status == .error {
                GxLog.e("[GravixMusic] step=post_decode_error \(error?.localizedDescription ?? "")")
                hitEnd = true
            }
            let n = Int(outBuffer.frameLength)
            if n > 0, let p = outBuffer.floatChannelData?[0] {
                for i in 0 ..< n { p[i] *= Self.int16Scale }
                _ = gxmp_write(core, p, Int32(n))
            }
            if hitEnd || status == .endOfStream {
                gxmp_set_eof(core, 1)
                eofSet = true
                return
            }
        }
    }

    private func reseekLocked(to frame: AVAudioFramePosition) {
        guard let file else { return }
        file.framePosition = frame
        converter?.reset()
        baseFrame = frame
        eofSet = false
        completedFired = false
        gxmp_flush(core)
        fillLocked()
    }

    private func positionFramesLocked() -> AVAudioFramePosition {
        guard let file else { return 0 }
        let r = rate
        let consumed = gxmp_consumed(core)
        var pos = baseFrame
        if r > 0, consumed > 0 {
            pos += AVAudioFramePosition(Double(consumed) * file.processingFormat.sampleRate / Double(r))
        }
        // the decoder's delay line: what went out is `lastDelay` frames behind
        if r > 0, lastDelay > 0 {
            pos -= AVAudioFramePosition(Double(lastDelay) * file.processingFormat.sampleRate / Double(r))
            if pos < baseFrame { pos = baseFrame }
        }
        if file.length > 0 { pos = loop ? pos % file.length : min(pos, file.length) }
        return pos
    }

    private func positionAgeUsLocked() -> Int {
        if paused { return 0 }
        let last = gxmp_last_consume_ns(core)
        guard last > 0 else { return 0 }
        let now = gxmp_now_ns()
        guard now > last else { return 0 }
        return min(1_000_000, Int((now - last) / 1000))
    }

    /// The voice's NS + effect delay at the capture rate (status readbacks;
    /// never on the audio thread).
    private func refreshDelayLocked() {
        let r = rate
        guard r > 0 else { return }
        var frames = GxVoiceFx.shared.latencyMs() * r / 1000
        frames += GxNoiseProcessor.shared.latencySamples(atRate: r)
        let d = Int32(min(max(frames, 0), 8192))
        if d != lastDelay {
            lastDelay = d
            gxmp_set_delay(core, d)
            GxLog.i("[GravixMusic] step=post_delay frames=\(d) rate=\(r)")
        }
    }

    private func stopLocked(fade: Bool) {
        timer?.cancel()
        timer = nil
        guard file != nil else { return }
        file = nil
        converter = nil
        inBuffer = nil
        outBuffer = nil
        convRate = 0
        monitorWanted = false
        monitorRateAsked = 0
        generation += 1
        if fade {
            // 20 ms fade-out, then off (a new start in between wins)
            gxmp_set_running(core, 0)
            let gen = generation
            queue.asyncAfter(deadline: .now() + .milliseconds(60)) { [weak self] in
                guard let self, self.generation == gen, self.file == nil else { return }
                gxmp_set_active(self.core, 0)
                gxmp_flush(self.core)
            }
        } else {
            gxmp_set_active(core, 0)
            gxmp_flush(core)
        }
    }
}
#endif
