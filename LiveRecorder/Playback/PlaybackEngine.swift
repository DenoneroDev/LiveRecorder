import Foundation
import AVFoundation
import MediaPlayer
import Observation

/// Spielt einen Tag als durchgehende Zeitachse ab; Cloud-Segmente werden bei Bedarf aus Drive geladen.
@MainActor @Observable
final class PlaybackEngine {
    var day: DayData?
    var position: Date = .distantPast
    var isPlaying = false
    var rate: Float = 1.0 { didSet { if isPlaying { player.rate = rate } } }
    var skipSilence = false
    var loadingText: String?
    var errorText: String?
    var currentSegmentID: String?

    @ObservationIgnored private let player = AVPlayer()
    @ObservationIgnored private var currentIndex: Int?
    @ObservationIgnored private var timeObserver: Any?
    @ObservationIgnored private var endObserver: NSObjectProtocol?
    @ObservationIgnored private var openToken = 0
    @ObservationIgnored var downloader: ((SegmentInfo) async throws -> URL)?
    @ObservationIgnored var recorderActive: () -> Bool = { false }

    static let silenceThreshold: UInt8 = UInt8(max(0, min(255, (-58.0 + 90) / 90 * 255)))

    init() {
        player.automaticallyWaitsToMinimizeStalling = false
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.25, preferredTimescale: 600), queue: .main) { [weak self] t in
            MainActor.assumeIsolated { self?.tick(t) }
        }
        setupRemoteCommands()
    }

    func load(day: DayData) {
        let sameDay = self.day?.day == day.day
        self.day = day
        if !sameDay {
            pause()
            currentIndex = nil
            currentSegmentID = nil
            position = day.segments.first?.start ?? day.dayStart
        }
    }

    // MARK: Steuerung

    func play(at date: Date, autoplay: Bool = true) {
        guard let day else { return }
        position = date
        if let i = day.segmentIndex(containing: date) {
            open(index: i, offset: date.timeIntervalSince(day.segments[i].start), autoplay: autoplay)
        } else if let i = day.nextSegmentIndex(after: date) {
            open(index: i, offset: 0, autoplay: autoplay)
        } else {
            errorText = "An dieser Stelle gibt es keine Aufnahme."
        }
    }

    func togglePlay() {
        if isPlaying { pause() } else if currentIndex != nil, player.currentItem != nil { resume() } else { play(at: position) }
    }

    func pause() {
        player.pause()
        isPlaying = false
        updateNowPlaying()
    }

    private func resume() {
        activateSession()
        player.rate = rate
        isPlaying = true
        updateNowPlaying()
    }

    func skip(by seconds: Double) {
        guard day != nil else { return }
        let target = position.addingTimeInterval(seconds)
        if let i = currentIndex, let d = day, i < d.segments.count, target >= d.segments[i].start, target < d.segments[i].end {
            position = target
            player.seek(to: CMTime(seconds: target.timeIntervalSince(d.segments[i].start), preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        } else {
            play(at: target, autoplay: isPlaying)
        }
    }

    func seekWithinDay(to date: Date) { play(at: date, autoplay: isPlaying) }

    private func activateSession() {
        if !recorderActive() {
            try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default, options: [])
            try? AVAudioSession.sharedInstance().setActive(true)
        }
    }

    // MARK: Segment öffnen

    private func open(index: Int, offset: Double, autoplay: Bool) {
        guard let day, index < day.segments.count else { return }
        let seg = day.segments[index]
        openToken += 1
        let token = openToken
        errorText = nil
        if currentIndex == index, player.currentItem != nil, currentSegmentID == seg.id {
            player.seek(to: CMTime(seconds: offset, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
            if autoplay { resume() }
            return
        }
        Task {
            do {
                let url: URL
                if seg.localExists { url = seg.audioURL } else {
                    guard let dl = downloader else { throw DriveError.notSignedIn }
                    loadingText = "Lade aus Drive …"
                    url = try await dl(seg)
                }
                guard token == openToken else { return }
                loadingText = nil
                attach(url: url, index: index, offset: offset, autoplay: autoplay)
                prefetchNext(after: index)
            } catch {
                guard token == openToken else { return }
                loadingText = nil
                errorText = error.localizedDescription
                isPlaying = false
            }
        }
    }

    private func attach(url: URL, index: Int, offset: Double, autoplay: Bool) {
        guard let day else { return }
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        let item = AVPlayerItem(url: url)
        item.audioTimePitchAlgorithm = .timeDomain
        endObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.advanceToNext() }
        }
        player.replaceCurrentItem(with: item)
        currentIndex = index
        currentSegmentID = day.segments[index].id
        player.seek(to: CMTime(seconds: offset, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        position = day.segments[index].start.addingTimeInterval(offset)
        if autoplay { resume() } else { isPlaying = false }
        updateNowPlaying()
    }

    private func advanceToNext() {
        guard let day, let i = currentIndex else { return }
        if i + 1 < day.segments.count {
            open(index: i + 1, offset: 0, autoplay: true)
        } else {
            isPlaying = false
            player.pause()
            updateNowPlaying()
        }
    }

    private func prefetchNext(after index: Int) {
        guard let day, index + 1 < day.segments.count, let dl = downloader else { return }
        let next = day.segments[index + 1]
        guard !next.localExists else { return }
        Task { _ = try? await dl(next) }
    }

    // MARK: Zeitgeber

    private func tick(_ t: CMTime) {
        guard let day, let i = currentIndex, i < day.segments.count, t.isNumeric else { return }
        let seg = day.segments[i]
        let sec = t.seconds
        position = seg.start.addingTimeInterval(sec)
        guard isPlaying, skipSilence, !seg.levels.isEmpty else { return }
        let s = Int(sec)
        guard s >= 0, s < seg.levels.count, seg.levels[s] < Self.silenceThreshold else { return }
        var end = s
        while end < seg.levels.count, seg.levels[end] < Self.silenceThreshold { end += 1 }
        if end - s >= 3 {
            let target = max(sec, Double(end) - 0.5)
            if target < seg.duration - 1 {
                player.seek(to: CMTime(seconds: target, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
            }
        }
    }

    // MARK: Sperrbildschirm

    private func setupRemoteCommands() {
        let c = MPRemoteCommandCenter.shared()
        c.playCommand.addTarget { [weak self] _ in MainActor.assumeIsolated { self?.togglePlayIfPaused(true) }; return .success }
        c.pauseCommand.addTarget { [weak self] _ in MainActor.assumeIsolated { self?.togglePlayIfPaused(false) }; return .success }
        c.togglePlayPauseCommand.addTarget { [weak self] _ in MainActor.assumeIsolated { self?.togglePlay() }; return .success }
        c.skipForwardCommand.preferredIntervals = [15]
        c.skipBackwardCommand.preferredIntervals = [15]
        c.skipForwardCommand.addTarget { [weak self] _ in MainActor.assumeIsolated { self?.skip(by: 15) }; return .success }
        c.skipBackwardCommand.addTarget { [weak self] _ in MainActor.assumeIsolated { self?.skip(by: -15) }; return .success }
        c.changePlaybackPositionCommand.addTarget { [weak self] e in
            guard let e = e as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            MainActor.assumeIsolated {
                guard let self, let d = self.day, let i = self.currentIndex, i < d.segments.count else { return }
                self.play(at: d.segments[i].start.addingTimeInterval(e.positionTime), autoplay: self.isPlaying)
            }
            return .success
        }
    }

    private func togglePlayIfPaused(_ wantPlay: Bool) {
        if wantPlay != isPlaying { togglePlay() }
    }

    private func updateNowPlaying() {
        guard let day, let i = currentIndex, i < day.segments.count else { return }
        let seg = day.segments[i]
        let f = DateFormatter(); f.dateFormat = "dd.MM. HH:mm"
        MPNowPlayingInfoCenter.default().nowPlayingInfo = [
            MPMediaItemPropertyTitle: "Aufnahme " + f.string(from: seg.start),
            MPMediaItemPropertyArtist: "LiveRecorder",
            MPMediaItemPropertyPlaybackDuration: seg.duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: position.timeIntervalSince(seg.start),
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? Double(rate) : 0.0,
        ]
    }
}
