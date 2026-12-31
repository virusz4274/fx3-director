import Combine
import Foundation
import StudioCore
#if canImport(FoundationModels) && compiler(>=6.2)
import FoundationModels
#endif

/// Only numbered passages and recent speech leave the playback engine. A matcher
/// can vote for a passage or wait. It has no access to playback or the recorder.
@MainActor protocol PrompterSemanticMatcher: AnyObject {
    func prepare() async throws
    func match(_ request: PrompterMatchRequest) async throws -> Int
    func stop()
}

struct PrompterMatchPrompt {
    let system: String
    let user: String
    private let count: Int
    private let confirmation: Int?

    init(_ request: PrompterMatchRequest, verifyChoice: Bool = false) {
        let passages = request.candidates.prefix(5)
        if verifyChoice, let choice = request.confirmation, choice > 0, choice <= passages.count {
            // Asking the Apple model to pick twice from the same list can
            // repeat a guess on a tangent. Verify just the candidate instead.
            confirmation = choice
            count = 1
            system = "Decide if the speaker is communicating the same idea as the script. Return 1 if the speaker is paraphrasing the specific idea despite different wording. Return 0 if they are saying something different, sharing only a topic, still getting started or unclear. A single digit only."
            user = "Script: \(passages[choice - 1].prefix(480))\nSpeaker: \(request.transcript.suffix(640))"
            return
        }
        confirmation = nil
        count = passages.count
        let lines = passages.enumerated().map { index, text in
            "\(index + 1). \(text.prefix(480))"
        }
        system = """
        Which script line best matches the idea the speaker is conveying so far? Allow paraphrases, unfinished speech and minor transcription errors. Match a specific action or claim, not just a subject. Choose 0 for vague remarks, asides, reversed meaning or uncertainty. Return one digit only.
        0. Wait — insufficient evidence, different idea, or uncertain.
        """ + "\n" + lines.joined(separator: "\n")
        user = "Speaker: " + request.transcript.suffix(640)
    }

    func choice(_ raw: String) -> Int {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.utf8.count == 1, let answer = Int(value), (0...count).contains(answer) else { return 0 }
        return answer == 1 ? (confirmation ?? 1) : answer
    }
}

enum PrompterMatcherError: Error { case unavailable }

@MainActor final class ApplePrompterMatcher: PrompterSemanticMatcher {
    static var available: Bool {
        #if canImport(FoundationModels) && compiler(>=6.2)
        if #available(macOS 26, *) { return SystemLanguageModel.default.isAvailable }
        #endif
        return false
    }

    private var failures = 0

    func prepare() async throws {
        guard Self.available else { throw PrompterMatcherError.unavailable }
        #if canImport(FoundationModels) && compiler(>=6.2)
        if #available(macOS 26, *) {
            LanguageModelSession(model: SystemLanguageModel.default).prewarm()
        }
        #endif
    }

    func match(_ request: PrompterMatchRequest) async throws -> Int {
        #if canImport(FoundationModels) && compiler(>=6.2)
        if #available(macOS 26, *), Self.available {
            let prompt = PrompterMatchPrompt(request, verifyChoice: true)
            // Independent sessions avoid accumulating scripts or previous answers.
            let session = LanguageModelSession(model: SystemLanguageModel.default, instructions: prompt.system)
            do {
                let response = try await session.respond(to: prompt.user, options: GenerationOptions(
                    samplingMode: .greedy, maximumResponseTokens: 8))
                failures = 0
                return prompt.choice(response.content)
            } catch {
                try Task.checkCancellation()
                // Consecutive revisions of a declined utterance should all hold.
                #if compiler(>=6.4)
                if #available(macOS 27, *), let refusal = error as? LanguageModelError {
                    switch refusal {
                    case .guardrailViolation, .refusal: return 0
                    default: break
                    }
                }
                #endif
                // The macOS 26 Foundation Models interface reports the older error type.
                if let refusal = error as? LanguageModelSession.GenerationError {
                    switch refusal {
                    case .guardrailViolation, .refusal: return 0
                    default: break
                    }
                }
                failures += 1
                if failures < 3, Self.available { return 0 }
            }
        }
        #endif
        throw PrompterMatcherError.unavailable
    }

    func stop() {}
}

