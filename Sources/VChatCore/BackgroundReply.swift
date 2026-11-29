import Foundation
import GRDB

extension ChatRequest {
    public typealias LocationText = @MainActor @Sendable () throws -> String?

    public func urlRequest(streaming: Bool) throws -> URLRequest {
        try urlRequest(streaming: streaming, turns: messages)
    }

    public func urlRequest(streaming: Bool, locationText: LocationText?) async throws -> URLRequest {
        guard let locationText, let text = try await locationText() else { return try urlRequest(streaming: streaming) }
        var turns = messages
        if turns.first?.role == "system", turns.first?.parts == nil {
            turns[0].content += "\n\n" + text
        } else {
            turns.insert(ChatTurn(role: "system", content: text), at: 0)
        }
        return try urlRequest(streaming: streaming, turns: turns)
    }

    private func urlRequest(streaming: Bool, turns: [ChatTurn]) throws -> URLRequest {
        guard !apiKey.isEmpty else { throw ClientError.missingKey }
        guard !configuration.model.isEmpty else { throw ClientError.missingModel }
        var call = URLRequest(url: try configuration.chatEndpoint())
        call.httpMethod = "POST"
        call.timeoutInterval = 600
        call.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        call.setValue("application/json", forHTTPHeaderField: "Content-Type")
        call.setValue(streaming ? "text/event-stream" : "application/json", forHTTPHeaderField: "Accept")
        struct Extensions: Encodable { let contactActivity: ContactActivity }
        struct Body: Encodable {
            let vcpchatExtensions: Extensions?
            let model: String, messages: [ChatTurn], temperature: Double?, contextTokenLimit: Int?, max_tokens: Int?, stream: Bool
        }
        call.httpBody = try JSONEncoder().encode(Body(vcpchatExtensions: contactActivity.map { Extensions(contactActivity: $0) }, model: configuration.model, messages: turns,
            temperature: temperature, contextTokenLimit: configuration.endpointMode == .vcpTools ? contextTokenLimit : nil,
            max_tokens: maxOutputTokens, stream: streaming))
        return call
    }
}

public struct BackgroundReplyJob: Codable, Sendable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "backgroundReplies"
    public let id: String, messageID: String, topicID: String
    public let userID: String?
    public init(id: String = UUID().uuidString, messageID: String, topicID: String, userID: String?) {
        self.id = id; self.messageID = messageID; self.topicID = topicID; self.userID = userID
    }
}

public struct FinishedReply: Sendable {
    public let text: String, reasoning: String
    public let segments: [HostedSegment]?
    public init(text: String, reasoning: String, segments: [HostedSegment]? = nil) { self.text = text; self.reasoning = reasoning; self.segments = segments }
    public init(data: Data) throws {
        struct Response: Decodable {
            struct Choice: Decodable {
                struct Message: Decodable { let content: String?, reasoning_content: String?, reasoning: String?, tool_calls: [JSONValue]? }
                let index: Int?, message: Message?
            }
            let choices: [Choice]?
        }
        guard let message = try JSONDecoder().decode(Response.self, from: data).choices?.first(where: { ($0.index ?? 0) == 0 })?.message,
              message.content != nil || message.reasoning_content != nil || message.reasoning != nil || message.tool_calls?.isEmpty == false else { throw ClientError.invalidResponse }
        var stream = HostedReplyStream()
        try stream.append(TokenDelta(text: message.content ?? "", reasoning: message.reasoning_content ?? message.reasoning ?? "", callParts: message.tool_calls ?? [], completeCalls: true, closesBatch: true))
        self.init(text: stream.text, reasoning: stream.reasoning, segments: stream.snapshot)
    }
}

extension ChatStore {
    public func registerBackgroundReply(_ job: BackgroundReplyJob) async throws {
        try await pool.write { try job.insert($0) }
    }
    public func backgroundReplies() async throws -> [BackgroundReplyJob] {
        try await pool.read { try BackgroundReplyJob.fetchAll($0) }
    }
    /// A late callback must neither resurrect a deleted message nor complete its regeneration.
    public func finishBackgroundReply(_ job: BackgroundReplyJob, reply: FinishedReply?, stopped: Bool = false, interrupted: Bool = false) async throws -> StoredMessage? {
        try await pool.write { db in
            guard try BackgroundReplyJob.deleteOne(db, key: job.id),
                  var message = try StoredMessage.fetchOne(db, key: job.messageID), message.topicID == job.topicID else { return nil }
            if let reply {
                guard message.content.utf8.count + message.reasoning.utf8.count + reply.text.utf8.count + reply.reasoning.utf8.count + HostedHistory.callBytes(message.assistantSegments) + HostedHistory.callBytes(reply.segments) <= 8_000_000 else { throw ClientError.tooLarge }
                message.assistantSegments = HostedHistory.joining(message.assistantSegments, text: message.content, tail: reply.segments, suffix: reply.text)
                message.content += reply.text; message.reasoning += reply.reasoning
            }
            if reply != nil && !interrupted && !stopped {
                message.status = "complete"
                if let id = job.userID {
                    try db.execute(sql: "DELETE FROM outbox WHERE id=?", arguments: [id])
                    try db.execute(sql: "UPDATE messages SET status='complete' WHERE id=? AND topicID=? AND role='user'", arguments: [id, job.topicID])
                }
            } else { message.status = stopped ? "stopped" : "interrupted" }
            try message.update(db)
            return message
        }
    }
}
