import Foundation

struct Episode: Codable, Hashable, Identifiable {
    var id: String { audioURL }
    let show: String
    let title: String
    let speakers: String
    let audioURL: String
    let durationSeconds: Double
    let published: String

    enum CodingKeys: String, CodingKey {
        case show, title, speakers, published
        case audioURL = "audio_url"
        case durationSeconds = "duration_seconds"
    }
}

/// One tap of Talk: what happened, how long each switch took, and what the model heard.
struct TalkRecord: Codable, Identifiable {
    struct Mark: Codable, Hashable {
        let name: String
        let ms: Int
    }

    var id = UUID()
    var startedAt = Date()
    var show = ""
    var episodeTitle = ""
    var positionSeconds = 0.0
    var speedKmh: Double?
    /// Routes are "PortType: Port name", for example "BluetoothHFP: Model Y".
    var voiceInput = ""
    var voiceOutput = ""
    var voiceSampleRate = 0.0
    var resumedOutput = ""
    /// Loudest mic level seen, 0 (silence, -50 dBFS) to 1 (-10 dBFS); near 0 means the mic heard nothing.
    var micPeak: Double?
    /// True when Talk used a voice session opened ahead of time.
    var warmSession: Bool?
    var marks: [Mark] = []
    var heard: [String] = []
    var replies: [String] = []
    var errors: [String] = []
    var endedBy = ""
    var recordingFile: String?

    func ms(_ name: String) -> Int? { marks.first { $0.name == name }?.ms }

    /// Tap to the chime that says "speak now".
    var toListening: Int? { ms("listening") }
    /// Resume request to the podcast audibly playing again.
    var backToPodcast: Int? {
        guard let a = ms("resume_requested"), let b = ms("playing") else { return nil }
        return b - a
    }
}

enum Settings {
    static let defaultServer = "https://lox-talkback.fly.dev"
    static let defaultFeed = "https://api.substack.com/feed/podcast/69345.rss"

    static var server: String { UserDefaults.standard.string(forKey: "server") ?? defaultServer }
    /// Release builds carry the token from the TALKBACK_TOKEN build setting; the field in the app overrides it.
    static let builtInToken = Bundle.main.object(forInfoDictionaryKey: "TalkbackToken") as? String ?? ""
    static var token: String {
        let saved = UserDefaults.standard.string(forKey: "token") ?? ""
        return saved.isEmpty ? builtInToken : saved
    }
}

struct API {
    struct Failure: LocalizedError {
        let errorDescription: String?
    }

    struct RealtimeToken: Decodable {
        let value: String
        let model: String
    }

    var base: String = Settings.server
    var token: String = Settings.token

    private func request(_ path: String, method: String = "GET", body: Data? = nil) throws -> URLRequest {
        guard let url = URL(string: base.trimmingCharacters(in: .whitespaces) + path) else {
            throw Failure(errorDescription: "Bad server URL")
        }
        var req = URLRequest(url: url, timeoutInterval: 20)
        req.httpMethod = method
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let body {
            req.httpBody = body
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return req
    }

    private func send(_ req: URLRequest) async throws -> Data {
        let (data, resp) = try await URLSession.shared.data(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            throw Failure(errorDescription: "Server returned \(status): \(text)")
        }
        return data
    }

    func episodes(feed: String) async throws -> [Episode] {
        var c = URLComponents()
        c.queryItems = [URLQueryItem(name: "feed", value: feed)]
        let data = try await send(request("/episodes?" + (c.percentEncodedQuery ?? "")))
        struct Response: Decodable { let episodes: [Episode] }
        return try JSONDecoder().decode(Response.self, from: data).episodes
    }

    func mintToken(episode: Episode?, position: Double) async throws -> RealtimeToken {
        let body: [String: Any] = [
            "show": episode?.show ?? "",
            "title": episode?.title ?? "",
            "speakers": episode?.speakers ?? "",
            "position_seconds": position.isFinite ? position : 0,
            "duration_seconds": episode?.durationSeconds ?? 0,
        ]
        let data = try await send(request("/realtime/token", method: "POST", body: try JSONSerialization.data(withJSONObject: body)))
        return try JSONDecoder().decode(RealtimeToken.self, from: data)
    }

    func upload(_ record: TalkRecord) async throws {
        _ = try await send(request("/spike/reports", method: "POST", body: try SpikeLog.encoder.encode(record)))
    }
}

/// Keeps every Talk record and a plain event log in the app's Documents folder.
@MainActor @Observable
final class SpikeLog {
    static let shared = SpikeLog()

    static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return e
    }()

    static let documents = URL.documentsDirectory
    static let recordsURL = documents.appending(path: "talks.json")
    static let eventsURL = documents.appending(path: "events.log")

    private(set) var records: [TalkRecord] = []
    private(set) var events: [String] = []

    private init() {
        if let data = try? Data(contentsOf: Self.recordsURL) {
            let d = JSONDecoder()
            d.dateDecodingStrategy = .iso8601
            records = (try? d.decode([TalkRecord].self, from: data)) ?? []
        }
        if let text = try? String(contentsOf: Self.eventsURL, encoding: .utf8) {
            events = text.split(separator: "\n").map(String.init)
        }
    }

    func save(_ record: TalkRecord) {
        records.append(record)
        try? Self.encoder.encode(records).write(to: Self.recordsURL)
        Task { try? await API().upload(record) }
    }

    /// Logs anything worth reading later, such as route changes and steering-wheel commands.
    func event(_ text: String) {
        let line = "\(Date().formatted(.iso8601.time(includingFractionalSeconds: true))) \(text)"
        events.append(line)
        if let handle = try? FileHandle(forWritingTo: Self.eventsURL) {
            handle.seekToEndOfFile()
            handle.write(Data((line + "\n").utf8))
            try? handle.close()
        } else {
            try? Data((line + "\n").utf8).write(to: Self.eventsURL)
        }
    }
}
