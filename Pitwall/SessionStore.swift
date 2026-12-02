import Foundation
import Observation

enum SessionStatus: Int, Comparable {
    case idle, running, waiting, failed

    static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
}

struct Session: Identifiable, Equatable {
    let id: String
    var project: String
    var folder: String?
    var transcriptPath: String?
    var startedAt: Date
    var lastEventAt: Date
    var activity: SessionStatus = .running
    var verifierFailed = false
    var verifierPassed = false
    var gate: String?
    var agents: [String] = []
    var defined: [String] = []
    var gateRuns: [String: GateRun] = [:]
    var action: ToolAction?
    var actionRunning = false
    /// Tool calls started and not finished, subagents' included; an Agent call itself isn't counted (its tools are).
    var toolsRunning = 0
    var todos: [Todo] = []
    var isEnded = false
    var pid: Int32?
    var tty: String?
    var terminalApp: String?
    /// Why it waits: the Notification's type (permission_prompt, idle_prompt, …), nil if not known.
    var waitingFor: String?
    /// When the prompt of the turn in progress was sent (UserPromptSubmit); nil once it stops.
    var turnStartedAt: Date?

    var status: SessionStatus { verifierFailed ? .failed : activity }
}

@Observable
final class SessionStore {
    static let timeout: TimeInterval = 30 * 60
    static let retention: TimeInterval = 24 * 3600
    static let agentTools: Set = ["Agent", "Task"]

    private(set) var sessions: [String: Session] = [:]
    @ObservationIgnored var verifierPattern: () -> String = { Verifier.pattern() }
    @ObservationIgnored var definedAgents: (String?) -> [String] = { GateRun.defined(in: $0) }
    @ObservationIgnored private var subagents = SubagentTracker()

    var activeSessions: [Session] {
        sessions.values.filter { !$0.isEnded }.sorted { $0.lastEventAt > $1.lastEventAt }
    }

    var aggregateStatus: SessionStatus {
        activeSessions.map(\.status).max() ?? .idle
    }

    var recentSessions: [Session] {
        sessions.values.sorted { $0.lastEventAt > $1.lastEventAt }
    }

    var recentFolders: [String] {
        var seen = Set<String>()
        return recentSessions.compactMap(\.folder).filter { seen.insert($0).inserted }
    }

    var headline: Session? {
        activeSessions.max { $0.status < $1.status }
    }

    /// Returns the event as applied: an untyped SubagentStop gets the agent it belongs to, when that is known.
    @discardableResult
    func apply(_ e: HookEvent) -> HookEvent {
        let e = subagents.resolve(e)
        var s = sessions[e.sessionId] ?? Session(id: e.sessionId, project: Self.projectName(e.cwd), folder: e.cwd,
                                                 startedAt: e.timestamp, lastEventAt: e.timestamp, defined: definedAgents(e.cwd))
        s.lastEventAt = max(s.lastEventAt, e.timestamp)
        s.transcriptPath = e.transcriptPath ?? s.transcriptPath
        s.isEnded = false

        switch e.hookEventName {
        case "SessionStart":
            s.activity = .running
            if let cwd = e.cwd {
                s.project = Self.projectName(cwd)
                if s.folder != cwd { s.defined = definedAgents(cwd) }
                s.folder = cwd
            }
        case "UserPromptSubmit":
            s.activity = .running
            s.turnStartedAt = e.timestamp
            s.toolsRunning = 0
        case "PostToolUse", "PostToolUseFailure", "PermissionDenied":
            s.activity = .running
            s.actionRunning = false
            if !SessionStore.agentTools.contains(e.toolName ?? "") { s.toolsRunning = max(0, s.toolsRunning - 1) }
        case "SubagentStop":
            s.activity = .running
            if let agent = e.subagentType, s.gateRuns[agent]?.end == nil {
                s.gateRuns[agent]?.end = e.timestamp
            }
        case "PreToolUse":
            s.activity = .running
            if let tool = e.toolName {
                s.action = ToolAction.describe(tool: tool, detail: e.toolDetail, subagent: e.subagentType, cwd: s.folder ?? e.cwd)
                s.actionRunning = true
                if !SessionStore.agentTools.contains(tool) { s.toolsRunning += 1 }
            }
            if let agent = GateRun.working(e) {
                if !s.agents.contains(agent) { s.agents.append(agent) }
                if s.gateRuns[agent].map({ $0.end != nil }) ?? true {
                    s.gateRuns[agent] = GateRun(start: e.timestamp)
                    s.verifierPassed = false
                }
                s.gate = agent
            }
            if let agent = GateRun.handingBack(e) { s.gateRuns[agent]?.end = e.timestamp }
        case "Notification" where e.notificationType != "auth_success":
            s.activity = .waiting
            s.waitingFor = e.notificationType
        case "Stop":
            s.activity = .idle
            s.actionRunning = false
            s.turnStartedAt = nil
            s.toolsRunning = 0
        case "SessionEnd":
            s.isEnded = true
        default:
            break
        }
        s.todos.apply(todos: e.todos, task: e.task)
        if let pid = e.pid {
            s.pid = pid
            s.tty = e.tty
            s.terminalApp = e.terminalApp ?? s.terminalApp
        }
        if e.hookEventName == "SubagentStop", e.subagentType == "verifier",
           let failed = Verifier.failed(message: e.lastMessage, verdict: e.verdict, pattern: verifierPattern()) {
            s.verifierFailed = failed
            s.verifierPassed = !failed
        }

        sessions[e.sessionId] = s
        return e
    }

    /// Denied from a Pitwall notification: Claude Code sends no event for the call after that.
    func toolDenied(_ id: String) {
        guard var s = sessions[id] else { return }
        s.actionRunning = false
        s.toolsRunning = max(0, s.toolsRunning - 1)
        sessions[id] = s
    }

    @discardableResult
    func expire(now: Date) -> [String] {
        var pruned: [String] = []
        for (id, s) in sessions {
            let quiet = now.timeIntervalSince(s.lastEventAt)
            if !s.isEnded, quiet > Self.timeout { sessions[id]?.isEnded = true }
            if quiet > Self.retention {
                sessions[id] = nil
                pruned.append(id)
            }
        }
        return pruned
    }

    static func projectName(_ cwd: String?) -> String {
        guard let cwd, !cwd.isEmpty else { return "unknown" }
        return URL(fileURLWithPath: cwd).lastPathComponent
    }
}
