import Foundation
import StudioBridge

/// Untrusted plan text only. In particular, this type cannot carry a shot ID,
/// selected shot or progress from a client. It is never decoded as `Shot`.
struct MCPShotPlan: Equatable {
    struct ProposedShot: Equatable {
        let title: String
        let line: String
        let framing: String
        let light: String
        let seconds: Int
    }

    let title: String
    let look: String
    let shots: [ProposedShot]

    init?(arguments: AIJSON) {
        guard MCPTools.valid("stage_shot_plan", arguments: arguments),
              let title = arguments["title"] as? String,
              let look = arguments["look"] as? String,
              let supplied = arguments["shots"] as? [AIJSON] else { return nil }
        var shots: [ProposedShot] = []
        for item in supplied {
            guard let title = item["title"] as? String, let line = item["line"] as? String,
                  let framing = item["framing"] as? String, let light = item["light"] as? String,
                  let seconds = item["seconds"] as? Int else { return nil }
            shots.append(.init(title: title, line: line, framing: framing, light: light, seconds: seconds))
        }
        self.title = title
        self.look = look
        self.shots = shots
    }

    /// Call only after the person approves this exact review. IDs and progress
    /// are created locally, not accepted from the proposed plan.
    func makeScript() -> Script {
        Script(title: title, look: look, shots: shots.map {
            Shot(title: $0.title, line: $0.line, framing: $0.framing, light: $0.light, seconds: $0.seconds)
        })
    }
}
