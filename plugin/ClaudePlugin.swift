import Foundation
import SwiftUI
import Security
import TypeWhisperPluginSDK

// MARK: - Claude Code credentials (read fresh from the Keychain)

/// Reads the Claude Code subscription OAuth token from the macOS Keychain. The
/// token is created and refreshed by Claude Code; the first read from this
/// plugin triggers a one-time macOS approval prompt ("Always Allow").
enum ClaudeCredentials {
    private static let lock = NSLock()
    private static var cached: String?

    static func accessToken(forceRefresh: Bool = false) throws -> String {
        lock.lock(); defer { lock.unlock() }
        if !forceRefresh, let cached { return cached }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "Claude Code-credentials",
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else {
            throw ClaudeError.noCredentials(status)
        }
        guard let json = try? JSONSerialization.jsonObject(with: data),
              let token = findToken(json) else {
            throw ClaudeError.tokenNotFound
        }
        cached = token
        return token
    }

    private static func findToken(_ obj: Any) -> String? {
        if let dict = obj as? [String: Any] {
            if let t = dict["accessToken"] as? String, !t.isEmpty { return t }
            for (_, v) in dict { if let t = findToken(v) { return t } }
        }
        return nil
    }
}

enum ClaudeError: LocalizedError {
    case noCredentials(OSStatus)
    case tokenNotFound
    var errorDescription: String? {
        switch self {
        case .noCredentials(let s):
            return "Couldn't read the Claude Code token from the Keychain (status \(s)). Open Claude Code once and approve Keychain access."
        case .tokenNotFound:
            return "The Claude Code Keychain entry didn't contain an accessToken."
        }
    }
}

// MARK: - Claude voice WebSocket (realtime streaming)

/// A single live transcription session streaming 16 kHz mono PCM to Claude's
/// speech-to-text WebSocket (Deepgram nova-3 behind Anthropic OAuth). Audio is
/// forwarded in capture order through an `AsyncStream`, with `KeepAlive` sent
/// before any audio so Claude never sees frames out of order.
final class ClaudeLiveSession: LiveTranscriptionSession, @unchecked Sendable {
    private let ws: URLSessionWebSocketTask
    private let onProgress: @Sendable (String) -> Bool
    private let audio: AsyncStream<Data>
    private let audioIn: AsyncStream<Data>.Continuation
    private var sendTask: Task<Void, Never>?
    private var receiveTask: Task<Void, Never>?

    // Only touched by `receiveLoop` (a single task); `finish()` reads them only
    // after awaiting that task, so no locking is needed.
    private var segments: [String] = []
    private var current = ""

