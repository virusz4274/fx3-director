import Foundation

public struct LightBaseline: Equatable, Sendable {
    public let bindings: [String: LightBinding]
    public let endpoints: [LightEndpoint]

    public init(bindings: [String: LightBinding], endpoints: [LightEndpoint]) {
        self.bindings = bindings
        self.endpoints = endpoints
    }

    public func endpoint(for role: String, automated: Bool = false) throws -> LightEndpoint {
        guard let binding = bindings[role], !automated || binding.allowsAI else {
            throw LightingError("This role has no authorised light.")
        }
        let matches = endpoints.filter { $0.id == binding.endpoint }
        guard !matches.isEmpty else { throw LightingError("Light disconnected.") }
        guard matches.count == 1, let endpoint = matches.first else { throw LightingError("Ambiguous light identity.") }
        return endpoint
    }

    public func snapshot() -> [SceneLight] {
        bindings.keys.sorted().compactMap { role in
            guard let target = try? endpoint(for: role), !target.reading.isEmpty,
                  (try? target.validate(target.reading)) != nil else { return nil }
            return SceneLight(role: role, change: target.reading)
        }
    }
}

public struct LightResult: Equatable, Sendable {
    public let id: UUID
    public let request: SceneLight
    public let before: LightEndpoint?
    public let receipt: LightReceipt

    /// A confirmed request can include values the lamp already had. Only
    /// fields observed both before and after a change belong in a restore.
    fileprivate var restoration: LightPatch {
        guard receipt.outcome == .confirmed, let before, let after = receipt.observed else { return .init() }
        var patch = request.change.previousValues(in: before.reading)
        if after.reading.brightness == nil || after.reading.brightness == patch.brightness { patch.brightness = nil }
        if after.reading.colour == nil || after.reading.colour == patch.colour { patch.colour = nil }
        // An explicit off state can be required to keep a brightness change
        // from powering on an endpoint that stayed off throughout (WLED).
        let keepOff = patch.power == false && patch.brightness != nil
        if after.reading.power == nil || (after.reading.power == patch.power && !keepOff) { patch.power = nil }
        return patch
    }
}

public struct LightReport: Equatable, Sendable {
    public let results: [LightResult]

    public var messages: [String] {
        results.map { "\($0.request.role) — \($0.receipt.detail)" }
    }

    public var hasRestorableChanges: Bool { results.contains { !$0.restoration.isEmpty } }

    /// Preserve earlier recovery only for an unchanged observation or an
    /// optional light skipped during planning. A missing reply is ambiguous.
    public var isUnchanged: Bool {
        results.allSatisfy { result in
            if result.receipt.outcome == .skipped && !result.request.required && result.before == nil { return true }
            return result.receipt.outcome == .confirmed && result.before != nil && result.receipt.observed == result.before
        }
    }

    public func requireSuccess() throws {
        if let failure = results.first(where: { $0.request.required && $0.receipt.outcome != .confirmed }) {
            throw LightingError("\(failure.request.role) — \(failure.receipt.detail)")
        }
    }

    /// A restore is a new, explicit plan. Never replay a value the adapter
    /// couldn't observe, or restore across a reconnect or subsequent edit.
    public func restorePlan(current: LightBaseline) throws -> LightPlan {
        try ScenePlanner.plan(restoreChanges(current: current), current: current)
    }

    public func restoreChanges(current: LightBaseline) throws -> [SceneLight] {
        try results.compactMap { result -> SceneLight? in
            let patch = result.restoration
            guard !patch.isEmpty, let before = result.before,
                  let after = result.receipt.observed else { return nil }
            let role = result.request.role
            guard try current.endpoint(for: role) == after, before.session == after.session else {
                throw LightingError("The light changed since the scene was applied.")
            }
            return .init(role: role, change: patch)
        }
    }
}

