import Foundation

/// Chats on disk: one JSON file per chat in chats/, so saving a change rewrites only that
/// chat instead of every chat with all their images.
///
/// Versions before this kept every chat in one conversations.json. `load` splits it up once,
/// then renames it conversations.json.before-split and deletes that copy 30 days later.
/// Builds from before the split don't read chats/, so they start with no chats.
struct ConversationStore: Sendable {
    let folder: URL

    init(folder: URL = Persistence.folder) {
        self.folder = folder
    }

    var chatsFolder: URL { folder.appendingPathComponent("chats", isDirectory: true) }
    private var oldFile: URL { folder.appendingPathComponent("conversations.json") }
    private var splitBackup: URL { folder.appendingPathComponent("conversations.json.before-split") }
    private static let keepBackupDays: Double = 30

    func url(for id: UUID) -> URL {
        chatsFolder.appendingPathComponent(id.uuidString + ".json")
    }

    /// Every chat, in no particular order. A file that can't be read is moved aside
    /// (name.unreadable-<time>), so it's neither lost nor overwritten.
    func load() -> [Conversation] {
        let leftOver = splitOldFile()
        let files = (try? FileManager.default.contentsOfDirectory(at: chatsFolder, includingPropertiesForKeys: nil)) ?? []
        var result: [Conversation] = []
        for file in files where file.pathExtension == "json" {
            if let data = try? Data(contentsOf: file), let conversation = try? JSONDecoder().decode(Conversation.self, from: data) {
                result.append(conversation)
            } else {
                moveAside(file)
            }
        }
        // Chats the split couldn't write yet still show; they get their own file when they change.
        let have = Set(result.map(\.id))
        result += leftOver.filter { !have.contains($0.id) }
        removeOldBackup()
        return result
    }

    /// Writes one chat; false if it couldn't be written (a full disk, say).
    @discardableResult
    func write(_ conversation: Conversation) -> Bool {
        do {
            try FileManager.default.createDirectory(at: chatsFolder, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(conversation)
            try data.write(to: url(for: conversation.id), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            return true
        } catch {
            return false
        }
    }

    func remove(_ id: UUID) {
        try? FileManager.default.removeItem(at: url(for: id))
    }

    /// Moves the chats in the old single file into chats/. A chat that already has its own
    /// file is left alone, since that one may be newer. The old file is renamed only once
    /// every chat in it is written; until then this runs again on each launch, and the
    /// chats still missing from chats/ are returned.
    private func splitOldFile() -> [Conversation] {
        guard FileManager.default.fileExists(atPath: oldFile.path) else { return [] }
        guard let data = try? Data(contentsOf: oldFile), let list = try? JSONDecoder().decode([Conversation].self, from: data) else {
            moveAside(oldFile)
            return []
        }
        var notWritten: [Conversation] = []
        for conversation in list where !FileManager.default.fileExists(atPath: url(for: conversation.id).path) {
            if !write(conversation) { notWritten.append(conversation) }
        }
        guard notWritten.isEmpty else { return notWritten }
        try? FileManager.default.removeItem(at: splitBackup)
        if (try? FileManager.default.moveItem(at: oldFile, to: splitBackup)) != nil {
            // Dated now, so the 30 days count from the split rather than the last chat.
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: splitBackup.path)
        }
        return []
    }

    private func removeOldBackup() {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: splitBackup.path),
              let date = attributes[.modificationDate] as? Date,
              Date().timeIntervalSince(date) > Self.keepBackupDays * 86400 else { return }
        try? FileManager.default.removeItem(at: splitBackup)
    }

    private func moveAside(_ file: URL) {
        let aside = file.deletingLastPathComponent()
            .appendingPathComponent(file.lastPathComponent + ".unreadable-\(Int(Date().timeIntervalSince1970))")
        try? FileManager.default.moveItem(at: file, to: aside)
    }
}
