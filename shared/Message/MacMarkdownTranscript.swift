#if os(macOS)
import AppKit
import SwiftUI
import WebKit

/// A single, persistent Markdown document for the whole Mac conversation.
/// The composer and conversation controls remain native SwiftUI views.
struct MacMarkdownTranscript: NSViewRepresentable {
    let sessionID: String
    let messages: [ChatMessageRecord]
    let workingDirectory: String?
    let host: ScheduledTaskHost
    let hasMore: Bool
    let loadingOlder: Bool
    let topInset: CGFloat
    @Binding var followsReply: Bool
    let onOlder: () -> Void

    func makeCoordinator() -> MacMarkdownCoordinator { MacMarkdownCoordinator() }

    func makeNSView(context: Context) -> WKWebView {
        let view = context.coordinator.makeWebView()
        updateNSView(view, context: context)
        return view
    }

    func updateNSView(_ view: WKWebView, context: Context) {
        let coordinator = context.coordinator
        coordinator.onOlder = onOlder
        coordinator.onScroll = { followsReply = $0 }
        coordinator.workingDirectory = workingDirectory
        coordinator.fileHost = host
        coordinator.update(.init(sessionID: sessionID, messages: messages, hasMore: hasMore,
            loadingOlder: loadingOlder, following: followsReply, topInset: Double(topInset)))
    }

    static func dismantleNSView(_ view: WKWebView, coordinator: MacMarkdownCoordinator) {
        view.stopLoading()
        view.configuration.userContentController.removeScriptMessageHandler(forName: "transcript")
        view.navigationDelegate = nil
        view.uiDelegate = nil
    }
}

struct MacMarkdownPayload: Encodable, Equatable {
    let sessionID: String
    let messages: [ChatMessageRecord]
    let hasMore: Bool
    let loadingOlder: Bool
    let following: Bool
    let topInset: Double

    var arguments: [String: Any] {
        ["sessionID": sessionID,
         "messages": messages.map { ["id": $0.id, "role": $0.role, "text": $0.text] },
         "hasMore": hasMore, "loadingOlder": loadingOlder, "following": following, "topInset": topInset]
    }
}

