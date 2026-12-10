import AppKit
import PDFKit
import UniformTypeIdentifiers
import WebKit

extension WKEngineFactory {
    @MainActor
    static func reportConfiguration(handler: any WKURLSchemeHandler) -> WKWebViewConfiguration {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.setURLSchemeHandler(handler, forURLScheme: "report-resource")
        return config
    }
}

@MainActor
final class ReportsResources: NSObject, WKURLSchemeHandler, WKNavigationDelegate {
    let root: URL
    private(set) var missing: Set<String> = []
    var onMissing: ((Int) -> Void)?

    private let page: URL
    private let pageData: Data?
    private let readFile: (URL) throws -> Data
    private var allowed: [String: URL] = [:]

    init(page: URL, hash: String = "", readFile: @escaping (URL) throws -> Data = { try Data(contentsOf: $0) }) {
        self.readFile = readFile
        root = page.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
        self.page = page.resolvingSymlinksInPath().standardizedFileURL
        let data = try? readFile(page)
        pageData = data.flatMap { ReportsIndex.matchesVersion($0, hash: hash) ? $0 : nil }
        super.init()
        collect(root.appendingPathComponent(page.lastPathComponent), depth: 0)
    }

    // Adapt the static HTML/CSS references from Reports' LocalFiles.spans.
    // Keep references under the report directory and exclude script literal guesses.
    private func collect(_ file: URL, depth: Int) {
        let path = file.standardizedFileURL.path
        let target = file.resolvingSymlinksInPath().standardizedFileURL
        guard path.hasPrefix(root.path + "/"), target.path.hasPrefix(root.path + "/"),
              allowed[path] == nil, allowed.count < 3000 else { return }
        allowed[path] = target
        guard depth < 8, ["html", "htm", "css"].contains(file.pathExtension.lowercased()),
              let text = target == page ? pageData.flatMap({ String(data: $0, encoding: .utf8) })
                  : (try? String(contentsOf: target, encoding: .utf8)) else { return }
        let source = text.replacingOccurrences(
            of: #"(?is)<!--.*?-->|(<script\b[^>]*>).*?</script\s*>"#,
            with: "$1", options: .regularExpression
        )
        let patterns = [
            #"(?i)\b(?:src|href|poster|srcset)\s*=\s*["']([^"'<>]+)["']"#,
            #"(?i)url\(\s*['"]?([^'")]+)['"]?\s*\)"#,
            #"(?i)@import\s+["']([^"']+)["']"#
        ]
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            for match in regex.matches(in: source, range: NSRange(source.startIndex..., in: source)) {
                guard let range = Range(match.range(at: 1), in: source),
                      let full = Range(match.range, in: source) else { continue }
                let value = source[range]
                let refs = source[full].lowercased().hasPrefix("srcset")
                    ? value.split(separator: ",").compactMap { $0.split(whereSeparator: \.isWhitespace).first }
                    : [value]
                for ref in refs {
                    let value = ref.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard let parts = URLComponents(string: value), parts.scheme == nil, parts.host == nil,
                          !parts.path.isEmpty, !parts.path.hasPrefix("/") else { continue }
                    collect(file.deletingLastPathComponent().appendingPathComponent(parts.path), depth: depth + 1)
                }
            }
        }
    }

    private func recordMissing(_ path: String) {
        if missing.insert(path).inserted { onMissing?(missing.count) }
    }

    func resolve(_ url: URL) -> URL? {
        guard url.scheme == "report-resource", url.host == "local" else { return nil }
        let file = root.appendingPathComponent(String(url.path.dropFirst())).standardizedFileURL
        guard let target = allowed[file.path], target == file.resolvingSymlinksInPath().standardizedFileURL,
              ReportsIndex.isFile(target) else {
            recordMissing(file.path)
            return nil
        }
        return target
    }

    func read(_ url: URL) -> (URL, Data)? {
        guard let file = resolve(url) else { return nil }
        guard let data = file == page ? pageData : (try? readFile(file)) else {
            recordMissing(file.path)
            return nil
        }
        return (file, data)
    }

    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        guard let url = task.request.url, let (file, contents) = read(url) else {
            task.didFailWithError(URLError(.fileDoesNotExist))
            return
        }
        var data = contents
        let mime = UTType(filenameExtension: file.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
        if mime == "text/html" {
            let security = """
                <!doctype html><meta http-equiv="Content-Security-Policy" content="default-src report-resource: data: blob:; script-src report-resource: 'unsafe-inline'; style-src report-resource: 'unsafe-inline'; frame-src 'none'; form-action 'none'; base-uri 'none'; object-src 'none'">
                """
            data = Data(security.utf8) + data
        }
        task.didReceive(URLResponse(url: url, mimeType: mime, expectedContentLength: data.count, textEncodingName: nil))
        task.didReceive(data)
        task.didFinish()
    }

    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {}

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        action.request.url?.scheme == "report-resource" && action.targetFrame?.isMainFrame == true ? .allow : .cancel
    }
}

