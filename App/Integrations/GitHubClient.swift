import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// GitHub REST API with a personal access token from the Keychain.
/// Reading is free; writes (commits, branches, pull requests) go through
/// the chat's approval prompt.
struct GitHubClient {
    static let tokenAccount = "github-token"
    let token: String

    init?() {
        guard let token = Keychain.string(for: Self.tokenAccount) else { return nil }
        self.token = token
    }

    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private func call(_ method: String, _ path: String, body: JSONValue? = nil) async throws -> JSONValue {
        guard let url = URL(string: "https://api.github.com" + path) else { throw Failure(message: "bad path \(path)") }
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.httpMethod = method
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        if let body {
            request.httpBody = try body.encoded()
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        let json = (try? JSONValue.decode(data)) ?? .null
        if let http = response as? HTTPURLResponse, !(200 ..< 300).contains(http.statusCode) {
            let message = json["message"]?.stringValue ?? String(decoding: data.prefix(300), as: UTF8.self)
            throw Failure(message: "GitHub \(http.statusCode): \(message)")
        }
        return json
    }

    /// owner/name, rejecting anything that could change the URL path.
    static func repo(_ value: String) throws -> String {
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        guard trimmed.range(of: "^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$", options: .regularExpression) != nil,
              !trimmed.split(separator: "/").contains(where: { $0 == "." || $0 == ".." })
        else {
            throw Failure(message: "Use owner/name for the repository, got \(value)")
        }
        return trimmed
    }

    static func path(_ value: String) -> String {
        value.split(separator: "/").filter { $0 != "." && $0 != ".." }.map { String($0).addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "?#"))) ?? "" }
            .joined(separator: "/")
    }

    private static func query(_ ref: String?) -> String {
        guard let ref, !ref.isEmpty else { return "" }
        return "?ref=" + (ref.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed.subtracting(CharacterSet(charactersIn: "&=+#"))) ?? "")
    }

    struct Repo: Identifiable, Hashable {
        var fullName: String
        var isPrivate: Bool
        var description: String?
        var id: String { fullName }
    }

    /// The user's repositories, most recently updated first (up to 100).
    func repos() async throws -> [Repo] {
        let repos = try await call("GET", "/user/repos?per_page=100&sort=updated").arrayValue ?? []
        return repos.compactMap { r in
            guard let name = r["full_name"]?.stringValue else { return nil }
            return Repo(fullName: name, isPrivate: r["private"] == .bool(true), description: r["description"]?.stringValue)
        }
    }

    func listRepos() async throws -> String {
        let repos = try await call("GET", "/user/repos?per_page=100&sort=updated").arrayValue ?? []
        return repos.map { r in
            let name = r["full_name"]?.stringValue ?? "?"
            let priv = r["private"] == .bool(true) ? " (private)" : ""
            let desc = r["description"]?.stringValue.map { " – \($0)" } ?? ""
            return name + priv + desc
        }.joined(separator: "\n")
    }

    func listDir(repo: String, path: String, ref: String?) async throws -> String {
        let r = try Self.repo(repo)
        let json = try await call("GET", "/repos/\(r)/contents/\(Self.path(path))\(Self.query(ref))")
        guard let items = json.arrayValue else { return "\(path) is a file; use github_read_file." }
        return items.map { item in
            let type = item["type"]?.stringValue == "dir" ? "/" : ""
            let size = item["size"]?.intValue.map { " (\($0) bytes)" } ?? ""
            return (item["name"]?.stringValue ?? "?") + type + (type.isEmpty ? size : "")
        }.joined(separator: "\n")
    }

    func readFile(repo: String, path: String, ref: String?) async throws -> String {
        let r = try Self.repo(repo)
        let json = try await call("GET", "/repos/\(r)/contents/\(Self.path(path))\(Self.query(ref))")
        // Files over 1 MB come back with encoding "none" and empty content, which would read as an empty file.
        guard json["encoding"]?.stringValue == "base64", let encoded = json["content"]?.stringValue,
              let data = Data(base64Encoded: encoded.replacingOccurrences(of: "\n", with: ""))
        else { throw Failure(message: "\(path) is a folder or too large for the contents API") }
        var text = String(decoding: data, as: UTF8.self)
        if text.count > 40000 { text = String(text.prefix(40000)) + "\n…[cut, \(text.count) characters total]" }
        return text
    }

    /// Creates or replaces a file with one commit on `branch`.
    func writeFile(repo: String, path: String, content: String, message: String, branch: String) async throws -> String {
        let r = try Self.repo(repo)
        let p = Self.path(path)
        var body: JSONValue = ["message": .string(message), "content": .string(Data(content.utf8).base64EncodedString()),
                               "branch": .string(branch)]
        if let existing = try? await call("GET", "/repos/\(r)/contents/\(p)\(Self.query(branch))"), let sha = existing["sha"]?.stringValue {
            body["sha"] = .string(sha)
        }
        let result = try await call("PUT", "/repos/\(r)/contents/\(p)", body: body)
        return "Committed \(result["commit"]?["sha"]?.stringValue?.prefix(7) ?? "") to \(branch): \(result["commit"]?["html_url"]?.stringValue ?? "")"
    }

    func createBranch(repo: String, branch: String, from: String?) async throws -> String {
        let r = try Self.repo(repo)
        let base: String
        if let from, !from.isEmpty { base = from } else {
            base = try await call("GET", "/repos/\(r)")["default_branch"]?.stringValue ?? "main"
        }
        let sha = try await call("GET", "/repos/\(r)/git/ref/heads/\(Self.path(base))")["object"]?["sha"]?.stringValue ?? ""
        _ = try await call("POST", "/repos/\(r)/git/refs", body: ["ref": .string("refs/heads/\(branch)"), "sha": .string(sha)])
        return "Created branch \(branch) from \(base) (\(sha.prefix(7)))."
    }

    func createPullRequest(repo: String, head: String, base: String?, title: String, body: String) async throws -> String {
        let r = try Self.repo(repo)
        let target: String
        if let base, !base.isEmpty { target = base } else {
            target = try await call("GET", "/repos/\(r)")["default_branch"]?.stringValue ?? "main"
        }
        let pr = try await call("POST", "/repos/\(r)/pulls",
                                body: ["title": .string(title), "head": .string(head), "base": .string(target), "body": .string(body)])
        return "Opened pull request #\(pr["number"]?.intValue ?? 0): \(pr["html_url"]?.stringValue ?? "")"
    }
}
