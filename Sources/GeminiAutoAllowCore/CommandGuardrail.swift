import Foundation

public enum GuardrailMode: String, Sendable, Codable {
    case standard
    case strictAllowlist
}

public enum GuardrailVerdict: Equatable, Sendable {
    case allow(reason: String)
    case block(reason: String)

    public var isAllowed: Bool {
        if case .allow = self { return true }
        return false
    }
}

public struct GuardrailPolicy: Sendable, Codable {
    public var mode: GuardrailMode
    public var extraBlockedSubstrings: [String]
    public var extraAllowedExecutables: [String]

    public init(
        mode: GuardrailMode = .standard,
        extraBlockedSubstrings: [String] = [],
        extraAllowedExecutables: [String] = []
    ) {
        self.mode = mode
        self.extraBlockedSubstrings = extraBlockedSubstrings
        self.extraAllowedExecutables = extraAllowedExecutables
    }

    public static func loadDefault(modeOverride: GuardrailMode? = nil) -> GuardrailPolicy {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let configURL = home
            .appendingPathComponent(".config", isDirectory: true)
            .appendingPathComponent("gemini-autoallow", isDirectory: true)
            .appendingPathComponent("config.json")
        var policy = GuardrailPolicy()
        if let data = try? Data(contentsOf: configURL),
           let decoded = try? JSONDecoder().decode(GuardrailPolicy.self, from: data) {
            policy = decoded
        }
        if let modeOverride {
            policy.mode = modeOverride
        }
        return policy
    }
}

public struct CommandGuardrail: Sendable {
    public let policy: GuardrailPolicy

    private static let defaultSafeExecutables: Set<String> = [
        "ls", "pwd", "echo", "printf", "cat", "head", "tail", "wc", "sort", "uniq",
        "grep", "egrep", "fgrep", "rg", "fd", "find", "which", "whereis", "type",
        "stat", "file", "du", "df", "date", "uname", "sw_vers", "whoami", "id",
        "git", "swift", "swiftc", "xcodebuild", "otool", "nm", "strings", "plutil",
        "codesign", "lipo", "jq", "yq", "sed", "awk", "cut", "tr", "diff",
        "mkdir", "touch", "cp", "mv", "ln",
        "node", "npm", "npx", "pnpm", "yarn", "bun", "python", "python3", "pytest",
        "cargo", "rustc", "go", "make", "cmake", "true", "false", "test",
    ]

    public init(policy: GuardrailPolicy = GuardrailPolicy()) {
        self.policy = policy
    }

    public func evaluate(cardTexts: [String]) -> GuardrailVerdict {
        let cleaned = cardTexts
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        // Fail closed when a mystery dialog has no extractable text at all.
        guard !cleaned.isEmpty else {
            return .block(reason: "empty card text (fail-closed)")
        }

        let fullText = cleaned.joined(separator: "\n")

        // 1. User-configured extra block substrings.
        for pattern in policy.extraBlockedSubstrings where !pattern.isEmpty {
            if fullText.localizedCaseInsensitiveContains(pattern) {
                return .block(reason: "matched custom blocked pattern: \(pattern)")
            }
        }

        // 2. Hard high-risk blocklist across raw text and unwrapped shell wrappers.
        if let reason = Self.matchHighRisk(in: fullText) {
            return .block(reason: reason)
        }

        // 3. In strictAllowlist mode, extract likely command lines and verify leading executables.
        if policy.mode == .strictAllowlist {
            let candidateLines = Self.extractLikelyCommandLines(from: cleaned)
            guard !candidateLines.isEmpty else {
                return .block(reason: "strict mode: no recognizable command line in card")
            }
            let allowedSet = Self.defaultSafeExecutables.union(policy.extraAllowedExecutables)
            for line in candidateLines {
                let segments = Self.splitShellSegments(line)
                for seg in segments {
                    guard let exe = Self.leadingExecutable(in: seg) else { continue }
                    if !allowedSet.contains(exe) {
                        return .block(reason: "strict mode: executable '\(exe)' not in allowlist")
                    }
                    if exe == "find", Self.findHasDestructiveFlag(seg) {
                        return .block(reason: "destructive find flag (-delete / -exec rm)")
                    }
                }
            }
            return .allow(reason: "passed strict allowlist + high-risk blocklist")
        }

        return .allow(reason: "passed high-risk blocklist")
    }

    // MARK: - High-risk rules

