import Foundation

@MainActor
final class Monitor {
    let store = SessionStore()
    let usage = UsageStore()
    let git = GitStatusStore()
    static let fileChangingTools: Set<String> = ["Edit", "Write", "MultiEdit", "NotebookEdit", "Bash", "PowerShell"]
    let prices: PriceTable
    let contextWindows: ContextWindows
    var contextThresholds: () -> (warn: Double, alert: Double) = { ContextLevel.thresholds() }
    private var contextAlerted = Set<String>()
    private let reader: EventLogReader
    private let notify: (String) -> Void
    var isAwaitingPermission: (String) -> Bool = { _ in false }
    var onTranscript: (String) -> Void = { _ in }
    var onEvents: () -> Void = {}
    var onLoop: (Loop, String) -> Void = { _, _ in }
    /// An alert about one session (message, session id): clicking it brings that session's terminal forward.
    var onSessionAlert: (String, String) -> Void = { _, _ in }
    var isFrontmost: (String?) -> Bool = { _ in false }
    static let finishedKey = "finishedAlertMinutes", defaultFinishedMinutes = 2.0
    var finishedMinutes: () -> Double = { UserDefaults.standard.object(forKey: Monitor.finishedKey) as? Double ?? Monitor.defaultFinishedMinutes }
    private var finished = Set<String>()
    private var loops = LoopDetector()
    private var collisions = CollisionDetector()
    private var cacheWarned: [String: Date] = [:]
    var cacheMinCost: () -> Double = { CacheExpiry.minCost() }
    var isEstimate: () -> Bool = { BudgetSettings.mode() == .subscription }
    private var watcher: EventLogWatcher?
    private var expiryTimer: Timer?