public struct LightPlan: Equatable, Sendable {
    fileprivate struct Item: Equatable, Sendable {
        let id = UUID()
        let request: SceneLight
        let target: LightEndpoint?
        let skip: String?
    }
    fileprivate let items: [Item]
    fileprivate let automated: Bool
    public var isEmpty: Bool { items.isEmpty }

    public var omissions: [String] {
        items.compactMap { item in item.skip.map { "\(item.request.role) — \($0)" } }
    }

    /// Check again after every suspension. In particular, an AI answer can
    /// arrive after a role was rebound or the owner revoked its permission.
    @MainActor public func apply(
        current: @escaping @MainActor () -> LightBaseline,
        locked: @escaping @MainActor () -> Bool,
        sessionFor: (EndpointID) -> (any LightSession)?
    ) async -> LightReport {
        var results: [LightResult] = []
        var stopped = false
        let isCurrent: @MainActor (Item) -> Bool = { item in
            guard let target = item.target,
                  let live = try? current().endpoint(for: item.request.role, automated: automated) else { return false }
            return live == target
        }
        // Camera edits may have taken place between planning and application.
        let invalid = items.contains { $0.request.required && !isCurrent($0) }
        for item in items {
            let target = item.target
            let receipt: LightReceipt
            if let reason = item.skip {
                receipt = .init(.skipped, detail: "Skipped. \(reason)")
            } else if stopped || invalid || locked() || Task.isCancelled {
                receipt = .init(.skipped, detail: "Scene stopped, locked or stale.")
            } else if let target, isCurrent(item), let session = sessionFor(target.id) {
                do {
                    try target.validate(item.request.change)
                    let response = try await session.apply(item.request.change, to: target) {
                        guard !Task.isCancelled, !locked(),
                              let live = try? current().endpoint(for: item.request.role, automated: automated) else { return false }
                        return live.id == target.id && live.session == target.session
                    }
                    let live = try? current().endpoint(for: item.request.role, automated: automated)
                    if live?.session != target.session || live?.id != target.id {
                        receipt = .init(.unknown, detail: "Session changed during the update. Check the light.")
                    } else if response.outcome == .confirmed, response.observed != live {
                        receipt = .init(.unknown, detail: "The reported state changed. Check the light.")
                    } else {
                        receipt = response
                    }
                } catch let e as LightingError {
                    receipt = .init(.rejected, detail: e.message)
                } catch {
                    receipt = .init(.unknown, detail: "No readback. Check the light before adjusting it again.")
                }
            } else {
                receipt = .init(.rejected, detail: "Light changed. Refresh before applying.")
            }
            results.append(.init(id: item.id, request: item.request, before: target, receipt: receipt))
            if item.request.required && receipt.outcome != .confirmed { stopped = true }
        }
        return .init(results: results)
    }
}

public enum ScenePlanner {
    /// Resolve every participant and reject conflicts before any device write.
    public static func plan(_ changes: [SceneLight], current: LightBaseline, automated: Bool = false,
                            baseline: LightBaseline? = nil) throws -> LightPlan {
        var roles = Set<String>(), ids = Set<EndpointID>()
        var items: [LightPlan.Item] = []
        for request in changes {
            guard !request.role.isEmpty, roles.insert(request.role).inserted else {
                throw LightingError("A light role is missing or repeated.")
            }
            if let id = current.bindings[request.role]?.endpoint, !ids.insert(id).inserted {
                throw LightingError("Two roles target the same light.")
            }
            do {
                let target = try current.endpoint(for: request.role, automated: automated)
                if let baseline, try baseline.endpoint(for: request.role, automated: automated) != target {
                    throw LightingError("Lighting has changed. Ask again.")
                }
                try target.validate(request.change)
                items.append(.init(request: request, target: target, skip: nil))
            } catch {
                if request.required || automated { throw LightingError("\(request.role) — \(error.localizedDescription)") }
                items.append(.init(request: request, target: nil, skip: error.localizedDescription))
            }
        }
        return LightPlan(items: items.filter { $0.request.required } + items.filter { !$0.request.required },
                         automated: automated)
    }
}
