# 2026-11-28 · 桌面与后端有哪些值得迁到 iOS

对照已发布的 [iOS 0.3.6 beta 4（build 22）](https://github.com/silk2onion/vcpchat-ios/releases/tag/v0.3.6-beta.4)。相对上次分别查到的版本，桌面 [ea8942cf → 262ceb93](https://github.com/lioensky/VCPChat/compare/ea8942cf...262ceb93) 多 19 个提交，后端 [34fb5d0f → 1ee3f4cb](https://github.com/lioensky/VCPToolBox/compare/34fb5d0f...1ee3f4cbd) 多 35 个（均含合并提交）。这里比较公开 main，不推断 37 的当前部署版本。

## 推荐的次序

1. **手动工具调用改用 JSON。** iOS [记忆中心](https://github.com/silk2onion/vcpchat-ios/blob/v0.3.6-beta.4/Sources/VChatCore/MemoryCenter.swift#L35-L51) 与[服务器文件](https://github.com/silk2onion/vcpchat-ios/blob/v0.3.6-beta.4/Sources/VChatCore/ServerFiles.swift#L19-L48)还把参数拼成工具标记，正文含分隔符时会被拒绝。桌面[统一发送 JSON](https://github.com/lioensky/VCPChat/commit/6f77337c4)；[新版后端](https://github.com/lioensky/VCPToolBox/blob/1ee3f4cbd/docs/API_ROUTES.md#L263-L294)在同一路径接受新旧两种格式。优先解决含协议示例的日记不能原样保存；保留旧后端可用性及审批，不能在写入结果不明时换格式再发。这条链路与聊天中的原生 FC 分开。
2. **单条或多条消息分享为 PNG。** 桌面 [#378](https://github.com/lioensky/VCPChat/pull/378) 可预览选中的消息，并分别隐藏思考、工具和时间。iOS 已可存回复里的原图、[导出 Markdown 对话](https://github.com/silk2onion/vcpchat-ios/blob/v0.3.6-beta.4/Sources/VChatApp/ChatView.swift#L131)，缺的是把消息本身排成分享图。建议消息菜单进入，默认隐藏思考和工具参数，按原对话顺序预览，再走系统分享。
3. **HTML 气泡匹配宿主浅色主题。** iOS [岛文档](https://github.com/silk2onion/vcpchat-ios/blob/v0.3.6-beta.4/Sources/VChatRendering/HTMLIsland.swift#L205-L212) 已设置 color-scheme 和 data-vcp-host-theme；桌面和后端模板用的 body.light-theme 与 data-vcp-theme 不会因此自动匹配。先对齐标记和颜色变量，尊重作者已写的日夜两套配色，不强刷所有深色卡。来源：[桌面 #385](https://github.com/lioensky/VCPChat/pull/385)、[后端 #668](https://github.com/lioensky/VCPToolBox/pull/668)。
4. **按日记本语义检索。** iOS 的[语义搜索](https://github.com/silk2onion/vcpchat-ios/blob/v0.3.6-beta.4/Sources/VChatCore/MemoryCenter.swift#L86-L105)走全库 LightMemo，按文件 ID 整理结果。新版[只读记忆接口](https://github.com/lioensky/VCPToolBox/blob/1ee3f4cbd/docs/MEMORY_SEARCH_HOOK.md#L15-L97)允许限定已授权日记库，保留服务端排名，区分直接和联想命中。适合记忆中心，普通聊天不重复注入召回。需要管理员签发独立只读令牌；用该令牌搜索不应预先调用管理接口列目录。未配置时可继续使用原搜索，已配置后若返回 403 则提示日记库未授权，不回退到全库查询。返回的是片段，打开原笔记或编辑仍需原有权限。

## 顺手修与暂缓项

- **表情目录缺包时不借图。** 当目录没有目标包、文件名也没命中时，桌面 [#380](https://github.com/lioensky/VCPChat/pull/380) 保留原 URL；[iOS 当前回退](https://github.com/silk2onion/vcpchat-ios/blob/v0.3.6-beta.4/Sources/VChatRendering/EmoticonCatalog.swift#L60-L89)会扫描整个目录并选相似项。优先消除错图，不取消同一包内的容错。
- **静态 Mermaid 仅考虑本地修正。** 桌面 [#383](https://github.com/lioensky/VCPChat/pull/383) 增加确定性修正和可选模型重试；iOS 的[原生解析器](https://github.com/silk2onion/vcpchat-ios/blob/v0.3.6-beta.4/Vendor/MermaidKit/Sources/MermaidLayout/MermaidParser.swift#L946-L976)已识别多种 subgraph 写法。先找手机确实失败的样例，再对渲染副本修正，不改聊天原文。实时图表不在范围。
- 后端 [#660](https://github.com/lioensky/VCPToolBox/pull/660) 把结构化错误给模型，用户侧沿用可读回执；[#674](https://github.com/lioensky/VCPToolBox/pull/674) 由插件生成正确的公网媒体 URL。两项都不需要造新的 iOS 卡片。原生 DailyNote 卡、群聊 FC 配对、话题分支、选区追问和富文本回执已经随 build 22 发布。
