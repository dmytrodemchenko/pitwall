import XCTest
@testable import Pitwall

final class HookCheckTests: XCTestCase {
    private let hooks = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "hooks")

    func testDigestsMatchTheHooksInTheRepo() throws {
        for (name, digest) in HookCheck.digests {
            let actual = HookCheck.sha256(try Data(contentsOf: hooks.appending(path: name)))
            XCTAssertEqual(actual, digest, "hooks/\(name) changed: set its digest in HookCheck.digests to \(actual)")
        }
    }

    func testOutdatedOnlyWhenAnInstalledHookDiffers() throws {
        let dir = tempDir()
        XCTAssertFalse(HookCheck.outdated(dir: dir)) // none installed
        for name in HookCheck.digests.keys {
            try FileManager.default.copyItem(at: hooks.appending(path: name), to: dir.appending(path: name))
        }
        XCTAssertFalse(HookCheck.outdated(dir: dir))
        append("# older\n", to: dir.appending(path: "monitor-hook.sh"))
        XCTAssertTrue(HookCheck.outdated(dir: dir))
    }
}
