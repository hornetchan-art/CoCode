import Foundation

/// Records uncaught Objective-C exceptions (what UIKit and WebKit throw) to a
/// file, so the next launch can show what happened in Settings. Swift runtime
/// traps aren't catchable this way; for those, iOS keeps a report under
/// Settings → Privacy & Security → Analytics & Improvements → Analytics Data.
enum CrashLog {
    static let url = Persistence.folder.appendingPathComponent("last-crash.txt")

    static func install() {
        NSSetUncaughtExceptionHandler { exception in
            let text = """
            \(Date())
            \(exception.name.rawValue): \(exception.reason ?? "")
            \(exception.callStackSymbols.prefix(40).joined(separator: "\n"))
            """
            try? text.write(to: CrashLog.url, atomically: true, encoding: .utf8)
        }
    }

    static var last: String? {
        try? String(contentsOf: url, encoding: .utf8)
    }

    static func clear() {
        try? FileManager.default.removeItem(at: url)
    }
}
