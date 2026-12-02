import Foundation

/// Shell commands that throw away work: uncommitted changes, stashes, branches, remote history, or files outside the project.
enum Destructive {
    /// The part of the command that does it ("git reset --hard"), or nil.
    /// ponytail: splits on whitespace and strips quotes, no real shell parsing; `bash -c "…"` and scripts that delete aren't seen.
    static func reason(_ command: String, cwd: String?) -> String? {
        for segment in segments(command) {
            var words = segment.split(whereSeparator: \.isWhitespace)
                .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "\"'")) }
            while let first = words.first, first == "sudo" || first.contains("=") { words.removeFirst() }
            guard let tool = words.first else { continue }
            let args = Array(words.dropFirst())
            if (tool == "git" && destructiveGit(args)) || (tool == "rm" && destructiveRm(args, cwd: cwd)) {
                return String(segment.trimmingCharacters(in: .whitespaces).prefix(80))
            }
        }
        return nil
    }

    /// Splits on ; | & and newlines outside quotes: a commit message that mentions a command isn't one.
    private static func segments(_ command: String) -> [String] {
        var result = [""], quote: Character?
        for c in command {
            if let q = quote {
                if c == q { quote = nil }
            } else if c == "\"" || c == "'" {
                quote = c
            } else if ";|&\n".contains(c) {
                result.append("")
                continue
            }
            result[result.count - 1].append(c)
        }
        return result
    }

    private static func destructiveGit(_ words: [String]) -> Bool {
        var rest = words[...]
        while let w = rest.first, w.hasPrefix("-") { // git -C dir, git -c key=value
            rest = rest.dropFirst(w == "-C" || w == "-c" ? 2 : 1)
        }
        guard let sub = rest.first else { return false }
        let args = Array(rest.dropFirst())
        let short = { (flag: Character) in args.contains { $0.hasPrefix("-") && !$0.hasPrefix("--") && $0.contains(flag) } }
        switch sub {
        case "reset": return args.contains("--hard")
        case "clean": return args.contains("--force") || short("f")
        case "checkout": return args.contains("--") || args.contains(".")
        case "restore": return !(args.contains("--staged") || short("S")) || args.contains("--worktree") || short("W")
        case "push": return args.contains("--force") || short("f")
        case "stash": return args.first == "drop" || args.first == "clear"
        case "branch": return short("D")
        default: return false
        }
    }

    static let temporary = ["/tmp/", "/private/tmp/", "/var/folders/", "/private/var/folders/", "$TMPDIR", "${TMPDIR"]

    /// rm -r of the home folder, the project itself, .git, or anything outside the project except temporary folders.
    static let home = FileManager.default.homeDirectoryForCurrentUser.path

    private static func destructiveRm(_ args: [String], cwd: String?) -> Bool {
        let flags = args.filter { $0.hasPrefix("-") }, targets = args.filter { !$0.hasPrefix("-") }
        guard flags.contains(where: { $0 == "--recursive" || (!$0.hasPrefix("--") && ($0.contains("r") || $0.contains("R"))) })
        else { return false }
        return targets.contains { t in
            if (t as NSString).lastPathComponent == ".git" { return true }
            if temporary.contains(where: t.hasPrefix) { return false }
            var path = t
            for prefix in ["${HOME}", "$HOME", "~"] where path == prefix || path.hasPrefix(prefix + "/") {
                path = home + path.dropFirst(prefix.count)
                break
            }
            if path.hasPrefix("~") { return true } // ~user
            if path.hasPrefix("$") { return false } // a variable: can't tell (`rm -rf "$out"`)
            guard let cwd, cwd.count > 1 else {
                return path.hasPrefix("/") || path.split(separator: "/").contains("..") || [".", "*", "./*"].contains(path)
            }
            if !path.hasPrefix("/") { path = cwd + "/" + path }
            path = (path as NSString).standardizingPath // resolves .., drops a trailing / and /.
            if (path as NSString).lastPathComponent == "*" { path = (path as NSString).deletingLastPathComponent }
            let project = (cwd as NSString).standardizingPath
            return path == project || !(path + "/").hasPrefix(project + "/")
        }
    }
}
