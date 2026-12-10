import Foundation
import WebKit
import OSLog

/// Handles WKDownload-based downloads (browser-initiated).
/// Pause is implemented as cancel+resumeData; resume restarts via WKWebView.resumeDownload.
@MainActor
final class WKBackend: NSObject {
    private static let logger = Logger(liloCategory: "WKBackend")

    var downloadsFolderProvider: () -> URL? = { nil }
    /// Set when the user wants to pick where each download goes: gets the proposed file and returns
    /// the chosen one, or nil to cancel the download. With `prompts`, it asks whatever the user's setting.
    var chooseDestination: ((URL, WKWebView?, _ prompts: Bool) async -> URL?)?
    /// chrome.downloads.onDeterminingFilename for a download about to start, nil when no extension suggests a name.
    var suggestFilename: ((WKDownload, DownloadItem) async -> FilenameSuggestion?)?
    var store: DownloadStore? {
        get { flight.store }
        set { flight.store = newValue }
    }
    var onUpdated: ((DownloadItem) -> Void)? {
        get { flight.onUpdated }
        set { flight.onUpdated = newValue }
    }

    /// Called for a download that failed with resume data, with the failure, before it settles.
    var onResumableFailure: ((Int64, Error) -> Void)?

    /// Maps WKDownload to DownloadItem.id (set once destination is decided).
    private var activeDownloads: [WKDownload: Int64] = [:]
    /// Downloads whose file WebKit has not written yet: the first bytes quarantine it, so it never
    /// sits unquarantined while it downloads, nor once interrupted.
    private var unquarantined: [Int64: (path: String, source: String)] = [:]
    /// The download's URL and the page it came from, written to the finished file as Chrome and Safari do. Private Spaces' have none.
    private var whereFroms: [Int64: [String]] = [:]

    private var agentDownloads: [WKDownload: CheckedContinuation<DownloadItem, any Error>] = [:]

    private var approvedOrigins: [WKDownload: URL] = [:]

    @MainActor
    private final class AgentStart {
        var download: WKDownload?
        var continuation: CheckedContinuation<DownloadItem, any Error>?
    }

