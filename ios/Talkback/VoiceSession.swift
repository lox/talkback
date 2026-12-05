import AVFoundation

/// A realtime voice conversation: the mic goes through Apple's voice
/// processing (echo cancellation) to an OpenAI Realtime WebSocket, and the
/// model's audio plays through the same engine. Events arrive on the main queue.
final class VoiceSession: @unchecked Sendable {
    enum Event {
        case speechStarted, speechStopped
        case heard(String), replied(String)
        case answerStarted, answerFinished
        case resumeRequested
        case level(Float)
        case error(String)
        /// Something worth a timeline mark, such as the first mic audio.
        case note(String)
    }

    private let emit: @MainActor (Event) -> Void
    private let engine = AVAudioEngine()
    private let speaker = AVAudioPlayerNode()
    private let wire = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 24000, channels: 1, interleaved: true)!
    private let playback = AVAudioFormat(standardFormatWithSampleRate: 24000, channels: 1)!
    private var audioStarted = false
    private var configObserver: NSObjectProtocol?
    private var recording: AVAudioFile?
    private var socket: URLSessionWebSocketTask?

    // Touched only on the main queue.
    /// True from a successful `connect` until the socket closes or `stop`.
    @MainActor private(set) var isOpen = false
    private var ready: CheckedContinuation<Void, Error>?
    private var queuedBuffers = 0
    private var generation = 0
    private var responseInFlight = false
    private var answering = false
    private var resumeAsked = false
    /// When the scheduled answer audio should have finished playing.
    private var playsUntil = Date.distantPast

    // Touched from the audio thread.
    private let lock = NSLock()
    private var streaming = false
    /// Mic audio captured before the session is ready, so a question asked
    /// straight after the tap isn't lost. Capped at a few seconds.
    private var pending: [String] = []
    private var lastLevel = Date.distantPast
    /// Mic audio isn't sent until then (simulator only, see `play`).
    private var muteUntil = Date.distantPast
    // Resampler state carried between mic buffers.
    private var resamplePos = 0.0
    private var lastSample: Float = 0
    private var micBuffers = 0

    init(emit: @escaping @MainActor (Event) -> Void) {
        self.emit = emit
    }

    /// Starts the mic and speaker. Call after the audio session is in `.playAndRecord`.
    func startAudio(recordingTo url: URL) throws {
        try engine.inputNode.setVoiceProcessingEnabled(true)
        engine.attach(speaker)
        engine.connect(speaker, to: engine.mainMixerNode, format: playback)
        let input = engine.inputNode.outputFormat(forBus: 0)
        guard input.sampleRate > 0, input.channelCount > 0 else {
            throw API.Failure(errorDescription: "No microphone input (\(input))")
        }
        recording = try AVAudioFile(forWriting: url, settings: wire.settings, commonFormat: .pcmFormatInt16, interleaved: true)
        // nil format: the tap follows the input's format if a route change alters it.
        engine.inputNode.installTap(onBus: 0, bufferSize: 2400, format: nil) { [weak self] buffer, _ in
            self?.microphone(buffer)
        }
        // A route change (such as the switch to call audio) stops the engine;
        // without a restart the mic sends nothing and answers never finish playing.
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self] _ in
            guard let self, self.audioStarted, !self.engine.isRunning else { return }
            do {
                try self.engine.start()
                self.speaker.play()
                MainActor.assumeIsolated { self.emit(.note("engine_restarted")) }
            } catch {
                MainActor.assumeIsolated { self.emit(.error("Audio engine restart failed: \(error.localizedDescription)")) }
            }
        }
        engine.prepare()
        try engine.start()
        speaker.play()
        audioStarted = true
        let format = "mic_format: \(Int(input.sampleRate)) Hz, \(input.channelCount) ch, \(input.commonFormat.rawValue)"
        Task { @MainActor in self.emit(.note(format)) }
    }

    /// Opens the realtime session and returns once the server says it's ready.
    @MainActor
    func connect(secret: String, model: String) async throws {
        var req = URLRequest(url: URL(string: "wss://api.openai.com/v1/realtime?model=\(model)")!)
        req.setValue("Bearer \(secret)", forHTTPHeaderField: "Authorization")
        let socket = URLSession.shared.webSocketTask(with: req)
        self.socket = socket
        socket.resume()
        receive()
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
            self?.ready?.resume(throwing: API.Failure(errorDescription: "Timed out opening the voice session"))
            self?.ready = nil
        }
        try await withCheckedThrowingContinuation { ready = $0 }
        isOpen = true
        let early = lock.withLock {
            streaming = true
            defer { pending = [] }
            return pending
        }
        for audio in early { send(["type": "input_audio_buffer.append", "audio": audio]) }
    }

    /// Ends the question now instead of waiting for silence.
    @MainActor func finishQuestion() {
        send(["type": "input_audio_buffer.commit"])
        send(["type": "response.create"])
    }

    /// Stops the model mid-answer.
    @MainActor func interrupt() {
        if responseInFlight { send(["type": "response.cancel"]) }
        silenceSpeaker()
    }

    /// Tells the model something it should know before the question, such as
    /// where the episode was paused. Used when the session was opened early.
    @MainActor func addContext(_ text: String) {
        send(["type": "conversation.item.create", "item": [
            "type": "message", "role": "system",
            "content": [["type": "input_text", "text": text]],
        ]])
    }

    @MainActor func stop() {
        isOpen = false
        lock.withLock { streaming = false }
        if audioStarted {
            audioStarted = false
            if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
        recording = nil
        socket?.cancel(with: .normalClosure, reason: nil)
        socket = nil
    }

    /// A short rising chime: the mic is live, start talking.
    @MainActor func chime() {
        let rate = playback.sampleRate
        let frames = AVAudioFrameCount(rate * 0.3)
        guard let buf = AVAudioPCMBuffer(pcmFormat: playback, frameCapacity: frames) else { return }
        buf.frameLength = frames
        let out = buf.floatChannelData![0]
        for i in 0..<Int(frames) {
            let t = Double(i) / rate
            let f = t < 0.15 ? 660.0 : 880.0
            let env = min(1, t / 0.01) * min(1, (0.3 - t) / 0.05)
            out[i] = Float(sin(2 * .pi * f * t) * 0.3 * env)
        }
        speaker.scheduleBuffer(buf)
    }

    // MARK: - Microphone (audio thread)

    private func microphone(_ buffer: AVAudioPCMBuffer) {
        micBuffers += 1
        if micBuffers == 1 { Task { @MainActor in self.emit(.note("first_mic_audio")) } }
        guard let input = buffer.floatChannelData?[0], buffer.frameLength > 1,
              let out = resample(input, count: Int(buffer.frameLength), rate: buffer.format.sampleRate)
        else { return }
        try? recording?.write(from: out)

        let samples = UnsafeBufferPointer(start: out.int16ChannelData![0], count: Int(out.frameLength))
        let now = Date()
        if now.timeIntervalSince(lastLevel) > 0.08 {
            lastLevel = now
            let rms = sqrt(samples.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(samples.count)) / 32768
            let level = Float(max(0, min(1, (20 * log10(max(rms, 1e-6)) + 50) / 40)))
            Task { @MainActor in self.emit(.level(level)) }
        }
        let audio = Data(buffer: samples).base64EncodedString()
        let live = lock.withLock {
            if !streaming && pending.count < 300 { pending.append(audio) }
            return streaming && now >= muteUntil
        }
        if live { send(["type": "input_audio_buffer.append", "audio": audio]) }
    }

    /// Linear resampling of the first channel to 24 kHz Int16, carrying the
    /// read position across buffers so there are no clicks at the joins.
    private func resample(_ x: UnsafePointer<Float>, count n: Int, rate: Double) -> AVAudioPCMBuffer? {
        let step = rate / wire.sampleRate
        let capacity = AVAudioFrameCount(Double(n) / step) + 2
        guard let out = AVAudioPCMBuffer(pcmFormat: wire, frameCapacity: capacity) else { return nil }
        let dst = out.int16ChannelData![0]
        var pos = resamplePos, k = 0
        while pos < Double(n - 1), k < Int(capacity) {
            let i = Int(pos.rounded(.down))
            let frac = Float(pos - Double(i))
            let s0 = i < 0 ? lastSample : x[i]
            let v = s0 + (x[i + 1] - s0) * frac
            dst[k] = Int16(max(-1, min(1, v)) * 32767)
            k += 1
            pos += step
        }
        resamplePos = max(-1, pos - Double(n))
        lastSample = x[n - 1]
        out.frameLength = AVAudioFrameCount(k)
        return k > 0 ? out : nil
    }

    // MARK: - Socket

    private func send(_ event: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: event),
              let text = String(data: data, encoding: .utf8) else { return }
        socket?.send(.string(text)) { _ in }
    }

    private func receive() {
        socket?.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(.string(let text)):
                DispatchQueue.main.async { MainActor.assumeIsolated { self.handle(text) } }
                self.receive()
            case .success:
                self.receive()
            case .failure(let error):
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard self.socket != nil else { return }
                        self.isOpen = false
                        self.fail("Voice connection closed: \(error.localizedDescription)")
                    }
                }
            }
        }
    }

    @MainActor private func fail(_ message: String) {
        if let ready {
            self.ready = nil
            ready.resume(throwing: API.Failure(errorDescription: message))
        } else {
            emit(.error(message))
        }
    }

    @MainActor private func handle(_ text: String) {
        guard let data = text.data(using: .utf8),
              let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = event["type"] as? String else { return }
        switch type {
        case "session.created":
            ready?.resume()
            ready = nil
        case "input_audio_buffer.speech_started":
            silenceSpeaker()
            emit(.speechStarted)
        case "input_audio_buffer.speech_stopped":
            emit(.speechStopped)
        case "conversation.item.input_audio_transcription.completed":
            emit(.heard(event["transcript"] as? String ?? ""))
        case "response.created":
            responseInFlight = true
        case "response.output_audio.delta":
            if let b64 = event["delta"] as? String, let pcm = Data(base64Encoded: b64) { play(pcm) }
        case "response.output_audio_transcript.done":
            emit(.replied(event["transcript"] as? String ?? ""))
        case "response.function_call_arguments.done":
            if event["name"] as? String == "resume" { resumeAsked = true }
        case "response.done":
            responseInFlight = false
            checkFinished()
            // If the engine never reports the audio as played, don't stay in
            // "answering" forever: finish once it should have played.
            let gen = generation
            DispatchQueue.main.asyncAfter(deadline: .now() + max(0, playsUntil.timeIntervalSinceNow) + 1.5) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, gen == self.generation, self.queuedBuffers > 0, !self.responseInFlight else { return }
                    self.queuedBuffers = 0
                    self.emit(.note("answer_finish_assumed"))
                    self.checkFinished()
                }
            }
        case "error":
            let detail = (event["error"] as? [String: Any])?["message"] as? String ?? text
            if ready != nil { fail(detail) } else { emit(.error(detail)) }
        default:
            break
        }
    }

    // MARK: - Speaker (main queue)

    @MainActor private func play(_ pcm: Data) {
        let frames = pcm.count / 2
        guard frames > 0, let buf = AVAudioPCMBuffer(pcmFormat: playback, frameCapacity: AVAudioFrameCount(frames)) else { return }
        buf.frameLength = AVAudioFrameCount(frames)
        let out = buf.floatChannelData![0]
        pcm.withUnsafeBytes { raw in
            let samples = raw.bindMemory(to: Int16.self)
            for i in 0..<frames { out[i] = Float(Int16(littleEndian: samples[i])) / 32768 }
        }
        if !answering {
            answering = true
            emit(.answerStarted)
        }
        queuedBuffers += 1
        playsUntil = max(playsUntil, Date()) + Double(frames) / playback.sampleRate
        #if targetEnvironment(simulator)
        // The simulator has no echo cancellation: the Mac's mic hears its
        // speakers and the model answers itself. On a phone, voice processing
        // cancels the echo, so the mic stays open and you can talk over it.
        let until = playsUntil + 0.6
        lock.withLock { muteUntil = until }
        #endif
        let gen = generation
        speaker.scheduleBuffer(buf, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, gen == self.generation else { return }
                    self.queuedBuffers -= 1
                    self.checkFinished()
                }
            }
        }
    }

    @MainActor private func silenceSpeaker() {
        lock.withLock { muteUntil = .distantPast }
        playsUntil = .distantPast
        generation += 1
        queuedBuffers = 0
        speaker.stop()
        speaker.play()
        if answering {
            answering = false
            emit(.answerFinished)
        }
    }

    /// Reports the end of an answer once it has finished playing, and only then
    /// asks to resume, so "Back to it." isn't cut off.
    @MainActor private func checkFinished() {
        guard !responseInFlight, queuedBuffers == 0 else { return }
        if answering {
            answering = false
            emit(.answerFinished)
        }
        if resumeAsked {
            resumeAsked = false
            emit(.resumeRequested)
        }
    }
}
