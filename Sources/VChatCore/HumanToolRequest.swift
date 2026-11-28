import Foundation

/// This is the manual-tool endpoint, not a model's hosted function call.
enum HumanToolRequest {
    static func encode(name: String, arguments: [String: JSONValue], legacy: Bool) throws -> (type: String, data: Data) {
        guard name.range(of: "^[A-Za-z0-9_-]{1,80}$", options: .regularExpression) != nil else { throw ClientError.server("工具名称无效") }
        if !legacy {
            let envelope = JSONValue.object(["name": .string(name), "arguments": .object(arguments)])
            return ("application/json", try JSONEncoder().encode(envelope))
        }
        var fields = ["tool_name:「始」\(name)「末」"]
        for (key, value) in arguments.sorted(by: { $0.key < $1.key }) {
            let text: String
            switch value {
            case .string(let s): text = s
            case .number: text = value.text
            case .bool(let b): text = b ? "true" : "false"
            default: throw ClientError.server("旧版文本协议不支持此参数类型")
            }
            guard key.range(of: "^[A-Za-z0-9_]+$", options: .regularExpression) != nil,
                  text.range(of: "「[始末]」|<<<|>>>", options: .regularExpression) == nil else {
                throw ClientError.server("参数含旧版文本协议标记。支持 JSON 的服务器可在「服务器与模型」切换手动工具格式。")
            }
            fields.append("\(key):「始」\(text)「末」")
        }
        return ("text/plain;charset=UTF-8", Data(("<<<[TOOL_REQUEST]>>>\n" + fields.joined(separator: ",\n") + "\n<<<[END_TOOL_REQUEST]>>>").utf8))
    }
    static func post(_ http: VCPHTTP, connection: ConnectionConfiguration, key: String, name: String, arguments: [String: JSONValue], limit: Int = 20_000_000) async throws -> HTTPDataReply {
        let body = try encode(name: name, arguments: arguments, legacy: connection.legacyHumanTools)
        return try await http.response(connection.endpoint("v1/human/tool"), method: "POST", headers: ["Authorization": "Bearer " + key, "Content-Type": body.type], body: body.data, limit: limit)
    }
}
