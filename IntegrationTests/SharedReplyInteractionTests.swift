import XCTest
import VChatCore
@testable import VChat

final class SharedReplyInteractionTests: XCTestCase {
    @MainActor func testSharedReplyUsesUTF16OffsetsAndOnlyAppearsInTheMatchingTranscript() throws {
        let vm = ChatViewModel(), agent = VCPAgent(id:"local-agent",name:"ContactLab")
        let topic = ChatTopic(id:"shared",ownerId:agent.id,title:"共享")
        vm.topics = [topic]; vm.activeTopicID = topic.id
        vm.rooms[topic.id] = ChatRoom(id:topic.id,messages:[])
        func append(_ offset:Int,_ text:String) -> Bool {
            vm.applySharedReply(.append(id:"same-reply",topic:topic.id,agent:agent,offset:offset,text:text))
        }
        XCTAssertTrue(append(0,"👋")); XCTAssertTrue(append(2,"好"))
        XCTAssertFalse(append(1,"重复")); XCTAssertEqual(vm.transcript.first?.text,"👋好")
        XCTAssertTrue(vm.messages.isEmpty)
        vm.activeTopicID = "other"; XCTAssertTrue(vm.transcript.isEmpty)
        vm.activeTopicID = topic.id
        XCTAssertTrue(append(0,"完整前缀")); XCTAssertEqual(vm.transcript.count,1)
        XCTAssertTrue(vm.applySharedReply(.end(id:"same-reply",topic:topic.id)))
        XCTAssertTrue(vm.transcript.isEmpty)
    }
}

extension SharedReplyInteractionTests {
    @MainActor func testPhoneDeletesAcrossMacDisconnect() async throws {
        let env=ProcessInfo.processInfo.environment
        guard let endpoint=env["LAB_DELETE_ENDPOINT"],let key=env["LAB_DELETE_KEY"],let device=env["LAB_DELETE_PHONE"],
              URL(string:endpoint)?.host=="localhost" else { throw XCTSkip("requires isolated 37 + desktop fixture") }
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        defer {try? FileManager.default.removeItem(at:root)}
        let db=try await ChatStore.open(path:root.appendingPathComponent("test.sqlite").path)
        let vm=ChatViewModel(),a=VCPAgent(id:"lab-only",name:"ContactLab")
        try await db.put(a,kind:"agent",id:a.id);vm.store=db;vm.agents=[a]
        vm.connectedFolders=ConnectedFolders(storage:root.appendingPathComponent("folders"));vm.services.fileNode.server=endpoint
        vm.services.fileNode.deviceID=device;vm.services.fileNode.enabled=true;vm.services.fileNode.topicTools.sponsor=true
        vm.services.fileNode.topicTools.writableAgents=[a.id];vm.serviceSecrets[.fileNodeKey]=key
        func wait(_ label:String,_ ok:() async throws->Bool) async throws {
            for _ in 0..<200 {if try await ok(){return};try await Task.sleep(for:.milliseconds(300))}
            throw NSError(domain:"SharedDelete: "+label,code:1)
        }
        func state() async throws -> [String:Bool] {let (data,_) = try await URLSession.shared.data(from: URL(string:endpoint+"/state")!);return try JSONDecoder().decode([String:Bool].self,from:data)}
        func topics() async throws -> [ChatTopic] {try await db.records(ChatTopic.self,kind:"topic")}
        await vm.connectMobileTools(persist:false)
        try await wait("all three test topics mirrored"){let s=try await state();return try await topics().count==3 && s["macMirrored"]==true}
        let original=try await topics();let controlBefore=try await db.messages(topicID:"keep-control")
        let first=try XCTUnwrap(original.first{$0.id=="delete-A"}),second=try XCTUnwrap(original.first{$0.id=="delete-B"})
        await vm.removeTopic(first)
        try await wait("Mac acknowledged online delete then disconnected"){let s=try await state();return s["macA"]==true && s["mac"]==false}
        await vm.fileNode.stop();await vm.removeTopic(second)
        let beforeReconnect=try await state();XCTAssertEqual(beforeReconnect["goneB"],false)
        let left=try await topics();XCTAssertEqual(left.map(\.id),["keep-control"])
        await vm.connectMobileTools(persist:false)
        try await wait("Mac reconnected and acknowledged the queued delete"){let s=try await state();return s["macB"]==true&&s["mac"]==true&&s["keep"]==true}
        await vm.fileNode.stop();await vm.connectMobileTools(persist:false)
        try await wait("phone reconnected"){try await state()["mobile"]==true}
        let final=try await topics(),after=try await db.messages(topicID:"keep-control")
        XCTAssertEqual(final.map(\.id),["keep-control"]);XCTAssertEqual(after.map(\.id),controlBefore.map(\.id));XCTAssertEqual(after.map(\.content),["fixture:keep-control"])
        await vm.fileNode.stop()
    }
}
