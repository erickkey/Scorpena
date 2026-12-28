import Foundation

/// Where the program keeps its own data (queue, history, caches, half-finished files).
/// A test build has its own data even when launched directly from Finder.
enum AppSupport {
    static var folder: URL {
        if let override = ProcessInfo.processInfo.environment["SCORPENA_SUPPORT_DIR"], !override.isEmpty {
            let url = URL(fileURLWithPath: override, isDirectory: true)
            try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            return url
        }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        #if SCORPENA_TEST
        return base.appendingPathComponent("ScorpenaE2E", isDirectory: true)
        #elseif SCORPENA_REVIEW
        return base.appendingPathComponent("ScorpenaReview", isDirectory: true)
        #else
        return base.appendingPathComponent("VideoDownloader", isDirectory: true)
        #endif
    }

    /// True when the folder is the real one.
    static var isReal: Bool {
        #if SCORPENA_TEST || SCORPENA_REVIEW
        return false
        #else
        return ProcessInfo.processInfo.environment["SCORPENA_SUPPORT_DIR"]?.isEmpty ?? true
        #endif
    }
}
