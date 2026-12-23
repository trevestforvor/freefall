import AVFoundation
import Foundation

protocol HandsFreeTranscribing {
    func checkHealth() async throws
    func transcribe(pcm24: Data) async throws -> String
}

enum PhononError: LocalizedError {
    case unavailable, wrongModel, busy, invalidReply, audio

    var errorDescription: String? {
        switch self {
        case .unavailable: return "Phonon is unavailable on this Mac. Check the speech service on port 9877."
        case .wrongModel: return "The local speech service isn't running the expected Phonon 2.5 English profile."
        case .busy: return "Phonon is busy. Try speaking again in a moment."
        case .invalidReply: return "Phonon didn't return a valid transcript. Please try again."
        case .audio: return "Couldn't convert the microphone recording. Please try again."
        }
    }
}

/// No model discovery, hosted fallback, ambient credentials or redirects.
/// Only complete utterances are passed to the local service.
struct PhononTranscriber: HandsFreeTranscribing {
    private static let healthURL = URL(string: "http://127.0.0.1:9877/health")!
    private static let speechURL = URL(string: "http://127.0.0.1:9877/v1/audio/transcriptions")!
    private static let model = "phonon-2"
    private struct Health: Decodable {
        let status, model, profile: String
    }
    private struct Final: Decodable { let text: String }
    private final class LocalOnly: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    typealias Transport = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)
    private let send: Transport

    init() { send = { try await Self.fetch($0) } }
    init(send: @escaping Transport) { self.send = send }

    static func configuration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 5
        config.timeoutIntervalForResource = 6
        config.waitsForConnectivity = false
        return config
    }

    private static func fetch(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let session = URLSession(configuration: configuration())
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(for: request, delegate: LocalOnly())
        guard let http = response as? HTTPURLResponse else { throw PhononError.invalidReply }
        var data = Data()
        for try await byte in bytes {
            guard data.count < 65_536 else { throw PhononError.invalidReply }
            data.append(byte)
        }
        return (data, http)
    }

    private func perform(_ request: URLRequest) async throws -> Data {
        try Task.checkCancellation()
        let (data, response) = try await send(request)
        try Task.checkCancellation()
        guard response.url == request.url else { throw PhononError.invalidReply }
        switch response.statusCode {
        case 200: return data
        case 429, 503: throw PhononError.busy
        default: throw PhononError.unavailable
        }
    }

    func checkHealth() async throws {
        let data = try await perform(URLRequest(url: Self.healthURL, timeoutInterval: 1.5))
        guard let health = try? JSONDecoder().decode(Health.self, from: data),
              health.status == "ok", health.model == Self.model,
              health.profile == "five-value-25-en" else { throw PhononError.wrongModel }
    }

    func transcribe(pcm24: Data) async throws -> String {
        // A different service may have taken the port since the user armed.
        try await checkHealth()
        let request = try Self.request(pcm24: pcm24)
        let data = try await perform(request)
        guard let result = try? JSONDecoder().decode(Final.self, from: data) else {
            throw PhononError.invalidReply
        }
        return result.text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func request(pcm24: Data) throws -> URLRequest {
        let boundary = "Freefall-\(UUID().uuidString)"
        var body = Data()
        func line(_ value: String) { body.append(contentsOf: (value + "\r\n").utf8) }
        for (name, value) in [("model", model), ("response_format", "json")] {
            line("--\(boundary)")
            line("Content-Disposition: form-data; name=\"\(name)\"")
            line("")
            line(value)
        }
        line("--\(boundary)")
        line("Content-Disposition: form-data; name=\"file\"; filename=\"speech.wav\"")
        line("Content-Type: audio/wav")
        line("")
        body.append(try wav(pcm24: pcm24))
        line("")
        line("--\(boundary)--")
        var request = URLRequest(url: speechURL, timeoutInterval: 5)
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        return request
    }

    /// Resample the complete utterance in one pass so filter state and fractional
    /// samples span microphone packet boundaries. No microphone data touches disk.
    static func wav(pcm24: Data) throws -> Data {
        guard !pcm24.isEmpty, pcm24.count.isMultiple(of: 2), pcm24.count <= 31 * 48_000,
              let source = AppleOnDeviceSpeech.buffer(pcm24),
              let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000,
                                         channels: 1, interleaved: true),
              let converter = AVAudioConverter(from: source.format, to: format),
              let dest = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: source.frameLength) else {
            throw PhononError.audio
        }
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: dest, error: &error) { _, out in
            if supplied {
                out.pointee = .endOfStream
                return nil
            }
            supplied = true
            out.pointee = .haveData
            return source
        }
        guard status != .error, error == nil, dest.frameLength > 0, let samples = dest.int16ChannelData else {
            throw PhononError.audio
        }
        let length = dest.frameLength * 2
        var data = Data(capacity: Int(length) + 44)
        func tag(_ text: String) { data.append(contentsOf: text.utf8) }
        func number<T: FixedWidthInteger>(_ n: T) {
            withUnsafeBytes(of: n.littleEndian) { data.append(contentsOf: $0) }
        }
        tag("RIFF")
        number(UInt32(36 + length))
        tag("WAVEfmt ")
        number(UInt32(16))
        number(UInt16(1))
        number(UInt16(1))
        number(UInt32(16_000))
        number(UInt32(32_000))
        number(UInt16(2))
        number(UInt16(16))
        tag("data")
        number(length)
        data.append(UnsafeRawPointer(samples[0]).assumingMemoryBound(to: UInt8.self), count: Int(length))
        return data
    }
}