    init(token: String, onProgress: @escaping @Sendable (String) -> Bool) {
        self.onProgress = onProgress

        var comps = URLComponents(string: "wss://api.anthropic.com/api/ws/speech_to_text/voice_stream")!
        comps.queryItems = [
            .init(name: "encoding", value: "linear16"),
            .init(name: "sample_rate", value: "16000"),
            .init(name: "channels", value: "1"),
            .init(name: "endpointing_ms", value: "300"),
            .init(name: "utterance_end_ms", value: "1000"),
            .init(name: "language", value: "en"),
            .init(name: "use_conversation_engine", value: "true"),
            .init(name: "stt_provider", value: "deepgram-nova3"),
        ]
        var req = URLRequest(url: comps.url!)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("claude-cli/2.1.187 (external, cli)", forHTTPHeaderField: "User-Agent")
        req.setValue("claude_code_cli", forHTTPHeaderField: "anthropic-client-platform")
        req.setValue("cli", forHTTPHeaderField: "x-app")
        ws = URLSession(configuration: .default).webSocketTask(with: req)

        (audio, audioIn) = AsyncStream.makeStream(of: Data.self)

        ws.resume()
        let socket = ws
        Task { try? await socket.send(.string(#"{"type":"KeepAlive"}"#)) }
        sendTask = Task { [audio] in
            for await chunk in audio { try? await socket.send(.data(chunk)) }
        }
        receiveTask = Task { [weak self] in await self?.receiveLoop() }
    }

    // LiveTranscriptionSession
    func appendAudio(samples: [Float]) async throws {
        var pcm = Data(capacity: samples.count * 2)
        for s in samples {
            let clamped = max(-1.0, min(1.0, s))
            var v = Int16(clamped * 32767.0).littleEndian
            withUnsafeBytes(of: &v) { pcm.append(contentsOf: $0) }
        }
        audioIn.yield(pcm)
    }

    func finish() async throws -> PluginTranscriptionResult {
        audioIn.finish()
        await sendTask?.value
        try? await ws.send(.string(#"{"type":"CloseStream"}"#))
        await receiveTask?.value
        var segs = segments
        if !current.isEmpty { segs.append(current) }
        let text = segs.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        return PluginTranscriptionResult(text: text)
    }

    func cancel() async {
        audioIn.finish()
        receiveTask?.cancel()
        ws.cancel(with: .goingAway, reason: nil)
    }

    private func receiveLoop() async {
        while true {
            let message: URLSessionWebSocketTask.Message
            do { message = try await ws.receive() } catch { break }
            guard case .string(let text) = message,
                  let data = text.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                continue
            }
            switch obj["type"] as? String {
            case "TranscriptText":
                current = (obj["data"] as? String) ?? current
                _ = onProgress((segments + [current]).joined(separator: " "))
            case "TranscriptEndpoint":
                if !current.isEmpty { segments.append(current); current = "" }
            default:
                break
            }
        }
    }
}

// MARK: - Plugin

@objc(ClaudePlugin)
final class ClaudePlugin: NSObject, LiveTranscriptionCapablePlugin, @unchecked Sendable {
    static let pluginId = "com.claudeproxy.claude-stt"
    static let pluginName = "Claude (subscription)"

    private var host: HostServices?
    required override init() { super.init() }
    func activate(host: HostServices) { self.host = host }
    func deactivate() { host = nil }

    // TranscriptionEnginePlugin
    var providerId: String { "claude-stt" }
    var providerDisplayName: String { "Claude (subscription)" }
    var isConfigured: Bool { (try? ClaudeCredentials.accessToken()) != nil }
    var transcriptionModels: [PluginModelInfo] {
        [PluginModelInfo(id: "claude-voice", displayName: "Claude Voice (nova-3)")]
    }
    var selectedModelId: String? { "claude-voice" }
    func selectModel(_ modelId: String) {}
    var supportsTranslation: Bool { false }
    var supportsStreaming: Bool { true }
    var supportedLanguages: [String] { ["en"] }

    // LiveTranscriptionCapablePlugin — the realtime path (used while you speak).
    func createLiveTranscriptionSession(
        language: String?,
        translate: Bool,
        prompt: String?,
        onProgress: @Sendable @escaping (String) -> Bool
    ) async throws -> any LiveTranscriptionSession {
        let token = try ClaudeCredentials.accessToken()
        return ClaudeLiveSession(token: token, onProgress: onProgress)
    }

    // Batch fallback (used when live preview is off). Streams the finished clip
    // to Claude at realtime pace, since Claude's endpoint truncates a fast dump.
    func transcribe(audio: AudioData, language: String?, translate: Bool, prompt: String?) async throws -> PluginTranscriptionResult {
        try await transcribe(audio: audio, language: language, translate: translate, prompt: prompt) { _ in true }
    }

    func transcribe(audio: AudioData, language: String?, translate: Bool, prompt: String?,
                    onProgress: @Sendable @escaping (String) -> Bool) async throws -> PluginTranscriptionResult {
        let token = try ClaudeCredentials.accessToken()
        let session = ClaudeLiveSession(token: token, onProgress: onProgress)
        // Feed ~100 ms windows at realtime so the conversation engine keeps up.
        let window = 1600 // samples @ 16 kHz = 100 ms
        var i = 0
        while i < audio.samples.count {
            let end = min(i + window, audio.samples.count)
            try await session.appendAudio(samples: Array(audio.samples[i..<end]))
            try? await Task.sleep(nanoseconds: 100 * 1_000_000)
            i = end
        }
        return try await session.finish()
    }
}