enum MacMarkdownLink {
    /// Only document destinations are accepted. Never hand script URLs or
    /// arbitrary app schemes from generated text to the operating system.
    static func destination(_ href: String, workingDirectory: String?) -> URL? {
        let raw = href.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty, !raw.contains("\0"), !raw.hasPrefix("#"), !raw.hasPrefix("//") else { return nil }
        if let url = URL(string: raw), let scheme = url.scheme?.lowercased() {
            switch scheme {
            case "http", "https": return url.host?.isEmpty == false ? url : nil
            case "mailto": return url.path.isEmpty ? nil : url
            case "file": return url.host == nil || url.host == "" || url.host == "localhost" ? url : nil
            default: return nil
            }
        }
        // Plain path handoffs and relative Markdown file links are common in
        // agent replies. Treat a trailing source line number as a file hint.
        var path = raw.removingPercentEncoding ?? raw
        guard !path.contains("\0") else { return nil }
        path = path.replacingOccurrences(of: #":\d+(?::\d+)?$"#, with: "", options: .regularExpression)
        if path.hasPrefix("~/") { path = (path as NSString).expandingTildeInPath }
        if path.hasPrefix("/") { return URL(fileURLWithPath: path).standardizedFileURL }
        guard let cwd = workingDirectory, cwd.hasPrefix("/") else { return nil }
        return URL(fileURLWithPath: cwd, isDirectory: true).appendingPathComponent(path).standardizedFileURL
    }
}

/// Attachment bytes stay outside WebKit. Fetch only after a deliberate click,
/// and keep the opened copy in a private temporary directory.
final class MacMarkdownFileTransfer: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    static func request(for file: URL, host: ScheduledTaskHost) -> URLRequest {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "+?;&=#")
        let path = file.path.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
        var request = host.request("/api/file?path=" + path)
        request.timeoutInterval = 60
        return request
    }

    static func download(_ request: URLRequest, filename: String) async throws -> URL {
        let session = URLSession(configuration: .ephemeral, delegate: MacMarkdownFileTransfer(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let (temporary, response) = try await session.download(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("lfg-open-files", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let destination = folder.appendingPathComponent((filename as NSString).lastPathComponent.isEmpty ? "Attachment" : (filename as NSString).lastPathComponent)
        try FileManager.default.moveItem(at: temporary, to: destination)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
        return destination
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        // The file API has no valid redirect path. Never send its credentials
        // to a login page or a different origin.
        completionHandler(nil)
    }
}

@MainActor
final class MacMarkdownCoordinator: NSObject, WKScriptMessageHandler, WKNavigationDelegate, WKUIDelegate {
    weak var webView: WKWebView?
    var onOlder: () -> Void = {}
    var onScroll: (Bool) -> Void = { _ in }
    var workingDirectory: String?
    var fileHost: ScheduledTaskHost?
    var fetchFile: (URLRequest, String) async throws -> URL = MacMarkdownFileTransfer.download
    var openFileURL: (URL, Bool) async throws -> Void = MacMarkdownCoordinator.openFileInDefaultApp
    var openURL: (URL, Bool) -> Void = { url, command in
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = !command
        NSWorkspace.shared.open(url, configuration: configuration, completionHandler: nil)
    }
    var copyText: (String) -> Void = { text in
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
    private(set) var ready = false
    private var pending: MacMarkdownPayload?
    private var delivered: MacMarkdownPayload?
    private let pageURL = Bundle.main.url(forResource: "transcript", withExtension: "html", subdirectory: "MarkdownViewer")

    static func openFileInDefaultApp(_ url: URL, command: Bool) async throws {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = !command
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            NSWorkspace.shared.open(url, configuration: configuration) { application, error in
                if let error { continuation.resume(throwing: error) }
                else if application == nil { continuation.resume(throwing: URLError(.cannotOpenFile)) }
                else { continuation.resume() }
            }
        }
    }

    func makeWebView() -> WKWebView {
        let controller = WKUserContentController()
        controller.add(self, name: "transcript")
        let configuration = WKWebViewConfiguration()
        configuration.userContentController = controller
        configuration.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = self
        view.uiDelegate = self
        view.setValue(false, forKey: "drawsBackground")
        view.appearance = NSAppearance(named: .darkAqua)
        view.setAccessibilityIdentifier("chat_markdown_transcript")
        view.setAccessibilityLabel("Conversation messages")
        view.allowsBackForwardNavigationGestures = false
        webView = view
        loadPage()
        return view
    }

    private func loadPage() {
        ready = false
        delivered = nil
        if let pageURL { webView?.loadFileURL(pageURL, allowingReadAccessTo: pageURL.deletingLastPathComponent()) }
        else {
            // Packaging failures must not silently hide a conversation.
            webView?.loadHTMLString("<p>The Markdown viewer could not load. Rebuild the Mac app to restore its bundled resources.</p>", baseURL: nil)
        }
    }

    func update(_ payload: MacMarkdownPayload) {
        pending = payload
        guard ready, payload != delivered, let webView else { return }
        delivered = payload
        webView.callAsyncJavaScript("window.lfgTranscript.update(payload)", arguments: ["payload": payload.arguments],
            in: nil, in: .page) { [weak self] result in
                if case .failure = result { self?.delivered = nil }
            }
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame, message.frameInfo.request.url == pageURL,
              let body = message.body as? [String: Any], let type = body["type"] as? String else { return }
        switch type {
        case "ready":
            ready = true
            if let pending { update(pending) }
        case "open":
            if let href = body["href"] as? String,
               let url = MacMarkdownLink.destination(href, workingDirectory: workingDirectory) {
                openURL(url, body["command"] as? Bool ?? false)
            }
        case "openFile":
            guard let href = body["href"] as? String, let id = body["id"] as? String else { return }
            let command = body["command"] as? Bool ?? false
            guard let url = MacMarkdownLink.destination(href, workingDirectory: workingDirectory) else {
                fileResult(id: id, failed: true)
                return
            }
            let host = fileHost
            Task { @MainActor [weak self] in
                guard let self else { return }
                do {
                    let destination: URL
                    if url.isFileURL, let host {
                        destination = try await fetchFile(MacMarkdownFileTransfer.request(for: url, host: host), url.lastPathComponent)
                    } else { destination = url }
                    try await openFileURL(destination, command)
                    fileResult(id: id, failed: false)
                } catch { fileResult(id: id, failed: true) }
            }
        case "copy":
            if let text = body["text"] as? String {
                copyText(text)
                webView?.evaluateJavaScript("window.lfgTranscript.copied()", completionHandler: nil)
            }
        case "older": onOlder()
        case "scroll":
            if let following = body["following"] as? Bool { onScroll(following) }
        default: break
        }
    }

    private func fileResult(id: String, failed: Bool) {
        webView?.callAsyncJavaScript("window.lfgTranscript.fileResult(result)",
            arguments: ["result": ["id": id, "failed": failed]], in: nil, in: .page, completionHandler: nil)
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if action.navigationType == .other, action.request.url == pageURL {
            decisionHandler(.allow)
        } else {
            // Handles keyboard/context-menu/new-window navigation as well as
            // clicks. The document itself always stays on the transcript.
            if action.navigationType == .linkActivated, let url = action.request.url,
               let destination = MacMarkdownLink.destination(url.absoluteString, workingDirectory: workingDirectory) {
                openURL(destination, action.modifierFlags.contains(.command))
            }
            decisionHandler(.cancel)
        }
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = navigationAction.request.url,
           let destination = MacMarkdownLink.destination(url.absoluteString, workingDirectory: workingDirectory) {
            openURL(destination, navigationAction.modifierFlags.contains(.command))
        }
        return nil
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { loadPage() }
}
#endif
