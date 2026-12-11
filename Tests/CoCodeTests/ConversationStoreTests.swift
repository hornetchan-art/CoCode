import XCTest
@testable import CoCode

/// One file per chat, and the move from the old single conversations.json.
final class ConversationStoreTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("store-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    private func chat(_ title: String) -> Conversation {
        var conversation = Conversation()
        conversation.title = title
        conversation.messages = [["role": "user", "content": .string(title)]]
        return conversation
    }

    private func files(in url: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []).sorted()
    }

    func testWriteLoadAndRemove() {
        let store = ConversationStore(folder: folder)
        let a = chat("a"), b = chat("b")
        XCTAssertTrue(store.write(a))
        XCTAssertTrue(store.write(b))
        XCTAssertEqual(Set(store.load().map(\.title)), ["a", "b"])
        store.remove(a.id)
        XCTAssertEqual(store.load().map(\.title), ["b"])
    }

    func testTheOldFileIsSplitOnce() throws {
        let a = chat("a"), b = chat("b")
        try JSONEncoder().encode([a, b]).write(to: folder.appendingPathComponent("conversations.json"))
        let store = ConversationStore(folder: folder)
        XCTAssertEqual(Set(store.load().map(\.id)), [a.id, b.id])
        XCTAssertEqual(files(in: folder), ["chats", "conversations.json.before-split"])
        XCTAssertEqual(files(in: store.chatsFolder).count, 2)
        // A second launch reads chats/ only.
        XCTAssertEqual(store.load().count, 2)
    }

    func testANewerFileWinsOverTheOldList() throws {
        var a = chat("old title")
        let store = ConversationStore(folder: folder)
        try JSONEncoder().encode([a]).write(to: folder.appendingPathComponent("conversations.json"))
        a.title = "new title"
        store.write(a)
        XCTAssertEqual(store.load().map(\.title), ["new title"])
    }

    func testAnUnreadableChatIsMovedAside() throws {
        let store = ConversationStore(folder: folder)
        store.write(chat("good"))
        try Data("not json".utf8).write(to: store.chatsFolder.appendingPathComponent("\(UUID().uuidString).json"))
        XCTAssertEqual(store.load().map(\.title), ["good"])
        XCTAssertEqual(files(in: store.chatsFolder).filter { $0.contains(".unreadable-") }.count, 1)
    }

    func testAnUnreadableOldFileIsKeptAside() throws {
        try Data("broken".utf8).write(to: folder.appendingPathComponent("conversations.json"))
        XCTAssertEqual(ConversationStore(folder: folder).load().count, 0)
        XCTAssertTrue(files(in: folder).contains { $0.hasPrefix("conversations.json.unreadable-") })
    }
}
