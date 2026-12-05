import Foundation

/// Tool schemas the chat model can call. Execution lives in ChatTools.
enum ToolDefinitions {
    static let browser: [JSONValue] = [
        tool("browser_open", "Open a URL (or search the web for text) in the user's in-app browser.",
             ["url": ["type": "string", "description": "Full URL, domain, or search words"]], required: ["url"]),
        tool("browser_read", "Read the current page: URL, title, visible text, and numbered interactive elements. Call this before clicking or typing, and again after the page changes.",
             [:]),
        tool("browser_click", "Click the element with this number from the latest browser_read.",
             ["index": ["type": "integer"]], required: ["index"]),
        tool("browser_type", "Type text into an input, textarea or select (choose an option by its text). Set submit to press Enter / submit the form.",
             ["index": ["type": "integer"], "text": ["type": "string"], "submit": ["type": "boolean"]], required: ["index", "text"]),
        tool("browser_scroll", "Scroll the page.",
             ["direction": ["type": "string", "enum": ["down", "up", "top"]]], required: ["direction"]),
        tool("browser_back", "Go back to the previous page.", [:]),
        tool("browser_screenshot", "See a screenshot of what the browser shows. Use when the text from browser_read isn't enough (layout, images, captchas).",
             [:]),
    ]

    static let vps: [JSONValue] = [
        tool("vps_list_folders", "List folders on the user's VPS, to pick where a coding task should run.",
             ["path": ["type": "string", "description": "Folder to list; defaults to the home folder"]]),
        tool("vps_start_task", """
            Hand a task to Claude Code running on the user's VPS. Use it for coding work (reading and changing \
            repositories, running tests, git) and for long web tasks that should keep running after the app closes. \
            The user approves the task on their phone before it starts. Returns a task id.
            """,
             ["folder": ["type": "string", "description": "Working folder on the VPS, for example ~/projects/app"],
              "prompt": ["type": "string", "description": "Complete instructions for Claude Code"],
              "mode": ["type": "string", "enum": ["plan", "ask", "edits", "auto"],
                       "description": "plan: read only; ask: ask the user before edits and commands; edits: edit freely, ask before commands; auto: never ask"],
              "browser": ["type": "string", "enum": ["none", "vps", "mac"],
                          "description": "Browser for the task: none, a headless Chrome on the VPS, or Chrome on the user's Mac (needs the Mac bridge running)"]],
             required: ["folder", "prompt"]),
        tool("vps_task_status", "Check a VPS task: its status and Claude Code's latest messages.",
             ["task_id": ["type": "string"]], required: ["task_id"]),
    ]

    private static func tool(_ name: String, _ description: String, _ properties: [String: JSONValue],
                             required: [String] = []) -> JSONValue
    {
        [
            "name": .string(name),
            "description": .string(description),
            "input_schema": [
                "type": "object",
                "properties": .object(properties),
                "required": .strings(required),
            ],
        ]
    }

    static func systemPrompt(hasVPS: Bool, model: String, now: Date = Date()) -> String {
        let date = ISO8601DateFormatter.string(from: now, timeZone: .current, formatOptions: [.withFullDate])
        var text = """
        You are CoCode, an assistant on the user's iPhone. Today is \(date). Reply in the user's language.

        This conversation runs on the model "\(model)", chosen by the user in CoCode. If asked which model \
        you are, give that exact name; don't guess another one from memory.

        You can drive an in-app browser with the browser_* tools. Read the page before acting and after it \
        changes. Keep going until the task is done, then summarize what you did. The user watches the browser \
        and approves risky steps; if they decline, don't retry the same step, ask what to do instead.

        Never type passwords, card numbers or one-time codes yourself. When a page needs them, stop and ask the \
        user to type them in the Browser tab, then continue. Don't buy anything, send messages or delete things \
        unless the user clearly asked for exactly that.
        """
        if hasVPS {
            text += """


            The user has a VPS with Claude Code. For coding work, or long jobs that should continue after the app \
            closes, use vps_start_task with complete instructions, then check it with vps_task_status. Prefer mode \
            "ask" unless the user said otherwise.
            """
        }
        return text
    }
}
