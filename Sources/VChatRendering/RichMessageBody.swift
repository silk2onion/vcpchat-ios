import SwiftUI
import Observation
import VChatCore
#if os(iOS)
import UIKit
#else
import AppKit
#endif

@MainActor @Observable final class RenderState {
    var blocks: [RenderBlock] = []
    var hasRendered = false
    var streaming = false
    private struct Finished { let input: Input; let blocks: [RenderBlock] }
    private final class Entry { let value: Finished; init(_ value: Finished) { self.value = value } }
    private static let recent: NSCache<NSString, Entry> = {
        let cache = NSCache<NSString, Entry>(); cache.countLimit = 48; cache.totalCostLimit = 8 * 1024 * 1024
        return cache
    }()
    static func prepared(_ input: Input) -> [RenderBlock]? {
        guard !input.streaming, let entry = recent.object(forKey: input.cacheKey), entry.value.input == input else { return nil }
        return entry.value.blocks
    }
    private static func payloadBytes(_ block: RenderBlock) -> Int {
        switch block {
        case .hostedCall(let call): return call.argumentBytes * 2
        case .diagram(_, let raster): return raster.image.map { $0.bytesPerRow * $0.height } ?? 0
        case .quote(let nested): return nested.reduce(0) { $0 + payloadBytes($1) }
        case .list(let items, _): return items.reduce(0) { sum, row in row.reduce(sum) { $0 + payloadBytes($1) } }
        default: return 0
        }
    }
    @ObservationIgnored private var requested: Input?
    @ObservationIgnored private var pending: Input?
    @ObservationIgnored private var worker: Task<Void, Never>?
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var prefixCache: (source: String, dark: Bool, options: RenderOptions, blocks: [RenderBlock])?
    @ObservationIgnored private var openFence: (source:String,tail:StreamFenceTail)?
    @ObservationIgnored private var hostedPrefix: (context: Input, segments: [HostedSegment], blocks: [RenderBlock])?
    private func projection(_ input:Input) -> StreamFenceTail? {
        guard input.streaming, input.options.enabled, input.rules.isEmpty else { openFence=nil; return nil }
        var next: StreamFenceTail?
        if let old=openFence, input.source.utf8.starts(with:old.source.utf8),
           let end=input.source.utf8.index(input.source.utf8.startIndex, offsetBy:old.source.utf8.count, limitedBy:input.source.utf8.endIndex),
           let split=String.Index(end,within:input.source) { next=old.tail.appending(input.source[split...]) }
        if next==nil { next=StreamFenceTail.split(input.source) }
        openFence=next.map { (input.source,$0) }
        return next
    }
    private func render(_ input: Input) async throws -> [RenderBlock] {
        guard let segments = input.hostedSegments else { return try await renderText(input) }
        // Only the final text segment can grow. Reuse completed Markdown, receipts and
        // decoded arguments as the stream advances; prose remains a real group boundary.
        let liveTail: String? = if input.streaming, case .text(let tail) = segments.last { tail } else { nil }
        let sealed = segments.prefix(segments.count - (liveTail == nil ? 0 : 1))
        let context = input.text("", streaming: false)
        var blocks: [RenderBlock] = [], start = 0
        if let cached = hostedPrefix, cached.context == context, sealed.starts(with: cached.segments) {
            blocks = cached.blocks; start = cached.segments.count
        } else { hostedPrefix = nil }
        if start < sealed.count {
            for segment in sealed.dropFirst(start) {
                try Task.checkCancellation()
                switch segment {
                case .calls(let calls): blocks += try await MessageRenderer.shared.hostedBlocks(calls)
                case .text(let text), .receipt(let text):
                    if !text.isEmpty { blocks += try await renderText(context.text(text, streaming: false)) }
                }
            }
            try Task.checkCancellation()
            hostedPrefix = (context, Array(sealed), blocks)
        }
        if let liveTail, !liveTail.isEmpty {
            blocks += try await renderText(context.text(liveTail, streaming: true))
        }
        return blocks
    }
    private func renderText(_ input: Input) async throws -> [RenderBlock] {
        if input.receipt {
            return try await MessageRenderer.shared.receiptBlocks(input.source, options: input.options, dark: input.dark)
        }
        if let tail=projection(input) {
            let prefix: [RenderBlock]
            if let c=prefixCache, c.source == tail.prefix, c.dark==input.dark, c.options==input.options { prefix=c.blocks }
            else {
                prefix=try await MessageRenderer.shared.render(tail.prefix,options:input.options,dark:input.dark,streaming:true)
                try Task.checkCancellation()
                prefixCache=(tail.prefix,input.dark,input.options,prefix)
            }
            return prefix + [.code(tail.language,tail.body,[])]
        }
        prefixCache=nil
        return try await MessageRenderer.shared.render(input.source,options:input.options,dark:input.dark,
            streaming:input.streaming,rules:input.rules,role:input.role,depth:input.depth)
    }
    struct Input: Equatable {
        var source: String; var options: RenderOptions; var dark: Bool; var streaming: Bool
        var rules: [RegexRule]; var role: String; var depth: Int; var receipt: Bool
        var hostedSegments: [HostedSegment]? = nil
        var cacheKey: NSString {
            // Function-only messages can all have the same (empty) flat transcript.
            if let hostedSegments {
                for case .calls(let calls) in hostedSegments {
                    if let id = calls.first?.id, !id.isEmpty { return ("hosted:" + id) as NSString }
                }
            }
            return source as NSString
        }
        func text(_ value: String, streaming: Bool) -> Self {
            .init(source: value, options: options, dark: dark, streaming: streaming,
                  rules: rules, role: role, depth: depth, receipt: receipt)
        }
    }
    func update(_ input: Input) {
        guard requested != input else { return }
        requested = input
        if let prior = Self.prepared(input) {
            cancel(); requested = input; blocks = prior; streaming = false; hasRendered = true; return
        }
        pending = input
        guard worker == nil else { return }
        let id = UUID(); generation = id
        worker = Task {
            while generation == id, let input = pending, !Task.isCancelled {
                pending = nil
                do {
                    let rendered = try await render(input)
                    if !Task.isCancelled && generation == id, pending == nil || input.streaming && pending?.streaming == true && pending?.source.hasPrefix(input.source) == true {
                        blocks = rendered; streaming = input.streaming; hasRendered = true
                        if !input.streaming {
                            let cost = rendered.reduce(input.source.utf8.count * 2) { $0 + Self.payloadBytes($1) }
                            Self.recent.setObject(Entry(Finished(input: input, blocks: rendered)), forKey: input.cacheKey, cost: cost)
                        }
                    }
                    if input.streaming { try await Task.sleep(for: .milliseconds(70)) }
                } catch is CancellationError { break }
                catch { if generation == id, !Task.isCancelled, pending == nil { blocks = [.literal("消息渲染失败：" + error.localizedDescription)] } }
            }
            if generation == id { worker = nil }
        }
    }
    func cancel() { requested = nil; generation = UUID(); worker?.cancel(); worker = nil; pending = nil; prefixCache=nil; openFence=nil; hostedPrefix=nil }
}
public struct RichMessageBody: View {
    public var source: String
    public var options: RenderOptions
    public var streaming: Bool
    public var rules: [RegexRule]
    public var role: String
    public var depth: Int
    public var expandsToFill: Bool
    private var assistantSegments: [HostedSegment]?
    private var receipt = false
    private var noteGallery = false
    @State private var selectedGallery: NotePhotoGallery?
    @State private var rendering = RenderState()
    @State private var visible = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.toolDisplay) private var toolDisplay
    @Environment(\.scenePhase) private var phase
    public init(_ source: String, options: RenderOptions = RenderOptions(), streaming: Bool = false, rules: [RegexRule] = [], role: String = "assistant", depth: Int = 0, expandsToFill: Bool = true, assistantSegments: [HostedSegment]? = nil) { self.assistantSegments = assistantSegments; self.source = source; self.options = options; self.streaming = streaming; self.rules = rules; self.role = role; self.depth = depth; self.expandsToFill = expandsToFill }
    public init(note source: String, options: RenderOptions = RenderOptions()) {
        self.init(source, options: options)
        noteGallery = true
    }
    init(receipt source: String, options: RenderOptions) {
        self.init(source, options: options)
        receipt = true
    }
    private var foldsHosted: Bool { role == "assistant" && assistantSegments != nil && (toolDisplay.mode == .grouped || toolDisplay.mode == .process) }
    private var input: RenderState.Input {
        .init(source:source, options:options, dark:scheme == .dark, streaming:streaming,
              rules:rules, role:role, depth:depth, receipt:receipt, hostedSegments: foldsHosted ? assistantSegments : nil)
    }
    private var plain: Bool { (!receipt || !options.enabled) && rules.isEmpty && (!options.enabled || (!source.contains("http://") && !source.contains("https://") && !(source.contains("@") && source.contains(".")) && (!source.hasPrefix("- ") && !source.contains("\n- ") && !source.contains("\n1. ") && !source.hasPrefix("1. ") && !source.contains(where: { "`~*#_[]<>$|\\".contains($0) })))) }
    private var openPhoto: @MainActor (MessageMedia) -> Void {
        { item in selectedGallery = NotePhotoGallery(blocks: rendering.blocks, selected: item) }
    }
    public var body: some View {
        if role == "assistant", let segments = assistantSegments, !foldsHosted {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(Array(segments.enumerated()), id: \.offset) { index, segment in
                    switch segment {
                    case .text(let text), .receipt(let text):
                        if !text.isEmpty {
                            RichMessageBody(text, options: options, streaming: streaming && index == segments.count - 1,
                                            rules: rules, role: role, depth: depth, expandsToFill: expandsToFill)
                        }
                    case .calls(let calls):
                        ForEach(calls, id: \.id) { call in HostedCallCard(call: call, options: options).equatable() }
                    }
                }
            }
        } else if noteGallery && options.enabled && options.media {
            content.environment(\.notePhotoAction, openPhoto)
                .sheet(item: $selectedGallery) { NotePhotoPager(gallery: $0, animations: options.motion) }
        } else { content }
    }
    private var showsPlainText: Bool { !foldsHosted && plain }
    private var content: some View {
        Group {
            if showsPlainText { MessageProse(AttributedString(source)) }
            else if let blocks = rendering.hasRendered || !rendering.blocks.isEmpty ? rendering.blocks : RenderState.prepared(input) {
                NativeBlocks(blocks: blocks, options: options, streaming: rendering.streaming, display: toolDisplay).equatable()
            } else { Text("正在排版…").font(.caption).foregroundStyle(.secondary).frame(minHeight: 44) }
        }
        .frame(maxWidth: expandsToFill ? .infinity : nil, alignment: .leading)
        .onChange(of: input, initial: true) { _, input in
            if visible && phase != .background && !showsPlainText { rendering.update(input) } else { rendering.cancel() }
        }
        .onAppear { visible = true; if phase != .background && !showsPlainText { rendering.update(input) } }
        .onDisappear { visible = false; rendering.cancel() }
        .onChange(of: phase) { _, next in
            if next == .background { rendering.cancel() }
            else if visible && !showsPlainText { rendering.update(input) }
        }
        .environment(\.openURL, OpenURLAction { url in
            if noteGallery, options.enabled, options.media, NotePhotoGallery.imageLink(url), let item = MessageMedia(source: url.absoluteString), item.kind == "image" {
                selectedGallery = NotePhotoGallery(blocks: rendering.blocks, selected: item); return .handled
            }
            return ["http", "https", "mailto"].contains(url.scheme) ? .systemAction : .discarded
        })
    }
}
private struct ButtonReceiptLabel: View {
    let title: String
    @Environment(\.messageEmphasisColor) private var accent
    @ScaledMetric(relativeTo: .body) private var iconSize: CGFloat = 27

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "hand.tap.fill")
                .font(.system(size: iconSize * 0.56, weight: .medium))
                .foregroundStyle(accent)
                .frame(width: iconSize, height: iconSize)
                .background(accent.opacity(0.12), in: RoundedRectangle(cornerRadius: iconSize * 0.30))
            Text(verbatim: title.isEmpty ? "已点击" : title)
                .font(.body.weight(.medium))
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: title.isEmpty ? "已点击按钮" : "已点击按钮：" + title))
    }
}