    init(dir: URL = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".claude-monitor"),
         notify: @escaping (String) -> Void) {
        let logURL = dir.appending(path: "events.jsonl")
        EventLogRotation.rotate(logURL)
        reader = EventLogReader(url: logURL)
        prices = PriceTable.load(userFile: dir.appending(path: "prices.json"),
                                 defaultFile: Bundle.main.url(forResource: "prices", withExtension: "json"))
        contextWindows = ConfigFile.load(userFile: dir.appending(path: "context.json"),
                                         defaultFile: Bundle.main.url(forResource: "context", withExtension: "json"),
                                         decode: ContextWindows.decode) ?? .standard
        self.notify = notify
        ingest(live: false)
        watcher = EventLogWatcher(url: logURL, queue: .main) { [weak self] in
            MainActor.assumeIsolated { self?.ingest(live: true) }
        }
        expiryTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.expire() }
        }
    }

    private func ingest(live: Bool) {
        var touched = Set<String>()
        var turns: [String: (start: Date, end: Date)] = [:]
        let events = reader.readNew()
        if live, !events.isEmpty { onEvents() }
        for e in events {
            // Decided here, not after the transcript is read: an idle reminder in the same batch must already see it.
            if live, e.hookEventName == "Stop", let s = store.sessions[e.sessionId], let start = s.turnStartedAt,
               case let minutes = finishedMinutes(), minutes > 0, e.timestamp.timeIntervalSince(start) >= minutes * 60,
               !isFrontmost(s.terminalApp) {
                turns[e.sessionId] = (start, e.timestamp)
                finished.insert(e.sessionId)
            }
            if e.hookEventName == "UserPromptSubmit" { finished.remove(e.sessionId) }
            let e = store.apply(e)
            touched.insert(e.sessionId)
            let verifierFailed = e.hookEventName == "SubagentStop" && e.subagentType == "verifier"
                ? Verifier.failed(message: e.lastMessage, verdict: e.verdict, pattern: store.verifierPattern()) : nil
            if let loop = loops.observe(e, verifierFailed: verifierFailed), live {
                let cost = prices.cost(of: usage.entries(for: e.sessionId).filter { $0.timestamp >= loop.since })
                onLoop(loop, loop.message(project: store.sessions[e.sessionId]?.project ?? "Claude", cost: cost, now: e.timestamp))
            }
            if let c = collisions.observe(e), live {
                let project = { (id: String) in self.store.sessions[id]?.project ?? "Claude" }
                notify(CollisionDetector.message(file: c.file, projects: (project(e.sessionId), project(c.other))))
            }
            if live, e.hookEventName == "PostToolUse", Self.fileChangingTools.contains(e.toolName ?? ""),
               let folder = store.sessions[e.sessionId]?.folder {
                git.refresh(folder)
            }
            if live, !(e.hookEventName == "Notification" && isAwaitingPermission(e.sessionId)),
               !(e.notificationType == "idle_prompt" && finished.contains(e.sessionId)),
               let message = Self.alert(for: e, project: store.sessions[e.sessionId]?.project ?? "Claude",
                                        action: store.sessions[e.sessionId]?.action?.text) {
                onSessionAlert(message, e.sessionId)
            }
        }
        let startOfToday = Calendar.current.startOfDay(for: Date())
        for id in touched {
            if let s = store.sessions[id], s.lastEventAt >= startOfToday, let path = s.transcriptPath {
                let turn = turns[id]
                usage.refresh(session: id, transcriptPath: path) { [weak self] in
                    self?.checkContext(id, project: s.project, live: live)
                    if let turn { self?.finish(id, turn: turn) }
                }
                if live { onTranscript(path) }
                if !s.isEnded, let folder = s.folder, !git.hasChecked(folder) { git.refresh(folder) }
            }
        }
        expire()
    }

    private func expire() {
        for id in store.expire(now: Date()) {
            usage.forget(id)
            contextAlerted.remove(id)
            loops.forget(id)
            collisions.forget(id)
            cacheWarned[id] = nil
            finished.remove(id)
        }
        checkCaches(now: Date())
    }

    func checkCaches(now: Date) {
        let min = cacheMinCost()
        guard min > 0 else { return }
        for s in store.activeSessions where s.activity != .running {
            guard let context = usage.contexts[s.id], cacheWarned[s.id] != context.at else { continue }
            let ttl = CacheExpiry.ttl(usage.entries(for: s.id))
            let left = context.at.addingTimeInterval(ttl).timeIntervalSince(now)
            guard left > 0, left <= CacheExpiry.lead,
                  let extra = CacheExpiry.extraCost(context, ttl: ttl, prices: prices), extra >= min else { continue }
            cacheWarned[s.id] = context.at
            notify(CacheExpiry.message(project: s.project, left: left, extra: extra, estimate: isEstimate()))
        }
    }

    /// "storefront finished: 14 min, $1.80, 3/3 tasks". Sent after the transcript is read, so the cost includes the
    /// last reply; the turn starts at the prompt, so it includes the first.
    private func finish(_ id: String, turn: (start: Date, end: Date)) {
        guard let s = store.sessions[id] else { return }
        let cost = prices.cost(of: usage.entries(for: id).filter { $0.timestamp >= turn.start })
        onSessionAlert(Self.finishedMessage(project: s.project, seconds: turn.end.timeIntervalSince(turn.start),
                                            cost: cost, estimate: isEstimate(), todos: s.todos), id)
    }

    nonisolated static func finishedMessage(project: String, seconds: TimeInterval, cost: Double?, estimate: Bool,
                                            todos: [Todo]) -> String {
        let spent = cost.flatMap { $0 >= 0.01 ? String(format: "%@$%.2f", estimate ? "≈ " : "", $0) : nil }
        let tasks = todos.isEmpty ? nil : "\(todos.filter { $0.status == "completed" }.count)/\(todos.count) tasks"
        return "\(project) finished: " + (["\(max(1, Int(seconds / 60))) min", spent, tasks].compactMap { $0 }.joined(separator: ", "))
    }

    private func checkContext(_ id: String, project: String, live: Bool) {
        guard !contextAlerted.contains(id), let context = usage.contexts[id] else { return }
        let percent = context.percent(of: contextWindows.window(for: context.model))
        guard percent > contextThresholds().alert else { return }
        contextAlerted.insert(id)
        if live { notify("\(project): context \(Int(percent))% full") }
    }

    nonisolated static func alert(for e: HookEvent, project: String, action: String? = nil) -> String? {
        if e.hookEventName == "Notification" {
            switch e.notificationType {
            case "auth_success": return nil
            case "permission_prompt": return "\(project) needs your permission" + (action.map { ": \($0)" } ?? "")
            case "idle_prompt": return "\(project) is waiting for your reply"
            case "elicitation_dialog": return "\(project) has a question for you"
            default: return "\(project) needs your input"
            }
        }
        if e.hookEventName == "SubagentStop", e.subagentType == "verifier",
           Verifier.failed(message: e.lastMessage, verdict: e.verdict, pattern: Verifier.pattern()) == true {
            return "\(project): verifier failed"
        }
        return nil
    }
}
