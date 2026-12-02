import XCTest
@testable import Pitwall

final class SessionStoreTests: XCTestCase {
    var store: SessionStore!

    override func setUp() {
        store = SessionStore()
        store.definedAgents = { _ in [] } // not the real ~/.claude/agents
    }

    private var s1: Session? { store.sessions["s1"] }

    func testStatusTransitions() {
        store.apply(event("SessionStart"))
        XCTAssertEqual(s1?.status, .running)
        XCTAssertEqual(s1?.project, "proj")
        store.apply(event("Notification"))
        XCTAssertEqual(s1?.status, .waiting)
        store.apply(event("PreToolUse", tool: "Bash"))
        XCTAssertEqual(s1?.status, .running)
        store.apply(event("Stop"))
        XCTAssertEqual(s1?.status, .idle)
        XCTAssertEqual(store.activeSessions.count, 1)
        store.apply(event("SessionEnd"))
        XCTAssertEqual(s1?.isEnded, true)
        XCTAssertTrue(store.activeSessions.isEmpty)
    }

    func testGateIsTheAgentAtWork() {
        store.apply(event("PreToolUse", tool: "Agent", agent: "architect"))
        XCTAssertEqual(s1?.gate, "architect")
        store.apply(event("PreToolUse", tool: "Bash")) // the main agent: no change
        store.apply(event("SubagentStop", agent: "angular-developer")) // not a PreToolUse
        XCTAssertEqual(s1?.gate, "architect")
        store.apply(event("PreToolUse", tool: "Bash", agent: "angular-developer")) // resumed via SendMessage
        store.apply(event("PreToolUse", tool: "Agent", agent: "qa-tester"))
        store.apply(event("PreToolUse", tool: "Agent", agent: "architect"))
        XCTAssertEqual(s1?.gate, "architect")
        XCTAssertEqual(s1?.agents, ["architect", "angular-developer", "qa-tester"])
    }

    func testDefinedAgentsFromProjectAndHome() throws {
        let project = tempDir(), home = tempDir()
        for (dir, names) in [(project, ["planner.md", "architect.md", "notes.txt", "general-purpose.md"]), (home, ["architect.md", "qa.md"])] {
            let agents = dir.appending(path: ".claude/agents")
            try FileManager.default.createDirectory(at: agents, withIntermediateDirectories: true)
            for n in names { try "x".write(to: agents.appending(path: n), atomically: true, encoding: .utf8) }
        }
        // Project first, each once; only .md files; built-in names aren't gates.
        XCTAssertEqual(GateRun.defined(in: project.path, home: home), ["architect", "planner", "qa"])
        XCTAssertEqual(GateRun.defined(in: nil, home: tempDir()), [])
    }

    /// The track shows the project's gates before any ran, gray; ran ones first, in order; built-ins left out.
    func testTrackListsGatesStillToRun() throws {
        store.definedAgents = { _ in ["architect", "developer", "planner", "verifier"] }
        store.apply(event("SessionStart"))
        XCTAssertEqual(PipelineTrack.agents(try XCTUnwrap(s1)), ["architect", "developer", "planner", "verifier"])
        store.apply(event("PreToolUse", tool: "Agent", agent: "planner"))
        store.apply(event("PreToolUse", tool: "Agent", agent: "general-purpose"))
        XCTAssertEqual(PipelineTrack.agents(try XCTUnwrap(s1)), ["planner", "architect", "developer", "verifier"])
        store.definedAgents = { _ in [] }
        store.apply(event("SessionStart", session: "s2"))
        store.apply(event("PreToolUse", session: "s2", tool: "Agent", agent: "Explore"))
        XCTAssertEqual(PipelineTrack.agents(try XCTUnwrap(store.sessions["s2"])), []) // no track for built-ins only
    }

    /// A lone gate that never ran is noise: hidden until it runs. Two or more show as a preview of the pipeline.
    func testLoneGateShowsOnlyOnceItRan() throws {
        store.definedAgents = { _ in ["verifier"] }
        store.apply(event("SessionStart"))
        XCTAssertFalse(PipelineTrack.visible(try XCTUnwrap(s1)))
        store.apply(event("PreToolUse", tool: "Agent", agent: "verifier"))
        XCTAssertTrue(PipelineTrack.visible(try XCTUnwrap(s1)))
        store.definedAgents = { _ in ["planner", "verifier"] }
        store.apply(event("SessionStart", session: "s2"))
        XCTAssertTrue(PipelineTrack.visible(try XCTUnwrap(store.sessions["s2"])))
    }

    /// A foreground verifier may end with an untyped SubagentStop (agent_type ""): it still counts as the verifier's.
    func testUntypedStopEndsTheAgentWaitingForIt() throws {
        let line = #"{"timestamp":"2026-10-30T08:00:00Z","session_id":"s1","hook_event_name":"SubagentStop","subagent_type":"","verdict":"fail","last_message":"VERDICT: FAIL"}"#
        let untyped = try XCTUnwrap(HookEvent.parse(Data(line.utf8)))
        XCTAssertNil(untyped.subagentType)
        store.apply(event("PreToolUse", tool: "Agent", agent: "verifier", at: untyped.timestamp))
        let applied = store.apply(untyped)
        XCTAssertEqual(applied.subagentType, "verifier")
        XCTAssertEqual(Monitor.alert(for: applied, project: "p"), "p: verifier failed")
        XCTAssertEqual(s1?.status, .failed)
        // Once its stop came, a later untyped stop isn't the verifier's again.
        XCTAssertNil(store.apply(untyped).subagentType)
    }

