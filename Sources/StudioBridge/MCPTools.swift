import Foundation

/// Both ends of the local socket validate against the same allowlist. Device
/// capabilities, consent and the freshness of references belong to the app.
public enum MCPTools {
    private typealias Object = [String: Any]

    private indirect enum Input {
        case string(Int)
        case integer(ClosedRange<Int>)
        case array(Input, Int)
        case object([String: Input], required: [String])

        var schema: Object {
            switch self {
            case .string(let limit):
                return ["type": "string", "minLength": 1, "maxLength": limit]
            case .integer(let range):
                return ["type": "integer", "minimum": range.lowerBound, "maximum": range.upperBound]
            case .array(let element, let limit):
                return ["type": "array", "items": element.schema, "maxItems": limit]
            case .object(let fields, let required):
                return ["type": "object", "properties": fields.mapValues(\.schema),
                        "additionalProperties": false, "required": required]
            }
        }

        func accepts(_ value: Any) -> Bool {
            switch self {
            case .string(let limit):
                guard let text = value as? String else { return false }
                return !text.isEmpty && text.unicodeScalars.count <= limit
            case .integer(let range):
                guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                      let integer = number as? Int else { return false }
                return range.contains(integer)
            case .array(let element, let limit):
                guard let items = value as? [Any] else { return false }
                return items.count <= limit && items.allSatisfy(element.accepts)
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

    private static let tools: [Tool] = {
        let ref = Input.string(128), requestID = Input.string(80)
        let camera = Input.object(["setting": .string(80), "value": .string(256)], required: ["setting", "value"])
        let light = Input.object(["handle": ref, "brightness": .integer(0...100), "kelvin": .integer(1...50000)],
                                 required: ["handle"])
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
                 ["snapshotRef": ref, "requestId": requestID, "camera": .array(camera, 32), "lights": .array(light, 64)],
                 readOnly: false),
            Tool("propose_scene", "Propose the shared scene’s camera and light settings for Mac review. Use a unique requestId.",
                 ["snapshotRef": ref, "sceneRef": ref, "requestId": requestID], readOnly: false),
            Tool("stage_prompter_draft",
                 "Offer supplied text up to 32 KiB as a prompter draft for Mac review. Use a unique requestId. Does not start playback.",
                 ["text": .string(32768), "requestId": requestID], readOnly: false),
            Tool("get_operation_status", "Check a submitted operation by ID. Pending review is not confirmation.",
                 ["id": ref])
        ]
    }()

    public static var definitions: [[String: Any]] { tools.map(\.definition) }

    public static func contains(_ name: String) -> Bool { tools.contains { $0.name == name } }

    public static func valid(_ tool: String, arguments: [String: Any]) -> Bool {
        guard let item = tools.first(where: { $0.name == tool }), item.input.accepts(arguments) else { return false }
        if let draft = arguments["text"] as? String, draft.utf8.count > 32 * 1024 { return false }
        if let lights = arguments["lights"] as? [Object], let camera = arguments["camera"] as? [Object] {
            return !(camera.isEmpty && lights.isEmpty) &&
                lights.allSatisfy { $0["kelvin"] != nil || $0["brightness"] != nil }
        }
        return true
    }
}
