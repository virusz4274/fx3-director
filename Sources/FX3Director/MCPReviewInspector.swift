import SwiftUI

/// Track unresolved requests seen in this window. The workspace owns the
/// authoritative review and retained outcomes; this never approves one.
@MainActor struct AssistantReviewSession {
    struct Key: Hashable {
        let connection: ObjectIdentifier
        let request: String
    }

    struct Entry: Identifiable {
        let client: MCPConnection
        let request: String
        var id: Key { .init(connection: ObjectIdentifier(client), request: request) }
        var outcomeID: MCPReviewOutcome.ID { .init(clientID: client.id, requestID: request) }
        var clientName: String { "\(client.label) · connection \(client.id.uuidString.prefix(8))" }
        @MainActor var isApplying: Bool { client.outcomes[request]?["status"] as? String == "applying" }
        @MainActor var isUnresolved: Bool {
            isApplying || (client.pending?.id == request &&
                (client.outcomes[request]?["status"] as? String == "pending_review" || client.outcomes[request] == nil))
        }

        @MainActor func status(in clients: [MCPConnection]) -> AssistantReviewStatus {
            let connected = clients.contains { $0 === client }
            let pending = connected && client.pending?.id == request
            let outcome = client.outcomes[request] ?? [:]
            let code = MCPPlanArchiveUncertainty.matches(outcome)
                ? MCPPlanArchiveUncertainty.localStatus : outcome["status"] as? String
            return AssistantReviewStatus(code: code, connected: connected, pending: pending)
        }
    }

    private(set) var entries: [Entry] = []

    static func pendingCount(in clients: [MCPConnection]) -> Int {
        clients.reduce(0) { $0 + ($1.pending == nil ? 0 : 1) }
    }

    static func pendingKeys(in clients: [MCPConnection]) -> [Key] {
        clients.compactMap { client in
            client.pending.map { Key(connection: ObjectIdentifier(client), request: $0.id) }
        }
    }

    @discardableResult mutating func capture(_ clients: [MCPConnection]) -> Bool {
        var added = false
        for client in clients {
            guard let review = client.pending else { continue }
            let entry = Entry(client: client, request: review.id)
            if !entries.contains(where: { $0.id == entry.id }) {
                entries.append(entry)
                added = true
            }
        }
        return added
    }

    @discardableResult mutating func include(_ other: AssistantReviewSession) -> Bool {
        var added = false
        for entry in other.entries where !entries.contains(where: { $0.id == entry.id }) {
            entries.append(entry)
            added = true
        }
        return added
    }

    func unresolved() -> AssistantReviewSession {
        var result = AssistantReviewSession()
        result.entries = entries.filter { $0.isUnresolved }
        return result
    }

    @discardableResult mutating func removeCompleted(_ outcomes: [MCPReviewOutcome]) -> Bool {
        let ids = Set(outcomes.map(\.id))
        let previous = entries.count
        entries.removeAll { ids.contains($0.outcomeID) || !$0.isUnresolved }
        return previous != entries.count
    }
}

/// One compact activity row can expose pending reviews and retained results.
struct AssistantReviewActivityState {
    let pendingCount: Int
    let outcomeCount: Int
    let applyingCount: Int
    let hasFeedback: Bool

    @MainActor static func current(workspace: MCPWorkspace, ui: UIState) -> Self {
        let tracked = ui.reviewingAssistants ? ui.assistantReviews : ui.assistantReviewWatch
        return .init(pendingCount: AssistantReviewSession.pendingCount(in: workspace.clients),
                     outcomeCount: workspace.reviewOutcomes.count,
                     applyingCount: tracked.entries.filter { $0.isApplying }.count,
                     hasFeedback: workspace.reviewFeedback != nil)
    }

    var canReview: Bool { pendingCount > 0 }
    var canViewUpdates: Bool { outcomeCount > 0 || applyingCount > 0 || (hasFeedback && !canReview) }
    var isVisible: Bool { canReview || canViewUpdates }
    var summary: String {
        if pendingCount > 0 {
            return pendingCount == 1 ? "Assistant request waiting" : "\(pendingCount) assistant requests waiting"
        }
        if outcomeCount > 0 {
            return outcomeCount == 1 ? "1 assistant update" : "\(outcomeCount) assistant updates"
        }
        return applyingCount > 0 ? "Assistant request in progress" : "Assistant update"
    }
}

/// Display an outcome for each seen request, including one whose client left.
/// An in-flight disconnect is never described as a successful cancellation.
enum AssistantReviewStatus: Equatable {
    case pending, applying, applyingDisconnected, applied, cancelled, disconnected
    case expired, stale, busy, partial, uncertain, failed, connectionUnverified, archiveUnverified, unavailable

    init(code: String?, connected: Bool, pending: Bool) {
        switch code {
        case "applying": self = connected ? .applying : .applyingDisconnected
        case "applied": self = .applied
        case "cancelled": self = connected ? .cancelled : .disconnected
        case "disconnected": self = .disconnected
        case "expired": self = .expired
        case "stale_snapshot": self = .stale
        case "busy": self = .busy
        case "partial": self = .partial
        case "outcome_unknown": self = .uncertain
        case "failed", "permission_denied": self = .failed
        case "connection_unverified": self = .connectionUnverified
        case "archive_unverified": self = .archiveUnverified
        case nil, "pending_review":
            self = !connected ? .disconnected : pending ? .pending : .unavailable
        default: self = .unavailable
        }
    }

