import XCTest
@testable import Pitwall

final class DestructiveTests: XCTestCase {
    func testFlagsCommandsThatThrowWorkAway() {
        let cwd = "/Users/me/proj"
        for (command, expected) in [
            ("git reset --hard HEAD~1", "git reset --hard HEAD~1"),
            ("cd /x && git -C sub reset --hard", "git -C sub reset --hard"),
            ("git clean -fdx", "git clean -fdx"),
            ("git checkout -- src/a.ts", "git checkout -- src/a.ts"),
            ("git checkout .", "git checkout ."),
            ("git restore src", "git restore src"),
            ("git push -f origin main", "git push -f origin main"),
            ("git push --force", "git push --force"),
            ("git stash drop", "git stash drop"),
            ("git branch -D feature", "git branch -D feature"),
            ("rm -rf ~/Documents", "rm -rf ~/Documents"),
            ("sudo rm -rf /", "sudo rm -rf /"),
            ("rm -rf .git", "rm -rf .git"),
            ("rm -r ../other", "rm -r ../other"),
            ("rm -rf *", "rm -rf *"),
            ("rm -rf /Users/me/other", "rm -rf /Users/me/other"),
            ("rm -rf \"$HOME/x\"", "rm -rf \"$HOME/x\""),
            ("rm -rf /Users/me/proj/", "rm -rf /Users/me/proj/"),
            ("rm -rf /Users/me/proj/.", "rm -rf /Users/me/proj/."),
            ("rm -rf /Users/me/proj/*", "rm -rf /Users/me/proj/*"),
            ("git restore -W a.ts", "git restore -W a.ts"),
        ] {
            XCTAssertEqual(Destructive.reason(command, cwd: cwd), expected, command)
        }
    }

    func testLeavesEverydayCommandsAlone() {
        for command in ["git status", "git checkout -b feature", "git checkout main", "git restore --staged a.ts",
                        "git push --force-with-lease", "git push origin main", "git stash", "git branch -d done",
                        "git reset HEAD a.ts", "rm -rf node_modules build", "rm -rf /Users/me/proj/dist", "rm -f ../a.log",
                        "npm test", "echo 'git reset --hard'x", "git restore -S a.ts",
                        "git commit -m \"docs; git reset --hard is flagged now\"", "git commit -m 'a && rm -rf ~'",
                        "rm -rf /tmp/build", "rm -rf /private/tmp/claude-501/x/scratchpad", "rm -rf \"$TMPDIR/pitwall-snapshots\"",
                        "rm -rf /var/folders/2b/x/T/out"] {
            XCTAssertNil(Destructive.reason(command, cwd: "/Users/me/proj"), command)
        }
    }

    func testPermissionForADestructiveCommandIsDenyOnly() throws {
        let line = #"{"session_id":"s1","cwd":"/x/proj","tool_name":"Bash","tool_input":{"command":"git reset --hard"}}"#
        let r = try XCTUnwrap(PermissionRequest.parse(Data(line.utf8)))
        XCTAssertTrue(r.isComplete)
        XCTAssertEqual(r.destructive, "git reset --hard")
        XCTAssertEqual(Notifier.category(for: r), Notifier.denyOnlyCategory)
    }
}
