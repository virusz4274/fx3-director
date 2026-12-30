import Foundation

/// A display name is never a key. Different accounts may expose different aliases or efforts.
public struct AIModel: Equatable, Sendable {
    public let id: String
    public let invocation: String?
    public let label: String
    public let resolved: String?
    public let isDefault: Bool
    public let efforts: [String]
    public let defaultEffort: String?
    public let supportsText: Bool
    public let imageLimit: Int
    public let structuredOutput: Bool

    public init(id: String, invocation: String?, label: String, resolved: String? = nil,
                isDefault: Bool = false, efforts: [String] = [], defaultEffort: String? = nil,
                supportsText: Bool = true, imageLimit: Int, structuredOutput: Bool = true) {
        self.id = id
        self.invocation = invocation
        self.label = label
        self.resolved = resolved
        self.isDefault = isDefault
        self.efforts = efforts
        self.defaultEffort = defaultEffort
        self.supportsText = supportsText
        self.imageLimit = imageLimit
        self.structuredOutput = structuredOutput
    }
}

public struct AISelection: Codable, Equatable, Sendable {
    public let provider: String
    /// nil follows the provider default on the next job.
    public var modelID: String?
    public var effort: String?

    public init(provider: String, modelID: String? = nil, effort: String? = nil) {
        self.provider = provider
        self.modelID = modelID
        self.effort = effort
    }
}

public enum AdvisorTask: CaseIterable, Sendable {
    case script, look, direction, review, drift

    public var images: ClosedRange<Int> {
        switch self {
        case .script: return 0...1
        case .direction, .review: return 1...3
        case .look, .drift: return 1...1
        }
    }
}

public struct AIPermissions: Codable, Equatable, Sendable {
    public var text = false
    public var stills = false
    public var scriptImage = false
    public var background = false
    public init() {}

    public func allows(_ task: AdvisorTask, images: Int) -> Bool {
        text && task.images.contains(images) && (images == 0 || stills)
            && (task != .script || images == 0 || scriptImage)
            && (task != .drift || background)
    }
}

public enum AIError: Error, LocalizedError, Equatable, Sendable {
    case disabled, permission, checking, missing, signedOut, catalog, retired, effort, unsupported
    case accountChanged, rerouted, protocolFailure, invalidAnswer, unsafeRuntime, timeout, quota, request

    public var errorDescription: String? {
        switch self {
        case .disabled: return "In Director, open AI off and choose Codex or Claude Code."
        case .permission: return "In Director, open AI sharing. Choose Text & preview for direction or Text only for scripts."
        case .checking: return "Wait for the sign-in check to finish, then try again."
        case .missing: return "Check that the selected AI app is installed on this Mac."
        case .signedOut: return "Sign in to the selected AI on this Mac, then choose Refresh models in Director."
        case .catalog: return "The model list is unavailable or empty. Refresh it before continuing."
        case .retired: return "The saved model is unavailable. Choose another model."
        case .effort: return "The selected effort is unavailable. Select a supported effort."
        case .unsupported: return "The selected model cannot handle this task or the requested images."
        case .accountChanged: return "The AI account or installation changed. Check the account, then choose what to share in Director → AI sharing."
        case .rerouted: return "The provider changed models. The result was discarded."
        case .protocolFailure: return "The provider returned an unexpected message. Check its version."
        case .invalidAnswer: return "The proposed answer did not match the requested format."
        case .unsafeRuntime: return "The provider could not run with tools and extensions disabled."
        case .timeout: return "The AI provider timed out."
        case .quota: return "The provider reached a usage limit."
        case .request: return "The request failed. Check the selected provider and refresh models."
        }
    }
}

public struct AIModelCatalog: Sendable {
    public let provider: String
    /// Opaque comparison key. Never render account details in prompts.
    public let scope: String
    public let models: [AIModel]
    public let fetchedAt: Date
    public let defaultOnly: Bool

    public init(provider: String, scope: String, models: [AIModel], fetchedAt: Date = Date(), defaultOnly: Bool = false) throws {
        guard !models.isEmpty, Set(models.map(\.id)).count == models.count,
              models.allSatisfy({ !$0.id.isEmpty && !$0.label.isEmpty && $0.invocation != "" }) else {
            throw AIError.catalog
        }
        self.provider = provider
        self.scope = scope
        self.models = models
        self.fetchedAt = fetchedAt
        self.defaultOnly = defaultOnly
    }

    public func resolve(_ selection: AISelection) throws -> AIModel {
        guard selection.provider == provider else { throw AIError.accountChanged }
        let matches = models.filter { entry in selection.modelID.map { $0 == entry.id } ?? entry.isDefault }
        guard matches.count == 1, let model = matches.first else { throw AIError.retired }
        if let effort = selection.effort, !model.efforts.contains(effort) { throw AIError.effort }
        return model
    }
}

/// Resolve an alias once. A later turn may narrow it to the model actually reported by the CLI.
public struct AIJob: Sendable {
    public let selection: AISelection
    public let model: AIModel
    public let scope: String
    public private(set) var reportedModel: String?

    public init(selection: AISelection, catalog: AIModelCatalog) throws {
        self.selection = selection
        model = try catalog.resolve(selection)
        scope = catalog.scope
    }

    public func check(_ task: AdvisorTask, images: Int, permissions: AIPermissions) throws {
        guard task.images.contains(images), model.supportsText,
              model.structuredOutput, images <= model.imageLimit else { throw AIError.unsupported }
        guard permissions.allows(task, images: images) else { throw AIError.permission }
    }

    public mutating func accept(reported: String?) throws {
        guard let reported else { return }
        if let expected = reportedModel ?? model.resolved, expected != reported { throw AIError.rerouted }
        reportedModel = reported
    }
}
