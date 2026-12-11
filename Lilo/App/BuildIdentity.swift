import Foundation

/// Who this build is: a Debug build never shares the installed app's data, socket, helper or keychain items.
/// Shared by the app, `lilo-mcp` and the power helper; Debug's identifier matches LILO_BUNDLE_ID_SUFFIX in project.yml.
enum BuildIdentity {
    #if DEBUG
    // janis: the fork never shares the official Lilo's data, socket, helper or keychain items.
    static let appIdentifier = "fr.arouillard.lilo.janis.debug"
    static let dataFolderName = "Lilo-Janis-Debug"
    #else
    static let appIdentifier = "fr.arouillard.lilo.janis"
    static let dataFolderName = "Lilo-Janis"
    #endif

    /// ~/Library/Application Support/<dataFolderName>; a non-empty LILO_APP_SUPPORT_DIR environment
    /// variable overrides it so tests and benchmarks can redirect all persistence, the agent socket included.
    static var appSupportDirectory: String {
        if let override = ProcessInfo.processInfo.environment["LILO_APP_SUPPORT_DIR"], !override.isEmpty {
            return override
        }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent(dataFolderName).path
    }

    /// ~/Downloads, or Downloads inside LILO_APP_SUPPORT_DIR: an isolated run never writes to the user's folders.
    /// The isolated folder is made here: a fresh profile has none, and WebKit cancels a download into a missing folder.
    static var defaultDownloadsDirectory: URL {
        if let override = ProcessInfo.processInfo.environment["LILO_APP_SUPPORT_DIR"], !override.isEmpty {
            let downloads = URL(fileURLWithPath: override, isDirectory: true).appendingPathComponent("Downloads", isDirectory: true)
            try? FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
            return downloads
        }
        return FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
    }
}