    var message: String {
        switch self {
        case .pending: return "Waiting for review."
        case .applying: return "Applying the reviewed request…"
        case .applyingDisconnected:
            return "The client disconnected while changes were being applied. The outcome is not yet confirmed; check current settings."
        case .applied: return "The reviewed request was applied."
        case .cancelled: return "Request cancelled. Nothing was changed by this request."
        case .disconnected: return "The client disconnected or connections were turned off. The pending request was cancelled."
        case .expired: return "Request expired. Nothing was changed by this request."
        case .stale: return "The setup, draft or shot plan changed. This request was not applied; ask for a new review."
        case .busy: return "The studio or reader became busy. This request was not applied."
        case .partial: return "Only some changes completed. Check current settings before continuing."
        case .uncertain: return "The outcome is uncertain. Check the equipment before continuing."
        case .failed: return "The request failed. Check current settings and permissions before continuing."
        case .connectionUnverified:
            return "Couldn’t verify the assistant connection. The shot plan was not changed. Ask for a new review."
        case .archiveUnverified: return MCPPlanArchiveUncertainty.message
        case .unavailable: return "This request is no longer available. Check the latest assistant update and current settings."
        }
    }

    var symbol: String {
        switch self {
        case .pending, .applying, .applyingDisconnected: return "clock"
        case .applied: return "checkmark.circle"
        case .cancelled, .disconnected, .expired: return "xmark.circle"
        case .stale, .busy, .partial, .uncertain, .failed, .connectionUnverified, .archiveUnverified, .unavailable:
            return "exclamationmark.triangle"
        }
    }
}

/// Presentation deliberately contains no proposed text, settings or plan.
struct AssistantReviewOutcomePresentation: Identifiable {
    let id: MCPReviewOutcome.ID
    let clientName: String
    let status: AssistantReviewStatus

    init(_ outcome: MCPReviewOutcome) {
        id = outcome.id
        clientName = "\(outcome.clientLabel) · connection \(outcome.id.clientID.uuidString.prefix(8))"
        status = AssistantReviewStatus(code: outcome.status, connected: true, pending: false)
    }
}

/// A nonmodal surface in the existing inspector. The shared card remains the
/// only place that describes and approves the exact proposed action.
struct MCPReviewInspector: View {
    @ObservedObject var workspace: MCPWorkspace
    @ObservedObject var ui: UIState

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                Text("Assistant review").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                Spacer()
                Button("Close") { ui.closeAssistantReview() }
                    .help("Return to the previous inspector view")
            }.padding(16)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if !workspace.reviewOutcomes.isEmpty {
                        Text("Assistant updates").font(.headline).accessibilityAddTraits(.isHeader)
                        ForEach(workspace.reviewOutcomes.reversed()) { outcome in
                            let item = AssistantReviewOutcomePresentation(outcome)
                            HStack(alignment: .top, spacing: 8) {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(item.clientName).font(.caption.bold())
                                    Label(item.status.message, systemImage: item.status.symbol)
                                        .fixedSize(horizontal: false, vertical: true)
                                }.frame(maxWidth: .infinity, alignment: .leading)
                                Button { workspace.dismissReviewOutcome(item.id) } label: {
                                    Label("Dismiss update", systemImage: "xmark.circle.fill").labelStyle(.iconOnly)
                                }
                                .buttonStyle(.plain)
                                .help("Dismiss this assistant update")
                                .accessibilityLabel("Dismiss update from \(item.clientName): \(item.status.message)")
                            }
                        }
                    }

                    let applying = ui.assistantReviews.entries.filter {
                        let status = $0.status(in: workspace.clients)
                        return status == .applying || status == .applyingDisconnected
                    }
                    if !applying.isEmpty {
                        Text("In progress").font(.headline).accessibilityAddTraits(.isHeader)
                        ForEach(applying) { entry in
                            let status = entry.status(in: workspace.clients)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(entry.clientName).font(.caption.bold())
                                Label(status.message, systemImage: status.symbol)
                                    .fixedSize(horizontal: false, vertical: true)
                            }.frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    if let feedback = workspace.reviewFeedback {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Connection \(feedback.id.clientID.uuidString.prefix(8))").font(.caption.bold())
                            Label(feedback.message, systemImage: "info.circle")
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    if AssistantReviewSession.pendingCount(in: workspace.clients) == 0 {
                        Text("No requests awaiting review.").foregroundStyle(.secondary)
                    } else {
                        Text("Review each request before approving it. Closing this view does not approve or cancel a request.")
                            .font(.callout).foregroundStyle(.secondary)
                        ForEach(workspace.clients) { client in
                            if let review = client.pending {
                                GroupBox {
                                    MCPReviewCard(workspace: workspace, client: client, review: review)
                                }
                            }
                        }
                    }

                    Divider()
                    Button("External assistants settings…") { ui.showAssistants = true }
                    Text("Manage connections and sharing in External assistants. Set camera AI permission in Studio and light AI permissions in Lights.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading).padding(16)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color(nsColor: .windowBackgroundColor))
        .onChange(of: AssistantReviewSession.pendingKeys(in: workspace.clients), initial: true) {
            ui.captureAssistantReviews(workspace.clients)
        }
    }
}
