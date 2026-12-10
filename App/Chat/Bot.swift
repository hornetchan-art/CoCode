import Foundation

/// Which tool groups a bot may use. Groups that aren't set up (no VPS, no GitHub)
/// stay off whatever this says.
struct BotTools: Codable, Hashable {
    var browser = true
    var shortcuts = true
    var vps = true
    var github = true

    static let all = BotTools()
    static let off = BotTools(browser: false, shortcuts: false, vps: false, github: false)

    init(browser: Bool = true, shortcuts: Bool = true, vps: Bool = true, github: Bool = true) {
        self.browser = browser
        self.shortcuts = shortcuts
        self.vps = vps
        self.github = github
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        browser = try c.decodeIfPresent(Bool.self, forKey: .browser) ?? true
        shortcuts = try c.decodeIfPresent(Bool.self, forKey: .shortcuts) ?? true
        vps = try c.decodeIfPresent(Bool.self, forKey: .vps) ?? true
        github = try c.decodeIfPresent(Bool.self, forKey: .github) ?? true
    }
}

/// A chat preset: instructions, model, temperature and tools. A new chat gets a copy,
/// so editing or deleting the bot later doesn't change chats already started.
struct Bot: Codable, Identifiable, Hashable {
    var id = UUID()
    var name = ""
    var emoji = "🤖"
    /// Added after CoCode's own instructions, which it can't override.
    var systemPrompt = ""
    /// Nil uses the model picked in Settings.
    var model: String?
    /// Nil leaves it to the endpoint's default.
    var temperature: Double?
    var tools = BotTools.all

    init(id: UUID = UUID(), name: String, emoji: String, systemPrompt: String = "", model: String? = nil,
         temperature: Double? = nil, tools: BotTools = .all)
    {
        self.id = id
        self.name = name
        self.emoji = emoji
        self.systemPrompt = systemPrompt
        self.model = model
        self.temperature = temperature
        self.tools = tools
    }

    /// Every field is optional on decode, like `Conversation`.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        emoji = try c.decodeIfPresent(String.self, forKey: .emoji) ?? "🤖"
        systemPrompt = try c.decodeIfPresent(String.self, forKey: .systemPrompt) ?? ""
        model = try c.decodeIfPresent(String.self, forKey: .model)
        temperature = try c.decodeIfPresent(Double.self, forKey: .temperature)
        tools = try c.decodeIfPresent(BotTools.self, forKey: .tools) ?? .all
    }

    var displayName: String { name.isEmpty ? L.t("未命名", "Untitled") : name }

    // MARK: - Sharing

    /// cocode://bot?d=<base64url JSON>, to send to someone else's CoCode. The id isn't
    /// included, so an imported bot is always a new one.
    var shareLink: String {
        var copy = self
        copy.id = UUID()
        let data = (try? JSONEncoder().encode(copy)) ?? Data()
        let encoded = data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return "cocode://bot?d=" + encoded
    }

    /// The bot in a share link, or nil if the link isn't one.
    static func from(link url: URL) -> Bot? {
        guard url.scheme == "cocode", url.host == "bot",
              var text = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "d" })?.value,
              text.count < 200_000
        else { return nil }
        text = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        text += String(repeating: "=", count: (4 - text.count % 4) % 4)
        guard let data = Data(base64Encoded: text), var bot = try? JSONDecoder().decode(Bot.self, from: data) else { return nil }
        bot.id = UUID()
        bot.name = String(bot.name.prefix(60))
        bot.emoji = bot.emoji.first.map(String.init) ?? "🤖"
        // The editor offers 0–1; a link can't set more.
        bot.temperature = bot.temperature.map { min(1, max(0, $0)) }
        return bot
    }

    // MARK: - Built-in presets

    /// Fixed ids, so "Restore presets" can tell which ones are missing.
    static let defaultID = UUID(uuidString: "C0C0DE00-0000-4000-8000-000000000001")!

    static var presets: [Bot] {
        [
            Bot(id: defaultID, name: L.t("默认助手", "Assistant"), emoji: "✦"),
            Bot(id: UUID(uuidString: "C0C0DE00-0000-4000-8000-000000000002")!,
                name: L.t("翻译", "Translator"), emoji: "🌐",
                systemPrompt: L.t("""
                你是翻译。用户发中文就译成地道的英文，发其他语言就译成简体中文。只输出译文，保留原文的格式、语气和专有名词；\
                原文有歧义时，在译文后用一行括号说明。
                """, """
                You are a translator. Translate the user's text into natural English; text that is already English goes \
                into Simplified Chinese, unless the user asks for another language. Output only the translation, keeping the original's formatting, tone and \
                proper nouns; if the source is ambiguous, add one line in brackets after it.
                """),
                temperature: 0.3, tools: .off),
            Bot(id: UUID(uuidString: "C0C0DE00-0000-4000-8000-000000000003")!,
                name: L.t("代码审阅", "Code reviewer"), emoji: "🔍",
                systemPrompt: L.t("""
                你是资深代码审阅者。先读相关代码再下结论，指出真实的 bug、安全问题和边界情况，给出文件和行号，以及具体的改法。\
                风格问题放在最后，简短说。不确定的地方直说不确定。
                """, """
                You are a senior code reviewer. Read the relevant code before concluding. Point out real bugs, security \
                problems and edge cases with file and line, and a concrete fix. Put style remarks last and keep them short. \
                Say so when you're unsure.
                """),
                tools: BotTools(browser: false, shortcuts: false, vps: true, github: true)),
            Bot(id: UUID(uuidString: "C0C0DE00-0000-4000-8000-000000000004")!,
                name: L.t("纯聊天", "Just chat"), emoji: "💬", tools: .off),
        ]
    }
}
