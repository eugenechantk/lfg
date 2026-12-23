import AppKit
import WebKit

/// Runs the production WebKit view offscreen. URL and pasteboard adapters are
/// replaced, so verification never launches a browser or changes the clipboard.
@MainActor
enum MacMarkdownTestCLI {
    struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    static func runIfRequested() {
        let mode = CommandLine.arguments.dropFirst().first
        guard mode == "--markdown-viewer-test" || mode == "--markdown-file-open-test" else { return }
        let output = CommandLine.arguments.dropFirst(2).first ?? "/tmp/lfg-markdown-evidence"
        let done = DispatchSemaphore(value: 0)
        var result: [String: Any] = [:]
        Task { @MainActor in
            do { result = try await (mode == "--markdown-file-open-test" ? runOpenProbe(output: output) : run(output: output)) }
            catch { result = ["ok": false, "error": error.localizedDescription] }
            done.signal()
        }
        while done.wait(timeout: .now() + 0.025) == .timedOut {
            RunLoop.current.run(until: Date().addingTimeInterval(0.025))
        }
        let data = try! JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys])
        print(String(decoding: data, as: UTF8.self))
        fflush(stdout)
        Darwin.exit(result["ok"] as? Bool == true ? 0 : 1)
    }

    static func run(output: String) async throws -> [String: Any] {
        try FileManager.default.createDirectory(atPath: output, withIntermediateDirectories: true)
        _ = NSApplication.shared
        let coordinator = MacMarkdownCoordinator()
        coordinator.workingDirectory = "/Users/test/Project"
        var opened: [(URL, Bool)] = [], copied: [String] = [], olderRequests = 0
        var scrollStates: [Bool] = []
        coordinator.openURL = { opened.append(($0, $1)) }
        coordinator.openFileURL = { opened.append(($0, $1)) }
        coordinator.copyText = { copied.append($0) }
        coordinator.onOlder = { olderRequests += 1 }
        coordinator.onScroll = { scrollStates.append($0) }
        let view = coordinator.makeWebView()
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 860, height: 1100),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = NSColor(red: 0x1b/255.0, green: 0x1b/255.0, blue: 0x1e/255.0, alpha: 1)
        defer {
            view.configuration.userContentController.removeScriptMessageHandler(forName: "transcript")
            view.stopLoading()
            window.close()
        }
        var passed: [String] = []
        func check(_ condition: Bool, _ name: String) throws {
            guard condition else { throw Failure(name) }
            passed.append(name)
            try passed.joined(separator: "\n").write(toFile: output + "/progress.txt", atomically: true, encoding: .utf8)
        }
        func js(_ source: String) async throws -> Any {
            do { return try await view.evaluateJavaScript(source) ?? NSNull() }
            catch {
                if let html = try? await view.evaluateJavaScript("document.documentElement.outerHTML") as? String {
                    try? html.write(toFile: output + "/failed-document.html", atomically: true, encoding: .utf8)
                }
                throw Failure("\(source): \((error as NSError).userInfo)")
            }
        }
        func assertJS(_ source: String, _ name: String) async throws {
            try check(try await js(source) as? Bool == true, name)
        }
        func settle() async throws { try await Task.sleep(for: .milliseconds(120)) }
        func message(_ id: String, _ text: String, role: String = "assistant") -> ChatMessageRecord {
            .init(id: id, sequence: 1, role: role, text: text, ts: 0, requestID: id)
        }
        func payload(_ messages: [ChatMessageRecord], following: Bool = true, more: Bool = true,
                     loading: Bool = false, session: String = "fixture") -> MacMarkdownPayload {
            .init(sessionID: session, messages: messages, hasMore: more, loadingOlder: loading,
                  following: following, topInset: 0)
        }
        for _ in 0..<160 {
            if coordinator.ready { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        try check(coordinator.ready, "Bundled Markdown viewer loads in native WebKit offline")
        try check(!view.configuration.websiteDataStore.isPersistent, "Viewer uses ephemeral website storage")
        let fixture = #"""
        # A complete Markdown reply

        Read **bold**, *italic*, ~~struck text~~, and `inline code`. Visit [Apple](https://www.apple.com/) or https://example.com.

        ---

        ## Code with exact whitespace

        ```swift
        struct Greeting {
            let text = "Hello, Mac"
        }
        ```

        > A quote with **formatting**.
        >
        > A second paragraph.

        ## Lists and tables

        1. First item
           - Nested detail
           - Another detail
        2. Second item

        - [x] Code blocks render
        - [ ] Read the next reply

        | Feature | Result | Notes |
        | :--- | :---: | ---: |
        | Rule | Visible | A proper horizontal line |
        | Link | Clickable | Supports Command-click |

        [Open a local file](/Users/test/Project/report.md) and [relative file](notes/readme.md).

        /Users/test/Project/result.md

        /Users/test/Project/My Report.md

        /Users/test/Project/Report (final).md

        [Go to lists](#lists-and-tables)
        """#
        let user = message("user", "Please render Markdown, including <script> and **literal user text**.", role: "user")
        let reply = message("reply", fixture)
        coordinator.update(payload([user, reply]))
        try await settle()
        try await assertJS("document.querySelectorAll('h1').length === 1 && document.querySelectorAll('h2').length === 2", "Headings render with hierarchy")
        try await assertJS("document.querySelectorAll('hr').length === 1 && getComputedStyle(document.querySelector('hr')).borderTopWidth === '1px'", "Horizontal rule renders as a real line")
        try await assertJS("document.querySelector('.assistant strong') !== null && document.querySelector('em') !== null && document.querySelector('del') !== null", "Inline Markdown renders")
        try await assertJS(#"document.querySelector('pre code').textContent === 'struct Greeting {\n    let text = "Hello, Mac"\n}'"#, "Fenced code preserves whitespace")
        try await assertJS("document.querySelector('code.language-swift .hljs-keyword') !== null", "Swift code receives syntax highlighting")
        try await assertJS("document.querySelectorAll('blockquote p').length === 2 && document.querySelector('ol ul li') !== null", "Quotes and nested lists render")
        try await assertJS("document.querySelectorAll('input[type=checkbox]').length === 2 && document.querySelector('input[type=checkbox]').checked", "Task lists render")
        try await assertJS("document.querySelectorAll('table tbody tr').length === 2 && document.querySelector('.table-scroll') !== null", "GFM tables render in their own scroll region")
        try await assertJS("document.querySelector('.user').textContent.includes('<script>') && document.querySelector('.user strong') === null", "User messages remain literal text")

        // Exercise the actual page-to-Swift bridge, preserving the modifier.
        _ = try await js("document.querySelector('a[href=\"https://www.apple.com/\"]').click()")
        _ = try await js("document.querySelector('a[href=\"https://www.apple.com/\"]').dispatchEvent(new MouseEvent('click', {bubbles:true, cancelable:true, metaKey:true}))")
        _ = try await js("document.querySelector('a[href=\"/Users/test/Project/report.md\"]').click()")
        _ = try await js("document.querySelector('a[href=\"notes/readme.md\"]').click()")
        _ = try await js("document.querySelector('a[href=\"/Users/test/Project/result.md\"]').click()")
        _ = try await js("document.querySelector('a[href=\"/Users/test/Project/My Report.md\"]').click()")
        _ = try await js("document.querySelector('a[href=\"/Users/test/Project/Report (final).md\"]').click()")
        try await settle()
        try check(opened.count == 7 && opened[0].0.absoluteString == "https://www.apple.com/" && !opened[0].1 && opened[1].1,
                  "Click and Command-click reach the native URL opener with correct modifiers")
        try check(opened[2].0.path == "/Users/test/Project/report.md" && opened[3].0.path == "/Users/test/Project/notes/readme.md" && opened[4].0.path == "/Users/test/Project/result.md",
                  "Markdown, relative, and plain file paths reach the native file opener")
        try check(opened[5].0.path == "/Users/test/Project/My Report.md" && opened[6].0.path == "/Users/test/Project/Report (final).md",
                  "Standalone file paths preserve spaces and parentheses through the native opener")
        _ = try await js("document.querySelector('[aria-label=\"Copy code\"]').focus(); document.querySelector('[aria-label=\"Copy code\"]').click()")
        try await settle()
        try check(copied == ["struct Greeting {\n    let text = \"Hello, Mac\"\n}"], "Copy code passes exact content to the pasteboard adapter")
        _ = try await js("document.getElementById('older').click()")
        try await settle()
        try check(olderRequests == 1, "Earlier messages reaches the native paging action")
        coordinator.update(payload([user, reply], loading: true))
        try await settle()
        try await assertJS("document.getElementById('older').disabled", "Earlier messages cannot submit twice while loading")
        coordinator.update(payload([user, reply]))
        try await settle()
        _ = try await js("scrollTo(0,0)")
        try await snapshot(view, path: output + "/markdown-wide.png")

        // Long blocks stay inside the column at a phone-sized Mac window.
        let longCode = "```text\n" + String(repeating: "long code ", count: 55) + "\n```"
        let headers = (0..<14).map { "Column \($0)" }.joined(separator: " | ")
        let separators = Array(repeating: "---", count: 14).joined(separator: " | ")
        let values = Array(repeating: "Value", count: 14).joined(separator: " | ")
        let wide = message("wide", "\(longCode)\n\n| \(headers) |\n| \(separators) |\n| \(values) |")
        window.setContentSize(NSSize(width: 390, height: 900))
        coordinator.update(payload([reply, wide], following: false))
        try await settle()
        try await assertJS("document.documentElement.scrollWidth <= innerWidth + 1", "Narrow transcript never overflows horizontally")
        try await assertJS("[...document.querySelectorAll('pre')].some(p => p.scrollWidth > p.clientWidth) && [...document.querySelectorAll('.table-scroll')].some(t => t.scrollWidth > t.clientWidth)", "Long code and wide tables scroll within their own blocks")
        _ = try await js("scrollTo(0,0)")
        try await snapshot(view, path: output + "/markdown-narrow.png")
        _ = try await js("scrollTo(0,document.documentElement.scrollHeight)")
        try await snapshot(view, path: output + "/markdown-overflow.png")

        window.setContentSize(NSSize(width: 700, height: 600))
        let history = (0..<24).map { message("history-\($0)", "## Reply \($0)\n\n" + String(repeating: "Readable transcript text. ", count: 12)) }
        coordinator.update(payload(history))
        try await settle()
        try await assertJS("innerHeight + scrollY >= document.documentElement.scrollHeight - 2", "Newest reply follows the bottom")
        _ = try await js("scrollTo(0,600)")
        try await settle()
        try check(scrollStates.last == false, "Scrolling upward disables native follow-newest state")
        _ = try await js("window.oldNode = document.querySelector('[data-message-id=\"history-5\"]'); window.oldY = scrollY; const range = document.createRange(); range.selectNodeContents(oldNode.querySelector('p')); getSelection().removeAllRanges(); getSelection().addRange(range); window.selected = getSelection().toString()")
        var streaming = history
        streaming[23] = message("history-23", history[23].text + "\n\nMore streamed text.")
        coordinator.update(payload(streaming, following: false))
        try await settle()
        try await assertJS("oldNode === document.querySelector('[data-message-id=\"history-5\"]') && selected === getSelection().toString() && Math.abs(scrollY-oldY) < 2", "Streaming preserves unchanged nodes, selection, and reader scroll position")
        streaming[5] = message("history-5", "Updated selected reply")
        coordinator.update(payload(streaming, following: false))
        try await settle()
        try await assertJS("getSelection().toString() === selected", "Streaming defers edits to a selected reply")
        _ = try await js("getSelection().removeAllRanges()")
        try await settle()
        try await assertJS("oldNode.textContent.includes('Updated selected reply')", "Deferred text appears when selection clears")
        _ = try await js("scrollTo(0,1000); window.anchor = [...document.querySelectorAll('article')].find(n => n.getBoundingClientRect().bottom > 0); window.anchorY = anchor.getBoundingClientRect().top")
        let expanded = [message("older-reply", String(repeating: "Older paragraph.\n\n", count: 20))] + streaming
        coordinator.update(payload(expanded, following: false))
        try await settle()
        try await assertJS("Math.abs(anchor.getBoundingClientRect().top - anchorY) < 2", "Prepending earlier messages preserves the visible message position")
        coordinator.update(payload(expanded, following: true))
        try await settle()
        try await assertJS("innerHeight + scrollY >= document.documentElement.scrollHeight - 2", "Resuming follow-newest reaches the latest reply")

        let unsafe = message("unsafe", #"""
        <script>window.hacked = true</script>
        <img src="bad" onerror="window.hacked = true">
        <iframe src="https://example.com"></iframe>
        [Bad](javascript:alert(1))
        <a href="data:text/html,bad">Bad data link</a>
        <form><input autofocus></form>
        <style>body {display:none}</style>
        <a href="https://example.com/new" target="_blank">New window</a>
        """#)
        coordinator.update(payload([unsafe], more: false, session: "safe-fixture"))
        try await settle()
        try await assertJS("!window.hacked && !document.querySelector('article script, article iframe, article form, article style, article [onerror], article [autofocus]') && !document.querySelector('a[href^=\"javascript:\"], a[href^=\"data:\"]')", "Unsafe Markdown cannot execute code, embed frames, or inject active controls")
        try await assertJS("document.querySelectorAll('article').length === 1 && document.getElementById('older').hidden", "Switching conversations clears previous messages and paging state")
        _ = try await js("document.querySelector('a[href=\"https://example.com/new\"]').setAttribute('target','_blank'); document.querySelector('a[href=\"https://example.com/new\"]').click()")
        try await settle()
        try check(opened.last?.0.absoluteString == "https://example.com/new", "New-window links route to native opener without replacing the transcript")
        try check(view.url?.lastPathComponent == "transcript.html", "Link activation never navigates away from the viewer")
        for raw in ["javascript:alert(1)", "data:text/html,bad", "vbscript:bad", "lfg://danger", "smb://server/file", "//server/file", "file://foreign-host/file", "#heading", ""] {
            try check(MacMarkdownLink.destination(raw, workingDirectory: "/tmp") == nil, "Reject unsafe destination: \(raw)")
        }
        try check(MacMarkdownLink.destination("/Users/test/a.swift:12:3", workingDirectory: nil)?.path == "/Users/test/a.swift", "Plain source paths accept line and column suffixes")
        try check(MacMarkdownLink.destination("notes/a%20b.md", workingDirectory: "/tmp")?.path == "/tmp/notes/a b.md", "Relative file links decode spaces")
        try check(MacMarkdownLink.destination("notes/a.md", workingDirectory: nil) == nil, "Relative links require a known working directory")

        // Image references are file actions. Rendering must never fetch bytes.
        let attachment = message("attachments", #"""
        ## Files

        ![Sample QR](/Users/test/Project/Sample%20QR%2B2.png)

        [![Thumbnail](/Users/test/Project/thumb.png)](/Users/test/Project/full.png)

        <img src="/Users/test/Project/raw.png" alt="Raw image">

        ![Web image](https://example.com/image.png)
        """#)
        let dummy = URL(fileURLWithPath: output).appendingPathComponent("Sample QR+2.png")
        try Data("Harmless attachment fixture".utf8).write(to: dummy)
        var fileRequests: [URLRequest] = []
        coordinator.fileHost = ScheduledTaskHost(id: "file-host", name: "File host", baseURL: URL(string: "https://files.example")!,
            headers: ["CF-Access-Client-Id": "dummy-id", "CF-Access-Client-Secret": "dummy-secret"])
        coordinator.fetchFile = { request, filename in
            fileRequests.append(request)
            try await Task.sleep(for: .milliseconds(100))
            return dummy
        }
        coordinator.update(payload([attachment], more: false, session: "attachments"))
        try await settle()
        try await assertJS("document.querySelectorAll('article img').length === 0 && document.querySelectorAll('button.file-button').length === 4", "Markdown, linked, and HTML images become file buttons without image elements")
        try check(fileRequests.isEmpty, "Rendering file buttons does not load any attachment bytes")
        try await assertJS("[...document.querySelectorAll('.file-button')].every(b => b.getAttribute('aria-label').startsWith('Open file:'))", "File buttons expose accessible action labels")
        try await assertJS("document.querySelector('meta[http-equiv=\"Content-Security-Policy\"]').content.includes(\"img-src 'none'\")", "Image loading is blocked by the document policy")
        _ = try await js("document.querySelectorAll('.file-button')[0].click()")
        try await assertJS("document.querySelectorAll('.file-button')[0].disabled", "File button disables while its file opens")
        try await Task.sleep(for: .milliseconds(250))
        try check(fileRequests.count == 1 && fileRequests[0].url?.host == "files.example" && fileRequests[0].url?.path == "/api/file",
                  "File click uses the selected host's read-only file endpoint")
        let requestedPath = fileRequests.first.flatMap { URLComponents(url: $0.url!, resolvingAgainstBaseURL: false)?.queryItems?.first?.value }
        try check(requestedPath == "/Users/test/Project/Sample QR+2.png" && fileRequests[0].url!.absoluteString.contains("%2B"),
                  "Attachment requests preserve spaces and plus signs")
        try check(fileRequests[0].value(forHTTPHeaderField: "CF-Access-Client-Secret") == "dummy-secret",
                  "Protected attachment requests use host authentication outside WebKit")
        try check(opened.last?.0 == dummy, "Downloaded attachment reaches the native file opener")
        try await assertJS("!document.querySelectorAll('.file-button')[0].disabled && !document.body.innerHTML.includes('dummy-secret')", "Opening completes without exposing host credentials in HTML")
        _ = try await js("document.querySelectorAll('.file-button')[1].click()")
        try await Task.sleep(for: .milliseconds(250))
        try check(URLComponents(url: fileRequests.last!.url!, resolvingAgainstBaseURL: false)?.queryItems?.first?.value == "/Users/test/Project/full.png",
                  "Linked images open the full linked file rather than the thumbnail")
        let beforeWeb = fileRequests.count
        _ = try await js("document.querySelectorAll('.file-button')[3].click()")
        try await settle()
        try check(opened.last?.0.absoluteString == "https://example.com/image.png" && fileRequests.count == beforeWeb,
                  "Web file buttons open in the browser without sending host credentials")
        coordinator.fetchFile = { _, _ in throw Failure("Fixture failure") }
        _ = try await js("document.querySelectorAll('.file-button')[2].click()")
        try await settle()
        try await assertJS("!document.querySelectorAll('.file-button')[2].disabled && document.querySelectorAll('.file-button')[2].textContent.includes('Retry')", "Failed file opening restores a usable retry button")
        coordinator.fetchFile = { _, _ in dummy }
        coordinator.openFileURL = { _, _ in throw Failure("Default app failure") }
        _ = try await js("document.querySelectorAll('.file-button')[2].click()")
        try await settle()
        try await assertJS("!document.querySelectorAll('.file-button')[2].disabled && document.querySelectorAll('.file-button')[2].textContent.includes('Retry')", "Default app opening failures also offer Retry")
        let redirect = HTTPURLResponse(url: URL(string: "https://files.example/api/file")!, statusCode: 302, httpVersion: nil,
            headerFields: ["Location": "https://unrelated.example/"])!
        let delegate = MacMarkdownFileTransfer()
        var redirected: URLRequest? = URLRequest(url: URL(string: "https://unrelated.example/")!)
        let unusedTask = URLSession.shared.dataTask(with: URL(string: "https://files.example/")!)
        delegate.urlSession(.shared, task: unusedTask, willPerformHTTPRedirection: redirect, newRequest: redirected!) { redirected = $0 }
        try check(redirected == nil, "File transport refuses redirects rather than forwarding host credentials")
        try await snapshot(view, path: output + "/file-buttons.png")
        let result: [String: Any] = ["ok": true, "tests": passed.count, "passed": passed,
                                    "snapshots": ["markdown-wide.png", "markdown-narrow.png", "markdown-overflow.png", "file-buttons.png"]]
        let data = try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: URL(fileURLWithPath: output).appendingPathComponent("results.json"))
        return result
    }

    /// A separate opt-in smoke probe opens a harmless PNG with the real
    /// production transfer and default-app opener. It requests background
    /// opening and never displays or records the user's VPN QR images.
    static func runOpenProbe(output: String) async throws -> [String: Any] {
        let folder = URL(fileURLWithPath: output, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let original = folder.appendingPathComponent("Open-file smoke test.png")
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 16, pixelsHigh: 16,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        for y in 0..<16 { for x in 0..<16 { bitmap.setColor(.systemBlue, atX: x, y: y) } }
        let png = bitmap.representation(using: .png, properties: [:])!
        try png.write(to: original)
        _ = NSApplication.shared
        let coordinator = MacMarkdownCoordinator()
        coordinator.fileHost = ScheduledTaskHost(id: "local-probe", name: "Local host", baseURL: URL(string: "http://127.0.0.1:8766")!)
        var destination: URL?, opened = false, failure: Error?
        coordinator.openFileURL = { url, command in
            guard command else { throw Failure("Probe must open in the background") }
            do {
                try await MacMarkdownCoordinator.openFileInDefaultApp(url, command: command)
                destination = url; opened = true
            } catch { failure = error; throw error }
        }
        let view = coordinator.makeWebView()
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 500, height: 200),
            styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        defer {
            view.configuration.userContentController.removeScriptMessageHandler(forName: "transcript")
            view.stopLoading(); window.close()
        }
        for _ in 0..<160 {
            if coordinator.ready { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        guard coordinator.ready else { throw Failure("Open probe viewer did not load") }
        let item = ChatMessageRecord(id: "open-probe", sequence: 1, role: "assistant",
            text: "![Harmless file](\(original.absoluteString))", ts: 0, requestID: "probe")
        coordinator.update(.init(sessionID: "open-probe", messages: [item], hasMore: false,
            loadingOlder: false, following: true, topInset: 0))
        try await Task.sleep(for: .milliseconds(150))
        _ = try await view.evaluateJavaScript("document.querySelector('.file-button').dispatchEvent(new MouseEvent('click',{bubbles:true,cancelable:true,metaKey:true}))")
        for _ in 0..<300 {
            if opened || failure != nil { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        if let failure { throw failure }
        guard opened, let destination else { throw Failure("Real file opening did not complete") }
        guard try Data(contentsOf: destination) == png else { throw Failure("Downloaded file differs from the original") }
        let attributes = try FileManager.default.attributesOfItem(atPath: destination.path)
        let appURL = NSWorkspace.shared.urlForApplication(toOpen: destination)
        let result: [String: Any] = ["ok": true, "realHostDownload": true, "realDefaultAppOpen": true,
            "sameBytes": true, "permissions": attributes[.posixPermissions] as? Int ?? -1,
            "openedFile": destination.path, "defaultApplication": appURL?.path ?? "unknown",
            "background": true, "fixture": original.path]
        let data = try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: folder.appendingPathComponent("open-probe.json"))
        return result
    }

    static func snapshot(_ view: WKWebView, path: String) async throws {
        let image = try await view.takeSnapshot(configuration: nil)
        guard let tiff = image.tiffRepresentation, let bitmap = NSBitmapImageRep(data: tiff),
              let png = bitmap.representation(using: .png, properties: [:]) else { throw Failure("Snapshot PNG encoding failed") }
        try png.write(to: URL(fileURLWithPath: path))
    }
}
