import XCTest
@testable import VChatCore

final class ContactDeliveryTests: XCTestCase {
    func testRealSendMetadataOnlyForPairedEndpoint() throws {
        var node = FileNodeSettings()
        node.enabled = true; node.server = "http://127.0.0.1:9191"; node.deviceID = "phone"
        let endpoint = ConnectionConfiguration(server: node.server,model: "test")
        var request = ChatRequest(configuration: endpoint,apiKey: "test",messages: [])
        func extensions(_ r: ChatRequest) throws -> JSONValue {
            try JSONDecoder().decode(JSONValue.self,from: XCTUnwrap(try r.urlRequest(streaming: true).httpBody))["vcpchatExtensions"]
        }
        XCTAssertEqual(try extensions(request), .null)
        request.contactActivity = node.contactActivity(for: endpoint,eventID:"human-1")
        XCTAssertEqual(try extensions(request)["contactActivity"]["deviceId"].text,"phone")
        XCTAssertNil(node.contactActivity(for: ConnectionConfiguration(server:"http://127.0.0.1:9192",model:"test"),eventID:"human-1"))
    }
    @MainActor func testLastMomentLocationDoesNotReplaceDeviceActivity() async throws {
        var node = FileNodeSettings()
        node.enabled = true; node.server = "http://127.0.0.1:9191"; node.deviceID = "phone"
        let endpoint = ConnectionConfiguration(server: node.server, model: "test")
        var request = ChatRequest(configuration: endpoint, apiKey: "test", messages: [ChatTurn(role: "user", content: "hello")])
        request.contactActivity = node.contactActivity(for: endpoint, eventID: "human-1")
        for allowed in [true, false] {
            let call = try await request.urlRequest(streaming: true, locationText: { allowed ? "fixture location" : nil })
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(call.httpBody)) as? [String: Any])
            let ext = try XCTUnwrap(json["vcpchatExtensions"] as? [String: Any])
            XCTAssertEqual((ext["contactActivity"] as? [String: Any])?["deviceId"] as? String, "phone")
            let turns = try XCTUnwrap(json["messages"] as? [[String: Any]])
            XCTAssertEqual(turns.compactMap { $0["content"] as? String }, allowed ? ["fixture location", "hello"] : ["hello"])
        }
    }
    func testCommittedReceiptAcrossRPCsAndPermissions() async throws {
        let dir=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:dir) }
        let store=try ChatStore(path:dir.appendingPathComponent("chat.db").path)
        let agent=VCPAgent(name:"Amadeus")
        try await store.put(agent,kind:"agent",id:agent.id)
        var policy=TopicToolPolicy();policy.sponsor=true;policy.writableAgents=[agent.id]
        var fields:[String:JSONValue]=["command":.string("CreateTopic"),"maid":.string(agent.name),"topic_name":.string("Hello"),"initial_message":.string("Hi"),"contact_delivery_id":.string("delivery-1")]
        let a=try await store.executeTopicTool("CreateTopic",arguments:.object(fields),requestID:"rpc1",policy:policy)
        fields["contact_receipt_only"] = .bool(true)
        let b=try await store.executeTopicTool("CreateTopic",arguments:.object(fields),requestID:"rpc2",policy:policy)
        XCTAssertEqual(a.value["topic_id"],b.value["topic_id"]);XCTAssertEqual(a.value["contact_delivery_id"].text,"delivery-1")
        fields["contact_delivery_id"] = .string("not-seen")
        let miss=try await store.executeTopicTool("CreateTopic",arguments:.object(fields),requestID:"rpc3",policy:policy)
        XCTAssertEqual(miss.value["topic_id"],.null)
        policy.writableAgents=[]
        let refused=try await store.executeTopicTool("CreateTopic",arguments:.object(fields),requestID:"rpc4",policy:policy)
        XCTAssertEqual(refused.value["contact_unavailable"],.bool(true))
        let topics=try await store.records(ChatTopic.self,kind:"topic"); XCTAssertEqual(topics.count,1)
    }
    func testSharedMirrorAndIndependentAlertReceipt() async throws {
        let dir=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:dir) }
        let store = try ChatStore(path:dir.appendingPathComponent("chat.db").path), agent=VCPAgent(name:"DeviceLab")
        try await store.put(agent,kind:"agent",id:agent.id)
        var policy=TopicToolPolicy();policy.sponsor=true;policy.writableAgents=[agent.id]
        let args:JSONValue = .object(["maid":.string(agent.name),"topic_id":.string("work"),"topic_name":.string("论文"),"message_id":.string("contact_one"),"message":.string("一条"),"role":.string("assistant"),"delivery_id":.string("occurrence")])
        for id in ["1","2"] { _ = try await store.executeTopicTool("ApplySharedMessage",arguments:args,requestID:id,policy:policy) }
        let history=try await store.messages(topicID:"work")
        XCTAssertEqual(history.map(\.id),["contact_one"])
        let a=try await store.executeTopicTool("NotifySharedTopic",arguments:args,requestID:"3",policy:policy)
        let b=try await store.executeTopicTool("NotifySharedTopic",arguments:args,requestID:"4",policy:policy)
        XCTAssertEqual(a.value["show_notice"].bool,true);XCTAssertEqual(b.value["show_notice"].bool,false)
    }
}
