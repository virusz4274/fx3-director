import Foundation
import StudioCore

/// JSONDecoder ignores unexpected properties. Check the closed schema generated for the
/// current scene before decoding a model response, including fake/offline responses.
enum AdvisorOutput {
    static func decode<T: Decodable>(_ type: T.Type, data: Data, schema: String) throws -> T {
        guard data.count <= 256 * 1024,
              let object = try? JSONSerialization.jsonObject(with: data),
              let shape = try? JSONSerialization.jsonObject(with: Data(schema.utf8)) as? AIJSON,
              valid(object, shape),
              let value = try? JSONDecoder().decode(type, from: data) else { throw AIError.invalidAnswer }
        return value
    }

    private static func valid(_ value: Any, _ shape: AIJSON) -> Bool {
        if let variants = shape["anyOf"] as? [AIJSON], !variants.contains(where: { valid(value, $0) }) { return false }
        if let choices = shape["enum"] as? [NSObject], !choices.contains(where: { $0.isEqual(value) }) { return false }
        if let constant = shape["const"] as? NSObject, !constant.isEqual(value) { return false }
        let types = shape["type"] as? [String] ?? (shape["type"] as? String).map { [$0] } ?? []
        func permits(_ type: String) -> Bool { types.isEmpty || types.contains(type) }
        if value is NSNull { return permits("null") }
        if let object = value as? AIJSON {
            guard permits("object") else { return false }
            let properties = shape["properties"] as? [String: AIJSON] ?? [:]
            guard (shape["required"] as? [String] ?? []).allSatisfy({ object[$0] != nil }) else { return false }
            return object.allSatisfy { key, child in
                guard let rule = properties[key] else { return shape["additionalProperties"] as? Bool != false }
                return valid(child, rule)
            }
        }
        if let array = value as? [Any] {
            guard permits("array"), array.count >= (shape["minItems"] as? Int ?? 0),
                  array.count <= (shape["maxItems"] as? Int ?? 128) else { return false }
            if let item = shape["items"] as? AIJSON { return array.allSatisfy { valid($0, item) } }
            return array.isEmpty
        }
        if let number = value as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return permits("boolean") }
            let n = number.doubleValue
            return n.isFinite && (permits("number") || permits("integer") && n.rounded() == n) &&
                n >= (shape["minimum"] as? Double ?? -.infinity) && n <= (shape["maximum"] as? Double ?? .infinity)
        }
        if let text = value as? String {
            return permits("string") && text.count >= (shape["minLength"] as? Int ?? 0) &&
                text.count <= (shape["maxLength"] as? Int ?? 4096)
        }
        return false
    }

    static func demo(_ task: AdvisorTask, text: String) throws -> Data {
        let object: AIJSON
        switch task {
        case .script:
            object = ["title": "Offline rehearsal", "look": "Current settings", "shots": [
                ["title": "Rehearsal", "line": "", "framing": "Current frame", "light": "Current light", "seconds": 3]
            ]]
        case .look:
            let offersISO = text.split(separator: "\n").contains { $0.hasPrefix("iso: now 400;") && $0.contains("800") }
            let edits = offersISO ? [["setting": "iso", "value": "800", "why": "Simulated exposure adjustment"]] : []
            object = ["note": "Offline rehearsal.", "ready": true, "grade": "No look", "changes": edits,
                      "lights": [], "physical": []]
        case .direction:
            object = ["say": "Offline rehearsal.", "task": "", "ready": true, "grade": "No look", "changes": [], "lights": []]
        case .review:
            object = ["keep": false, "note": "Check the rehearsal locally.", "fixes": []]
        case .drift:
            object = ["note": "Check the light locally.", "physical": []]
        }
        return try JSONSerialization.data(withJSONObject: object)
    }
}
