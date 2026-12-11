import Foundation

/// Follows one task while its screen is open: polls the server, keeps the
/// transcript, and surfaces approval requests.
@MainActor
final class TaskWatcher: ObservableObject {
    let id: String
    @Published private(set) var transcript = TaskTranscript()
    @Published private(set) var summary: TaskSummary?
    @Published private(set) var approvals: [ApprovalRequest] = []
    @Published var error: String?
    @Published private(set) var sending = false

    /// Bytes of events.jsonl before the loaded part; above 0, there's more to scroll back to.
    @Published private(set) var earlierStart = 0
    @Published private(set) var loadingEarlier = false

    private let center: TaskCenter
    private var offset = 0
    /// The first poll asks for the newest part only, so a long task opens at once.
    private var opened = false
    /// Every event line loaded so far, to rebuild the transcript when earlier ones arrive.
    private var loadedText = ""
    /// How much is loaded at a time: on open and per "load earlier".
    private static let window = 256 * 1024
    private var loop: Task<Void, Never>?

    init(id: String, center: TaskCenter) {
        self.id = id
        self.center = center
    }

    func start() {
        guard loop == nil else { return }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let more = await self.pollOnce()
                if more { continue }
                // Every 1.5 s while it works. Idle, every 15 s, checked in steps so a run
                // started meanwhile (a follow-up polls once itself) is followed closely again.
                for _ in 0 ..< ((self.summary?.isActive ?? true) ? 1 : 10) {
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                    if Task.isCancelled || self.summary?.isActive == true { break }
                }
            }
        }
    }

    func stop() {
        loop?.cancel()
        loop = nil
    }

    /// Returns true when more output is waiting.
    @discardableResult
    func pollOnce() async -> Bool {
        let from = offset
        let first = !opened
        do {
            let result = try await center.poll(id: id, offset: first ? -Self.window : from)
            // Another poll (from answer, follow or stop) finished first and already
            // took these events; ingesting them again would duplicate rows.
            guard offset == from else { return true }
            if first {
                opened = true
                earlierStart = result.start ?? 0
            }
            if !result.events.isEmpty {
                transcript.ingest(result.events)
                loadedText += result.events
            }
            offset = result.offset
            summary = result.summary
            approvals = result.approvals
            error = nil
            return result.more
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }

    /// Loads the window before what's shown and rebuilds the transcript.
    /// Returns how many rows were added at the top, to keep the reader's place.
    @discardableResult
    func loadEarlier() async -> Int {
        guard earlierStart > 0, !loadingEarlier else { return 0 }
        loadingEarlier = true
        defer { loadingEarlier = false }
        do {
            let end = earlierStart
            let earlier = try await center.earlierEvents(id: id, from: max(0, end - Self.window), end: end)
            guard earlierStart == end else { return 0 }
            let before = transcript.rows.count
            loadedText = earlier.events + loadedText
            var rebuilt = TaskTranscript()
            rebuilt.ingest(loadedText)
            let added = max(0, rebuilt.rows.count - before)
            rebuilt.idBase = transcript.idBase - added
            transcript = rebuilt
            earlierStart = earlier.start
            return added
        } catch {
            self.error = error.localizedDescription
            return 0
        }
    }

    /// A mode picked while it runs applies right away, so 全部放行 also releases
    /// what's waiting for approval.
    func changeMode(_ mode: TaskMode) async {
        guard summary?.accepting == true, summary?.mode != mode.rawValue else { return }
        do {
            try await center.setMode(id: id, mode: mode)
        } catch SSHError.notRunning {
            return // The next message starts a new run in this mode.
        } catch {
            self.error = error.localizedDescription
        }
        await pollOnce()
    }

    /// A model picked while it runs applies from its next step; otherwise from the next message.
    func changeModel(_ model: String) async {
        guard summary?.accepting == true, (summary?.model ?? "") != model else { return }
        do {
            try await center.setModel(id: id, model: model)
        } catch SSHError.notRunning {
            return
        } catch {
            self.error = error.localizedDescription
        }
        await pollOnce()
    }

    func answer(_ request: ApprovalRequest, allow: Bool, message: String? = nil, updatedInput: JSONValue? = nil,
                mode: TaskMode? = nil) async {
        approvals.removeAll { $0.id == request.id }
        do {
            try await center.answer(id: id, request: request, allow: allow, message: message,
                                    updatedInput: updatedInput, mode: mode)
        } catch {
            self.error = error.localizedDescription
        }
        await pollOnce()
    }

    /// While Claude Code runs, the message goes straight to it (it reads it at its next
    /// step); otherwise, or if the run is just ending, it continues the session as a new run.
    /// Mode and effort apply to a new run; a mode change also reaches a running one.
    /// `model` "" is the server default.
    func submit(_ text: String, attachments: [TaskAttachment], mode: TaskMode, effort: TaskEffort, model: String) async {
        sending = true
        defer { sending = false }
        do {
            if summary?.accepting == true {
                do {
                    if let current = summary?.mode.flatMap(TaskMode.init(rawValue:)), current != mode {
                        try await center.setMode(id: id, mode: mode)
                    }
                    if (summary?.model ?? "") != model {
                        try await center.setModel(id: id, model: model)
                    }
                    try await center.send(id: id, text: text, attachments: attachments)
                    await pollOnce()
                    return
                } catch SSHError.notRunning {
                    // The run finished meanwhile; wait for it to wrap up, then follow up.
                    for _ in 0 ..< 20 where summary?.isActive == true {
                        await pollOnce()
                        try? await Task.sleep(nanoseconds: 500_000_000)
                    }
                }
            }
            try await center.follow(id: id, prompt: text, mode: mode, effort: effort, model: model, attachments: attachments)
            await pollOnce()
        } catch {
            self.error = error.localizedDescription
        }
    }

    func interrupt() async {
        do {
            try await center.interrupt(id: id)
        } catch SSHError.notRunning {
            // Already finishing.
        } catch {
            self.error = error.localizedDescription
        }
        await pollOnce()
    }

    func stopTask() async {
        do {
            try await center.stop(id: id)
        } catch {
            self.error = error.localizedDescription
        }
        await pollOnce()
    }
}
