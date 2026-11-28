#if os(iOS)
import CoreTransferable
import SwiftUI
import UniformTypeIdentifiers
import VChatRendering
import VChatCore

private struct ChatPNG: Transferable {
    var data: Data
    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .png) { $0.data }.suggestedFileName("聊天长图.png")
    }
}

struct MessageShareSheet: View {
    let model: ChatViewModel
    let source: MessageViewModel
    @Environment(\.dismiss) private var dismiss
    private struct Options: Equatable {
        var ids: Set<String>
        var reasoning = false
        var tools = false
    }
    @State private var options: Options
    @State private var selecting = false
    @State private var draftIDs = Set<String>()
    @State private var rendered: (image: UIImage, file: ChatPNG, options: Options)?
    private var output: (image: UIImage, file: ChatPNG, options: Options)? { rendered?.options == options ? rendered : nil }
    @State private var failure: String?
    init(model: ChatViewModel, source: MessageViewModel) {
        self.model = model; self.source = source
        _options = State(initialValue: Options(ids: [source.id]))
    }
    private var messages: [MessageViewModel] { (model.rooms[source.topicID]?.messages ?? [source]).filter { !["connecting", "streaming"].contains($0.status) } }
    private var palette: WorkspacePalette { .init(theme: model.appearance.theme) }
    private func author(_ m: MessageViewModel) -> String {
        if m.role == "user", m.authorName.isEmpty || m.authorName == "助手" {
            return model.profile.name.isEmpty ? "我" : model.profile.name
        }
        return m.authorName.isEmpty ? model.authorAgent(for: m)?.name ?? "助手" : m.authorName
    }
    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HStack {
                    Button { draftIDs = options.ids; selecting = true } label: { Label("选择消息（\(options.ids.count)）", systemImage: "checklist") }.accessibilityIdentifier("share-select")
                    Spacer()
                    Menu {
                        Toggle("包含思考过程", isOn: $options.reasoning)
                        Toggle("包含工具调用与回执", isOn: $options.tools)
                    } label: { Label("内容", systemImage: "slider.horizontal.3") }
                }.padding().background(palette.glass)
                Divider()
                if let output {
                    ScrollView {
                        Image(uiImage: output.image).resizable().scaledToFit().accessibilityLabel("长图预览")
                            .clipShape(RoundedRectangle(cornerRadius: 8)).padding(16)
                    }
                } else if let failure {
                    ContentUnavailableView("无法生成长图", systemImage: "photo", description: Text(failure))
                } else if options.ids.isEmpty {
                    ContentUnavailableView("选择要分享的消息", systemImage: "checklist")
                } else {
                    ProgressView("正在排版…").frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }.workspacePageSurface().navigationTitle("分享为图片").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } } }
            .safeAreaInset(edge: .bottom) {
                if let output {
                    ShareLink(item: output.file, preview: SharePreview("聊天长图", image: Image(uiImage: output.image))) {
                        Label("分享长图", systemImage: "square.and.arrow.up").frame(maxWidth: .infinity)
                    }.workspaceAction(palette, primary: true).padding(.horizontal).padding(.vertical, 6)
                }
            }
            .sheet(isPresented: $selecting) {
                NavigationStack {
                    ScrollViewReader { proxy in
                        List(messages) { m in
                            Button {
                                if !draftIDs.insert(m.id).inserted { draftIDs.remove(m.id) }
                            } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: draftIDs.contains(m.id) ? "checkmark.circle.fill" : "circle")
                                        .foregroundStyle(draftIDs.contains(m.id) ? Color.accentColor : Color.secondary)
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(author(m)).font(.subheadline.weight(.semibold))
                                        Text(m.text.isEmpty ? (m.attachments.first?.name ?? "消息") : String(m.text.prefix(120)))
                                            .lineLimit(2).font(.callout).foregroundStyle(.secondary)
                                    }
                                }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                            }.buttonStyle(.plain).id(m.id)
                                .accessibilityAddTraits(draftIDs.contains(m.id) ? .isSelected : [])
                        }.onAppear { proxy.scrollTo(source.id, anchor: .center) }
                    }.navigationTitle("选择消息").navigationBarTitleDisplayMode(.inline)
                        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { options.ids = draftIDs; selecting = false } } }
                }
            }
            .task(id: options) { await render(options) }
        }
    }
    @MainActor private func render(_ selected: Options) async {
        rendered = nil; failure = nil
        guard !selected.ids.isEmpty else { return }
        do {
            var rows = [ShareImageRow]()
            for m in messages where selected.ids.contains(m.id) {
                var record = m.record
                if let segments = record.assistantSegments, !segments.isEmpty {
                    var visible = [HostedSegment]()
                    let rules = model.displayRules(for: m), depth = model.rooms[m.topicID]?.depths[m.id] ?? 0
                    for part in segments {
                        switch part {
                        case .text(let text): visible.append(.text(try await RegexEngine.shared.apply(text, rules: rules, scope: "frontend", role: m.role, depth: depth)))
                        default: visible.append(part)
                        }
                    }
                    record.assistantSegments = visible
                } else { record.content = try await model.displayedText(m) }
                rows.append(ShareImageRow(record, author: author(m), reasoning: selected.reasoning, tools: selected.tools))
            }
            let title = model.topics.first { $0.id == source.topicID }?.title ?? "聊天记录"
            let data = try await ShareImageRenderer().png(title: title, rows: rows, media: model.renderOptions.media && model.renderOptions.enabled)
            try Task.checkCancellation()
            guard let image = UIImage(data: data) else { throw ClientError.server("图片解码失败") }
            rendered = (image, ChatPNG(data: data), selected)
        } catch { if !Task.isCancelled { failure = error.localizedDescription } }
    }
}
#endif
