import AVFAudio
import SwiftUI

@main
struct TalkbackApp: App {
    @State private var player: PodcastPlayer
    @State private var talk: TalkController
    @State private var store = EpisodeStore()

    init() {
        let p = PodcastPlayer()
        _player = State(initialValue: p)
        _talk = State(initialValue: TalkController(player: p))
    }

    var body: some Scene {
        WindowGroup {
            HomeView(store: store, talk: talk)
        }
    }
}

/// Parked-only screen: pick and download an episode, set the server, read the log.
struct HomeView: View {
    @Bindable var store: EpisodeStore
    let talk: TalkController
    @State private var driving = false
    @AppStorage("feed") private var feed = Settings.defaultFeed
    @AppStorage("server") private var server = Settings.defaultServer
    @AppStorage("token") private var token = ""

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button {
                        driving = true
                    } label: {
                        Label("Open Drive view", systemImage: "car.fill")
                            .font(.title3.weight(.semibold))
                    }
                    .disabled(talk.player.episode == nil)
                    if let ep = talk.player.episode {
                        Text("\(ep.show): \(ep.title)").font(.footnote).foregroundStyle(.secondary)
                    }
                }

                Section("Episodes") {
                    if let error = store.error {
                        Text(error).foregroundStyle(.red).font(.footnote)
                    }
                    ForEach(store.episodes) { ep in
                        EpisodeRow(ep: ep, store: store, selected: ep.id == talk.player.episode?.id)
                    }
                }

                Section("Server") {
                    TextField("Feed URL", text: $feed)
                        .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                    TextField("Server", text: $server)
                        .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                    SecureField(Settings.builtInToken.isEmpty ? "App token" : "App token (built in)", text: $token)
                    Button("Load episodes") { Task { await store.load(feed: feed) } }
                }

                Section {
                    NavigationLink("Talk log (\(SpikeLog.shared.records.count))") { LogView() }
                }
            }
            .navigationTitle("Talkback")
            .refreshable { await store.load(feed: feed) }
        }
        .fullScreenCover(isPresented: $driving) { DriveView(talk: talk) }
        .onChange(of: store.selected, initial: true) { _, ep in
            guard let ep, store.isDownloaded(ep), ep.id != talk.player.episode?.id else { return }
            talk.player.load(ep, file: store.file(for: ep))
        }
        .task {
            // Ask now, while parked, so no permission prompt appears in the Drive view.
            talk.location.requestPermission()
            _ = await AVAudioApplication.requestRecordPermission()
            #if DEBUG
            // Screenshots in the simulator: -drive opens the Drive view, -phase picks its state.
            let args = UserDefaults.standard
            if args.bool(forKey: "drive") { driving = true }
            if let p = args.string(forKey: "phase") { talk.preview(p) }
            if args.bool(forKey: "autotalk") {
                try? await Task.sleep(for: .seconds(3))
                talk.talk()
            }
            #endif
            if store.episodes.isEmpty && !Settings.token.isEmpty { await store.load(feed: feed) }
        }
    }
}

private struct EpisodeRow: View {
    let ep: Episode
    let store: EpisodeStore
    let selected: Bool

    var body: some View {
        Button {
            if store.isDownloaded(ep) { store.selected = ep } else { store.download(ep) }
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(ep.title).foregroundStyle(.primary).lineLimit(2)
                    Text("\(ep.speakers) · \(Int(ep.durationSeconds / 60)) min")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if let p = store.progress[ep.id] {
                    ProgressView(value: p).frame(width: 44)
                } else if selected {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.tint)
                } else if store.isDownloaded(ep) {
                    Image(systemName: "arrow.down.circle.fill").foregroundStyle(.secondary)
                } else {
                    Image(systemName: "arrow.down.circle").foregroundStyle(.tint)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// Every Talk with its timings and what the model heard, for reading once parked.
struct LogView: View {
    private var log: SpikeLog { SpikeLog.shared }

    var body: some View {
        List {
            Section {
                ShareLink("Share talk log", item: SpikeLog.recordsURL)
                ShareLink("Share event log", item: SpikeLog.eventsURL)
            }
            ForEach(log.records.reversed()) { r in
                NavigationLink {
                    RecordView(record: r)
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(r.startedAt.formatted(date: .abbreviated, time: .shortened)).font(.headline)
                        Text(summary(r)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        if let q = r.heard.first { Text("“\(q)”").font(.footnote).lineLimit(2) }
                    }
                }
            }
            Section("Events") {
                ForEach(Array(log.events.suffix(200).reversed().enumerated()), id: \.offset) { _, line in
                    Text(line).font(.caption2.monospaced())
                }
            }
        }
        .navigationTitle("Talk log")
    }

    private func summary(_ r: TalkRecord) -> String {
        var parts: [String] = []
        if let s = r.speedKmh { parts.append("\(Int(s)) km/h") }
        if let t = r.toListening { parts.append("tap→listen \(t) ms") }
        if let b = r.backToPodcast { parts.append("back \(b) ms") }
        parts.append("ended: \(r.endedBy)")
        if !r.errors.isEmpty { parts.append("\(r.errors.count) error(s)") }
        return parts.joined(separator: " · ")
    }
}

private struct RecordView: View {
    let record: TalkRecord

    var body: some View {
        List {
            Section("Route") {
                LabeledContent("Voice in", value: record.voiceInput)
                LabeledContent("Voice out", value: record.voiceOutput)
                LabeledContent("Sample rate", value: "\(Int(record.voiceSampleRate)) Hz")
                LabeledContent("Resumed on", value: record.resumedOutput)
                if let s = record.speedKmh { LabeledContent("Speed", value: "\(Int(s)) km/h") }
                if let p = record.micPeak { LabeledContent("Mic peak", value: "\(Int(p * 100))%") }
            }
            Section("Timeline (ms from tap)") {
                ForEach(record.marks, id: \.self) { m in
                    LabeledContent(m.name, value: "\(m.ms)").font(.footnote.monospacedDigit())
                }
            }
            Section("Heard") { ForEach(record.heard, id: \.self) { Text($0) } }
            Section("Replied") { ForEach(record.replies, id: \.self) { Text($0) } }
            if !record.errors.isEmpty {
                Section("Errors") { ForEach(record.errors, id: \.self) { Text($0).foregroundStyle(.red) } }
            }
            if let file = record.recordingFile {
                Section("Mic recording") {
                    ShareLink(file, item: SpikeLog.documents.appending(path: file))
                }
            }
        }
        .navigationTitle(record.episodeTitle)
    }
}
