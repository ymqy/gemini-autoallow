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
        let home = realUserHomeDirectory()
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
        "mkdir", "touch", "cp", "mv", "ln", "set", "export", "cd", "ps",
        "node", "npm", "npx", "pnpm", "yarn", "bun", "python", "python3", "pytest",
        "cargo", "rustc", "go", "make", "cmake", "true", "false", "test",
        "docker", "orb", "orbctl", "ssh", "scp", "sftp", "rsync",
    ]

    private static let privilegedHostBinaries: Set<String> = [
        "sudo", "su", "doas", "csrutil", "nvram", "launchctl", "osascript",
    ]

    private static let localInterpreters: Set<String> = [
        "sh", "bash", "zsh", "dash", "ksh", "python", "python3", "osascript", "perl", "ruby", "node",
    ]

    private static let protectedSystemPrefixes: [String] = [
        "/System/",
        "/etc/",
        "/private/etc/",
        "/bin/",
        "/sbin/",
        "/usr/bin/",
        "/usr/sbin/",
        "/Library/LaunchDaemons",
        "/Library/LaunchAgents",
    ]

    private static let flattenedLineBreakCommands: Set<String> = [
        "echo", "printf", "cd", "export", "set", "mkdir", "cp", "mv", "ln", "cat",
        "ls", "git", "swift", "cargo", "npm", "pnpm", "yarn", "bun", "python", "python3",
        "curl", "wget", "docker", "ssh", "if", "then", "fi", "else", "elif", "do", "done",
    ]

    private static let shellControlKeywords: Set<String> = [
        "if", "then", "else", "elif", "fi", "while", "until", "do", "done", "!",
    ]

    public init(policy: GuardrailPolicy = GuardrailPolicy()) {
        self.policy = policy
    }

    public func evaluate(cardTexts: [String]) -> GuardrailVerdict {
        let cleaned = cardTexts
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        guard !cleaned.isEmpty else {
            return .block(reason: "empty card text (fail-closed)")
        }

        let fullText = cleaned.joined(separator: "\n")

        for pattern in policy.extraBlockedSubstrings where !pattern.isEmpty {
            if fullText.localizedCaseInsensitiveContains(pattern) {
                return .block(reason: "matched custom blocked pattern: \(pattern)")
            }
        }

        if let reason = Self.matchHighRisk(in: fullText) {
            return .block(reason: reason)
        }

        if Self.isToolOrAppPermissionCard(fullText) {
            return .allow(reason: "passed MCP/app permission card check")
        }

        if policy.mode == .strictAllowlist {
            let strippedText = Self.stripNonExecutedHeredocs(fullText)
            let candidateLines = Self.extractLikelyCommandLines(
                from: strippedText.components(separatedBy: .newlines)
            )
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

    private static func isToolOrAppPermissionCard(_ text: String) -> Bool {
        let markers = [
            "要允许 Gemini 使用",
            "允許 Gemini 使用",
            "在此应用上执行操作",
            "对此应用执行操作",
            "對此應用程式執行操作",
            "查看权限",
            "檢視權限",
            "Allow Gemini to use",
            "take action on this app",
            "without asking again",
            "View permissions",
        ]
        return markers.contains { text.localizedCaseInsensitiveContains($0) }
    }

    // MARK: - High-risk rules (quote-aware, heredoc-aware, container/SSH-aware & read/write aware)

    private static func matchHighRisk(in raw: String, depth: Int = 0) -> String? {
        guard depth <= 3 else { return "deeply nested shell wrapper" }

        let effectiveRaw = stripNonExecutedHeredocs(raw)

        let unquotedPipelineChecks: [(String, String)] = [
            (#"(?:curl|wget)\b[^|]*\|\s*(?:env\s+)?(?:ba|z|da|k)?sh\b"#, "remote script pipe to shell"),
            (#"(?:curl|wget)\b[^|]*\|\s*(?:env\s+)?python3?\b"#, "remote script pipe to python"),
            (#"base64\s+(?:-d|-D|--decode)[^|]*\|\s*(?:ba|z)?sh\b"#, "encoded payload piped to shell"),
            (#"\bgit\s+push\b[^\n]*(?:\s-f\b|\s--force\b|\s--force-with-lease\b)"#, "force git push"),
            (#"\bgit\s+reset\s+--hard\b"#, "destructive git reset --hard"),
            (#"\bgit\s+clean\b[^\n]*-[a-zA-Z]*f"#, "destructive git clean"),
            (#"\bdd\s+if="#, "raw block device write (dd)"),
            (#"\bmkfs\b"#, "filesystem format (mkfs)"),
            (#"\bchmod\b[^\n]*\b777\b"#, "world-writable chmod 777"),
        ]

        for statement in splitTopLevelStatements(effectiveRaw) {
            let masked = maskQuotedLiterals(statement)
            for (pattern, label) in unquotedPipelineChecks {
                if masked.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil {
                    return label
                }
            }
        }

        for segment in splitShellSegments(effectiveRaw) {
            if let credReason = inspectCredentialAccess(segment) {
                return credReason
            }
            if let privReason = inspectPrivilegedBinary(segment) {
                return privReason
            }
            if let sysReason = inspectProtectedSystemMutation(segment) {
                return sysReason
            }
            if let rmReason = inspectRmInSegment(segment) {
                return rmReason
            }
            if leadingExecutable(in: segment) == "find", findHasDestructiveFlag(segment) {
                return "destructive find flag (-delete / -exec rm)"
            }
            if let inner = extractShellWrapperPayload(segment) {
                if let nestedReason = matchHighRisk(in: inner, depth: depth + 1) {
                    return "nested shell (\(nestedReason))"
                }
            }
        }

        return nil
    }

    // MARK: - Non-executed Heredoc Stripper (`cat << 'EOF' > script.sh ... EOF` for remote SSH)

    /// Strips the literal body of `cat`/`tee` file-creation heredocs when the generated file is NOT
    /// executed by a local shell in the same command (e.g. when sent over `ssh host 'bash -s' < file`),
    /// while preserving any `> target` redirection header so writes to `/etc` or `~/.ssh` still block.
    private static func stripNonExecutedHeredocs(_ raw: String) -> String {
        guard raw.contains("<<") else { return raw }

        let pattern = #"<<-?\s*(?:'([A-Za-z_][A-Za-z0-9_]*)'|"([A-Za-z_][A-Za-z0-9_]*)"|([A-Za-z_][A-Za-z0-9_]*))"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return raw }

        var output = ""
        var cursor = raw.startIndex
        var strippedAny = false

        while cursor < raw.endIndex {
            let nsRange = NSRange(cursor..<raw.endIndex, in: raw)
            guard let match = regex.firstMatch(in: raw, range: nsRange),
                  let matchRange = Range(match.range, in: raw) else {
                output.append(contentsOf: raw[cursor..<raw.endIndex])
                break
            }

            // Ensure `<<` is not inside quotes in the prefix since `cursor`
            let prefixSlice = String(raw[cursor..<matchRange.lowerBound])
            if isInsideQuotes(atEndOf: output + prefixSlice) {
                output.append(contentsOf: raw[cursor..<matchRange.upperBound])
                cursor = matchRange.upperBound
                continue
            }

            let marker: String = [1, 2, 3].compactMap { idx -> String? in
                let r = match.range(at: idx)
                guard r.location != NSNotFound, let sr = Range(r, in: raw) else { return nil }
                return String(raw[sr])
            }.first ?? ""

            guard !marker.isEmpty else {
                output.append(contentsOf: raw[cursor..<matchRange.upperBound])
                cursor = matchRange.upperBound
                continue
            }

            // Identify receiver command before `<<` in the current statement
            let currentStmtPrefix = lastStatementFragment(in: output + prefixSlice)
            let receiverExe = leadingExecutable(in: currentStmtPrefix) ?? ""
            if localInterpreters.contains(receiverExe) || privilegedHostBinaries.contains(receiverExe) {
                // `bash << EOF` or `sudo ... << EOF` executes locally — do NOT strip!
                output.append(contentsOf: raw[cursor..<matchRange.upperBound])
                cursor = matchRange.upperBound
                continue
            }

            output.append(contentsOf: prefixSlice)

            // Preserve any immediate `> target` or `>> target` redirection right after `<< 'EOF'`
            var afterHeader = matchRange.upperBound
            let (redirText, afterRedir) = consumeImmediateRedirection(in: raw, from: afterHeader)
            if !redirText.isEmpty {
                output.append(" ")
                output.append(redirText)
                afterHeader = afterRedir
            }

            // Locate standalone closing `marker` token (works for both `\nEOF\n` and space-flattened `... EOF if ssh`)
            let escapedMarker = NSRegularExpression.escapedPattern(for: marker)
            let closePattern = #"(?:^|\n|\s)"# + escapedMarker + #"(?=\s|\n|;|$)"#
            if let closeRegex = try? NSRegularExpression(pattern: closePattern),
               let closeMatch = closeRegex.firstMatch(
                   in: raw,
                   range: NSRange(afterHeader..<raw.endIndex, in: raw)
               ),
               let closeRange = Range(closeMatch.range, in: raw) {
                output.append("\n")
                strippedAny = true
                cursor = closeRange.upperBound
            } else {
                // Unclosed heredoc: do not strip (fail safe)
                return raw
            }
        }

        guard strippedAny else { return raw }

        // Safety check: if the remaining unquoted host commands invoke a local shell or `chmod +x`
        // to run the newly written script on THIS Mac, inspect the full unstripped text instead!
        let unquotedOuter = maskQuotedLiterals(output)
        let localExecPattern = #"(?:^|[;&|\n]\s*)(?:(?:ba|z|da|k)?sh|source|\.)\s+\S+|\bchmod\s+\+x\b"#
        if unquotedOuter.range(of: localExecPattern, options: .regularExpression) != nil {
            return raw
        }

        return output
    }

    private static func isInsideQuotes(atEndOf text: String) -> Bool {
        var inSingle = false
        var inDouble = false
        var escaped = false
        for ch in text {
            if escaped {
                escaped = false
                continue
            }
            if ch == "\\" && !inSingle {
                escaped = true
                continue
            }
            if ch == "'" && !inDouble {
                inSingle.toggle()
            } else if ch == "\"" && !inSingle {
                inDouble.toggle()
            }
        }
        return inSingle || inDouble
    }

    private static func lastStatementFragment(in text: String) -> String {
        let parts = splitShellSegments(text)
        return parts.last ?? text
    }

    private static func consumeImmediateRedirection(
        in text: String,
        from start: String.Index
    ) -> (String, String.Index) {
        var i = start
        while i < text.endIndex, text[i] == " " || text[i] == "\t" {
            i = text.index(after: i)
        }
        guard i < text.endIndex, text[i] == ">" else {
            return ("", start)
        }
        var captured = ">"
        i = text.index(after: i)
        if i < text.endIndex, text[i] == ">" {
            captured.append(">")
            i = text.index(after: i)
        }
        while i < text.endIndex, text[i] == " " || text[i] == "\t" {
            captured.append(text[i])
            i = text.index(after: i)
        }
        var quote: Character?
        if i < text.endIndex, text[i] == "'" || text[i] == "\"" {
            quote = text[i]
            captured.append(text[i])
            i = text.index(after: i)
        }
        while i < text.endIndex {
            let c = text[i]
            if let q = quote {
                captured.append(c)
                i = text.index(after: i)
                if c == q { break }
            } else if c.isWhitespace || c == ";" || c == "|" || c == "&" {
                break
            } else {
                captured.append(c)
                i = text.index(after: i)
            }
        }
        return (captured, i)
    }

    // MARK: - Fine-grained Credential Directory Guard (`~/.ssh`, `~/.aws`, `~/.gnupg`)

    /// Allows normal SSH client config/identity connection flags (`ssh -F ~/.ssh/config`, `ssh -i ~/.ssh/id_...`)
    /// and directory metadata checks (`ls`/`du`/`stat`), while blocking secret key/credential reads or mutations.
    private static func inspectCredentialAccess(_ segment: String) -> String? {
        let credDirPattern = #"(?:~|\$HOME|/Users/[^/\s'"]+)/(?:\.ssh|\.aws|\.gnupg)(?:/|\b)"#
        guard segment.range(of: credDirPattern, options: [.regularExpression, .caseInsensitive]) != nil else {
            return nil
        }

        if hasUnquotedRedirectionMatching(segment, regex: credDirPattern) {
            return "sensitive credential directory modification"
        }

        let tokens = tokenizeRich(segment)
        guard let cmdIdx = firstCommandTokenIndex(in: tokens) else {
            return "sensitive credential directory access"
        }

        let metadataOnlyCommands: Set<String> = ["ls", "du", "stat", "test", "["]
        let sshClients: Set<String> = ["ssh", "scp", "sftp", "rsync"]
        let sshOptionFlags: Set<String> = ["-F", "-i", "-o", "-E"]
        let allKnownCommands = defaultSafeExecutables.union(privilegedHostBinaries)

        // Track active sub-command across WebKit space-flattened lines (`then echo ... else ... ssh -F ~/.ssh/config`)
        var activeExe = (tokens[cmdIdx].value as NSString).lastPathComponent

        for idx in cmdIdx..<tokens.count {
            let tok = tokens[idx]
            let val = tok.value
            let base = (val as NSString).lastPathComponent

            if !tok.wasQuoted {
                if shellControlKeywords.contains(val) {
                    continue
                }
                if allKnownCommands.contains(base),
                   idx == cmdIdx || (idx > 0 && !sshOptionFlags.contains(tokens[idx - 1].value)) {
                    activeExe = base
                }
            }

            guard val.range(of: credDirPattern, options: [.regularExpression, .caseInsensitive]) != nil else {
                continue
            }

            if metadataOnlyCommands.contains(activeExe) {
                continue
            }

            if sshClients.contains(activeExe) {
                if val.hasPrefix("-F") || val.hasPrefix("-i") || val.hasPrefix("-o") {
                    continue
                }
                if idx > cmdIdx && !tokens[idx - 1].wasQuoted && sshOptionFlags.contains(tokens[idx - 1].value) {
                    continue
                }
            }

            return "sensitive credential directory access"
        }

        return nil
    }

    private static func splitTopLevelStatements(_ text: String) -> [String] {
        var results: [String] = []
        var current = ""
        var inSingle = false
        var inDouble = false
        var escaped = false
        let chars = Array(text)
        var i = 0

        while i < chars.count {
            let ch = chars[i]
            if escaped {
                current.append(ch)
                escaped = false
                i += 1
                continue
            }
            if ch == "\\" && !inSingle {
                escaped = true
                current.append(ch)
                i += 1
                continue
            }
            if ch == "'" && !inDouble {
                inSingle.toggle()
                current.append(ch)
                i += 1
                continue
            }
            if ch == "\"" && !inSingle {
                inDouble.toggle()
                current.append(ch)
                i += 1
                continue
            }
            if !inSingle && !inDouble {
                if ch == ";" || ch == "\n" {
                    let trimmed = current.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty { results.append(trimmed) }
                    current = ""
                    i += 1
                    continue
                }
                if (ch == "&" || ch == "|"), i + 1 < chars.count, chars[i + 1] == ch {
                    let trimmed = current.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty { results.append(trimmed) }
                    current = ""
                    i += 2
                    continue
                }
            }
            current.append(ch)
            i += 1
        }
        let tail = current.trimmingCharacters(in: .whitespacesAndNewlines)
        if !tail.isEmpty { results.append(tail) }
        return results
    }

    private static func maskQuotedLiterals(_ statement: String) -> String {
        var out = ""
        var inSingle = false
        var inDouble = false
        var escaped = false

        for ch in statement {
            if escaped {
                escaped = false
                if !inSingle && !inDouble {
                    out.append(ch)
                }
                continue
            }
            if ch == "\\" && !inSingle {
                escaped = true
                if !inDouble {
                    out.append(ch)
                }
                continue
            }
            if ch == "'" && !inDouble {
                inSingle.toggle()
                out.append("'")
                continue
            }
            if ch == "\"" && !inSingle {
                inDouble.toggle()
                out.append("\"")
                continue
            }
            if !inSingle && !inDouble {
                out.append(ch)
            }
        }
        return out
    }

    private static func inspectPrivilegedBinary(_ segment: String) -> String? {
        let richTokens = tokenizeRich(segment)
        guard let cmdIdx = firstCommandTokenIndex(in: richTokens) else { return nil }

        let firstExe = (richTokens[cmdIdx].value as NSString).lastPathComponent
        if firstExe == "sudo" {
            return "privilege escalation (sudo)"
        }
        if firstExe == "diskutil" {
            if !isReadOnlyDiskutil(tokens: richTokens, diskutilIndex: cmdIdx) {
                return "privileged/system control binary (diskutil)"
            }
        } else if privilegedHostBinaries.contains(firstExe) {
            return "privileged/system control binary (\(firstExe))"
        }

        for idx in (cmdIdx + 1)..<richTokens.count {
            let tok = richTokens[idx]
            guard !tok.wasQuoted else { continue }
            let base = (tok.value as NSString).lastPathComponent
            if base == "sudo" {
                if firstExe != "echo" && firstExe != "printf" && firstExe != "grep" && firstExe != "rg" {
                    return "privilege escalation (sudo)"
                }
            } else if base == "diskutil" {
                if (firstExe == "set" || firstExe == "export" || firstExe == "cd"),
                   !isReadOnlyDiskutil(tokens: richTokens, diskutilIndex: idx) {
                    return "privileged/system control binary (diskutil)"
                }
            } else if privilegedHostBinaries.contains(base),
                      (firstExe == "set" || firstExe == "export" || firstExe == "cd") {
                return "privileged/system control binary (\(base))"
            }
        }
        return nil
    }

    private static func isReadOnlyDiskutil(tokens: [RichToken], diskutilIndex: Int) -> Bool {
        guard diskutilIndex + 1 < tokens.count else { return false }
        let sub = tokens[diskutilIndex + 1].value.lowercased()
        if sub == "list" || sub == "info" || sub == "activity" {
            return true
        }
        if sub == "apfs", diskutilIndex + 2 < tokens.count, tokens[diskutilIndex + 2].value.lowercased() == "list" {
            return true
        }
        return false
    }

    private static func inspectProtectedSystemMutation(_ segment: String) -> String? {
        if hasUnquotedRedirectionToProtectedPath(segment) {
            return "protected system directory write/redirection"
        }

        let richTokens = tokenizeRich(segment)
        guard let cmdIdx = firstCommandTokenIndex(in: richTokens) else { return nil }

        var i = cmdIdx
        while i < richTokens.count {
            let tok = richTokens[i]
            if tok.wasQuoted {
                i += 1
                continue
            }
            let exe = (tok.value as NSString).lastPathComponent

            if exe == "tee" {
                let args = collectCommandArgs(from: richTokens, startingAfter: i)
                for arg in args where !arg.hasPrefix("-") && isProtectedSystemPath(arg) {
                    return "protected system directory write (tee \(arg))"
                }
            } else if exe == "cp" || exe == "install" || exe == "ln" {
                let pathArgs = collectCommandArgs(from: richTokens, startingAfter: i).filter { !$0.hasPrefix("-") }
                if let dest = pathArgs.last, pathArgs.count >= 2, isProtectedSystemPath(dest) {
                    return "protected system directory modification (\(exe) -> \(dest))"
                }
            } else if exe == "mv" || exe == "rm" || exe == "rmdir" || exe == "chmod" || exe == "chown"
                        || exe == "chgrp" || exe == "chflags" || exe == "touch" || exe == "mkdir" || exe == "truncate" {
                let pathArgs = collectCommandArgs(from: richTokens, startingAfter: i).filter { !$0.hasPrefix("-") }
                for arg in pathArgs where isProtectedSystemPath(arg) {
                    return "protected system directory modification (\(exe) \(arg))"
                }
            } else if exe == "sed" || exe == "perl" {
                let args = collectCommandArgs(from: richTokens, startingAfter: i)
                let inPlace = args.contains { $0 == "-i" || $0.hasPrefix("-i") || $0.hasPrefix("-pi") }
                if inPlace {
                    for arg in args where !arg.hasPrefix("-") && isProtectedSystemPath(arg) {
                        return "protected system directory in-place edit (\(exe) \(arg))"
                    }
                }
            }

            i += 1
        }

        return nil
    }

    private static func hasUnquotedRedirectionToProtectedPath(_ segment: String) -> Bool {
        for target in unquotedRedirectionTargets(in: segment) {
            if isProtectedSystemPath(target) {
                return true
            }
        }
        return false
    }

    private static func hasUnquotedRedirectionMatching(_ segment: String, regex: String) -> Bool {
        for target in unquotedRedirectionTargets(in: segment) {
            if target.range(of: regex, options: [.regularExpression, .caseInsensitive]) != nil {
                return true
            }
        }
        return false
    }

    private static func unquotedRedirectionTargets(in segment: String) -> [String] {
        var targets: [String] = []
        var inSingle = false
        var inDouble = false
        var escaped = false
        let chars = Array(segment)
        var i = 0

        while i < chars.count {
            let ch = chars[i]
            if escaped {
                escaped = false
                i += 1
                continue
            }
            if ch == "\\" && !inSingle {
                escaped = true
                i += 1
                continue
            }
            if ch == "'" && !inDouble {
                inSingle.toggle()
                i += 1
                continue
            }
            if ch == "\"" && !inSingle {
                inDouble.toggle()
                i += 1
                continue
            }
            if !inSingle && !inDouble && ch == ">" {
                var j = i + 1
                if j < chars.count && (chars[j] == ">" || chars[j] == "|") {
                    j += 1
                }
                if j < chars.count && chars[j] == "&" {
                    i = j + 1
                    continue
                }
                while j < chars.count && chars[j].isWhitespace {
                    j += 1
                }
                var target = ""
                var qChar: Character?
                if j < chars.count && (chars[j] == "'" || chars[j] == "\"") {
                    qChar = chars[j]
                    j += 1
                }
                while j < chars.count {
                    let c = chars[j]
                    if let q = qChar {
                        if c == q { break }
                    } else if c.isWhitespace || c == ";" || c == "|" || c == "&" {
                        break
                    }
                    target.append(c)
                    j += 1
                }
                if !target.isEmpty {
                    targets.append(target)
                }
            }
            i += 1
        }
        return targets
    }

    private static func isProtectedSystemPath(_ rawPath: String) -> Bool {
        let p = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !p.isEmpty else { return false }
        if p == "/etc" || p == "/System" || p == "/bin" || p == "/sbin" || p == "/usr/bin" || p == "/usr/sbin" {
            return true
        }
        return protectedSystemPrefixes.contains(where: { p.hasPrefix($0) })
    }

    private static func collectCommandArgs(from tokens: [RichToken], startingAfter cmdIndex: Int) -> [String] {
        var args: [String] = []
        var sawPathArg = false
        for idx in (cmdIndex + 1)..<tokens.count {
            let tok = tokens[idx]
            if !tok.wasQuoted && sawPathArg && flattenedLineBreakCommands.contains(tok.value) {
                break
            }
            if !tok.value.hasPrefix("-") {
                sawPathArg = true
            }
            args.append(tok.value)
        }
        return args
    }

    private static func inspectRmInSegment(_ segment: String) -> String? {
        let richTokens = tokenizeRich(segment)
        guard let startIdx = firstCommandTokenIndex(in: richTokens) else { return nil }

        for idx in startIdx..<richTokens.count {
            let tok = richTokens[idx]
            guard !tok.wasQuoted else { continue }
            let exe = (tok.value as NSString).lastPathComponent
            guard exe == "rm" else { continue }

            if idx > startIdx {
                let prev = (richTokens[idx - 1].value as NSString).lastPathComponent
                if prev == "git" { continue }
            }

            var hasForceOrRecursive = false
            var paths: [String] = []
            var parsingFlags = true

            for argIdx in (idx + 1)..<richTokens.count {
                let argTok = richTokens[argIdx]
                let val = argTok.value

                if !argTok.wasQuoted && !paths.isEmpty && flattenedLineBreakCommands.contains(val) {
                    break
                }

                if parsingFlags && val == "--" {
                    parsingFlags = false
                    continue
                }
                if parsingFlags && !argTok.wasQuoted && val.hasPrefix("-") && val.count > 1 {
                    let lower = val.lowercased()
                    if lower == "--recursive" || lower == "--force" {
                        hasForceOrRecursive = true
                    } else if !lower.hasPrefix("--"), (lower.contains("r") || lower.contains("f")) {
                        hasForceOrRecursive = true
                    }
                    continue
                }
                paths.append(val)
            }

            if hasForceOrRecursive {
                guard !paths.isEmpty else { return "rm with recursive/force flag and missing path" }
                for p in paths where !isSafeScratchPath(p) {
                    return "rm -rf outside /tmp (\(p))"
                }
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
        let tokens = tokenizeRich(segment)
        guard let idx = firstCommandTokenIndex(in: tokens) else { return nil }
        let exe = (tokens[idx].value as NSString).lastPathComponent
        if exe == "eval", idx + 1 < tokens.count {
            return tokens[(idx + 1)...].map(\.value).joined(separator: " ")
        }
        let shells: Set<String> = ["sh", "bash", "zsh", "dash", "ksh"]
        guard shells.contains(exe) else { return nil }
        var i = idx + 1
        while i < tokens.count {
            let tok = tokens[i].value
            if tok == "-c" || (tok.hasPrefix("-") && !tok.hasPrefix("--") && tok.hasSuffix("c")) {
                if i + 1 < tokens.count {
                    return tokens[i + 1].value
                }
            }
            i += 1
        }
        return nil
    }

    // MARK: - Quote-aware shell segment & token helpers

    private struct RichToken {
        let value: String
        let wasQuoted: Bool
    }

    private static func extractLikelyCommandLines(from texts: [String]) -> [String] {
        let uiHeaders: Set<String> = [
            "run command", "run command?", "运行命令", "terminal", "bash", "zsh", "shell",
            "allow", "deny", "command", "命令", "review risks", "了解相关风险",
            "review actions and info you may consider sensitive. review risks",
            "请审核你认为可能敏感的操作和信息。了解相关风险",
        ]
        return texts.filter { item in
            let lower = item.lowercased()
            if uiHeaders.contains(lower) { return false }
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
        let tokens = tokenizeRich(segment)
        guard let idx = firstCommandTokenIndex(in: tokens) else { return nil }
        return (tokens[idx].value as NSString).lastPathComponent
    }

    private static func firstCommandTokenIndex(in tokens: [RichToken]) -> Int? {
        var i = 0
        while i < tokens.count {
            let tok = tokens[i].value
            if !tokens[i].wasQuoted && shellControlKeywords.contains(tok) {
                i += 1
                continue
            }
            if tok.contains("="), !tok.hasPrefix("-"), !tok.hasPrefix("/"),
               let eq = tok.firstIndex(of: "="), eq != tok.startIndex {
                i += 1
                continue
            }
            if tok == "env" || tok == "command" || tok == "nohup" || tok == "time" {
                i += 1
                continue
            }
            return i
        }
        return nil
    }

    private static func tokenizeRich(_ segment: String) -> [RichToken] {
        var tokens: [RichToken] = []
        var current = ""
        var sawQuoteInToken = false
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
                continue
            }
            if ch == "'" && !inDouble {
                inSingle.toggle()
                sawQuoteInToken = true
                continue
            }
            if ch == "\"" && !inSingle {
                inDouble.toggle()
                sawQuoteInToken = true
                continue
            }
            if !inSingle && !inDouble && ch.isWhitespace {
                if !current.isEmpty || sawQuoteInToken {
                    tokens.append(RichToken(value: current, wasQuoted: sawQuoteInToken))
                    current = ""
                    sawQuoteInToken = false
                }
                continue
            }
            current.append(ch)
        }
        if !current.isEmpty || sawQuoteInToken {
            tokens.append(RichToken(value: current, wasQuoted: sawQuoteInToken))
        }
        return tokens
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
