import XCTest
@testable import Pitwall

@MainActor
final class StallTests: XCTestCase {
    private let iso = ISO8601DateFormatter()

    private func setUp(_ events: [(String, Date, String)], transcript lines: String, modified: Date)
        throws -> (Monitor, URL, URL) {
        let dir = tempDir(), log = dir.appending(path: "events.jsonl"), transcript = dir.appending(path: "t.jsonl")
        try lines.write(to: transcript, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: transcript.path)
        let monitor = Monitor(dir: dir) { _ in }
        guard !events.isEmpty else { return (monitor, log, transcript) }
        let got = expectation(description: "read")
        monitor.onEvents = { got.fulfill() }
        append(events.map { name, at, extra in
            #"{"timestamp":"\#(iso.string(from: at))","session_id":"s1","cwd":"/x/p","transcript_path":"\#(transcript.path)","hook_event_name":"\#(name)"\#(extra)}"# + "\n"
        }.joined(), to: log)
        wait(for: [got], timeout: 2)
        return (monitor, log, transcript)
    }

    func testASilentRunningSessionAlertsOnce() throws {
        let start = Date()
        let (monitor, _, transcript) = try setUp([("UserPromptSubmit", start, ""), ("PostToolUse", start, #","tool_name":"Read""#)],
                                                  transcript: #"{"type":"assistant"}"# + "\n", modified: start + 120)
        var alerts: [String] = []
        monitor.onSessionAlert = { m, _ in alerts.append(m) }
        monitor.checkStalls(now: start + 9 * 60)
        monitor.checkStalls(now: start + 11 * 60) // the transcript changed 2 min in: 9 min quiet
        XCTAssertEqual(alerts, [])
        monitor.checkStalls(now: start + 13 * 60)
        monitor.checkStalls(now: start + 20 * 60)
        XCTAssertEqual(alerts, ["p may be stuck: no activity for 11 min"])

        // Esc writes the interrupt to the transcript and sends no Stop: not stuck.
        try (#"{"type":"user","message":{"content":[{"type":"text","text":"[Request interrupted by user]"}]}}"# + "\n")
            .write(to: transcript, atomically: true, encoding: .utf8)
        XCTAssertTrue(Monitor.wasInterrupted(Monitor.tail(transcript.path)))
        XCTAssertFalse(Monitor.wasInterrupted(#"{"type":"user","text":"[Request interrupted by user]"}"# + "\n" + #"{"type":"assistant"}"#))
    }

    func testNoAlertWhileAToolRunsOrWhenInterruptedOrOff() throws {
        let start = Date()
        let interrupted = #"{"type":"user","message":{"content":"[Request interrupted by user]"}}"# + "\n"
        // Two tools at once (parallel subagents): the short one finishing doesn't end the long build.
        let (monitor, log, _) = try setUp([("UserPromptSubmit", start, ""), ("PreToolUse", start, #","tool_name":"Agent""#),
                                           ("PreToolUse", start, #","tool_name":"Bash","tool_detail":"npm run build""#),
                                           ("PreToolUse", start, #","tool_name":"Read","tool_detail":"/x/p/a""#),
                                           ("PostToolUse", start, #","tool_name":"Read","tool_detail":"/x/p/a""#)],
                                          transcript: interrupted, modified: start)
        var alerts: [String] = []
        monitor.onSessionAlert = { m, _ in alerts.append(m) }
        monitor.checkStalls(now: start + 25 * 60) // a long build
        XCTAssertEqual(monitor.store.sessions["s1"]?.toolsRunning, 1)
        monitor.stallMinutes = { 0 }
        let got = expectation(description: "read")
        monitor.onEvents = { got.fulfill() }
        append(#"{"timestamp":"\#(iso.string(from: start))","session_id":"s1","cwd":"/x/p","hook_event_name":"PostToolUse","tool_name":"Bash"}"# + "\n", to: log)
        wait(for: [got], timeout: 2)
        monitor.checkStalls(now: start + 20 * 60) // off
        monitor.stallMinutes = { 10 }
        monitor.checkStalls(now: start + 20 * 60) // Esc
        XCTAssertEqual(alerts, [])
    }

    func testAFailedToolDoesNotKeepTheAlertOff() throws {
        let start = Date()
        let (monitor, _, _) = try setUp([("UserPromptSubmit", start, ""), ("PreToolUse", start, #","tool_name":"Bash","tool_detail":"grep x a""#),
                                         ("PostToolUseFailure", start, #","tool_name":"Bash","tool_detail":"grep x a""#)],
                                        transcript: "", modified: start)
        var alerts: [String] = []
        monitor.onSessionAlert = { m, _ in alerts.append(m) }
        monitor.checkStalls(now: start + 11 * 60)
        XCTAssertEqual(alerts, ["p may be stuck: no activity for 11 min"])
    }

    func testASubagentWritingIsActivity() throws {
        let start = Date()
        let (monitor, _, transcript) = try setUp([("UserPromptSubmit", start, "")], transcript: "", modified: start)
        let sub = transcript.deletingPathExtension().appending(path: "subagents")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        let agent = sub.appending(path: "agent-1.jsonl")
        try "{}".write(to: agent, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: start + 300], ofItemAtPath: agent.path)
        var alerts: [String] = []
        monitor.onSessionAlert = { m, _ in alerts.append(m) }
        monitor.checkStalls(now: start + 12 * 60)
        XCTAssertEqual(alerts, [])
        monitor.checkStalls(now: start + 16 * 60)
        XCTAssertEqual(alerts, ["p may be stuck: no activity for 11 min"])
    }

    func testADestructiveCommandThatRanAlerts() throws {
        let start = Date()
        let (monitor, log, _) = try setUp([], transcript: "", modified: start)
        var alerts: [(String, String)] = []
        let got = expectation(description: "alert")
        monitor.onSessionAlert = { alerts.append(($0, $1)); got.fulfill() }
        append(#"{"timestamp":"\#(iso.string(from: start))","session_id":"s1","cwd":"/x/p","hook_event_name":"PostToolUse","tool_name":"Bash","tool_detail":"git stash && git reset --hard origin/main"}"# + "\n", to: log)
        wait(for: [got], timeout: 2)
        XCTAssertEqual(alerts.first?.0, "p ran a destructive command: git reset --hard origin/main")
        XCTAssertEqual(alerts.first?.1, "s1")
        monitor.onSessionAlert = { alerts.append(($0, $1)) }

        // Asked first (Deny only, allowed in the terminal): no alert after it ran.
        let push = PermissionRequest(sessionId: "s1", toolName: "Bash", summary: "", isComplete: true, cwd: "/x/p",
                                     destructive: "git push --force", command: "git push --force")
        let post = #"{"timestamp":"\#(iso.string(from: start))","session_id":"s1","cwd":"/x/p","hook_event_name":"PostToolUse","tool_name":"Bash","tool_detail":"git push --force"}"# + "\n"
        let ingest = { (text: String) in
            let read = self.expectation(description: "read")
            monitor.onEvents = { read.fulfill() }
            append(text, to: log)
            self.wait(for: [read], timeout: 2)
        }
        monitor.askedPermission(push)
        ingest(post)
        XCTAssertEqual(alerts.count, 1)

        // Asked and denied: the same command run later without asking still alerts.
        monitor.askedPermission(push)
        monitor.permissionAnswered(push, .deny)
        ingest(post)
        XCTAssertEqual(alerts.count, 2)
    }
}
