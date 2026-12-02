import CryptoKit
import Foundation

/// The hooks in ~/.claude-monitor against the ones this build was made with. install.sh copies them as they are, so
/// any other content is a hook from another version (or edited), which may miss fixes and fields the app relies on.
enum HookCheck {
    /// SHA-256 of hooks/*.sh. HookCheckTests fails with the new value when a hook changes.
    static let digests = [
        "monitor-hook.sh": "dc0714c6d3688d6d607e8195333cfd7a7446ae9ce4fc2598559e64716c495619",
        "permission-hook.sh": "e8d5e17c47814289b4691229fc13771f3b9c9a103027a2b72ac96f0df1122d0c",
    ]
    static let installCommand =
        "curl -fsSL https://github.com/dmytrodemchenko/pitwall/releases/latest/download/install.sh | sh"

    /// A hook that isn't installed doesn't count: some people only want the monitor, not Allow from notifications.
    static func outdated(dir: URL = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".claude-monitor")) -> Bool {
        digests.contains { name, digest in
            (try? Data(contentsOf: dir.appending(path: name))).map { sha256($0) != digest } ?? false
        }
    }

    static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
