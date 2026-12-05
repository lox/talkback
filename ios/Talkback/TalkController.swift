import AVFoundation
import CoreLocation

/// Runs one Talk: pause the podcast, switch to call audio, hold a voice
/// conversation, then switch back to stereo and resume 5 s earlier.
/// Every step is timed into a `TalkRecord`.
@MainActor @Observable
final class TalkController {
    enum Phase { case idle, connecting, listening, thinking, answering, resuming }

    private(set) var phase = Phase.idle
    private(set) var level: Float = 0
    let player: PodcastPlayer
    let location = SpeedMonitor()

    private var voice: VoiceSession?
    private var record = TalkRecord()
    private var start = ContinuousClock.now
    private var pausedAt = 0.0
    private var idleTimer: Task<Void, Never>?
    private var routeObserver: NSObjectProtocol?

    /// No speech for this long after the chime or an answer resumes the podcast.
    private let idleTimeout: Duration = .seconds(12)

    init(player: PodcastPlayer) {
        self.player = player
        routeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
        ) { [weak self] note in
            let reason = (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt).flatMap(AVAudioSession.RouteChangeReason.init)
            MainActor.assumeIsolated { self?.routeChanged(reason) }
        }
    }

    var inConversation: Bool { phase != .idle }

    /// The big button. What it does depends on the phase, as in the mockup.
    func talk() {
        switch phase {
        case .idle: Task { await begin() }
        case .listening: voice?.finishQuestion(); phase = .thinking; mark("finished_by_tap")
        case .answering: voice?.interrupt(); phase = .listening; mark("interrupted_by_tap")
        case .connecting, .thinking, .resuming: break
        }
    }

    /// The small button: play/pause, or drop the question and resume.
    func playPause() {
        if inConversation {
            Task { await finish(endedBy: "button") }
        } else if player.isPlaying {
            player.pause()
        } else {
            player.play()
        }
    }

    // MARK: - Switching

    private func begin() async {
        phase = .connecting
        start = .now
        record = TalkRecord()
        record.show = player.episode?.show ?? ""
        record.episodeTitle = player.episode?.title ?? ""
        record.speedKmh = location.speedKmh

        player.pause()
        pausedAt = player.currentTime
        record.positionSeconds = pausedAt
        mark("paused")

        let episode = player.episode, position = pausedAt
        let token = Task {
            let t = try await API().mintToken(episode: episode, position: position)
            self.mark("token_minted")
            return t
        }

        do {
            let s = AVAudioSession.sharedInstance()
            // `.voiceChat` turns on voice processing and moves Bluetooth to HFP,
            // so the Tesla's cabin microphones are used. Without Bluetooth, use the loudspeaker, not the earpiece.
            try s.setCategory(.playAndRecord, mode: .voiceChat, options: [.allowBluetoothHFP, .defaultToSpeaker])
            mark("category_set")
            try s.setActive(true)
            mark("voice_session_active")
            record.voiceInput = describe(s.currentRoute.inputs)
            record.voiceOutput = describe(s.currentRoute.outputs)
            record.voiceSampleRate = s.sampleRate

            let v = VoiceSession { [weak self] in self?.handle($0) }
            voice = v
            let file = "talk-\(record.id.uuidString.prefix(8)).wav"
            try v.startAudio(recordingTo: SpikeLog.documents.appending(path: file))
            record.recordingFile = file
            mark("mic_started")

            let secret = try await token.value
            try await v.connect(secret: secret.value, model: secret.model)
            mark("session_ready")
            guard phase == .connecting else { return }
            v.chime()
            phase = .listening
            mark("listening")
            armIdleTimer()
        } catch {
            token.cancel()
            record.errors.append(error.localizedDescription)
            await finish(endedBy: "error")
        }
    }

    private func finish(endedBy: String) async {
        guard phase != .resuming, phase != .idle else { return }
        phase = .resuming
        idleTimer?.cancel()
        record.endedBy = endedBy
        mark("resume_requested")

        voice?.stop()
        voice = nil
        mark("voice_stopped")
        let s = AVAudioSession.sharedInstance()
        try? s.setActive(false, options: .notifyOthersOnDeactivation)
        mark("voice_session_inactive")
        do {
            try player.activatePlayback()
            mark("playback_session_active")
        } catch {
            record.errors.append("playback session: \(error.localizedDescription)")
        }
        player.seek(to: pausedAt - 5)
        await player.playAndWait()
        mark("playing")
        record.resumedOutput = describe(s.currentRoute.outputs)

        SpikeLog.shared.save(record)
        level = 0
        phase = .idle
    }

    private func handle(_ event: VoiceSession.Event) {
        guard phase != .idle, phase != .resuming else { return }
        switch event {
        case .level(let l):
            level = l
            record.micPeak = max(record.micPeak ?? 0, Double(l))
        case .speechStarted:
            idleTimer?.cancel()
            if record.ms("first_speech") == nil { mark("first_speech") }
            phase = .listening
        case .speechStopped:
            mark("speech_stopped")
            phase = .thinking
        case .heard(let text):
            record.heard.append(text)
        case .replied(let text):
            record.replies.append(text)
        case .answerStarted:
            mark("answer_started")
            phase = .answering
        case .answerFinished:
            mark("answer_finished")
            if phase == .answering { phase = .listening }
            armIdleTimer()
        case .resumeRequested:
            Task { await finish(endedBy: "voice") }
        case .error(let message):
            record.errors.append(message)
            if message.hasPrefix("Voice connection closed") { Task { await finish(endedBy: "error") } }
        }
    }

    private func armIdleTimer() {
        idleTimer?.cancel()
        idleTimer = Task { [idleTimeout] in
            try? await Task.sleep(for: idleTimeout)
            guard !Task.isCancelled, self.phase == .listening else { return }
            await self.finish(endedBy: "idle")
        }
    }

    #if DEBUG
    func preview(_ name: String) {
        let phases: [String: Phase] = ["connecting": .connecting, "listening": .listening, "thinking": .thinking, "answering": .answering, "resuming": .resuming]
        phase = phases[name] ?? .idle
        level = 0.6
    }
    #endif

    // MARK: - Logging

    private func mark(_ name: String) {
        let ms = Int((ContinuousClock.now - start) / .milliseconds(1))
        record.marks.append(.init(name: name, ms: ms))
    }

    private func routeChanged(_ reason: AVAudioSession.RouteChangeReason?) {
        let route = AVAudioSession.sharedInstance().currentRoute
        let text = "in [\(describe(route.inputs))] out [\(describe(route.outputs))]"
        SpikeLog.shared.event("route change (\(reason.map { "\($0.rawValue)" } ?? "?")): \(text)")
        if phase != .idle { mark("route: " + text) }
    }

    private func describe(_ ports: [AVAudioSessionPortDescription]) -> String {
        ports.map { "\($0.portType.rawValue): \($0.portName)" }.joined(separator: ", ")
    }
}

/// Speed at the moment Talk is tapped, so answers can be grouped by road noise.
@MainActor
final class SpeedMonitor: NSObject, CLLocationManagerDelegate {
    private let manager = CLLocationManager()
    private(set) var speedKmh: Double?

    func requestPermission() { manager.requestWhenInUseAuthorization() }

    func start() {
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBest
        manager.startUpdatingLocation()
    }

    func stop() { manager.stopUpdatingLocation() }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let speed = locations.last?.speed, speed >= 0 else { return }
        Task { @MainActor in self.speedKmh = speed * 3.6 }
    }
}
