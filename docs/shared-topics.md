# 让 iPhone 和桌面共享 Agent 话题（build 27）

同一个 Agent 可以有多个共享话题。两端各看各的；在另一端打开同一话题，可以看到同一条回复继续生成。Agent 主动联系时，消息同步到已配对设备，**提醒只发给一台**。

## 先分清要装哪一层

| 想做什么 | 桌面端 | VCPToolBox 后端 |
| --- | --- | --- |
| 手动导入或双向同步 Agent、历史和头像 | 启用支持 Wire 1.6 的 VCPMobileSync，与 iPhone 配对 | 不需要 ContactUser |
| iPhone 锁屏、断网后取回自己发起的回复 | 不需要桌面在线 | 安装 [VChatReplySync](../Companion/VChatReplySync/README.md)；iPhone 开启「后台收回复」和「使用 VCP 回复续传插件」 |
| 实时共享单聊、接力看流、同步删除、按设备顺位提醒 | 能发布 TopicSponsor 并处理共享事件的 VCPChat | 带共享话题适配的 ContactUser、聊天处理器和分布式 WebSocket；主动联系另需配置心跳 |

下面是第三种接法。**本 Release 交付 iOS 客户端**，源码附带 VChatReplySync；不含桌面程序或 ContactUser 后端发行包。已有普通 TopicSponsor 或能完成 Wire 同步，并不能说明实时共享已经接通。

## 已有适配版：发布节点，再配对

1. **桌面（Mac / Windows）**：让 VCPChat 的聊天连接和分布式节点指向同一 VCP 服务。启用桌面分布式节点，发布该端的 TopicSponsor。到服务端查看已注册节点，记录它的 `capabilities.contactDeviceId` 和实际发布的工具名；不要用电脑名称代替安装 ID。
2. **iPhone**：在「移动工具节点」填入同一 VCP 的分布式服务地址和 **分布式 Key**。打开「TopicSponsor · 创建与回复话题」，仅给需要的 Agent 开启「允许创建和追加回复」，点「保存并连接」（已连接就点「保存并重新发布工具」）。不必授权文件夹。聊天 API Key、分布式 Key 与桌面同步 Token 分别用于不同连接。手机节点在前台收消息；App 未运行时不发 APNs 提醒。
3. **后端**：在适配版的 `Plugin/ContactUser/` 将 `config.env.example` 复制为 `config.env`（已有配置只编辑对应项）。按实际注册值替换下例中的 ID、工具名和 Agent 名。手机工具名带本机后缀，要完整照抄。

   ```dotenv
   CONTACT_SHARED_TOPICS=true
   CONTACT_DEVICE_BINDINGS='{"<桌面安装ID>":{"tool":"MacTopicSponsor","agents":["<Agent名>"]},"<手机安装ID>":{"tool":"MobileTopicSponsor_<本机后缀>","agents":["<Agent名>"]}}'
   ```

   Windows 同样按**已发布**的名字填写，例如 `WinTopicSponsor`。每台安装使用不同 ID；聊天 HTTP 与该端的分布式 WebSocket 必须使用同一个 ID。按部署流程加载配置；若更换聊天处理器、WebSocket 或回复续传路由，安排空闲时重启服务。配置密钥和 `AppData/ContactUser/contact.sqlite` 保留在本机。
4. **主动联系**：在目标 Agent 的心跳提示中加入 `{{VCPContactUser}}`，让它调用 `ContactUser`，而不是逐台直接调用 TopicSponsor。已有话题先用 `command=ListTopics` 和 `maid` 查 ID，再用 `topic_id` 追加；新话题用 `topic_name`。正文填 `initial_message`。同一次心跳或重试复用同一个投递标识。

## 移植到自己的桌面端和后端

**桌面端要分开处理“写记录”和“提醒”。** 在聊天发送入口生成稳定的用户消息 ID。仅当用户确实点了发送，才向同源聊天请求附上以下字段；打开话题、回放历史、接收镜像和流式更新都不要上报为发言。同步来的消息不能改变本机当前选择的话题。

```json
{"vcpchatExtensions":{"contactActivity":{"kind":"human_send","deviceId":"<安装ID>","eventId":"<用户消息ID>","conversation":{"maid":"<Agent名>","topic":"<话题ID>","title":"<话题标题>","text":"<本次发言>","replyId":"<助手回复ID>"}}}}
```

- 在分布式连接的 `register_tools` 中发布 `contactDeviceId`，按实际实现声明 `sharedTopics: 1`、`sharedStreams: 1`、`sharedDeletes: 1`。TopicSponsor 支持 `DescribeSharedTopic` 查询话题、`ApplySharedMessage` 按消息 ID 幂等落库、`NotifySharedTopic` 单独提醒并返回回执。不要在写入镜像时顺手弹一次通知。
- 接到 `shared_stream` 时按话题和原回复 ID 更新同一条消息，偏移按 **UTF-16 码元**计算；重连用 `shared_stream_subscribe` 补流，最终记录仍写回原 ID。接到 `shared_topic_removed`，删除对应本地话题并落盘后再回 `shared_delete_applied`。iPhone 发起删除使用 `shared_delete_request`。
- Electron 版移植入口：`modules/ipc/chatHandlers.js` 负责发言元数据，`VCPDistributedServer/VCPDistributedServer.js` 负责能力注册和分发，`modules/services/sharedTopicReplica.js` 负责镜像和提醒。iOS 对应实现见 [节点注册、重连与删除](../Sources/VChatCore/MobileFileNode.swift) 和 [TopicSponsor 命令与授权](../Sources/VChatCore/TopicTools.swift)。

**后端要让生成任务独立于某台设备的 HTTP 连接。** `modules/chatCompletionHandler.js` 接收并消费 `contactActivity`，把真实发言交给 ContactUser 排序；分布式 WebSocket 按已绑定安装 ID、工具和 Agent 选节点。若启用手机回复续传，使用 build 27 随附的插件，把同一份元数据转交原聊天处理器。只装续传插件，不会自动建立共享话题账本。

- ContactUser 持久化话题、事件、各设备游标、提醒回执和删除标记。客户端断流只移除订阅，不取消共享生成；重连先处理删除，旧镜像不得恢复已删话题。
- 最近设备按服务器收到的**不重复真实发言**排序。心跳先写一条共享消息，再提醒最近在线的授权端；确定离线或未发送时才顺位。已经发出但回执不明时查原投递，不能换个 ID 再提醒下一台。

## 用一个测试话题验收

1. 桌面和手机各选不同话题，先在桌面发一句，再在手机发一句。触发一次心跳：只有手机提醒，桌面可看到同一条记录，当前话题不跳转。手机「停止发布」后触发**下一次**心跳：这次只有桌面提醒。
2. 桌面发一条慢回复，出字后断开桌面连接。在手机打开同一话题，应接着显示；桌面重连后只有一条完整回复。
3. 让桌面离线，在手机删除这个**测试话题**。桌面重连后也应删除，再同步一次不会复活。
