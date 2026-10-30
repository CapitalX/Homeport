import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

/// Apple's on-device Foundation Model, behind the same synchronous
/// `complete(system:user:)` shape as the HTTP client in `LocalLLM`.
///
/// Optional local inference; prompt sizes follow `LocalLLM.budget`.
enum OnDeviceLLM {

    /// Human-readable, for `bridge_ping`. "available" or the reason it is not.
    static var availability: String {
        #if canImport(FoundationModels)
        guard #available(macOS 26.0, *) else { return "unavailable: needs macOS 26" }
        switch SystemLanguageModel.default.availability {
        case .available:
            return "available"
        case .unavailable(let reason):
            switch reason {
            case .deviceNotEligible:          return "unavailable: device not eligible for Apple Intelligence"
            case .appleIntelligenceNotEnabled: return "unavailable: Apple Intelligence is turned off"
            case .modelNotReady:              return "unavailable: model still downloading"
            @unknown default:                 return "unavailable: \(reason)"
            }
        }
        #else
        return "unavailable: built without FoundationModels"
        #endif
    }

    static func complete(system: String, user: String, maxTokens: Int,
                         temperature: Double) throws -> String {
        #if canImport(FoundationModels)
        guard #available(macOS 26.0, *) else {
            throw ToolError("The on-device model needs macOS 26.")
        }
        guard case .available = SystemLanguageModel.default.availability else {
            throw ToolError("The on-device model is \(availability).")
        }

        // A fresh session per call: callers are stateless map/reduce steps,
        // and a reused session would spend the small window on old turns.
        let session = LanguageModelSession(instructions: system)
        let options = GenerationOptions(temperature: temperature,
                                        maximumResponseTokens: maxTokens)

        // Handlers run synchronously on the bridge's serial queue. The model
        // call is async and runs on the cooperative pool, never on that queue,
        // so blocking here cannot deadlock it.
        var result: Result<String, Error>?
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            do {
                let response = try await session.respond(to: user, options: options)
                result = .success(response.content)
            } catch {
                result = .failure(error)
            }
            done.signal()
        }
        done.wait()

        switch result {
        case .success(let text)?:
            return text
        case .failure(let error)?:
            throw ToolError(describe(error))
        case nil:
            throw ToolError("The on-device model finished without a result.")
        }
        #else
        throw ToolError("This build has no FoundationModels support.")
        #endif
    }

    #if canImport(FoundationModels)
    @available(macOS 26.0, *)
    private static func describe(_ error: Error) -> String {
        guard let e = error as? LanguageModelSession.GenerationError else {
            return "On-device model failed: \(error.localizedDescription)"
        }
        switch e {
        case .exceededContextWindowSize:
            return "On-device model: prompt exceeded its context window."
        case .guardrailViolation:
            return "On-device model declined the content (safety guardrail)."
        case .unsupportedLanguageOrLocale:
            return "On-device model does not support this language."
        case .assetsUnavailable:
            return "On-device model assets are unavailable."
        case .rateLimited:
            return "On-device model is rate limited."
        default:
            return "On-device model failed: \(e.localizedDescription)"
        }
    }
    #endif
}