    // Install the delegate in WebKit's callback, before it asks for the destination.
    func agentDownload(_ request: URLRequest, in view: WKWebView, approvedOrigin: URL? = nil) async throws -> DownloadItem {
        let start = AgentStart()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                start.continuation = continuation
                view.startDownload(using: request) { download in
                    guard let continuation = start.continuation else {
                        download.cancel { _ in }
                        return
                    }
                    start.continuation = nil
                    start.download = download
                    self.agentDownloads[download] = continuation
                    self.approvedOrigins[download] = approvedOrigin
                    self.startTracking(download)
                }
            }
        } onCancel: {
            Task { @MainActor in
                let cancelled = AgentToolError("Download cancelled", code: "unclear_outcome")
                if let continuation = start.continuation {
                    start.continuation = nil
                    continuation.resume(throwing: cancelled)
                } else if let download = start.download, self.agentDownloads[download] != nil {
                    if let id = self.activeDownloads[download] {
                        self.cancel(id: id)
                    } else {
                        let continuation = self.agentDownloads.removeValue(forKey: download)
                        self.approvedOrigins.removeValue(forKey: download)
                        download.delegate = nil
                        _ = await download.cancel()
                        continuation?.resume(throwing: cancelled)
                    }
                }
            }
        }
    }

    nonisolated static func agentResponseError(_ response: URLResponse) -> AgentToolError? {
        let status = (response as? HTTPURLResponse)?.statusCode ?? 200
        if status == 404 || status == 410 {
            return AgentToolError("Download was not found", code: "not_found")
        }
        if status == 401 || status == 403 || response.mimeType == "text/html" || response.mimeType == "application/xhtml+xml" {
            return AgentToolError("Download requires login", code: "needs_user",
                                  nextStep: "Sign in using the target tab in Lilo, then retry.".localized)
        }
        if !(200..<300).contains(status) {
            return AgentToolError("Download response is unsupported", code: "unsupported")
        }
        return nil
    }

    nonisolated static func agentFailure(_ error: any Error) -> AgentToolError {
        let error = error as NSError
        if (error.domain == NSPOSIXErrorDomain && error.code == Int(ENOSPC)) ||
            (error.domain == NSCocoaErrorDomain && error.code == NSFileWriteOutOfSpaceError) ||
            (error.domain == NSURLErrorDomain && error.code == NSURLErrorCannotWriteToFile) {
            return AgentToolError("Cannot write download", code: "conflict")
        }
        if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError, underlying !== error {
            return agentFailure(underlying)
        }
        return AgentToolError("Download interrupted", code: "unclear_outcome")
    }

    private let flight = InFlightDownloads()

    /// KVO on WKDownload.progress (the delegate has no progress callback). Raw KVO fires per network chunk, so a leading-edge gate
    /// throttles forwarding to one event per `progressInterval`, with no wakeups while no bytes flow.
    private var progressObservations: [ObjectIdentifier: NSKeyValueObservation] = [:]
    private nonisolated static let progressInterval: TimeInterval = 0.2

    /// Begin tracking a new browser-initiated download.
    func startTracking(_ download: WKDownload) {
        download.delegate = self
        // id is populated inside decideDestination callback; progress observation starts there too.
    }

    func pause(id: Int64) async {
        guard let download = activeDownloads.first(where: { $0.value == id })?.key else { return }
        let resumeData: Data? = await withCheckedContinuation { cont in
            download.cancel { data in cont.resume(returning: data) }
        }
        stopObservingProgress(for: download)
        activeDownloads.removeValue(forKey: download)
        // A finish or failure that landed during the await already settled the item: keep it.
        flight.settle(id) { item in
            guard item.state == .inProgress else { return false }
            DownloadQuarantine.stamp(path: item.destinationPath, source: item.url)
            item.resumeData = resumeData
            item.state = .paused
            return true
        }
    }

    /// Resumes a paused download, or an interrupted one that still carries resumeData (retry), in `webView`.
    /// Returns false when nothing was resumed (no resumeData, or no webView to host it).
    @discardableResult
    func resume(id: Int64, in webView: WKWebView?) async -> Bool {
        guard var item = try? store?.fetch(id: id),
              item.state == .paused || item.state == .interrupted,
              let resumeData = item.resumeData,
              let wv = webView else { return false }
        guard InFlightDownloads.reserve(URL(fileURLWithPath: item.destinationPath)) else { return false }
        let download = await wv.resumeDownload(fromResumeData: resumeData)
        download.delegate = self
        activeDownloads[download] = id
        startObservingProgress(for: download)
        item.resumeData = nil
        item.state = .inProgress
        item.error = nil
        item.endedAt = nil
        try? store?.update(item)
        flight.begin(id, item)
        return true
    }

    func cancel(id: Int64) {
        guard let download = activeDownloads.first(where: { $0.value == id })?.key else { return }
        let completion = agentDownloads.removeValue(forKey: download)
        approvedOrigins.removeValue(forKey: download)
        stopObservingProgress(for: download)
        whereFroms[id] = nil
        activeDownloads.removeValue(forKey: download)
        // WebKit leaves the bytes it wrote under the final name. Chrome deletes them; the row says the file is gone, so nothing
        // later deletes another download that takes the name.
        let path = flight.settle(id, releasingDestination: false) { item in
            item.state = .interrupted; item.error = DownloadInterruptReason.userCanceled.rawValue; item.endedAt = Date(); item.fileMissing = true
            return true
        }?.destinationPath
        download.cancel { _ in
            Task { @MainActor in
                if let path {
                    try? FileManager.default.removeItem(atPath: path)
                    InFlightDownloads.release(URL(fileURLWithPath: path))
                }
                completion?.resume(throwing: AgentToolError("Download cancelled", code: "unclear_outcome"))
            }
        }
    }

    func isTracking(id: Int64) -> Bool {
        activeDownloads.values.contains(id)
    }

    var trackedIds: [Int64] { Array(activeDownloads.values) }

    // MARK: - Progress observation (WKDownloadDelegate has no progress callback)

    private func startObservingProgress(for download: WKDownload) {
        let key = ObjectIdentifier(download)
        let gate = ProgressEmitGate()
        progressObservations[key] = download.progress.observe(\.completedUnitCount) { [weak self, weak download] _, _ in
            guard gate.pass(interval: Self.progressInterval) else { return }
            Task { @MainActor [weak self, weak download] in
                guard let self, let download, let id = self.activeDownloads[download] else { return }
                if download.progress.completedUnitCount > 0, let file = self.unquarantined.removeValue(forKey: id) {
                    DownloadQuarantine.stamp(path: file.path, source: file.source)
                }
                self.flight.tick(id, bytesReceived: download.progress.completedUnitCount,
                                 totalBytes: download.progress.totalUnitCount)
            }
        }
    }

    private func stopObservingProgress(for download: WKDownload) {
        progressObservations.removeValue(forKey: ObjectIdentifier(download))?.invalidate()
        if let id = activeDownloads[download] { unquarantined[id] = nil }
    }

    private func destination(for proposed: URL, from webView: WKWebView?, prompts: Bool) async -> URL? {
        guard let chooseDestination else { return proposed }
        return await chooseDestination(proposed, webView, prompts)
    }

    /// Where the extensions' suggestion puts `item`, else its proposed destination, and whether the user picks the file:
    /// the suggested one is taken and the suggestion says "prompt".
    private func suggestedDestination(for download: WKDownload, item: DownloadItem, in directory: URL) async -> (url: URL, prompts: Bool) {
        var item = item
        item.profileId = store?.profileId
        guard let suggestion = await suggestFilename?(download, item) else { return (URL(fileURLWithPath: item.destinationPath), false) }
        return Self.destination(for: suggestion, in: directory)
    }

    /// Where an extension's suggestion puts a download, and whether the user picks the file (it exists and the suggestion says "prompt").
    nonisolated static func destination(for suggestion: FilenameSuggestion, in directory: URL) -> (url: URL, prompts: Bool) {
        let target = directory.appendingPathComponent(suggestion.filename)
        try? FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard FileManager.default.fileExists(atPath: target.path) else { return (target, false) }
        switch suggestion.conflictAction {
        case "overwrite":
            // WebKit fails a download whose destination exists.
            try? FileManager.default.removeItem(at: target)
            return (target, false)
        case "prompt":
            return (target, true)
        default:
            return (resolveDestination(for: suggestion.filename, in: directory), false)
        }
    }

    nonisolated static func agentFilenameIsValid(_ filename: String, in directory: URL) -> Bool {
        guard !filename.isEmpty, filename != ".", filename != "..",
              filename == (filename as NSString).lastPathComponent,
              !filename.contains("/"), !filename.contains("\\"), !filename.utf8.contains(0) else { return false }
        let root = directory.standardizedFileURL.resolvingSymlinksInPath()
        let destination = root.appendingPathComponent(filename, isDirectory: false)
        return destination.standardizedFileURL.deletingLastPathComponent().path == root.path
    }

    /// Resolves a filename to a path in the given directory that neither exists nor is `reserved`.
    nonisolated static func resolveDestination(for suggestedFilename: String, in directory: URL, reserved: Set<String> = [], agent: Bool = false) -> URL {
        let destination = directory.appendingPathComponent(suggestedFilename)
        var finalURL = destination
        var name = destination.deletingPathExtension().lastPathComponent
        var ext = destination.pathExtension
        // As Chrome's FilePath::Extension: up to 4 characters before a compression suffix belong to the extension.
        let inner = (name as NSString).pathExtension
        if !inner.isEmpty, inner.count <= 4,
           ["bz", "bz2", "gz", "lz", "lzma", "lzo", "xz", "z", "zst"].contains(ext.lowercased()) || "\(inner).\(ext)".lowercased() == "user.js" {
            name = (name as NSString).deletingPathExtension
            ext = "\(inner).\(ext)"
        }
        var counter = agent ? 2 : 1
        while reserved.contains(finalURL.standardizedFileURL.resolvingSymlinksInPath().path) || FileManager.default.fileExists(atPath: finalURL.path) {
            let basename = agent ? "\(name)-\(counter)" : "\(name) (\(counter))"
            let newName = ext.isEmpty ? basename : "\(basename).\(ext)"
            finalURL = destination.deletingLastPathComponent().appendingPathComponent(newName)
            counter += 1
        }
        return finalURL
    }
}

