import Foundation

struct GateRun: Equatable {
    var start: Date
    var end: Date?

    static let limitKey = "gateLimitMinutes", defaultLimitMinutes = 10.0

    static func working(_ e: HookEvent) -> String? {
        guard e.hookEventName == "PreToolUse", let agent = e.subagentType, !agent.isEmpty else { return nil }
        return agent
    }

    static func handingBack(_ e: HookEvent) -> String? { e.toolName == "SubagentHandback" ? working(e) : nil }

    static func isPipeline(_ agent: String) -> Bool { !builtIn.contains(agent) && !agent.contains(":") }

    static let builtIn: Set = ["general-purpose", "Explore", "Plan", "claude-code-guide", "statusline-setup",
                               "output-style-setup", "web-fetch"]

    static func defined(in folder: String?, home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [String] {
        let dirs = [folder.map { URL(filePath: $0).appending(path: ".claude/agents") }, home.appending(path: ".claude/agents")]
        let names = dirs.compactMap { $0 }.flatMap { dir in
            ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [])
                .filter { $0.hasSuffix(".md") }.map { String($0.dropLast(3)) }.sorted()
        }
        var seen = Set<String>()
        return names.filter { isPipeline($0) && seen.insert($0).inserted }
    }

    func duration(now: Date) -> TimeInterval { max(0, (end ?? now).timeIntervalSince(start)) }

    static func format(_ seconds: TimeInterval) -> String {
        let s = Int(seconds)
        switch s {
        case ..<60: return "\(s)s"
        case ..<3600: return "\(s / 60)m \(s % 60)s"
        default: return "\(s / 3600)h \(s % 3600 / 60)m"
        }
    }
}

/// Which subagent an untyped SubagentStop (agent_type "", sent for some foreground agents) belongs to. Their tool calls
/// are typed, so it's the one agent that handed back and hasn't stopped yet, else the only one still open. When two
/// could be finishing, the stop stays untyped rather than taking another agent's report as the verifier's.
struct SubagentTracker {
    private struct Run {
        var seen: Date
        var handedBack = false
    }

    private var runs: [String: [String: Run]] = [:]

    /// Feeds one event in log order; returns it with `subagentType` set when it is an untyped stop that can be resolved.
    mutating func resolve(_ e: HookEvent) -> HookEvent {
        var e = e
        // ponytail: an agent whose stop never came drops out after the session timeout, not sooner.
        var open = (runs[e.sessionId] ?? [:]).filter { e.timestamp.timeIntervalSince($0.value.seen) < SessionStore.timeout }
        if let agent = GateRun.working(e) {
            open[agent, default: Run(seen: e.timestamp)].seen = e.timestamp
            if GateRun.handingBack(e) != nil { open[agent]?.handedBack = true }
        } else if e.hookEventName == "SubagentStop" {
            if e.subagentType == nil {
                let finishing = open.filter(\.value.handedBack)
                let candidates = finishing.isEmpty ? open : finishing
                if candidates.count == 1 { e.subagentType = candidates.first?.key }
            }
            if let agent = e.subagentType { open[agent] = nil }
        } else if e.hookEventName == "SessionEnd" {
            open = [:]
        }
        runs[e.sessionId] = open.isEmpty ? nil : open
        return e
    }
}

enum Verifier {
    static let patternKey = "verifierFailPattern", defaultPattern = "VERDICT: FAIL"

    static func pattern(_ defaults: UserDefaults = .standard) -> String {
        let p = defaults.string(forKey: patternKey)?.trimmingCharacters(in: .whitespaces) ?? ""
        return p.isEmpty ? defaultPattern : p
    }

    static func isValid(_ pattern: String) -> Bool { (try? NSRegularExpression(pattern: pattern)) != nil }

    static func failed(message: String, pattern: String) -> Bool {
        let last = message.split(whereSeparator: \.isNewline).last { !$0.allSatisfy(\.isWhitespace) } ?? ""
        return last.range(of: pattern, options: isValid(pattern) ? [.regularExpression, .caseInsensitive] : .caseInsensitive) != nil
    }

    static func failed(message: String?, verdict: String?, pattern: String) -> Bool? {
        if let message { return failed(message: message, pattern: pattern) }
        return verdict.map { $0 == "fail" }
    }
}
