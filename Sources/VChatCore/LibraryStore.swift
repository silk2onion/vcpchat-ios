import Foundation
import GRDB

public struct SharedRemoval: Codable, Sendable {
    public let scope: String, maid: String, topic: String
    public var pending: Bool
    public init(scope: String, maid: String, topic: String, pending: Bool = true) {
        self.scope=scope; self.maid=maid; self.topic=topic; self.pending=pending
    }
    public var key: String { scope + "|" + topic }
}
extension ChatStore {
    public func sharedRemoval(_ key: String) async throws -> SharedRemoval? {
        try await pool.read { db in
            try Data.fetchOne(db, sql:"SELECT payload FROM library WHERE kind='shared-removal' AND id=?",arguments:[key]).map { try JSONDecoder().decode(SharedRemoval.self,from:$0) }
        }
    }
    public func records<T: Decodable & Sendable>(_ type: T.Type, kind: String) async throws -> [T] {
        try await pool.read { db in
            try Data.fetchAll(db, sql: "SELECT payload FROM library WHERE kind=? ORDER BY updatedAt DESC", arguments: [kind]).map { try JSONDecoder().decode(type, from: $0) }
        }
    }
    public func put<T: Encodable & Sendable>(_ value: T, kind: String, id: String) async throws {
        let data = try JSONEncoder().encode(value)
        try await pool.write { db in
            try db.execute(sql: "INSERT INTO library(kind,id,payload,updatedAt) VALUES(?,?,?,?) ON CONFLICT(kind,id) DO UPDATE SET payload=excluded.payload,updatedAt=excluded.updatedAt", arguments: [kind, id, data, Date().timeIntervalSince1970])
        }
    }
    public func removeRecord(kind: String, id: String) async throws {
        try await pool.write { try $0.execute(sql: "DELETE FROM library WHERE kind=? AND id=?", arguments: [kind, id]) }
    }
    public func removeTopic(_ id: String, shared: SharedRemoval? = nil) async throws {
        try await pool.write { db in
            if let shared {
                guard shared.topic == id else { throw ClientError.server("共享删除的话题不匹配") }
                try db.execute(sql:"INSERT OR REPLACE INTO library(kind,id,payload,updatedAt) VALUES('shared-removal',?,?,?)",arguments:[shared.key,try JSONEncoder().encode(shared),Date().timeIntervalSince1970])
            }
            try db.execute(sql: "DELETE FROM outbox WHERE id IN (SELECT id FROM messages WHERE topicID=?)", arguments: [id])
            try db.execute(sql: "DELETE FROM messages WHERE topicID=?", arguments: [id])
            try db.execute(sql: "DELETE FROM library WHERE kind='draft' AND id=?", arguments: [id])
            try db.execute(sql: "DELETE FROM library WHERE kind='topic' AND id=?", arguments: [id])
        }
    }
    public func removeMessage(_ id: String) async throws {
        try await pool.write { db in
            try db.execute(sql: "DELETE FROM outbox WHERE id=?", arguments: [id])
            try db.execute(sql: "DELETE FROM messages WHERE id=?", arguments: [id])
        }
    }
}
