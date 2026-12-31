import Foundation
import StudioCore

/// Both ends of the local socket validate against the same allowlist. Device
/// capabilities, consent and the freshness of references belong to the app.
public enum MCPTools {
    private typealias Object = [String: Any]

    private indirect enum Input {
        case string(Int, min: Int)
        case nonblank(Int)
        case integer(ClosedRange<Int>)
        case array(Input, min: Int, max: Int)
        case object([String: Input], required: [String])

        var schema: Object {
            switch self {
            case .string(let limit, let minimum):
                return ["type": "string", "minLength": minimum, "maxLength": limit]
            case .nonblank(let limit):
                // Spell out Foundation's whitespace/newline set rather than
                // ECMAScript's subtly different definition of `\\s`.
                let pattern = "[^\\u0009-\\u000D\\u0020\\u0085\\u00A0\\u1680\\u2000-\\u200A\\u2028\\u2029\\u202F\\u205F\\u3000]"
                return ["type": "string", "minLength": 1, "maxLength": limit, "pattern": pattern]
            case .integer(let range):
                return ["type": "integer", "minimum": range.lowerBound, "maximum": range.upperBound]
            case .array(let element, let minimum, let limit):
                var schema: Object = ["type": "array", "items": element.schema, "maxItems": limit]
                if minimum > 0 { schema["minItems"] = minimum }
                return schema
            case .object(let fields, let required):
                return ["type": "object", "properties": fields.mapValues(\.schema),
                        "additionalProperties": false, "required": required]
            }
        }

        func accepts(_ value: Any) -> Bool {
            switch self {
            case .string(let limit, let minimum):
                guard let text = value as? String else { return false }
                return (minimum...limit).contains(text.unicodeScalars.count)
            case .nonblank(let limit):
                guard let text = value as? String else { return false }
                return text.unicodeScalars.count <= limit &&
                    !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            case .integer(let range):
                guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                      let integer = number as? Int else { return false }
                return range.contains(integer)
            case .array(let element, let minimum, let limit):
                guard let items = value as? [Any] else { return false }
                return (minimum...limit).contains(items.count) && items.allSatisfy(element.accepts)
            case .object(let fields, let required):
                guard let args = value as? Object, required.allSatisfy({ args[$0] != nil }) else { return false }
                return args.allSatisfy { fields[$0.key]?.accepts($0.value) == true }
            }
        }
    }

    private struct Tool {
        let name: String
        let description: String
        let input: Input
        let readOnly: Bool

        init(_ name: String, _ description: String, _ fields: [String: Input] = [:],
             optional: [String] = [], readOnly: Bool = true) {
            self.name = name
            self.description = description
            input = .object(fields, required: fields.keys.filter { !optional.contains($0) }.sorted())
            self.readOnly = readOnly
        }

        var definition: Object {
            ["name": name, "description": description, "inputSchema": input.schema,
             "annotations": ["readOnlyHint": readOnly, "destructiveHint": false, "openWorldHint": false]]
        }
    }

    /// Independent of the socket's frame limit: cap both the content and its
    /// JSON representation, since escaping can expand short UTF-8 text.
    public static let shotPlanTextByteLimit = 64 * 1024
    public static let shotPlanSerializedLimit = 128 * 1024