@MainActor
final class ReportsDocumentView: NSView {
    private let index: ReportsIndex
    private let reference: ReportsDocument.Reference
    private let resources: ReportsResources?
    private let status = NSTextField(labelWithString: "")
    private let feedback = NSTextField(wrappingLabelWithString: "")
    private let missing = NSTextField(labelWithString: "")
    private let comment = NSTextField()
    private lazy var shareButton = NSButton(title: "Copy share link".localized, target: self, action: #selector(copyShare))
    private var pending: (String, Int64)?

    init(document: ReportsDocument, index: ReportsIndex) {
        self.index = index
        reference = document.reference
        let isPDF = document.file.pathExtension.lowercased() == "pdf"
        resources = isPDF ? nil : ReportsResources(page: document.file, hash: document.version.hash)
        super.init(frame: .zero)

        let view: NSView
        if let resources {
            let web = WKWebView(frame: .zero, configuration: WKEngineFactory.reportConfiguration(handler: resources))
            web.navigationDelegate = resources
            resources.onMissing = { [weak self] count in
                self?.missing.stringValue = unsafe String(format: "%d components are missing.".localized, count)
            }
            var parts = URLComponents()
            parts.scheme = "report-resource"
            parts.host = "local"
            parts.path = "/" + document.file.lastPathComponent
            if let url = parts.url { web.load(URLRequest(url: url)) }
            view = web
        } else {
            let pdf = PDFView()
            pdf.autoScales = true
            if let data = try? Data(contentsOf: document.file), ReportsIndex.matchesVersion(data, hash: document.version.hash) {
                pdf.document = PDFDocument(data: data)
            }
            view = pdf
        }

        let done = NSButton(title: "Mark as done".localized, target: self, action: #selector(markDone))
        let submit = NSButton(title: "Add comment".localized, target: self, action: #selector(addComment))
        let comments = NSButton(title: "Comments".localized, target: self, action: #selector(showComments))
        comment.placeholderString = "Comment".localized
        let header = NSStackView(views: [status, done, comments, shareButton])
        let controls = NSStackView(views: [comment, submit])
        let layout = NSStackView(views: [header, controls, feedback, missing, view])
        layout.orientation = .vertical
        layout.alignment = .leading
        layout.edgeInsets = NSEdgeInsets(top: 8, left: 10, bottom: 0, right: 10)
        layout.translatesAutoresizingMaskIntoConstraints = false
        addSubview(layout)
        NSLayoutConstraint.activate([
            layout.leadingAnchor.constraint(equalTo: leadingAnchor),
            layout.trailingAnchor.constraint(equalTo: trailingAnchor),
            layout.topAnchor.constraint(equalTo: topAnchor),
            layout.bottomAnchor.constraint(equalTo: bottomAnchor),
            view.widthAnchor.constraint(equalTo: widthAnchor, constant: -20),
            comment.widthAnchor.constraint(greaterThanOrEqualToConstant: 180)
        ])
        update(document)
    }

    required init?(coder: NSCoder) { nil }

    private func update(_ document: ReportsDocument) {
        let date = Date(timeIntervalSince1970: document.version.date).formatted()
        let label = switch document.status {
        case "done": "Done".localized
        case "read": "Report read".localized
        default: "Report unread".localized
        }
        status.stringValue = "\(label) · \(date)"
        feedback.stringValue = document.snapshot ? (unsafe String(format: "Original missing, showing version from %@.".localized, date)) : ""
        shareButton.isEnabled = document.share != nil
        shareButton.toolTip = document.share
    }

    private func perform(_ action: () throws -> Void) {
        do {
            try action()
            update(try index.document(path: reference.path, reference: reference))
        } catch let error as ReportsIndex.Failure {
            feedback.stringValue = "\(error.rawValue) · \(error.nextStep.localized)"
        } catch {
            feedback.stringValue = ReportsIndex.Failure.conflict.rawValue
        }
    }

    @objc private func markDone() {
        perform { try index.mark(.done, path: reference.path, reference: reference) }
    }

    @objc private func addComment() {
        let body = comment.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else { return }
        let operation = pending?.0 == body ? pending?.1 ?? -1 : Int64.random(in: Int64.min ... -(1 << 60))
        pending = (body, operation)
        perform {
            try index.comment(path: reference.path, body: body, operation: operation, reference: reference)
            pending = nil
            comment.stringValue = ""
        }
    }

    @objc private func copyShare() {
        perform {
            let current = try index.document(path: reference.path, reference: reference)
            guard let share = current.share else { throw ReportsIndex.Failure.conflict }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(share, forType: .string)
        }
    }

    @objc private func showComments() {
        perform {
            let document = try index.document(path: reference.path, reference: reference)
            guard let window = unsafe window else { return }
            let alert = NSAlert()
            alert.messageText = "Comments".localized
            alert.informativeText = document.comments.joined(separator: "\n\n")
            alert.beginSheetModal(for: window)
        }
    }
}

extension MainWindowController {
    @discardableResult
    func showReportsDocument(_ report: ReportsDocument, in spaceId: UUID, folderId: UUID? = nil, activate: Bool = true) throws -> Tab {
        let tab = Tab(url: report.reference.url, title: report.version.title, spaceId: spaceId, kind: .document)
        _ = try applyBrowserCommand(.createTab(spaceId: spaceId, tab: tab, activate: activate))
        if let folderId {
            _ = try applyBrowserCommand(.moveSidebarItem(
                spaceId: spaceId, kind: .tab, itemId: tab.id, parentFolderId: folderId, section: .unpinned, insert: .index(Int.max)
            ))
        }
        if activate { tabManager.activateTabRuntime(id: tab.id) }
        return tab
    }

    func openReportSearchResult(id: String) {
        guard let window, let spaceId = tabManager.currentSpaceId else { return }
        do {
            try showReportsDocument(ReportsIndex().resolveDocument(id: id), in: spaceId)
        } catch {
            let failure = error as? ReportsIndex.Failure ?? .conflict
            let alert = NSAlert()
            alert.messageText = failure.rawValue
            alert.informativeText = failure.nextStep.localized
            alert.beginSheetModal(for: window)
        }
    }

    @objc func openReportsDocument(_ sender: Any?) {
        guard let window, let spaceId = tabManager.currentSpaceId else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.pdf, .html]
        panel.beginSheetModal(for: window) { [weak self] result in
            guard result == .OK, let self, self.tabManager.currentSpaceId == spaceId, let file = panel.url else { return }
            do {
                let report = try ReportsIndex().document(path: file.path)
                try self.showReportsDocument(report, in: spaceId)
            } catch {
                let alert = NSAlert()
                alert.messageText = (error as? ReportsIndex.Failure ?? .conflict).rawValue
                alert.beginSheetModal(for: window)
            }
        }
    }
}
