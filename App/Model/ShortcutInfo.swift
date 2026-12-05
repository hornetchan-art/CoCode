import Foundation

/// A shortcut the user told CoCode about. iOS doesn't let apps list the
/// user's shortcuts, so they're entered in Settings.
struct ShortcutInfo: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
    var note: String = ""
}

enum ShortcutURL {
    /// shortcuts://x-callback-url/run-shortcut?name=…[&input=text&text=…]&x-success=cocode://shortcut/done?id=…
    static func run(name: String, input: String?, callbackID id: String) -> URL? {
        func back(_ path: String) -> String {
            var callback = URLComponents()
            callback.scheme = "cocode"
            callback.host = "shortcut"
            callback.path = "/" + path
            callback.queryItems = [URLQueryItem(name: "id", value: id)]
            return callback.string ?? ""
        }
        var components = URLComponents(string: "shortcuts://x-callback-url/run-shortcut")!
        var items = [URLQueryItem(name: "name", value: name)]
        if let input, !input.isEmpty {
            items += [URLQueryItem(name: "input", value: "text"), URLQueryItem(name: "text", value: input)]
        }
        items += [URLQueryItem(name: "x-success", value: back("done")),
                  URLQueryItem(name: "x-error", value: back("error")),
                  URLQueryItem(name: "x-cancel", value: back("cancel"))]
        components.queryItems = items
        // URLComponents leaves '+' alone, but Shortcuts reads it as a space.
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return components.url
    }
}
