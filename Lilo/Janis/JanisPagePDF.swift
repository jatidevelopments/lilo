import AppKit
import WebKit

@MainActor
enum JanisPagePDF {
    static func save(_ webView: WKWebView, in folder: URL) throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let output = folder.appendingPathComponent("page-\(UUID().uuidString).pdf")
        let info = NSPrintInfo(dictionary: [:])
        info.orientation = .portrait
        info.paperSize = NSSize(width: 210 * 72 / 25.4, height: 297 * 72 / 25.4)
        info.isHorizontallyCentered = false
        info.isVerticallyCentered = false
        info.jobDisposition = .save
        info.dictionary()[NSPrintInfo.AttributeKey.jobSavingURL] = output

        let operation = webView.printOperation(with: info)
        operation.showsPrintPanel = false
        operation.showsProgressPanel = false
        guard operation.run(), FileManager.default.fileExists(atPath: output.path) else {
            try? FileManager.default.removeItem(at: output)
            throw CocoaError(.fileWriteUnknown)
        }
        return output
    }
}
