import Foundation

/// Builders for the JSON Schemas of tool inputs and outputs (draft 2020-12 subset), so tool definitions read
/// as data. Every property carries a description written for a model reader.
public enum Schema {
    public static func object(_ properties: [String: JSONValue], required: [String] = [], description: String? = nil,
                              additionalProperties: Bool = false) -> JSONValue {
        var o: [String: JSONValue] = ["type": "object", "properties": .object(properties)]
        if !required.isEmpty { o["required"] = .array(required.map { .string($0) }) }
        if let description { o["description"] = .string(description) }
        if !additionalProperties { o["additionalProperties"] = false }
        return .object(o)
    }

    public static func string(_ description: String, enum values: [String]? = nil, pattern: String? = nil,
                              maxLength: Int? = nil, default value: String? = nil) -> JSONValue {
        var o: [String: JSONValue] = ["type": "string", "description": .string(description)]
        if let values { o["enum"] = .array(values.map { .string($0) }) }
        if let pattern { o["pattern"] = .string(pattern) }
        if let maxLength { o["maxLength"] = .number(Double(maxLength)) }
        if let value { o["default"] = .string(value) }
        return .object(o)
    }

    public static func number(_ description: String, minimum: Double? = nil, maximum: Double? = nil,
                              default value: Double? = nil) -> JSONValue {
        var o: [String: JSONValue] = ["type": "number", "description": .string(description)]
        if let minimum { o["minimum"] = .number(minimum) }
        if let maximum { o["maximum"] = .number(maximum) }
        if let value { o["default"] = .number(value) }
        return .object(o)
    }

    public static func integer(_ description: String, minimum: Int? = nil, maximum: Int? = nil,
                               default value: Int? = nil) -> JSONValue {
        var o: [String: JSONValue] = ["type": "integer", "description": .string(description)]
        if let minimum { o["minimum"] = .number(Double(minimum)) }
        if let maximum { o["maximum"] = .number(Double(maximum)) }
        if let value { o["default"] = .number(Double(value)) }
        return .object(o)
    }

    public static func boolean(_ description: String, default value: Bool? = nil) -> JSONValue {
        var o: [String: JSONValue] = ["type": "boolean", "description": .string(description)]
        if let value { o["default"] = .bool(value) }
        return .object(o)
    }

    public static func array(_ items: JSONValue, _ description: String, minItems: Int? = nil, maxItems: Int? = nil) -> JSONValue {
        var o: [String: JSONValue] = ["type": "array", "items": items, "description": .string(description)]
        if let minItems { o["minItems"] = .number(Double(minItems)) }
        if let maxItems { o["maxItems"] = .number(Double(maxItems)) }
        return .object(o)
    }

    /// A value of one of several JSON types (e.g. a sweep given as an index or an elevation).
    public static func anyOf(_ alternatives: [JSONValue], _ description: String) -> JSONValue {
        ["anyOf": .array(alternatives), "description": .string(description)]
    }

    /// Latitude and longitude in WGS84 decimal degrees, north- and east-positive. The server instructions say so
    /// once, so a property named lat/lon carries only its bounds unless the call site says something specific.
    public static func latitude(_ description: String? = nil) -> JSONValue {
        bounded(description, minimum: -90, maximum: 90)
    }

    public static func longitude(_ description: String? = nil) -> JSONValue {
        bounded(description, minimum: -180, maximum: 180)
    }

    private static func bounded(_ description: String?, minimum: Double, maximum: Double) -> JSONValue {
        if let description { return number(description, minimum: minimum, maximum: maximum) }
        return ["type": "number", "minimum": .number(minimum), "maximum": .number(maximum)]
    }

    public static func point(_ description: String) -> JSONValue {
        object(["lat": latitude(), "lon": longitude()], required: ["lat", "lon"], description: description)
    }

    /// An ISO-8601 time; the tools read it as UTC unless it carries an offset.
    public static func time(_ description: String) -> JSONValue {
        // The server instructions say that an offset (+03:00) is converted.
        string(description + " UTC ISO-8601, e.g. 2009-06-28T14:55Z.", maxLength: 40)
    }
}

