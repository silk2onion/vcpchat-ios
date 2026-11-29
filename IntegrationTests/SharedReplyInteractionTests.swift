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
