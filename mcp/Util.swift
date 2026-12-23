// macrdp-mcp: small helpers shared by the rest.

import Foundation

typealias JSONObject = [String: Any]

struct ToolError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

extension Dictionary where Key == String, Value == Any {
    func string(_ key: String) -> String? {
        if let s = self[key] as? String { return s.isEmpty ? nil : s }
        if let n = self[key] as? NSNumber { return n.stringValue }
        return nil
    }
    func double(_ key: String) -> Double? {
        if let n = self[key] as? NSNumber { return n.doubleValue.isFinite ? n.doubleValue : nil }
        if let s = self[key] as? String { return Double(s) }
        return nil
    }
    func int(_ key: String) -> Int? { double(key).map { Int($0.rounded()) } }
    func bool(_ key: String) -> Bool? {
        if let n = self[key] as? NSNumber { return n.boolValue }
        if let s = self[key] as? String { return ["true", "yes", "1", "on"].contains(s.lowercased()) }
        return nil
    }
    func object(_ key: String) -> JSONObject? { self[key] as? JSONObject }
}

extension NSLock {
    @discardableResult
    func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock()
        defer { unlock() }
        return try body()
    }
}

/// What a tool hands back: text and pictures.
struct ToolResult {
    var content: [JSONObject] = []
    var isError = false

    mutating func addText(_ s: String) { content.append(["type": "text", "text": s]) }
    mutating func addImage(_ data: Data, mime: String) {
        content.append(["type": "image", "data": data.base64EncodedString(), "mimeType": mime])
    }
    static func text(_ s: String) -> ToolResult {
        var r = ToolResult()
        r.addText(s)
        return r
    }
    static func error(_ s: String) -> ToolResult {
        var r = ToolResult.text(s)
        r.isError = true
        return r
    }
    var json: JSONObject { ["content": content, "isError": isError] }
}

func log(_ s: String) {
    FileHandle.standardError.write(("macrdp-mcp: " + s + "\n").data(using: .utf8)!)
}

func jsonText(_ v: Any) -> String {
    guard JSONSerialization.isValidJSONObject(v),
          let d = try? JSONSerialization.data(withJSONObject: v, options: [.sortedKeys, .withoutEscapingSlashes]) else {
        return "\(v)"
    }
    return String(decoding: d, as: UTF8.self)
}

func sleepMs(_ ms: Double) async {
    guard ms > 0 else { return }
    try? await Task.sleep(nanoseconds: UInt64(ms * 1_000_000))
}

func fmt(_ v: Double) -> String {
    v == v.rounded() ? String(Int(v)) : String(format: "%.1f", v)
}
