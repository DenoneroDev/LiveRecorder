import Foundation
import AVFoundation

struct FinishedSegment {
    let recordId: String
    let audioURL: URL
    let start: Date
    let end: Date
    let frames: Int64
    let sampleRate: Int
    let levels: [UInt8]
}

enum RecorderError: LocalizedError {
    case noInput, permissionDenied
    var errorDescription: String? {
        switch self {
        case .noInput: return "Kein Mikrofon verfügbar."
        case .permissionDenied: return "Mikrofon-Berechtigung fehlt."
        }
    }
}

/// Dauerhafte, verlustfreie Aufnahme in 15-Minuten-Segmenten (ALAC, 48 kHz, mono).
final class RecorderService: NSObject {
    static let sampleRate = 48_000
    static let bitDepth = 16
    static let segmentSeconds = Int(ProcessInfo.processInfo.environment["LR_SEGMENT_SECONDS"] ?? "") ?? 900

    enum State: Equatable { case idle, recording, interrupted }

    private(set) var state: State = .idle {
        didSet { if state != oldValue { let s = state; emit { $0.onState?(s) } } }
    }
    var onState: ((State) -> Void)?
    var onLevel: ((Float) -> Void)?
    var onSegment: ((FinishedSegment) -> Void)?
    var onSegmentStarted: ((Date) -> Void)?
    var onEvent: ((String, String?, Date) -> Void)?
    var onNeedsAttention: ((String) -> Void)?

