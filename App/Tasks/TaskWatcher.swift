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

    private let center: TaskCenter
    private var offset = 0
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
                let active = self.summary?.isActive ?? true
                // Fast while something happens, slow when idle.
                let delay: UInt64 = more ? 0 : (active ? 1_500_000_000 : 6_000_000_000)
                try? await Task.sleep(nanoseconds: delay)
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
        do {
            let result = try await center.poll(id: id, offset: from)
            // Another poll (from answer, follow or stop) finished first and already
            // took these events; ingesting them again would duplicate rows.
            guard offset == from else { return true }
            if !result.events.isEmpty { transcript.ingest(result.events) }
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

    func answer(_ request: ApprovalRequest, allow: Bool, message: String? = nil) async {
        approvals.removeAll { $0.id == request.id }
        do {
            try await center.answer(id: id, request: request.id, allow: allow, message: message)
        } catch {
            self.error = error.localizedDescription
        }
        await pollOnce()
    }

    func follow(_ prompt: String, mode: TaskMode) async {
        do {
            try await center.follow(id: id, prompt: prompt, mode: mode)
            await pollOnce()
        } catch {
            self.error = error.localizedDescription
        }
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