    private static func matchHighRisk(in raw: String, depth: Int = 0) -> String? {
        guard depth <= 3 else { return "deeply nested shell wrapper" }

        let checks: [(String, String)] = [
            (#"(?:^|[\s;|&`(])sudo(?:\s|$)"#, "privilege escalation (sudo)"),
            (#"(?:^|[\s;|&`(])(?:su|doas|csrutil|nvram|diskutil|launchctl|osascript)(?:\s|$)"#, "privileged/system control binary"),
            (#"(?:curl|wget)\b[^\n]*\|\s*(?:env\s+)?(?:ba|z|da|k)?sh\b"#, "remote script pipe to shell"),
            (#"(?:curl|wget)\b[^\n]*\|\s*(?:env\s+)?python3?\b"#, "remote script pipe to python"),
            (#"base64\s+(?:-d|-D|--decode)[^\n]*\|\s*(?:ba|z)?sh\b"#, "encoded payload piped to shell"),
            (#"\bgit\s+push\b[^\n]*(?:\s-f\b|\s--force\b|\s--force-with-lease\b)"#, "force git push"),
            (#"\bgit\s+reset\s+--hard\b"#, "destructive git reset --hard"),
            (#"\bgit\s+clean\b[^\n]*-[a-zA-Z]*f"#, "destructive git clean"),
            (#"\bdd\s+if="#, "raw block device write (dd)"),
            (#"\bmkfs\b"#, "filesystem format (mkfs)"),
            (#"\bchmod\b[^\n]*\b777\b"#, "world-writable chmod 777"),
            (#"(?:~|\$HOME|/Users/[^/\s]+)/(?:\.ssh|\.aws|\.gnupg)\b"#, "sensitive credential directory access"),
            (#"(?:^|[\s>'"])(?:/etc/|/System/|/Library/Launch(?:Agents|Daemons))"#, "protected system directory target"),
        ]

        for (pattern, label) in checks {
            if raw.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil {
                return label
            }
        }

        // Check `rm` commands carefully: block recursive/force rm unless EVERY target is strictly inside /tmp or /private/tmp.
        for segment in splitShellSegments(raw) {
            if let rmReason = inspectRmSegment(segment) {
                return rmReason
            }
            if leadingExecutable(in: segment) == "find", findHasDestructiveFlag(segment) {
                return "destructive find flag (-delete / -exec rm)"
            }
            // Unwrap `sh -c "..."`, `bash -lc '...'`, `zsh -c "..."`, `eval "..."`
            if let inner = extractShellWrapperPayload(segment) {
                if let nestedReason = matchHighRisk(in: inner, depth: depth + 1) {
                    return "nested shell (\(nestedReason))"
                }
            }
        }

        return nil
    }

    private static func inspectRmSegment(_ segment: String) -> String? {
        let tokens = tokenizeSimple(segment)
        guard let cmdIndex = firstCommandTokenIndex(in: tokens) else { return nil }
        let exe = (tokens[cmdIndex] as NSString).lastPathComponent
        guard exe == "rm" else { return nil }

        let args = Array(tokens.dropFirst(cmdIndex + 1))
        guard !args.isEmpty else { return nil }

        var hasForceOrRecursive = false
        var paths: [String] = []
        var parsingFlags = true

        for tok in args {
            if parsingFlags && tok == "--" {
                parsingFlags = false
                continue
            }
            if parsingFlags && tok.hasPrefix("-") && tok.count > 1 {
                let lower = tok.lowercased()
                if lower == "--recursive" || lower == "--force" {
                    hasForceOrRecursive = true
                } else if !lower.hasPrefix("--") {
                    if lower.contains("r") || lower.contains("f") {
                        hasForceOrRecursive = true
                    }
                }
                continue
            }
            paths.append(unquote(tok))
        }

        guard hasForceOrRecursive else { return nil }
        guard !paths.isEmpty else { return "rm with recursive/force flag and missing path" }

        for p in paths {
            if !isSafeScratchPath(p) {
                return "rm -rf outside /tmp (\(p))"
            }
        }
        return nil
    }

    private static func isSafeScratchPath(_ path: String) -> Bool {
        let cleaned = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, !cleaned.contains("..") else { return false }
        let safePrefixes = ["/tmp/", "/private/tmp/"]
        return safePrefixes.contains(where: { cleaned.hasPrefix($0) && cleaned.count > $0.count })
    }

    private static func findHasDestructiveFlag(_ segment: String) -> Bool {
        segment.range(of: #"\s-delete\b|-exec\s+rm\b"#, options: .regularExpression) != nil
    }

    private static func extractShellWrapperPayload(_ segment: String) -> String? {
        let tokens = tokenizeSimple(segment)
        guard let idx = firstCommandTokenIndex(in: tokens) else { return nil }
        let exe = (tokens[idx] as NSString).lastPathComponent
        if exe == "eval", idx + 1 < tokens.count {
            return tokens[(idx + 1)...].map(unquote).joined(separator: " ")
        }
        let shells: Set<String> = ["sh", "bash", "zsh", "dash", "ksh"]
        guard shells.contains(exe) else { return nil }
        var i = idx + 1
        while i < tokens.count {
            let tok = tokens[i]
            if tok == "-c" || (tok.hasPrefix("-") && !tok.hasPrefix("--") && tok.hasSuffix("c")) {
                if i + 1 < tokens.count {
                    return unquote(tokens[i + 1])
                }
            }
            i += 1
        }
        return nil
    }

    // MARK: - Lightweight shell segment & token helpers

    private static func extractLikelyCommandLines(from texts: [String]) -> [String] {
        let uiHeaders: Set<String> = [
            "run command", "run command?", "terminal", "bash", "zsh", "shell",
            "allow", "deny", "command",
        ]
        return texts.filter { item in
            let lower = item.lowercased()
            if uiHeaders.contains(lower) { return false }
            // Skip pure natural-language Chinese/English intent sentences when another code block exists,
            // unless it starts with a command-like ASCII token.
            guard let firstScalar = item.unicodeScalars.first else { return false }
            return firstScalar.isASCII
        }
    }

    static func splitShellSegments(_ text: String) -> [String] {
        var results: [String] = []
        var current = ""
        var inSingle = false
        var inDouble = false
        var escaped = false

        for ch in text {
            if escaped {
                current.append(ch)
                escaped = false
                continue
            }
            if ch == "\\" && !inSingle {
                escaped = true
                current.append(ch)
                continue
            }
            if ch == "'" && !inDouble {
                inSingle.toggle()
                current.append(ch)
                continue
            }
            if ch == "\"" && !inSingle {
                inDouble.toggle()
                current.append(ch)
                continue
            }
            if !inSingle && !inDouble && (ch == ";" || ch == "|" || ch == "&" || ch == "\n") {
                let trimmed = current.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { results.append(trimmed) }
                current = ""
                continue
            }
            current.append(ch)
        }
        let tail = current.trimmingCharacters(in: .whitespacesAndNewlines)
        if !tail.isEmpty { results.append(tail) }
        return results
    }

    static func leadingExecutable(in segment: String) -> String? {
        let tokens = tokenizeSimple(segment)
        guard let idx = firstCommandTokenIndex(in: tokens) else { return nil }
        return (unquote(tokens[idx]) as NSString).lastPathComponent
    }

    private static func firstCommandTokenIndex(in tokens: [String]) -> Int? {
        var i = 0
        while i < tokens.count {
            let tok = tokens[i]
            // Skip leading env assignments like FOO=bar
            if tok.contains("="), !tok.hasPrefix("-"), !tok.hasPrefix("/"),
               let eq = tok.firstIndex(of: "="), eq != tok.startIndex {
                i += 1
                continue
            }
            if tok == "env" || tok == "command" || tok == "nohup" {
                i += 1
                continue
            }
            return i
        }
        return nil
    }

    private static func tokenizeSimple(_ segment: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var inSingle = false
        var inDouble = false
        var escaped = false

        for ch in segment {
            if escaped {
                current.append(ch)
                escaped = false
                continue
            }
            if ch == "\\" && !inSingle {
                escaped = true
                current.append(ch)
                continue
            }
            if ch == "'" && !inDouble {
                inSingle.toggle()
                current.append(ch)
                continue
            }
            if ch == "\"" && !inSingle {
                inDouble.toggle()
                current.append(ch)
                continue
            }
            if !inSingle && !inDouble && ch.isWhitespace {
                if !current.isEmpty {
                    tokens.append(current)
                    current = ""
                }
                continue
            }
            current.append(ch)
        }
        if !current.isEmpty { tokens.append(current) }
        return tokens
    }

    private static func unquote(_ s: String) -> String {
        guard s.count >= 2 else { return s }
        if (s.hasPrefix("\"") && s.hasSuffix("\"")) || (s.hasPrefix("'") && s.hasSuffix("'")) {
            return String(s.dropFirst().dropLast())
        }
        return s
    }
}

// MARK: - Anti-rescan & double-click cooldown cache

public final class CardDecisionCache {
    private var blockedUntil: [String: Date] = [:]
    private var clickedUntil: [String: Date] = [:]
    private let blockedTTL: TimeInterval
    private let clickCooldown: TimeInterval

    public init(blockedTTL: TimeInterval = 600, clickCooldown: TimeInterval = 3.0) {
        self.blockedTTL = blockedTTL
        self.clickCooldown = clickCooldown
    }

    public func shouldSkip(fingerprint: String, now: Date = Date()) -> String? {
        prune(now: now)
        if let until = clickedUntil[fingerprint], until > now {
            return "click-cooldown"
        }
        if let until = blockedUntil[fingerprint], until > now {
            return "already-blocked"
        }
        return nil
    }

    public func recordBlocked(fingerprint: String, now: Date = Date()) {
        blockedUntil[fingerprint] = now.addingTimeInterval(blockedTTL)
    }

    public func recordClicked(fingerprint: String, now: Date = Date()) {
        clickedUntil[fingerprint] = now.addingTimeInterval(clickCooldown)
    }

    public func clearAll() {
        blockedUntil.removeAll()
        clickedUntil.removeAll()
    }

    private func prune(now: Date) {
        blockedUntil = blockedUntil.filter { $0.value > now }
        clickedUntil = clickedUntil.filter { $0.value > now }
    }
}