/// Validates arguments against the schema subset `Schema` produces: type, properties, required,
/// additionalProperties, enum, minimum/maximum, minLength/maxLength, pattern, items, minItems/maxItems, anyOf.
/// The messages are sentences naming the argument, for a model to correct its call.
public enum SchemaValidator {
    public static func validate(_ value: JSONValue, against schema: JSONValue, path: String = "arguments") -> [String] {
        var problems: [String] = []
        check(value, schema, path, &problems)
        return problems
    }

    private static func check(_ value: JSONValue, _ schema: JSONValue, _ path: String, _ problems: inout [String]) {
        if let alternatives = schema["anyOf"]?.arrayValue {
            let fits = alternatives.contains { validate(value, against: $0, path: path).isEmpty }
            if !fits {
                let types = alternatives.compactMap { $0["type"]?.stringValue }.joined(separator: " or ")
                problems.append("\(path) must be \(types.isEmpty ? "one of the allowed forms" : types)")
            }
            return
        }
        if let type = schema["type"]?.stringValue, !matches(value, type) {
            problems.append("\(path) must be \(article(type)) \(type), not \(article(value.typeName)) \(value.typeName)")
            return
        }
        if let allowed = schema["enum"]?.arrayValue, !allowed.contains(value) {
            let list = allowed.map { $0.stringValue.map { "\"\($0)\"" } ?? $0.compactText }.joined(separator: ", ")
            problems.append("\(path) must be one of \(list)")
        }
        switch value {
        case .number(let n):
            if let minimum = schema["minimum"]?.doubleValue, n < minimum { problems.append("\(path) must be ≥ \(format(minimum))") }
            if let maximum = schema["maximum"]?.doubleValue, n > maximum { problems.append("\(path) must be ≤ \(format(maximum))") }
        case .string(let s):
            if let minLength = schema["minLength"]?.intValue, s.count < minLength {
                problems.append("\(path) must have at least \(minLength) characters")
            }
            if let maxLength = schema["maxLength"]?.intValue, s.count > maxLength {
                problems.append("\(path) must have at most \(maxLength) characters")
            }
            if let pattern = schema["pattern"]?.stringValue, s.range(of: pattern, options: .regularExpression) == nil {
                problems.append("\(path) has an invalid format (expected the pattern \(pattern))")
            }
        case .array(let items):
            if let minItems = schema["minItems"]?.intValue, items.count < minItems {
                problems.append("\(path) needs at least \(minItems) item\(minItems == 1 ? "" : "s")")
            }
            if let maxItems = schema["maxItems"]?.intValue, items.count > maxItems {
                problems.append("\(path) allows at most \(maxItems) items")
            }
            if let itemSchema = schema["items"] {
                for (i, item) in items.enumerated() { check(item, itemSchema, "\(path)[\(i)]", &problems) }
            }
        case .object(let o):
            let properties = schema["properties"]?.objectValue ?? [:]
            for name in schema["required"]?.arrayValue?.compactMap(\.stringValue) ?? [] where o[name] == nil {
                problems.append("\(path).\(name) is required")
            }
            for (name, item) in o.sorted(by: { $0.key < $1.key }) {
                if let propertySchema = properties[name] {
                    // An explicit null for an optional argument means "not given".
                    if item == .null, !(schema["required"]?.arrayValue?.contains(.string(name)) ?? false) { continue }
                    check(item, propertySchema, "\(path).\(name)", &problems)
                } else if schema["additionalProperties"] == .bool(false) {
                    let known = properties.keys.sorted().joined(separator: ", ")
                    problems.append("\(path).\(name) is not a known argument (known: \(known))")
                }
            }
        default:
            break
        }
    }

    private static func matches(_ value: JSONValue, _ type: String) -> Bool {
        switch type {
        case "object": value.objectValue != nil
        case "array": value.arrayValue != nil
        case "string": value.stringValue != nil
        case "boolean": value.boolValue != nil
        case "number": value.doubleValue != nil
        case "integer": value.intValue != nil
        case "null": value.isNull
        default: true
        }
    }

    private static func article(_ word: String) -> String {
        ["a", "e", "i", "o", "u"].contains(word.prefix(1)) ? "an" : "a"
    }

    private static func format(_ n: Double) -> String {
        n == n.rounded() ? String(Int(n)) : String(n)
    }
}