@MainActor final class GemmaPrompterMatcher: PrompterSemanticMatcher {
    private let runtime: GemmaRuntime
    private let model: PrompterIntelligence
    private let models: PrompterModels

    init(_ model: PrompterIntelligence, models: PrompterModels, runtime: GemmaRuntime) {
        self.model = model
        self.models = models
        self.runtime = runtime
    }

    func prepare() async throws {
        let url = try await models.verifiedURL(for: model)
        try Task.checkCancellation()
        try await runtime.prepare(modelURL: url)
    }

    func match(_ request: PrompterMatchRequest) async throws -> Int {
        let prompt = PrompterMatchPrompt(request)
        let raw = try await runtime.answer(system: prompt.system, user: prompt.user)
        return prompt.choice(raw)
    }

    func stop() { runtime.stop() }
}

/// One model per reader. Keep at most the newest pending snapshot while the
/// current lookup finishes. Voice tracking never waits for this queue.
@MainActor final class PrompterHybrid: ObservableObject {
    enum State: Equatable {
        case idle, preparing, ready, fallback(String)
    }
    typealias Factory = @MainActor (PrompterIntelligence, PrompterModels) -> any PrompterSemanticMatcher

    @Published private(set) var state = State.idle
    private(set) var model = PrompterIntelligence.regular
    var onChoice: ((Int, PrompterMatchRequest) -> Void)?
    private let factory: Factory
    private var matcher: (any PrompterSemanticMatcher)?
    private var preparation: Task<Void, Never>?
    private var lookup: Task<Void, Never>?
    private var pending: PrompterMatchRequest?
    private var pressure: DispatchSourceMemoryPressure?

    init(factory: Factory? = nil) {
        self.factory = factory ?? { choice, models in
            if choice.isGemma { return GemmaPrompterMatcher(choice, models: models, runtime: GemmaRuntime()) }
            return ApplePrompterMatcher()
        }
    }

    func prepare(_ choice: PrompterIntelligence, models: PrompterModels) {
        if model == choice, matcher != nil { return }
        stop()
        guard choice != .regular else { return }
        model = choice
        let engine = factory(choice, models)
        matcher = engine
        state = .preparing
        if choice.isGemma {
            let source = DispatchSource.makeMemoryPressureSource(eventMask: .critical, queue: .main)
            source.setEventHandler { [weak self, weak engine] in
                guard let self, let engine, self.matcher === engine else { return }
                self.fallback("Memory is low.")
            }
            pressure = source
            source.resume()
        }
        preparation = Task { [weak self] in
            do {
                try Task.checkCancellation()
                try await engine.prepare()
                guard !Task.isCancelled, let self, matcher === engine else { return }
                preparation = nil
                state = .ready
            } catch {
                guard !Task.isCancelled, let self, matcher === engine else { return }
                fallback("Couldn’t prepare \(choice.title).")
            }
        }
    }

    func submit(_ request: PrompterMatchRequest) {
        guard state == .ready, let engine = matcher else { return }
        if lookup != nil { pending = request; return }
        lookup = Task { [weak self] in
            do {
                try Task.checkCancellation()
                let result = try await engine.match(request)
                guard !Task.isCancelled, let self, matcher === engine else { return }
                lookup = nil
                onChoice?(result, request)
                if let next = pending {
                    pending = nil
                    submit(next)
                }
            } catch {
                guard !Task.isCancelled, let self, matcher === engine else { return }
                fallback("Hybrid tracking stopped.")
            }
        }
    }

    func reset() {
        pending = nil
        lookup?.cancel()
        lookup = nil
    }

    func stop() {
        reset()
        pressure?.cancel()
        pressure = nil
        preparation?.cancel()
        preparation = nil
        matcher?.stop()
        matcher = nil
        model = .regular
        state = .idle
    }

    private func fallback(_ reason: String) {
        stop()
        state = .fallback(reason)
    }
}
