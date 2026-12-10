import AppKit
import WebKit

@MainActor
enum JanisPagePDF {
    static func save(_ webView: WKWebView, in folder: URL) async throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let output = folder.appendingPathComponent("page-\(UUID().uuidString).pdf")
        guard let window = unsafe webView.window,
              let info = NSPrintInfo.shared.copy() as? NSPrintInfo else {
            throw CocoaError(.fileWriteUnknown)
        }
        info.orientation = .portrait
        info.paperSize = NSSize(width: 210 * 72 / 25.4, height: 297 * 72 / 25.4)
        info.isHorizontallyCentered = false
        info.isVerticallyCentered = false
        info.jobDisposition = .save
        info.dictionary()[NSPrintInfo.AttributeKey.jobSavingURL] = output

        let operation = webView.printOperation(with: info)
        operation.showsPrintPanel = false
        operation.showsProgressPanel = false
        // WebKit initially returns an open-ended page range. Use the same AppKit entry
        // point as interactive printing so WebKit can finish pagination asynchronously.
        var printDelegate: PrintCompletionProxy?
        let success = await withCheckedContinuation { continuation in
            let proxy = PrintCompletionProxy { continuation.resume(returning: $0) }
            printDelegate = proxy
            unsafe operation.runModal(for: window, delegate: proxy,
                                      didRun: #selector(PrintCompletionProxy.printOperationDidRun(_:success:contextInfo:)),
                                      contextInfo: nil)
        }
        withExtendedLifetime(printDelegate) {}
        guard success, FileManager.default.fileExists(atPath: output.path) else {
            try? FileManager.default.removeItem(at: output)
            throw CocoaError(.fileWriteUnknown)
        }
        return output
    }
}