    /// Two agents at once: an untyped stop is the one that handed back; with both still working it is neither's.
    func testUntypedStopWithAgentsOverlapping() {
        let untyped = event("SubagentStop", at: t0 + 30)
        store.apply(event("PreToolUse", tool: "Bash", agent: "verifier", at: t0))
        store.apply(event("PreToolUse", tool: "Read", agent: "Explore", at: t0 + 10))
        XCTAssertNil(store.apply(untyped).subagentType)
        store.apply(event("PreToolUse", tool: "SubagentHandback", agent: "Explore", at: t0 + 20))
        XCTAssertEqual(store.apply(untyped).subagentType, "Explore")
        XCTAssertEqual(store.apply(untyped).subagentType, "verifier") // the only one left
        XCTAssertEqual(s1?.gateRuns["verifier"]?.end, t0 + 30)
    }

    /// The verifier's first call and its untyped stop in one read of the log: the alert still goes out.
    @MainActor
    func testUntypedVerifierStopInTheSameBatchAlerts() {
        let dir = tempDir(), log = dir.appending(path: "events.jsonl"), ts = ISO8601DateFormatter().string(from: Date())
        let got = expectation(description: "verifier alert")
        var alerts: [String] = []
        let monitor = Monitor(dir: dir) { _ in }
        monitor.onSessionAlert = { m, _ in alerts.append(m); if m.hasSuffix("verifier failed") { got.fulfill() } }
        append(#"{"timestamp":"\#(ts)","session_id":"s1","cwd":"/x/p","hook_event_name":"PreToolUse","tool_name":"Bash","subagent_type":"verifier"}"# + "\n"
               + #"{"timestamp":"\#(ts)","session_id":"s1","cwd":"/x/p","hook_event_name":"SubagentStop","subagent_type":null,"verdict":"fail","last_message":"VERDICT: FAIL"}"# + "\n",
               to: log)
        wait(for: [got], timeout: 2)
        XCTAssertEqual(alerts, ["p: verifier failed"])
        XCTAssertEqual(monitor.store.sessions["s1"]?.status, .failed)
    }

    func testFailedAndDeniedToolsEnd() {
        let store = SessionStore()
        store.apply(event("UserPromptSubmit"))
        store.apply(event("PreToolUse", tool: "Bash"))
        store.apply(event("PreToolUse", tool: "Read"))
        store.apply(event("PreToolUse", tool: "Edit"))
        XCTAssertEqual(store.sessions["s1"]?.toolsRunning, 3)
        store.apply(event("PostToolUseFailure", tool: "Bash")) // exit code 1
        store.apply(event("PermissionDenied", tool: "Read")) // auto mode
        XCTAssertEqual(store.sessions["s1"]?.toolsRunning, 1)
        store.toolDenied("s1") // Deny from a Pitwall notification: no event follows
        XCTAssertEqual(store.sessions["s1"]?.toolsRunning, 0)
        XCTAssertEqual(store.sessions["s1"]?.actionRunning, false)
        store.toolDenied("s1")
        XCTAssertEqual(store.sessions["s1"]?.toolsRunning, 0)
    }

    func testWaitingReasonAndTurnStart() {
        var note = event("Notification", at: t0 + 10)
        note.notificationType = "permission_prompt"
        store.apply(event("SessionStart"))
        store.apply(event("UserPromptSubmit", at: t0 + 2))
        XCTAssertEqual(s1?.turnStartedAt, t0 + 2)
        store.apply(event("PreToolUse", tool: "Bash", at: t0 + 5))
        store.apply(note)
        XCTAssertEqual(s1?.status, .waiting)
        XCTAssertEqual(s1?.waitingFor, "permission_prompt")
        store.apply(event("Stop", at: t0 + 30))
        XCTAssertNil(s1?.turnStartedAt)
        note.notificationType = "auth_success"
        store.apply(note)
        XCTAssertEqual(s1?.status, .idle) // a login, not a wait
        store.apply(event("PostToolUse", tool: "Bash", agent: "background", at: t0 + 40)) // after the turn: not a new one
        XCTAssertNil(s1?.turnStartedAt)
        store.apply(event("UserPromptSubmit", at: t0 + 60))
        XCTAssertEqual(s1?.status, .running) // working on the prompt before its first tool call
        store.apply(event("UserPromptSubmit", at: t0 + 600)) // the last turn was cut off with Esc: no Stop
        XCTAssertEqual(s1?.turnStartedAt, t0 + 600)
    }

