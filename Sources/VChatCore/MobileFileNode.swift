import Foundation
public struct FileNodeSettings: Codable, Sendable, Equatable {
    public var server = ""
    public var name = "VCPChat Mobile"
    public var deviceID = UUID().uuidString
    public var enabled = false
    public var topicTools = TopicToolPolicy()
    public init() {}
    enum CodingKeys: String, CodingKey { case server, name, deviceID, enabled, topicTools }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        server = try c.decodeIfPresent(String.self,forKey: .server) ?? ""
        name = try c.decodeIfPresent(String.self,forKey: .name) ?? "VCPChat Mobile"
        deviceID = try c.decodeIfPresent(String.self,forKey: .deviceID) ?? UUID().uuidString
        enabled = try c.decodeIfPresent(Bool.self,forKey: .enabled) ?? false
        topicTools = try c.decodeIfPresent(TopicToolPolicy.self,forKey: .topicTools) ?? TopicToolPolicy()
    }
}
extension FileNodeSettings {
    public var removalScope: String? {
        guard let url = try? MobileFileTool.endpoint(server:server,key:"scope") else { return nil }
        return deviceID + "|" + url.absoluteString
    }
    public func removal(topic: ChatTopic, agent: VCPAgent?) -> SharedRemoval? {
        guard topic.ownerType=="agent",let agent,agent.id==topic.ownerId,topicTools.sponsor,
              topicTools.writableAgents.contains(agent.id),let scope=removalScope,
              topic.id.range(of:"^[A-Za-z0-9_-]{1,160}$",options:.regularExpression) != nil else {return nil}
        return SharedRemoval(scope:scope,maid:agent.name,topic:topic.id)
    }
    public func contactActivity(for config: ConnectionConfiguration, eventID: String) -> ContactActivity? {
        guard enabled, let node = try? MobileFileTool.endpoint(server: server, key: "origin-check"),
              let api = try? config.chatEndpoint(), let host = node.host?.lowercased(),
              host == api.host?.lowercased(), (node.scheme == "wss") == (api.scheme == "https"),
              (node.port ?? (node.scheme == "wss" ? 443 : 80)) == (api.port ?? (api.scheme == "https" ? 443 : 80))
        else { return nil }
        return ContactActivity(deviceId: deviceID, eventId: eventID)
    }
}
public enum MobileFileTool {
    public static let commands = ["ListAllowedDirectories","ListDirectory","FileInfo","ReadFile","WriteFile","AppendFile","EditFile","CopyFile","MoveFile","RenameFile","DeleteFile","CreateDirectory"]
    public static func manifest(deviceID: String) throws -> JSONValue {
        let suffix = deviceID.filter { $0.isASCII && ($0.isLetter || $0.isNumber) }
        guard !suffix.isEmpty, suffix.count <= 80 else { throw ClientError.server("设备标识无效") }
        return .object(["name": .string("MobileFileOperator_" + suffix),"displayName": .string("移动文件操作器"),"pluginType": .string("synchronous"),"entryPoint": .object(["command": .string("native:connected-folders")]),"communication": .object(["protocol": .string("direct"),"timeout": .number(120000)]),"version": .string("1.0.0"),"description": .string("直接操作本设备经用户连接并授权的文件夹，修改前保存备份。路径必须相对于folderId；不访问未授权目录。"),"capabilities": .object(["invocationCommands": .array(commands.map { .object(["command": .string($0),"description": .string($0 == "ListAllowedDirectories" ? "列出已授权Agent的文件夹id、名称和权限，不返回系统绝对路径。" : "必需folderId。路径相对于该目录；ListDirectory用directoryPath（根目录空字符串），文件用filePath，复制/移动/改名用sourcePath与destinationPath。ReadFile上限200KB；修改前ReadFile或FileInfo取得expectedVersion。WriteFile用content及encoding(utf8/base64)，覆盖须overwrite:true。EditFile用oldText和content作单次唯一替换。文件上限20MB，目录备份上限100MB/2000项，同名目标不覆盖。")]) })])])
    }
    public static func endpoint(server: String,key: String) throws -> URL {
        guard !key.isEmpty, var c = URLComponents(string: server),["http","https","ws","wss"].contains(c.scheme),c.host != nil,c.user == nil,c.password == nil,c.query == nil,c.fragment == nil else { throw ClientError.server("请填写不带密钥或查询参数的 VCP 分布式地址") }
        // The backend compares raw paths; reuse the raw-safe key validation.
        _ = try SocketEndpoint.url(server: server,key: key,channel: .info)
        c.scheme = ["https","wss"].contains(c.scheme) ? "wss" : "ws"
        var path = c.percentEncodedPath; while path.hasSuffix("/") { path.removeLast() }; if path.hasSuffix("/vcp-distributed-server") { path.removeLast("/vcp-distributed-server".count) }
        c.percentEncodedPath = path + "/vcp-distributed-server/VCP_Key=" + key
        guard let url = c.url else { throw ClientError.invalidConfiguration }; return url
    }
    public static func execute(_ input: JSONValue,requestID: String,folders: ConnectedFolders) async throws -> JSONValue {
        guard case .object(var args) = input, commands.contains(input["command"].text), !requestID.isEmpty,requestID.count <= 160 else { throw ClientError.server("移动文件操作器参数或指令无效") }
        if args["overwrite"] != nil { args["overwrite"] = .bool(input["overwrite"].bool == true || input["overwrite"].text == "true") }
        let value = try await folders.execute(folderID: input["folderId"].text,args: args,operationID: requestID,agent: true)
        return .object(["status": .string("success"),"result": .object(["details": value,"content": .array([.object(["type": .string("text"),"text": .string(value["text"].text.isEmpty ? value.pretty : value["text"].text)])])])])
    }
}
/// Frame offsets on the shared VCP wire are JavaScript UTF-16 code units.
public enum SharedReplyUpdate: Sendable {
    case append(id:String, topic:String, agent:VCPAgent, offset:Int, text:String)
    case end(id:String, topic:String)
    case reset
}
public actor MobileFileNode {
    private let folders: ConnectedFolders
    private let store: ChatStore?
    private let rerank: RecallRerankSettings
    private let rerankKey: String
    private let sharedNotice: (@Sendable (String,String,String) async -> Void)?
    private let topicChanged: (@Sendable (String) async -> Void)?
    private let sharedReply: (@Sendable (SharedReplyUpdate) async -> Bool)?
    private let socket = JSONSocket()
    private var task: Task<Void,Never>?
    private var timeout: Task<Void,Never>?
    private var generation: UUID?
    private var continuation: AsyncStream<String>.Continuation?
    private var removedTopics = Set<String>()
    private var sessionSettings: FileNodeSettings?
    private var acknowledged = false
    public func sendRemoval(_ removal: SharedRemoval) async {
        guard sessionSettings?.removalScope==removal.scope else { return };removedTopics.insert(removal.topic)
        guard acknowledged else {return}
        do { try await socket.send(.object(["type":.string("shared_delete_request"),"data":.object(["maid":.string(removal.maid),"topic":.string(removal.topic)])])) }
        catch { await socket.close() } // persisted outbox drains on reconnect
    }
    public init(folders: ConnectedFolders, store: ChatStore? = nil, rerank: RecallRerankSettings = .init(), rerankKey: String = "", topicChanged: (@Sendable (String) async -> Void)? = nil,sharedNotice: (@Sendable (String,String,String) async -> Void)? = nil, sharedReply: (@Sendable (SharedReplyUpdate) async -> Bool)? = nil) {
        self.sharedReply = sharedReply
        self.sharedNotice=sharedNotice
        self.folders = folders; self.store = store; self.rerank = rerank; self.rerankKey = rerankKey; self.topicChanged = topicChanged
    }
    public func start(_ settings: FileNodeSettings,key: String) async throws -> AsyncStream<String> {
        await stop(); let url = try MobileFileTool.endpoint(server: settings.server,key: key), manifest = try MobileFileTool.manifest(deviceID: settings.deviceID), id = UUID(); generation = id; sessionSettings = settings
        let topics = try MobileTopicTool.manifests(deviceID: settings.deviceID,policy: settings.topicTools)
        guard topics.isEmpty || store != nil else { throw ClientError.server("话题工具需要本机数据库") }
        let tools = [manifest] + topics
        let (updates,c) = AsyncStream<String>.makeStream(bufferingPolicy: .bufferingNewest(8)); continuation = c
        task = Task {
            while !Task.isCancelled && generation == id {
                c.yield("正在鉴权"); acknowledged = false
                let stream = await socket.connect(url)
                timeout = Task { do { try await Task.sleep(for: .seconds(10)) } catch { return }; if generation == id && !acknowledged { await socket.close() } }
                var sharedAgents: [String: VCPAgent] = [:]
                do { for try await message in stream {
                    guard generation == id, !Task.isCancelled else { return }
                    if message["type"].text == "connection_ack" {
                        timeout?.cancel(); acknowledged = true
                        try await socket.send(.object(["type": .string("register_tools"),"data": .object(["serverName": .string(settings.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "VCPChat Mobile" : settings.name),"capabilities": .object(["contactDeviceId": .string(settings.deviceID),"sharedTopics": .number(1),"sharedDeletes": .number(settings.topicTools.sponsor ? 1 : 0),"sharedStreams": .number(sharedReply != nil && settings.topicTools.sponsor ? 1 : 0)]), "tools": .array(tools)])]))
                        if settings.topicTools.sponsor,let store {
                            removedTopics.removeAll()
                            for r in try await store.records(SharedRemoval.self,kind:"shared-removal") where r.scope==settings.removalScope {
                                removedTopics.insert(r.topic);guard r.pending else {continue}
                                if (try? await store.topicAgent(.object(["maid":.string(r.maid)]),policy:settings.topicTools,writing:true)) != nil { await sendRemoval(r) }
                            }
                        }
                        c.yield("已连接"); continue
                    }
                    if acknowledged,["shared_delete_received","shared_topic_removed"].contains(message["type"].text),let store,let scope=settings.removalScope {
                        let d=message["data"],tid=d["topic"].text,maid=d["maid"].text
                        guard settings.topicTools.sponsor,tid.range(of:"^[A-Za-z0-9_-]{1,160}$",options:.regularExpression) != nil,
                              let agent=try? await store.topicAgent(.object(["maid":.string(maid)]),policy:settings.topicTools,writing:true) else {continue}
                        let r=SharedRemoval(scope:scope,maid:maid,topic:tid,pending:false)
                        if message["type"].text=="shared_delete_received" {
                            guard let old=try await store.sharedRemoval(r.key),old.maid==maid else {continue}
                            try await store.put(r,kind:"shared-removal",id:r.key)
                        } else {
                            let existing = try await store.records(ChatTopic.self,kind:"topic").first{$0.id==tid}
                            guard existing == nil || (existing?.ownerId==agent.id && existing?.ownerType=="agent") else {continue}
                            try await store.removeTopic(tid,shared:r);removedTopics.insert(tid);await topicChanged?(tid)
                            try await socket.send(.object(["type":.string("shared_delete_applied"),"data":d]))
                        }
                        continue
                    }
                    if acknowledged, message["type"].text == "shared_stream", settings.topicTools.sponsor, let sharedReply {
                        let f = message["data"], scope = f["scope"], maid = scope["itemId"].text
                        let tid = scope["topicId"].text, mid = f["id"].text
                        guard scope["itemType"].text == "agent", !maid.isEmpty, !tid.isEmpty, !mid.isEmpty else { continue }
                        if removedTopics.contains(tid) {continue}
                        if f["kind"].text == "streamEnd" {
                            _ = await sharedReply(.end(id:mid,topic:tid))
                        } else if f["kind"].text == "stream", case .string(let body) = f["body"],
                                  let n = f["offset"].number, let offset = Int(exactly:n), offset >= 0 {
                            if sharedAgents[maid] == nil {
                                sharedAgents[maid] = try? await store?.topicAgent(.object(["maid":.string(maid)]),policy:settings.topicTools,writing:true)
                            }
                            guard let agent = sharedAgents[maid], generation == id else { continue }
                            if !(await sharedReply(.append(id:mid,topic:tid,agent:agent,offset:offset,text:body))) {
                                try await socket.send(.object(["type":.string("shared_stream_subscribe")]))
                            }
                        }
                        continue
                    }
                    guard acknowledged,message["type"].text == "execute_tool" else { continue }
                    let data = message["data"], requestID = data["requestId"].text
                    guard !requestID.isEmpty,requestID.count <= 160,tools.contains(where: { $0["name"].text == data["toolName"].text }) else { continue }
                    var answer: [String: JSONValue] = ["requestId": .string(requestID)]
                    do {
                        if data["toolName"].text == manifest["name"].text { answer["result"] = try await MobileFileTool.execute(data["toolArgs"],requestID: requestID,folders: folders) }
                        else {
                            let a=data["toolArgs"]
                            if removedTopics.contains(a["topic_id"].text),["ApplySharedMessage","NotifySharedTopic"].contains(a["command"].text),let scope=settings.removalScope,
                               let r=try await store?.sharedRemoval(scope+"|"+a["topic_id"].text),r.maid==a["maid"].text {
                                await sendRemoval(r)
                                throw ClientError.server("此共享话题已删除")
                            }
                            let reply = try await executeTopic(tool: data["toolName"].text,args: data["toolArgs"],requestID: requestID,policy: settings.topicTools)
                            answer["result"] = .object(["status": .string("success"),"result": .object(["details": reply.value,"content": .array([.object(["type": .string("text"),"text": .string(reply.value.pretty)])])])])
                            if reply.value["show_notice"].bool == true { let a=data["toolArgs"]; await sharedNotice?(a["topic_id"].text,a["topic_name"].text,a["message"].text) }; if let topicID = reply.changedTopicID { await topicChanged?(topicID) }
                        }
                        answer["status"] = .string("success")
                    }
                    catch { answer["status"] = .string("error"); answer["error"] = .string(error.localizedDescription) }
                    guard generation == id,!Task.isCancelled else { return }
                    try await socket.send(.object(["type": .string("tool_result"),"data": .object(answer)]))
                } } catch { if Task.isCancelled || generation != id { return } }
                timeout?.cancel(); await socket.close(); guard generation == id,!Task.isCancelled else { return }
                _ = await sharedReply?(.reset)
                c.yield("已断开，3 秒后重连"); do { try await Task.sleep(for: .seconds(3)) } catch { return }
            }
        }
        return updates
    }
    private func executeTopic(tool: String,args input: JSONValue,requestID: String,policy: TopicToolPolicy) async throws -> TopicToolReply {
        guard let store,case .object(var fields) = input else { throw ClientError.server("话题参数或数据库不可用") }
        if fields["topic_id"] == nil { fields["topic_id"] = fields["topicId"] ?? fields["TopicId"] }
        let args = JSONValue.object(fields)
        var command = args["command"].text
        if tool.hasPrefix("MobileDeepMemo_") {
            guard policy.deepMemo,command.isEmpty || command == "DeepMemo" else { throw ClientError.server("DeepMemo指令无效") }
            let agent = try await store.topicAgent(args,policy: policy)
            let query = try MobileTopicTool.text(args["keyword"],limit: 2000)
            let window = try MobileTopicTool.integer(args["window_size"],default: 10,range: 1...20)
            let limit = try MobileTopicTool.integer(args["limit"],default: 10,range: 1...10)
            var hits = try await store.recall(agentID: agent.id,query: RecallQuery(query),window: window,limit: limit)
            let requested: Bool?
            switch args["rerank"] {
            case .null: requested = nil
            case .bool(let value): requested = value
            case .string(let value) where ["true","false"].contains(value.lowercased()): requested = value.lowercased() == "true"
            default: throw ClientError.server("rerank必须为true或false")
            }
            if requested ?? rerank.enabled { hits = try await RecallReranker().rank(hits,query: query,settings: rerank,key: rerankKey) }
            return TopicToolReply(value: .object(["agent_id": .string(agent.id),"source": .string("本机聊天记录"),"hits": .array(hits.map(\.json)),"count": .number(Double(hits.count))]),changedTopicID: nil)
        }
        if tool.hasPrefix("MobileTopicMemo_") {
            guard policy.memo else { throw ClientError.server("TopicMemo未启用") }; if command.isEmpty { command = "ListTopics" }
            guard MobileTopicTool.memoCommands.contains(command) else { throw ClientError.server("TopicMemo只支持只读查询") }
        } else {
            guard policy.sponsor,(MobileTopicTool.sponsorCommands.contains(command) || ["DescribeSharedTopic","ApplySharedMessage","NotifySharedTopic"].contains(command)) else { throw ClientError.server("TopicSponsor指令未启用或不支持") }
        }
        return try await store.executeTopicTool(command,arguments: args,requestID: requestID,policy: policy,removalScope:sessionSettings?.removalScope)
    }
    public func stop() async { generation = nil; acknowledged=false; sessionSettings=nil; _ = await sharedReply?(.reset); task?.cancel(); task = nil; timeout?.cancel(); timeout = nil; await socket.close(); continuation?.yield("未连接"); continuation?.finish(); continuation = nil }
}
