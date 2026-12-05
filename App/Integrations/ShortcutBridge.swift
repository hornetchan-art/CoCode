import Foundation
import UIKit

/// Runs Shortcuts through their x-callback-url and waits for the result:
/// shortcuts://x-callback-url/run-shortcut?name=…&input=text&text=…
/// Shortcuts opens cocode://shortcut/done?id=…&result=… when it finishes.
@MainActor
final class ShortcutBridge: ObservableObject {
    static let shared = ShortcutBridge()

    @Published var shortcuts: [ShortcutInfo] {
        didSet { Persistence.save(shortcuts, to: "shortcuts.json") }
    }

    private var waiting: [String: CheckedContinuation<Result<String, Error>, Never>] = [:]

    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private init() {
        shortcuts = Persistence.load([ShortcutInfo].self, from: "shortcuts.json") ?? []
    }

    /// Runs the shortcut and returns its text output (empty if it has none).
    func run(name: String, input: String?, timeout: Double = 180) async throws -> String {
        let id = UUID().uuidString
        guard let url = ShortcutURL.run(name: name, input: input, callbackID: id) else { throw Failure(message: "bad shortcut name") }

        let result: Result<String, Error> = await withCheckedContinuation { continuation in
            waiting[id] = continuation
            UIApplication.shared.open(url) { opened in
                Task { @MainActor in
                    if !opened {
                        self.finish(id, .failure(Failure(message: L.t("打不开快捷指令 App", "Couldn't open the Shortcuts app"))))
                    }
                }
            }
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                self.finish(id, .failure(Failure(message: L.t("快捷指令 \(Int(timeout)) 秒内没有返回", "The shortcut didn't come back within \(Int(timeout)) s"))))
            }
        }
        return try result.get()
    }

    /// Handles cocode://shortcut/… callbacks. Returns true if the URL was ours.
    @discardableResult
    func handle(_ url: URL) -> Bool {
        guard url.scheme == "cocode", url.host == "shortcut",
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              let id = items.first(where: { $0.name == "id" })?.value
        else { return false }
        let value = { (key: String) in items.first(where: { $0.name == key })?.value }
        switch url.path {
        case "/done": finish(id, .success(value("result") ?? ""))
        case "/cancel": finish(id, .failure(Failure(message: L.t("快捷指令被取消了", "The shortcut was cancelled"))))
        default: finish(id, .failure(Failure(message: value("errorMessage") ?? L.t("快捷指令出错了", "The shortcut failed"))))
        }
        return true
    }

    private func finish(_ id: String, _ result: Result<String, Error>) {
        waiting.removeValue(forKey: id)?.resume(returning: result)
    }
}
