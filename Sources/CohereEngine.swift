import CohereASR
import Foundation
import MacWisprCore

/// Cohere Transcribe 2 Nano on mlx-asm (our C + Metal engine), inside the app.
/// Calls are serialized: the C handle is not thread-safe.
final class CohereEngine: @unchecked Sendable {
    struct EngineError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private let lock = NSLock()
    private var model: OpaquePointer?

    init(directory: URL) throws {
        guard let opened = cohere_asr_open(directory.path) else {
            throw EngineError(message: "Cohere Nano: \(Self.lastError)")
        }
        model = opened
    }

    deinit { close() }

    func close() {
        lock.lock(); defer { lock.unlock() }
        cohere_asr_close(model)
        model = nil
    }

    /// "metal3", "metal4" or "metal4+mpp-q8" (for diagnostics).
    var backendName: String {
        lock.lock(); defer { lock.unlock() }
        guard let model else { return "closed" }
        return String(cString: cohere_asr_backend_name(model))
    }

    /// 16 kHz mono samples. Longer clips are split inside the engine.
    func transcribe(samples: [Float], language: String?) throws -> String {
        guard SpeechGate.mayContainSpeech(samples) else { return "" }
        lock.lock(); defer { lock.unlock() }
        guard let model else { throw EngineError(message: "Cohere Nano is not loaded") }

        var out: UnsafeMutablePointer<CChar>?
        let status = CohereNanoPack.languageOption(language).withCString { lang in
            "clean".withCString { mode in
                var options = CohereAsrOptions(language: lang, mode: mode, punctuation: 1)
                return cohere_asr_transcribe(model, samples, samples.count, &options, &out)
            }
        }
        defer { cohere_asr_free_text(out) }
        guard status == 0, let out else { throw EngineError(message: "Cohere Nano: \(Self.lastError)") }
        return String(cString: out).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static var lastError: String {
        let text = String(cString: cohere_asr_last_error())
        return text.isEmpty ? "unknown error" : text
    }
}