    private let engine = AVAudioEngine()
    private let lock = NSLock()
    private let outQueue = DispatchQueue(label: "dev.denonero.liverecorder.recorder.out")
    private var converter: AVAudioConverter?
    private let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(RecorderService.sampleRate), channels: 1, interleaved: false)!

    // Zustand des aktuellen Segments (nur unter `lock`)
    private var file: AVAudioFile?
    private var currentID = ""
    private var currentURL: URL?
    private var currentStart = Date()
    private var frames: Int64 = 0
    private var levels: [UInt8] = []
    private var secSumSq = 0.0
    private var secCount = 0

    private var wantsRecording = false
    private var retryCount = 0
    private var retryWork: DispatchWorkItem?
    private var lastBuffer = Date.distantPast
    private let lastBufferLock = NSLock()

    var lastBufferDate: Date { lastBufferLock.lock(); defer { lastBufferLock.unlock() }; return lastBuffer }
    var isRunning: Bool { state == .recording && engine.isRunning }

    override init() {
        super.init()
        let nc = NotificationCenter.default
        nc.addObserver(self, selector: #selector(onInterruption(_:)), name: AVAudioSession.interruptionNotification, object: nil)
        nc.addObserver(self, selector: #selector(onRouteChange(_:)), name: AVAudioSession.routeChangeNotification, object: nil)
        nc.addObserver(self, selector: #selector(onMediaReset), name: AVAudioSession.mediaServicesWereResetNotification, object: nil)
        nc.addObserver(self, selector: #selector(onEngineConfig), name: .AVAudioEngineConfigurationChange, object: engine)
    }

    private func emit(_ block: @escaping (RecorderService) -> Void) {
        outQueue.async { [weak self] in if let self { block(self) } }
    }

    // MARK: Steuerung

    func start(reason: String) throws {
        guard AVAudioApplication.shared.recordPermission == .granted else { throw RecorderError.permissionDenied }
        wantsRecording = true
        retryCount = 0
        try activateSessionAndEngine()
        state = .recording
        let now = Date()
        emit { $0.onEvent?("recording_started", reason, now) }
    }

    func stop(reason: String) {
        wantsRecording = false
        retryWork?.cancel()
        teardownEngine()
        closeSegment(at: Date())
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        state = .idle
        let now = Date()
        emit { $0.onEvent?("recording_stopped", reason, now) }
    }

    /// Wird bei App-Aktivierung und periodisch aufgerufen.
    func ensureRunning() {
        guard wantsRecording else { return }
        if !(engine.isRunning && state == .recording) { attemptResume(reason: "ensure_running") }
    }

    // MARK: Session & Engine

    private func activateSessionAndEngine() throws {
        let s = AVAudioSession.sharedInstance()
        try s.setCategory(.playAndRecord, mode: .measurement, options: [.defaultToSpeaker, .mixWithOthers, .allowBluetoothA2DP])
        try s.setPreferredSampleRate(Double(Self.sampleRate))
        try? s.setPreferredIOBufferDuration(0.1)
        try s.setActive(true)
        pinBuiltInMic()
        try startEngine()
    }

    private func pinBuiltInMic() {
        let s = AVAudioSession.sharedInstance()
        if let mic = s.availableInputs?.first(where: { $0.portType == .builtInMic }), s.preferredInput?.portType != .builtInMic {
            try? s.setPreferredInput(mic)
        }
    }

    private func startEngine() throws {
        teardownEngine()
        let input = engine.inputNode
        let inFormat = input.outputFormat(forBus: 0)
        guard inFormat.sampleRate > 0, inFormat.channelCount > 0 else { throw RecorderError.noInput }
        if Int(inFormat.sampleRate) == Self.sampleRate && inFormat.channelCount == 1 {
            converter = nil
        } else {
            converter = AVAudioConverter(from: inFormat, to: target)
        }
        input.installTap(onBus: 0, bufferSize: 8192, format: inFormat) { [weak self] buffer, _ in self?.process(buffer) }
        engine.prepare()
        try engine.start()
    }

    private func teardownEngine() {
        engine.inputNode.removeTap(onBus: 0)
        if engine.isRunning { engine.stop() }
    }

    // MARK: Audio-Verarbeitung (Audio-Thread)

    private func process(_ input: AVAudioPCMBuffer) {
        var buf = input
        if let conv = converter {
            let cap = AVAudioFrameCount(Double(input.frameLength) * target.sampleRate / input.format.sampleRate) + 64
            guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: cap) else { return }
            var supplied = false
            var err: NSError?
            conv.convert(to: out, error: &err) { _, status in
                if supplied { status.pointee = .noDataNow; return nil }
                supplied = true
                status.pointee = .haveData
                return input
            }
            guard err == nil, out.frameLength > 0 else { return }
            buf = out
        }
        guard let data = buf.floatChannelData?[0] else { return }
        let n = Int(buf.frameLength)
        let now = Date()
        lastBufferLock.lock(); lastBuffer = now; lastBufferLock.unlock()

        var sumSq = 0.0
        var failed: Error?
        var finished: FinishedSegment?
        var startedAt: Date?

        lock.lock()
        if file == nil {
            let start = now.addingTimeInterval(-Double(n) / Double(Self.sampleRate))
            do { try openSegment(start: start); startedAt = start } catch { failed = error }
        }
        if let f = file {
            do { try f.write(from: buf) } catch { failed = error }
            for i in 0..<n {
                let v = Double(data[i])
                sumSq += v * v
                secSumSq += v * v
                secCount += 1
                if secCount >= Self.sampleRate {
                    let rms = (secSumSq / Double(secCount)).squareRoot()
                    levels.append(Self.encodeLevel(rms))
                    secSumSq = 0; secCount = 0
                }
            }
            frames += Int64(n)
            if frames >= Int64(Self.segmentSeconds * Self.sampleRate) {
                finished = finalizeCurrent(end: now)
                do { try openSegment(start: now); startedAt = now } catch { failed = error }
            }
        }
        lock.unlock()

        if let s = finished { emit { $0.onSegment?(s) } }
        if let d = startedAt { emit { $0.onSegmentStarted?(d) } }
        let rms = n > 0 ? (sumSq / Double(n)).squareRoot() : 0
        let db = Float(20 * log10(max(rms, 1e-7)))
        emit { $0.onLevel?(db) }
        if let failed {
            DispatchQueue.main.async { [weak self] in
                self?.onNeedsAttention?("Schreibfehler: \(failed.localizedDescription)")
                self?.handleEngineLoss(reason: "write_error: \(failed.localizedDescription)")
            }
        }
    }

    static func encodeLevel(_ rms: Double) -> UInt8 {
        let db = 20 * log10(max(rms, 1e-6))
        return UInt8(max(0, min(255, (db + 90) / 90 * 255)))
    }

    // MARK: Segmente (unter `lock`)

    private func openSegment(start: Date) throws {
        let id = EvidenceService.recordId(date: start)
        let url = Store.dayFolder(for: start).appendingPathComponent(id + ".caf")
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatAppleLossless,
            AVSampleRateKey: Double(Self.sampleRate),
            AVNumberOfChannelsKey: 1,
            AVEncoderBitDepthHintKey: Self.bitDepth,
        ]
        file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        currentID = id
        currentURL = url
        currentStart = start
        frames = 0
        levels = []
        secSumSq = 0
        secCount = 0
    }

    private func finalizeCurrent(end: Date) -> FinishedSegment? {
        guard file != nil, let url = currentURL else { return nil }
        file = nil
        return FinishedSegment(recordId: currentID, audioURL: url, start: currentStart, end: end,
                               frames: frames, sampleRate: Self.sampleRate, levels: levels)
    }

    private func closeSegment(at end: Date) {
        lock.lock()
        let seg = finalizeCurrent(end: end)
        lock.unlock()
        if let seg { emit { $0.onSegment?(seg) } }
    }

    // MARK: Unterbrechungen & Wiederaufnahme

    @objc private func onInterruption(_ n: Notification) {
        guard let raw = n.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: raw), wantsRecording else { return }
        let now = Date()
        switch type {
        case .began:
            var reason = "unbekannt"
            if let r = n.userInfo?[AVAudioSessionInterruptionReasonKey] as? UInt { reason = "reason=\(r)" }
            closeSegment(at: now)
            teardownEngine()
            state = .interrupted
            emit { $0.onEvent?("interruption_began", reason, now) }
            emit { $0.onNeedsAttention?("Aufnahme unterbrochen (Anruf, Siri oder andere App).") }
        case .ended:
            emit { $0.onEvent?("interruption_ended", nil, now) }
            attemptResume(reason: "interruption_ended")
        @unknown default: break
        }
    }

    @objc private func onRouteChange(_ n: Notification) {
        guard wantsRecording else { return }
        let s = AVAudioSession.sharedInstance()
        if s.currentRoute.inputs.first?.portType != .builtInMic, s.currentRoute.inputs.first?.portType != .usbAudio {
            pinBuiltInMic()
        }
        if let raw = n.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
           let reason = AVAudioSession.RouteChangeReason(rawValue: raw),
           reason == .oldDeviceUnavailable || reason == .newDeviceAvailable {
            let now = Date()
            let desc = s.currentRoute.inputs.first?.portName ?? "?"
            emit { $0.onEvent?("route_change", "Eingang: \(desc)", now) }
        }
    }

    @objc private func onMediaReset() { handleEngineLoss(reason: "media_services_reset") }

    @objc private func onEngineConfig() {
        guard wantsRecording, state == .recording, !engine.isRunning else { return }
        handleEngineLoss(reason: "engine_configuration_change")
    }

    private func handleEngineLoss(reason: String) {
        guard wantsRecording else { return }
        let now = Date()
        closeSegment(at: now)
        teardownEngine()
        state = .interrupted
        emit { $0.onEvent?("engine_lost", reason, now) }
        attemptResume(reason: reason)
    }

    private func attemptResume(reason: String) {
        guard wantsRecording else { return }
        retryWork?.cancel()
        do {
            try activateSessionAndEngine()
            retryCount = 0
            let was = state
            state = .recording
            if was != .recording {
                let now = Date()
                emit { $0.onEvent?("recording_resumed", reason, now) }
            }
        } catch {
            retryCount += 1
            state = .interrupted
            let delay = min(60.0, 3.0 * Double(retryCount))
            let work = DispatchWorkItem { [weak self] in self?.attemptResume(reason: "retry") }
            retryWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
            if retryCount == 3 {
                emit { $0.onNeedsAttention?("Aufnahme lässt sich nicht fortsetzen: \(error.localizedDescription)") }
            }
        }
    }
}

// MARK: Wiederherstellung nach hartem Beenden

extension RecorderService {
    /// Baut aus einer verwaisten CAF-Datei (kein Manifest) ein Segment, damit sie in die Kette aufgenommen wird.
    static func recoverSegment(url: URL) -> FinishedSegment? {
        let id = url.deletingPathExtension().lastPathComponent
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        guard let start = f.date(from: String(id.prefix(16))), let file = try? AVAudioFile(forReading: url), file.length > 0 else { return nil }
        let rate = Int(file.processingFormat.sampleRate)
        var levels: [UInt8] = []
        if let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(rate)) {
            while file.framePosition < file.length {
                guard (try? file.read(into: buf)) != nil, buf.frameLength > 0, let d = buf.floatChannelData?[0] else { break }
                var sum = 0.0
                for i in 0..<Int(buf.frameLength) { sum += Double(d[i]) * Double(d[i]) }
                levels.append(encodeLevel((sum / Double(buf.frameLength)).squareRoot()))
            }
        }
        let end = start.addingTimeInterval(Double(file.length) / Double(rate))
        return FinishedSegment(recordId: id, audioURL: url, start: start, end: end, frames: file.length, sampleRate: rate, levels: levels)
    }
}
