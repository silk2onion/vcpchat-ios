#if os(iOS)
import UIKit
import WebKit
import VChatCore

/// A static export. No chat bridges, tool handlers, cookies, or authored scripts.
public struct ShareImageRow: Encodable, Sendable {
    public struct Part: Encodable, Sendable { let kind: String; let text: String }
    let author: String
    let user: Bool
    let parts: [Part]
    public init(_ message: StoredMessage, author: String, reasoning: Bool, tools: Bool) {
        self.author = author; user = message.role == "user"
        var parts = [Part]()
        func add(_ kind: String, _ value: String) {
            if !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { parts.append(.init(kind: kind, text: value)) }
        }
        func result(_ r: VCPMarkup.Result) {
            add("detail", ([r.tool, r.status] + r.fields.map { $0.key + "：" + $0.value } + [r.content]).filter { !$0.isEmpty }.joined(separator: "\n"))
        }
        func prose(_ source: String) {
            for section in HTMLIslandPolicy.extractSections(from: source) {
                switch section {
                case .markdown(let s): add("markdown", s)
                case .island(let s): add("island", s)
                }
            }
        }
        func assistant(_ source: String) {
            for segment in VCPMarkup.parse(source, protectingHTMLLiterals: true) {
                switch segment {
                case .text(let s): prose(s)
                case .think(_, let body, _): if reasoning { add("detail", body) }
                case .tool(let name, _, let body, _): if tools { add("detail", name + "\n" + body) }
                case .result(let r, _): if tools { result(r) }
                case .summary(let items, _): if tools { add("detail", items.joined(separator: "\n")) }
                case .batch(let receipts, _): if tools { for r in receipts {
                    switch r { case .note(let s): add("detail", s); case .summary(let items, _): add("detail", items.joined(separator: "\n")); case .result(let value, _): result(value) }
                } }
                case .diary(let note, _): if tools { add("detail", [note.title, note.content, note.target, note.replacement].filter { !$0.isEmpty }.joined(separator: "\n")) }
                case .push(let s, _): if tools { add("detail", s) }
                case .divider: break
                }
            }
        }
        for a in message.attachments {
            if a.kind == "image", let url = a.dataUrl, url.hasPrefix("data:image/") { add("image", url) }
            else { add("attachment", a.name) }
        }
        if user { add("markdown", message.content) }
        else {
            if reasoning { add("detail", message.reasoning) }
            if let segments = message.assistantSegments, !segments.isEmpty {
                for s in segments {
                    switch s {
                    case .text(let v): assistant(v)
                    case .receipt(let v): if tools { assistant(v) }
                    case .calls(let calls): if tools { for call in calls { add("detail", call.function.name + "\n" + call.function.arguments) } }
                    }
                }
            } else { assistant(message.content) }
        }
        self.parts = parts
    }
}

/// PDF captures the whole document, including content below the viewport.
@MainActor public final class ShareImageRenderer: NSObject, WKNavigationDelegate {
    private let web: WKWebView
    private var loading: CheckedContinuation<Void, Error>?
    public override init() {
        let cfg = WKWebViewConfiguration(); cfg.websiteDataStore = .nonPersistent()
        cfg.defaultWebpagePreferences.allowsContentJavaScript = false
        web = WKWebView(frame: CGRect(x:0,y:0,width:390,height:600), configuration:cfg)
        super.init(); web.navigationDelegate = self
    }
    public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { loading?.resume(); loading = nil }
    public func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { loading?.resume(throwing:error); loading = nil }
    public func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { loading?.resume(throwing:error); loading = nil }
    public func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { loading?.resume(throwing:ClientError.server("预览进程已退出，请重试")); loading = nil }
    public func png(title: String, rows: [ShareImageRow], media: Bool = true) async throws -> Data {
        guard let script = IslandScripts.load(["marked.min","share-image"]) else { throw ClientError.server("缺少长图排版资源") }
        try Task.checkCancellation()
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void,Error>) in
            loading = c
            web.loadHTMLString("""
            <!doctype html><meta name="viewport" content="width=device-width,initial-scale=1"><meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'; img-src \(media ? "https: data:" : "data:"); base-uri 'none'; form-action 'none'">
            <style>*{box-sizing:border-box}html,body{margin:0;background:#f7f6f1;color:#202e2a;font:16px -apple-system,sans-serif}main{padding:28px 22px 20px}.brand{color:#346651;letter-spacing:2px;font-weight:700;font-size:11px}h1{font-size:25px;letter-spacing:-.6px;line-height:1.25;margin:7px 0 20px;overflow-wrap:anywhere}article{border-top:1px solid #cdd6cf;padding:15px 0 3px}header{font-weight:650;color:#376c56;font-size:13px;margin-bottom:8px}article.user header{color:#77512e}footer{color:#607168;font-size:11px;margin-top:18px}section{margin:7px 0 10px}</style>
            <main><div class="brand">VCHAT</div><h1></h1><div id="messages"></div><footer></footer></main>
            """, baseURL:nil)
        }
        let data = try JSONEncoder().encode(rows)
        let objects = try JSONSerialization.jsonObject(with:data)
        try Task.checkCancellation()
        let height: NSNumber? = try await withCheckedThrowingContinuation { reply in
            web.__callAsyncJavaScript(script + "\nreturn await buildShareImage(title, rows);", arguments:["title":title,"rows":objects], inFrame:nil,in:.defaultClient) { value, error in
                if let error { reply.resume(throwing:error) } else { reply.resume(returning:value as? NSNumber) }
            }
        }
        guard let height, height.doubleValue > 0 else { throw ClientError.server("无法测量长图") }
        let size = CGSize(width:390,height:ceil(height.doubleValue))
        let cfg = WKPDFConfiguration(); cfg.rect = CGRect(origin:.zero,size:size)
        let pdf = try await web.pdf(configuration:cfg)
        try Task.checkCancellation()
        guard let provider = CGDataProvider(data:pdf as CFData), let doc = CGPDFDocument(provider), let page = doc.page(at:1) else { throw ClientError.server("长图排版失败") }
        // Preserve ordinary Retina resolution; do not allocate a giant 3x screen buffer for long selections.
        let format = UIGraphicsImageRendererFormat(); format.opaque = true
        format.scale = min(2, sqrt(12_000_000 / (size.width*size.height)), 30_000/size.height)
        return UIGraphicsImageRenderer(size:size,format:format).pngData { renderer in
            let ctx = renderer.cgContext
            UIColor.white.setFill(); renderer.fill(CGRect(origin:.zero,size:size))
            ctx.translateBy(x:0,y:size.height); ctx.scaleBy(x:1,y:-1)
            ctx.concatenate(page.getDrawingTransform(.mediaBox,rect:CGRect(origin:.zero,size:size),rotate:0,preserveAspectRatio:false))
            ctx.drawPDFPage(page)
        }
    }
}
#endif