    func testVerifierFailureIsStickyUntilPass() {
        store.apply(event("SubagentStop", agent: "verifier", verdict: "fail"))
        XCTAssertEqual(s1?.status, .failed)
        store.apply(event("Notification"))
        store.apply(event("PreToolUse", tool: "Bash"))
        XCTAssertEqual(s1?.status, .failed)
        store.apply(event("SubagentStop", agent: "verifier", verdict: "pass"))
        XCTAssertEqual(s1?.status, .running)
    }

    func testExpiryAfter30MinutesAndRevival() {
        store.apply(event("SessionStart"))
        store.expire(now: t0 + 29 * 60)
        XCTAssertEqual(s1?.isEnded, false)
        store.expire(now: t0 + 31 * 60)
        XCTAssertEqual(s1?.isEnded, true)
        store.apply(event("PreToolUse", tool: "Bash", at: t0 + 32 * 60))
        XCTAssertEqual(s1?.isEnded, false)
    }

    func testEndedSessionsAreDroppedAfterADay() {
        store.apply(event("SessionStart", session: "old"))
        store.apply(event("SessionEnd", session: "old", at: t0 + 60))
        store.apply(event("SessionStart", session: "new", at: t0 + 20 * 3600))
        XCTAssertEqual(store.expire(now: t0 + 23 * 3600), [])
        XCTAssertNotNil(store.sessions["old"]) // ended, but under a day ago: still offered for Resume
        XCTAssertEqual(store.expire(now: t0 + 25 * 3600), ["old"])
        XCTAssertEqual(Set(store.sessions.keys), ["new"])
    }

    func testAggregateStatusPriority() {
        XCTAssertEqual(store.aggregateStatus, .idle)
        store.apply(event("Stop", session: "a"))
        XCTAssertEqual(store.aggregateStatus, .idle)
        store.apply(event("SessionStart", session: "b"))
        XCTAssertEqual(store.aggregateStatus, .running)
        store.apply(event("Notification", session: "c"))
        XCTAssertEqual(store.aggregateStatus, .waiting)
        store.apply(event("SubagentStop", session: "d", agent: "verifier", verdict: "fail"))
        XCTAssertEqual(store.aggregateStatus, .failed)
        store.apply(event("SessionEnd", session: "d")) // ended sessions don't count
        XCTAssertEqual(store.aggregateStatus, .waiting)
    }

    func testProjectComesFromSessionStartNotLaterCd() {
        store.apply(event("PreToolUse", tool: "Bash", cwd: "/Users/me/proj/hooks"))
        store.apply(event("SessionStart", cwd: "/Users/me/proj"))
        store.apply(event("PreToolUse", tool: "Bash", cwd: "/Users/me/proj/sub"))
        XCTAssertEqual(s1?.project, "proj")
    }

    func testProjectName() {
        XCTAssertEqual(SessionStore.projectName("/Users/me/menu-bar"), "menu-bar")
        XCTAssertEqual(SessionStore.projectName("/Users/me/menu-bar/"), "menu-bar")
        XCTAssertEqual(SessionStore.projectName(nil), "unknown")
    }
}

extension SessionStoreTests {
    func testHeadlineIsWorstThenMostRecent() {
        XCTAssertNil(store.headline)
        store.apply(event("PreToolUse", session: "a", tool: "Agent", agent: "planner", at: t0))
        store.apply(event("PreToolUse", session: "b", tool: "Agent", agent: "developer", at: t0 + 1))
        XCTAssertEqual(store.headline?.id, "b")
        store.apply(event("Notification", session: "a", at: t0 + 2))
        store.apply(event("PreToolUse", session: "b", tool: "Bash", at: t0 + 3))
        XCTAssertEqual(store.headline?.id, "a")
        XCTAssertEqual(MarkState(session: store.headline).gate, "planner")
        XCTAssertEqual(MarkState(session: store.headline).mode, .waiting)
    }
}

extension SessionStoreTests {
    func testToolStartAndPassedTracking() {
        store.apply(event("SessionStart", at: t0))
        store.apply(event("PreToolUse", tool: "Bash", at: t0 + 5))
        XCTAssertEqual(s1?.action?.text, "Running a command")
        XCTAssertEqual(s1?.actionRunning, true)
        XCTAssertEqual(s1?.startedAt, t0)
        store.apply(event("PostToolUse", tool: "Bash", at: t0 + 6))
        XCTAssertEqual(s1?.action?.text, "Running a command") // kept after PostToolUse,
        XCTAssertEqual(s1?.actionRunning, false)                // but shown as finished
        store.apply(event("PreToolUse", tool: "Agent", agent: "verifier"))
        XCTAssertEqual(s1?.action?.text, "Delegating to verifier")
        store.apply(event("SubagentStop", agent: "verifier", verdict: "pass"))
        XCTAssertEqual(s1?.verifierPassed, true)
        XCTAssertEqual(MarkState(session: s1).mode, .passed)
        store.apply(event("PreToolUse", tool: "Agent", agent: "architect"))
        XCTAssertEqual(s1?.verifierPassed, false)
        XCTAssertEqual(MarkState(session: s1).mode, .running)
    }
}
