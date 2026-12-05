import AVFoundation
import CryptoKit
import MediaPlayer

/// Plays a downloaded episode in stereo (A2DP) and logs every remote command
/// the car sends, so the steering-wheel buttons can be mapped later.
@MainActor @Observable
final class PodcastPlayer {
    private(set) var episode: Episode?
    private(set) var isPlaying = false
    private(set) var currentTime = 0.0
    var duration: Double { episode?.durationSeconds ?? 0 }
    var progress: Double { duration > 0 ? min(1, currentTime / duration) : 0 }

    /// Called for remote commands the Drive view wants, such as tilt-left as Talk.
    var onRemoteCommand: ((String) -> Bool)?

    private let player = AVPlayer()
    private var timeObserver: Any?
    private var statusObservation: NSKeyValueObservation?

    init() {
        player.automaticallyWaitsToMinimizeStalling = false
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 1, preferredTimescale: 10), queue: .main) { [weak self] t in
            MainActor.assumeIsolated { self?.tick(t.seconds) }
        }
        statusObservation = player.observe(\.timeControlStatus) { [weak self] p, _ in
            let playing = p.timeControlStatus == .playing
            Task { @MainActor in self?.isPlaying = playing }
        }
        setUpRemoteCommands()
    }

    func load(_ ep: Episode, file: URL) {
        episode = ep
        player.replaceCurrentItem(with: AVPlayerItem(url: file))
        let saved = UserDefaults.standard.double(forKey: "position:" + ep.id)
        currentTime = saved
        player.seek(to: CMTime(seconds: saved, preferredTimescale: 600))
        updateNowPlaying()
    }

    /// Stereo podcast audio. `.spokenAudio` makes navigation prompts pause rather than duck it.
    func activatePlayback() throws {
        let s = AVAudioSession.sharedInstance()
        try s.setCategory(.playback, mode: .spokenAudio)
        try s.setActive(true)
    }

    func play() {
        try? activatePlayback()
        player.play()
        updateNowPlaying()
    }

    func pause() {
        player.pause()
        currentTime = player.currentTime().seconds
        savePosition()
        updateNowPlaying()
    }

    func seek(to seconds: Double) {
        currentTime = max(0, seconds)
        player.seek(to: CMTime(seconds: currentTime, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        savePosition()
    }

    /// Starts playback and returns once audio is actually playing (or after 5 s).
    func playAndWait() async {
        player.play()
        let deadline = Date().addingTimeInterval(5)
        while player.timeControlStatus != .playing && Date() < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        updateNowPlaying()
    }

    private func tick(_ seconds: Double) {
        guard seconds.isFinite else { return }
        currentTime = seconds
        if Int(seconds) % 10 == 0 { savePosition() }
    }

    private func savePosition() {
        if let ep = episode { UserDefaults.standard.set(currentTime, forKey: "position:" + ep.id) }
    }

    private func updateNowPlaying() {
        guard let ep = episode else { return }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = [
            MPMediaItemPropertyTitle: ep.title,
            MPMediaItemPropertyArtist: ep.show,
            MPMediaItemPropertyPlaybackDuration: ep.durationSeconds,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: player.currentTime().seconds,
            MPNowPlayingInfoPropertyPlaybackRate: player.rate,
        ]
    }

    private func setUpRemoteCommands() {
        let c = MPRemoteCommandCenter.shared()
        c.skipBackwardCommand.preferredIntervals = [15]
        c.skipForwardCommand.preferredIntervals = [30]
        let commands: [(String, MPRemoteCommand)] = [
            ("play", c.playCommand), ("pause", c.pauseCommand), ("toggle", c.togglePlayPauseCommand),
            ("next", c.nextTrackCommand), ("previous", c.previousTrackCommand),
            ("skip_back", c.skipBackwardCommand), ("skip_forward", c.skipForwardCommand),
        ]
        for (name, command) in commands {
            command.isEnabled = true
            command.addTarget { [weak self] _ in
                MainActor.assumeIsolated { self?.remote(name) ?? .commandFailed }
            }
        }
    }

    private func remote(_ name: String) -> MPRemoteCommandHandlerStatus {
        SpikeLog.shared.event("remote command: \(name)")
        if onRemoteCommand?(name) == true { return .success }
        switch name {
        case "play": play()
        case "pause": pause()
        case "toggle": isPlaying ? pause() : play()
        case "skip_back", "previous": seek(to: player.currentTime().seconds - 15)
        case "skip_forward", "next": seek(to: player.currentTime().seconds + 30)
        default: return .commandFailed
        }
        return .success
    }
}

/// Lists a feed's episodes from the server and downloads one to the phone,
/// so dead zones on the road don't interrupt playback.
@MainActor @Observable
final class EpisodeStore {
    private(set) var episodes: [Episode] = []
    private(set) var progress: [String: Double] = [:]
    var error: String?
    var selected: Episode? {
        didSet { UserDefaults.standard.set(try? JSONEncoder().encode(selected), forKey: "selected") }
    }

    private var observations: [String: NSKeyValueObservation] = [:]

    init() {
        if let data = UserDefaults.standard.data(forKey: "selected") {
            selected = try? JSONDecoder().decode(Episode.self, from: data)
        }
        if let data = UserDefaults.standard.data(forKey: "episodes") {
            episodes = (try? JSONDecoder().decode([Episode].self, from: data)) ?? []
        }
    }

    func load(feed: String) async {
        error = nil
        do {
            episodes = try await API().episodes(feed: feed)
            UserDefaults.standard.set(try? JSONEncoder().encode(episodes), forKey: "episodes")
        } catch {
            self.error = error.localizedDescription
        }
    }

    func file(for ep: Episode) -> URL {
        let hash = SHA256.hash(data: Data(ep.audioURL.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        return URL.documentsDirectory.appending(path: "episode-\(hash).mp3")
    }

    func isDownloaded(_ ep: Episode) -> Bool {
        FileManager.default.fileExists(atPath: file(for: ep).path)
    }

    func download(_ ep: Episode) {
        guard progress[ep.id] == nil, let url = URL(string: ep.audioURL) else { return }
        progress[ep.id] = 0
        let dest = file(for: ep)
        let task = URLSession.shared.downloadTask(with: url) { [weak self] tmp, _, err in
            var failure = err?.localizedDescription
            if let tmp {
                do {
                    try? FileManager.default.removeItem(at: dest)
                    try FileManager.default.moveItem(at: tmp, to: dest)
                } catch { failure = error.localizedDescription }
            }
            Task { @MainActor in
                self?.progress[ep.id] = nil
                self?.observations[ep.id] = nil
                if let failure { self?.error = failure } else { self?.selected = ep }
            }
        }
        observations[ep.id] = task.progress.observe(\.fractionCompleted) { [weak self] p, _ in
            let f = p.fractionCompleted
            Task { @MainActor in if self?.progress[ep.id] != nil { self?.progress[ep.id] = f } }
        }
        task.resume()
    }
}