extension WKBackend: WKDownloadDelegate {
    private func originRejection(for download: WKDownload, url: URL?) -> AgentToolError? {
        guard let origin = approvedOrigins[download] else { return nil }
        if let url, url.scheme == origin.scheme, url.host == origin.host, url.port == origin.port,
           url.user == nil, url.password == nil { return nil }
        approvedOrigins.removeValue(forKey: download)
        return AgentToolError("Download requires login", code: "needs_user",
                              nextStep: "Sign in using the target tab in Lilo, then retry.".localized)
    }

    nonisolated func download(_ download: WKDownload, decidedPolicyForHTTPRedirection response: HTTPURLResponse,
                              newRequest request: URLRequest) async -> WKDownload.RedirectPolicy {
        await MainActor.run {
            guard let error = originRejection(for: download, url: request.url) else { return .allow }
            agentDownloads.removeValue(forKey: download)?.resume(throwing: error)
            return .cancel
        }
    }

    nonisolated func download(
        _ download: WKDownload,
        decideDestinationUsing response: URLResponse,
        suggestedFilename: String
    ) async -> URL? {
        // In-flight files may not exist yet: skipping their paths keeps two downloads of one name apart.
        let agent = await MainActor.run { agentDownloads[download] != nil }
        let rejected = await MainActor.run {
            guard agent else { return false }
            let directory = resolvedDownloadsFolder(downloadsFolderProvider())
            let invalidName = AgentToolError("Download response is unsupported", code: "unsupported")
            let filenameError = Self.agentFilenameIsValid(suggestedFilename, in: directory) ? nil : invalidName
            guard let error = originRejection(for: download, url: response.url)
                ?? Self.agentResponseError(response) ?? filenameError else { return false }
            approvedOrigins.removeValue(forKey: download)
            agentDownloads.removeValue(forKey: download)?.resume(throwing: error)
            return true
        }
        guard !rejected else { return nil }
        let (dir, proposedURL) = await MainActor.run {
            let dir = resolvedDownloadsFolder(downloadsFolderProvider())
            let url = Self.resolveDestination(for: suggestedFilename, in: dir, reserved: InFlightDownloads.destinationPaths, agent: agent)
            _ = InFlightDownloads.reserve(url)
            return (dir, url)
        }
        var item = DownloadItem(id: nil, url: response.url?.absoluteString ?? "",
            filename: suggestedFilename, destinationPath: proposedURL.path,
            bytesReceived: 0, totalBytes: response.expectedContentLength,
            state: .inProgress, startedAt: Date(), fileMissing: false)
        item.mimeType = response.mimeType
        let selected: URL?
        if agent {
            selected = proposedURL
        } else {
            let suggested = await suggestedDestination(for: download, item: item, in: dir)
            selected = await destination(for: suggested.url, from: await download.webView, prompts: suggested.prompts)
        }
        guard let finalURL = selected else {
            await MainActor.run { InFlightDownloads.release(proposedURL) }
            return nil
        }
        item.filename = finalURL.lastPathComponent
        item.destinationPath = finalURL.path

        let tracked: Bool = await MainActor.run { [item] in
            var item = item
            if finalURL != proposedURL {
                InFlightDownloads.release(proposedURL)
                guard InFlightDownloads.reserve(finalURL) else { return false }
            }
            guard !agent || agentDownloads[download] != nil else {
                InFlightDownloads.release(finalURL)
                return false
            }
            guard (try? store?.insert(&item)) != nil, let id = item.id else {
                InFlightDownloads.release(finalURL)
                approvedOrigins.removeValue(forKey: download)
                agentDownloads.removeValue(forKey: download)?.resume(throwing: AgentToolError("Download could not be tracked", code: "conflict"))
                // Returning nil from decideDestination makes WebKit cancel silently, so leave a trail.
                Self.logger.error("download dropped before tracking (store nil or insert failed), WebKit will cancel: \(finalURL.lastPathComponent, privacy: .private) from \(response.url?.absoluteString ?? "nil", privacy: .private)")
                return false
            }
            activeDownloads[download] = id
            unquarantined[id] = (finalURL.path, item.url)
            if let webView = download.webView, webView.configuration.websiteDataStore.isPersistent {
                let page = webView.url.flatMap { ["http", "https"].contains($0.scheme) && $0.absoluteString != item.url ? $0.absoluteString : nil }
                whereFroms[id] = [item.url] + (page.map { [$0] } ?? [])
            }
            startObservingProgress(for: download)
            flight.begin(id, item)
            return true
        }
        guard tracked else { return nil }
        return finalURL
    }