    private static let tools: [Tool] = {
        let ref = Input.string(128, min: 1), requestID = Input.string(80, min: 1)
        let camera = Input.object(["setting": .string(80, min: 1), "value": .string(256, min: 1)], required: ["setting", "value"])
        let light = Input.object(["handle": ref, "brightness": .integer(0...100), "kelvin": .integer(1...50000)],
                                 required: ["handle"])
        let shot = Input.object(["title": .nonblank(250), "line": .string(5000, min: 0),
                                 "framing": .string(1000, min: 0), "light": .string(1000, min: 0),
                                 "seconds": .integer(1...600)],
                                required: ["title", "line", "framing", "light", "seconds"])
        return [
            Tool("get_studio_status",
                 "Check the running studio, recording destination, observed recorder states and reader. Start here for a snapshotRef. OBS cannot confirm camera recording."),
            Tool("get_camera_settings", "Read camera values, available settings and locks from the app.",
                 ["snapshotRef": ref], optional: ["snapshotRef"]),
            Tool("get_lights", "Read confirmed light settings, units, limits and temporary handles.",
                 ["snapshotRef": ref], optional: ["snapshotRef"]),
            Tool("compare_scene", "Compare the setup shared by the operator against current settings.",
                 ["sceneRef": ref]),
            Tool("get_frame_stats", "Read brightness and clipping from the current preview without sharing an image."),
            Tool("get_preview_frame", "Request one fresh preview JPEG for this connection. Requires approval on the Mac."),
            Tool("propose_adjustments",
                 "Submit exact changes for review on the Mac. Use offered camera values and light handles. Brightness is a percentage. Use [] for unchanged groups and a unique requestId.",
                 ["snapshotRef": ref, "requestId": requestID, "camera": .array(camera, min: 0, max: 32), "lights": .array(light, min: 0, max: 64)],
                 readOnly: false),
            Tool("propose_scene", "Propose the shared scene’s camera and light settings for Mac review. Use a unique requestId.",
                 ["snapshotRef": ref, "sceneRef": ref, "requestId": requestID], readOnly: false),
            Tool("stage_prompter_draft",
                 "Offer supplied text up to 32 KiB as a prompter draft for Mac review. Use a unique requestId. Does not start playback.",
                 ["text": .string(32768, min: 1), "requestId": requestID], readOnly: false),
            Tool("stage_shot_plan",
                 "Offer a 1–50 shot Director plan for explicit Mac review. Each shot has title, line, framing, light and integer seconds; use empty text for silent shots or unused cues. Total text is limited to 64 KiB UTF-8 and serialized arguments to 128 KiB; effective duration is at most 600 seconds per shot and 3600 seconds total. This can replace the current plan, but never starts a recording or changes the separate prompter draft. Use a unique requestId.",
                 ["requestId": requestID, "title": .nonblank(250), "look": .string(2000, min: 0),
                  "shots": .array(shot, min: 1, max: 50)], readOnly: false),
            Tool("get_operation_status", "Check a submitted operation by ID. Pending review is not confirmation.",
                 ["id": ref])
        ]
    }()

    public static var definitions: [[String: Any]] { tools.map(\.definition) }

    public static func contains(_ name: String) -> Bool { tools.contains { $0.name == name } }

    public static func valid(_ tool: String, arguments: [String: Any]) -> Bool {
        guard let item = tools.first(where: { $0.name == tool }), item.input.accepts(arguments) else { return false }
        if tool == "stage_shot_plan" { return validShotPlan(arguments) }
        if let draft = arguments["text"] as? String, draft.utf8.count > 32 * 1024 { return false }
        if let lights = arguments["lights"] as? [Object], let camera = arguments["camera"] as? [Object] {
            return !(camera.isEmpty && lights.isEmpty) &&
                lights.allSatisfy { $0["kelvin"] != nil || $0["brightness"] != nil }
        }
        return true
    }

    /// Match Director's existing duration rules before a request can cross
    /// either end of the bridge. Shot IDs and progress are not input fields.
    private static func validShotPlan(_ args: Object) -> Bool {
        guard let request = args["requestId"] as? String, let title = args["title"] as? String,
              let look = args["look"] as? String, let shots = args["shots"] as? [Object] else { return false }
        var bytes = request.utf8.count + title.utf8.count + look.utf8.count
        var total = 0.0
        for shot in shots {
            guard let title = shot["title"] as? String, let line = shot["line"] as? String,
                  let framing = shot["framing"] as? String, let light = shot["light"] as? String,
                  let seconds = shot["seconds"] as? Int else { return false }
            bytes += title.utf8.count + line.utf8.count + framing.utf8.count + light.utf8.count
            guard bytes <= shotPlanTextByteLimit else { return false }
            let duration = StudioText.shotDuration(line: line, seconds: seconds)
            guard duration <= 600 else { return false }
            total += duration
            guard total <= 3600 else { return false }
        }
        guard bytes <= shotPlanTextByteLimit,
              let serialized = try? JSONSerialization.data(withJSONObject: args, options: .withoutEscapingSlashes)
        else { return false }
        return serialized.count <= shotPlanSerializedLimit
    }
}