private struct NativeBlocks: View, Equatable {
    var blocks: [RenderBlock]
    var options: RenderOptions
    var streaming = false
    private var contentWidth: CGFloat? {
        if blocks.count == 1, case .buttonReceipt = blocks[0] { return nil }
        return .infinity
    }
    var display: ToolDisplay
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if display.mode == .legacy {
                ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in blockView(block) }
            } else {
                ToolTimeline(items: ToolPresentation.project(blocks, display: display, streaming: streaming, media: options.media),
                             display: display, options: options, streaming: streaming, blockView: blockView)
            }
        }.frame(maxWidth: contentWidth, alignment: .leading)
    }
    @ViewBuilder func blockView(_ block: RenderBlock) -> some View {
        switch block {
        case .hostedCall(let call): HostedCallPayload(call: call, options: options)
        case .html(let source): HTMLIsland(source: source, options: options,streaming: streaming)
        case .buttonReceipt(let title): ButtonReceiptLabel(title: title)
        case .diagram(let source,let raster): VStack(alignment: .leading,spacing: 8) { NativeDiagram(source: source,raster: raster); MessageDisclosure(kind:"diagram",title:"图表源码") { Text("图表源码") } content: { NativeCode(language: "mermaid",source: source,spans: []) } }
        case .vcp(let segment): VCPCardView(segment: segment, options: options)
        case .literal(let text): MessageProse(AttributedString(text))
        case .paragraph(let runs): InlineBody(runs: runs,animations: options.motion)
        case .heading(let level, let text): InlineBody(runs: text,animations: options.motion, style: .heading(level)).font(level == 1 ? .title2.bold() : level == 2 ? .title3.bold() : .headline)
        case .quote(let blocks): HStack(alignment: .top, spacing: 10) { RoundedRectangle(cornerRadius: 2).fill(.secondary.opacity(0.35)).frame(width: 3); NativeBlocks(blocks: blocks, options: options,streaming: streaming, display: display).foregroundStyle(.secondary) }.fixedSize(horizontal: false, vertical: true)
        case .list(let items, let start):
            VStack(alignment: .leading, spacing: 8) { ForEach(Array(items.enumerated()), id: \.offset) { index, blocks in HStack(alignment: .top, spacing: 8) { Text(start.map { "\($0 + index)." } ?? "•").foregroundStyle(.secondary); NativeBlocks(blocks: blocks, options: options,streaming: streaming, display: display) } } }
        case .rule: Divider()
        case .math(let source): ScrollView(.horizontal) { NativeMath(source).fixedSize().padding(.vertical, 3) }
        case .code(let language, let code, let spans): NativeCode(language: language, source: code, spans: spans)
        case .table(let rows):
            ScrollView(.horizontal) {
                Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 10) {
                    ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                        GridRow { ForEach(Array(row.enumerated()), id: \.offset) { _, cell in InlineBody(runs: cell,animations: options.motion, style: index == 0 ? .tableHeader : .body).fontWeight(index == 0 ? .semibold : .regular).frame(minWidth: 70, alignment: .leading) } }
                        if index == 0 { Divider().gridCellUnsizedAxes(.horizontal) }
                    }
                }.padding(12)
            }.background(.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 12))
        }
    }
}
private struct NativeCode: View {
    var language: String
    var source: String
    var spans: [CodeSpan]
    var text: AttributedString {
        guard !spans.isEmpty else { return AttributedString(source) }
        var result = AttributedString()
        for span in spans {
            var text = AttributedString(span.text)
            if let c = span.color, c.count == 4 { text.foregroundColor = Color(.sRGB, red: c[0], green: c[1], blue: c[2], opacity: c[3]) }
            result.append(text)
        }
        return result
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack { Text(language.isEmpty ? "代码" : language).font(.caption); Spacer(); CopyCode(source: source) }.foregroundStyle(.secondary).padding(11)
            Divider()
            ScrollView(.horizontal) { MessageProse(text, style: .code).font(.system(.callout, design: .monospaced)).fixedSize(horizontal: true, vertical: false).padding(12) }
        }.background(.secondary.opacity(0.07), in: RoundedRectangle(cornerRadius: 12)).overlay(RoundedRectangle(cornerRadius: 12).stroke(.secondary.opacity(0.12)))
    }
}
private struct CopyCode: View {
    var source: String
    @State private var copied = false
    var body: some View {
        Button {
            #if os(iOS)
            UIPasteboard.general.string = source
            #else
            NSPasteboard.general.clearContents(); NSPasteboard.general.setString(source, forType: .string)
            #endif
            copied = true
        } label: { Label(copied ? "已复制" : "复制", systemImage: copied ? "checkmark" : "doc.on.doc") }.buttonStyle(.plain).font(.caption)
    }
}
private struct InlineBody: View {
    @Environment(\.askAboutSelection) private var ask
    @Environment(\.messageEmphasisColor) private var emphasisColor
    private func emphasized(_ value: AttributedString) -> AttributedString { MarkdownTextStyle.emphasized(value,color: emphasisColor) }
    var runs: [InlineRun]
    var animations = true
    var style: MessageProse.Style = .body
    var text: AttributedString {
        runs.reduce(into: AttributedString()) { result, run in if case .text(let text) = run { result.append(emphasized(text)) } }
    }
    var hasMath: Bool { runs.contains { if case .math = $0 { return true }; return false } }
    var pieces: [InlineRun] {
        var pieces: [InlineRun] = []
        for run in runs {
            guard case .text(let text) = run else { pieces.append(run); continue }
            var start = text.startIndex
            for index in text.characters.indices where text.characters[index].isWhitespace {
                let end = text.characters.index(after: index)
                pieces.append(.text(AttributedString(text[start..<end]))); start = end
            }
            if start < text.endIndex { pieces.append(.text(AttributedString(text[start...]))) }
        }
        return pieces
    }
    var body: some View {
        if runs.contains(where: { if case .media = $0 { true } else { false } }) {
            VStack(alignment: .leading,spacing: 10) { ForEach(Array(runs.enumerated()),id: \.offset) { _,run in
                switch run { case .text(let value): MessageProse(emphasized(value), style: style).lineSpacing(4); case .math(let value): NativeMath(value); case .media(let item): NativeMessageMedia(item: item,animations: animations) }
            } }
        } else if !hasMath { MessageProse(text, style: style).lineSpacing(4) }
        else {
            InlineFlow {
                // Keep each stretch of prose selectable on either side of a formula.
                ForEach(Array((ask == nil ? pieces : runs).enumerated()), id: \.offset) { _, part in
                    switch part { case .text(let value): MessageProse(emphasized(value), style: style); case .math(let value): NativeMath(value, size: 17).fixedSize(); case .media(let item): NativeMessageMedia(item: item,animations: animations) }
                }
            }
        }
    }
}
private struct InlineFlow: Layout {
    func positions(width: CGFloat, subviews: Subviews) -> (CGSize, [CGPoint]) {
        var points: [CGPoint] = []; var x: CGFloat = 0; var y: CGFloat = 0; var row: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(ProposedViewSize(width: width, height: nil))
            if x > 0 && x + size.width > width { x = 0; y += row + 3; row = 0 }
            points.append(CGPoint(x: x, y: y)); x += size.width; row = max(row, size.height)
        }
        return (CGSize(width: width, height: y + row), points)
    }
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize { positions(width: proposal.width ?? 350, subviews: subviews).0 }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let (_, points) = positions(width: bounds.width, subviews: subviews)
        for (view, point) in zip(subviews, points) { view.place(at: CGPoint(x: bounds.minX + point.x, y: bounds.minY + point.y), anchor: .topLeading, proposal: ProposedViewSize(width: bounds.width, height: nil)) }
    }
}
