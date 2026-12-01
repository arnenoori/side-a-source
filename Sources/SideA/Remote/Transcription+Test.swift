import Foundation
import SideAProtocol

extension RemoteTranscription {
    /// Why Test didn't hear the phrase back, read as closely as the phone's key check reads it, so Settings can offer the
    /// one thing that fixes each.
    enum Problem: Equatable {
        /// OpenAI doesn't know the key, its account has no credit, or the key may not use the audio models.
        case key(CallKeyProblem)
        case unreachable, busy, noRecording
        /// Anything else, in dictation's own words (a model OpenAI doesn't have is one).
        case other(String)

        /// Nil for an answer that is not a refusal.
        init?(_ answer: OpenAITranscription.Answer) {
            switch OpenAIKeyCheck.failure(status: answer.status, body: answer.body) {
            case nil: return nil
            case .keyInvalid(let problem)?: self = .key(problem)
            case _? where answer.status == 429: self = .busy
            case _?:
                do throws(OpenAITranscription.Failure) {
                    _ = try OpenAITranscription.text(of: answer)
                    self = .other("OpenAI answered \(answer.status).")
                } catch {
                    self = Problem(error)
                }
            }
        }

        init(_ failure: OpenAITranscription.Failure) {
            switch failure {
            case .refused: self = .key(.wrong)
            case .unreachable: self = .unreachable
            case .noKey, .tooLong, .provider: self = .other(failure.message)
            }
        }

        /// Settings' own words, short enough for one line in the key's row; the phone's come from its routes.
        var message: String {
            switch self {
            case .key(.wrong): "OpenAI didn't recognize this key."
            case .key(.credit): "This OpenAI account has no credit."
            case .key(.permission): "This key can't use audio models."
            case .unreachable: "This Mac couldn't reach OpenAI."
            case .busy: "OpenAI is busy."
            case .noRecording: "This Mac couldn't make the test recording."
            case .other(let message): message
            }
        }

        /// For the log: never the provider's words, which could quote the request.
        var logName: String {
            switch self {
            case .key(let problem): "key refused: \(problem.rawValue)"
            case .unreachable: "unreachable"
            case .busy: "busy"
            case .noRecording: "no recording"
            case .other: "provider error"
            }
        }
    }

    static func outcome(_ answer: OpenAITranscription.Answer) -> Test {
        if let problem = Problem(answer) { return .failed(problem) }
        do throws(OpenAITranscription.Failure) {
            return .heard(try OpenAITranscription.text(of: answer))
        } catch {
            return .failed(Problem(error))
        }
    }
}