    nonisolated func downloadDidFinish(_ download: WKDownload) {
        Task { @MainActor in
            stopObservingProgress(for: download)
            guard let id = activeDownloads[download] else { return }
            let settled = flight.settle(id) { item in
                DownloadQuarantine.stamp(path: item.destinationPath, source: item.url)
                item.state = .complete; item.endedAt = Date()
                if let urls = whereFroms.removeValue(forKey: id) { DownloadQuarantine.recordOrigin(path: item.destinationPath, urls: urls) }
                if item.totalBytes > 0 { item.bytesReceived = item.totalBytes }  // throttled progress may lag the final bytes; snap to 100%
                return true
            }
            guard let settled else { return }
            approvedOrigins.removeValue(forKey: download)
            agentDownloads.removeValue(forKey: download)?.resume(returning: settled)
            activeDownloads.removeValue(forKey: download)
        }
    }

    nonisolated func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        Task { @MainActor in
            stopObservingProgress(for: download)
            approvedOrigins.removeValue(forKey: download)
            let completion = agentDownloads.removeValue(forKey: download)
            if let id = activeDownloads[download], completion == nil, resumeData != nil { onResumableFailure?(id, error) }
            let settled = activeDownloads[download].flatMap { id in
                flight.settle(id) { item in
                    if completion != nil {
                        try? FileManager.default.removeItem(atPath: item.destinationPath)
                        item.fileMissing = true
                    } else {
                        DownloadQuarantine.stamp(path: item.destinationPath, source: item.url)
                        item.resumeData = resumeData
                    }
                    item.state = .interrupted; item.error = error.localizedDescription; item.endedAt = Date()
                    return true
                }
            }
            completion?.resume(throwing: Self.agentFailure(error))
            guard settled != nil else {
                Self.logger.error("download failed before it was tracked: \(error.localizedDescription, privacy: .public)")
                return
            }
            activeDownloads.removeValue(forKey: download)
        }
    }
}
