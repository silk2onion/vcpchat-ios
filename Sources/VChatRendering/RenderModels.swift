import Foundation
import SwiftUI
import VChatCore

public struct RenderOptions: Codable, Sendable, Equatable {
    public var enabled = true
    public var code = true
    public var math = true
    public var mermaid = true
    public var html = true
    public var motion = true
    public var media = true
    public init() {}
}
public struct CodeSpan: Sendable, Equatable {
    public var text: String
    public var color: [Double]?
    public init(text: String, color: [Double]? = nil) { self.text = text; self.color = color }
}
public enum InlineRun: Sendable, Equatable { case text(AttributedString); case math(String); case media(MessageMedia) }
/// Display data for one sealed call. Its arguments never enter the markup parser.
public struct HostedFunctionBlock: Sendable, Equatable {
    enum Detail: Sendable, Equatable { case arguments(JSONValue), unparsed(String), diary(VCPMarkup.Diary) }
    let name: String
    let detail: Detail
    let argumentBytes: Int
    init(_ call: HostedCall) {
        let raw = call.function.arguments
        let args = try? JSONDecoder().decode(JSONValue.self, from: Data(raw.utf8))
        let tool = args?["tool_name"].text.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        name = tool.isEmpty ? call.function.name : tool
        argumentBytes = raw.utf8.count
        if let diary = VCPMarkup.hostedDiary(function: call.function.name, arguments: args) { detail = .diary(diary) }
        else { detail = args.map(Detail.arguments) ?? .unparsed(raw) }
    }
}
public enum RenderBlock: Sendable, Equatable {
    case html(String)
    case hostedCall(HostedFunctionBlock)
    case buttonReceipt(String)
    case diagram(String, DiagramRaster)
    case vcp(VCPMarkup.Segment)
    case literal(String)
    case paragraph([InlineRun])
    case heading(Int, [InlineRun])
    case code(String, String, [CodeSpan])
    case quote([RenderBlock])
    case list([[RenderBlock]], Int?)
    case table([[[InlineRun]]])
    case rule
    case math(String)
}

private struct MessageEmphasisKey: EnvironmentKey { static let defaultValue = Color.accentColor }
public extension EnvironmentValues {
    var messageEmphasisColor: Color {
        get { self[MessageEmphasisKey.self] }
        set { self[MessageEmphasisKey.self] = newValue }
    }
}
public enum MarkdownTextStyle {
    public static func emphasized(_ source: AttributedString,color: Color) -> AttributedString {
        var result = source
        for run in source.runs where run.inlinePresentationIntent?.contains(.stronglyEmphasized) == true && run.inlinePresentationIntent?.contains(.code) != true {
            result[run.range].foregroundColor = color
        }
        return result
    }
}
