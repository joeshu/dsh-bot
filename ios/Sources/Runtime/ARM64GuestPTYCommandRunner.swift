import Foundation

public struct ARM64GuestPTYCommandResult: Sendable, Equatable {
    public let output: String
    public let exitCode: Int32
    public let truncated: Bool
}

public enum ARM64GuestPTYCommandPolicy {
    private static let blockedEnvKeys: Set<String> = [
        "PATH", "LD_PRELOAD", "LD_LIBRARY_PATH", "ENV", "BASH_ENV", "IFS", "SHELLOPTS", "PS4"
    ]

    public static func validate(_ command: String) throws -> String {
        guard !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ARM64GuestPTYProtocolError.guestRejected("terminal_exec requires a non-empty command.")
        }
        guard command.utf16.count <= 8_000, command.utf8.count <= 32_000 else {
            throw ARM64GuestPTYProtocolError.guestRejected("terminal_exec command exceeds the 8,000-character / 32 KiB limit.")
        }
        guard !command.split(separator: "\n", omittingEmptySubsequences: false).contains(where: { $0.utf8.count > 3_500 }) else {
            throw ARM64GuestPTYProtocolError.guestRejected("Each terminal_exec command line must be at most 3.5 KiB for Linux canonical PTY input.")
        }
        for scalar in command.unicodeScalars {
            let value = scalar.value
            let forbiddenControl = (value <= 0x1f && value != 0x09 && value != 0x0a) || value == 0x7f
            let invisibleOrBidi = value == 0x061c
                || (0x200b...0x200f).contains(value)
                || (0x2028...0x202e).contains(value)
                || (0x2060...0x206f).contains(value)
                || value == 0xfeff
            guard !forbiddenControl, !invisibleOrBidi else {
                throw ARM64GuestPTYProtocolError.guestRejected("terminal_exec does not accept control characters or invisible/bidirectional Unicode controls.")
            }
        }
        if let blocked = detectSpinHangNetlinkCommand(command) {
            throw ARM64GuestPTYProtocolError.guestRejected(
                "已拦截 iSH 禁区命令 '\(blocked)'：iSH 用户态内核的 netlink/DNS 路径会永久 R 态自旋、无法被 kill -9 回收并耗尽 PTY 槽位。如需网络请求、DNS 解析或端口探测，请改用宿主原生 `python_exec`、`web_fetch` 或 `web_search`。"
            )
        }
        return command
    }

    private static let spinHangNetlinkCommands: Set<String> = [
        "ip", "ifconfig", "route", "arp", "netstat", "ss", "nslookup", "dig"
    ]

    /// Detects leading invocations of commands known to permanently spin-hang in iSH user-mode netlink/DNS.
    public static func detectSpinHangNetlinkCommand(_ command: String) -> String? {
        let separators = CharacterSet(charactersIn: "\n;|&")
        for rawSegment in command.components(separatedBy: separators) {
            let trimmed = rawSegment.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
            var tokens = trimmed.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            while let first = tokens.first {
                // Skip leading env assignments (FOO=bar)
                if first.contains("=") && !first.hasPrefix("=") && !first.hasPrefix("/") {
                    tokens.removeFirst()
                    continue
                }
                let base = (first as NSString).lastPathComponent
                if base == "busybox" || base == "env" || base == "command" || base == "exec" || base == "nohup" {
                    tokens.removeFirst()
                    continue
                }
                if base == "timeout" {
                    tokens.removeFirst()
                    // Skip timeout flags (e.g. -s KILL, -k 5) and duration token
                    while let next = tokens.first, next.hasPrefix("-") {
                        tokens.removeFirst()
                        if (next == "-s" || next == "-k" || next == "-t") && !tokens.isEmpty {
                            tokens.removeFirst()
                        }
                    }
                    if !tokens.isEmpty { tokens.removeFirst() }
                    continue
                }
                if spinHangNetlinkCommands.contains(base) {
                    return base
                }
                break
            }
        }
        return nil
    }

    /// Validates an optional workspace-relative working directory (or `/workspace/...`) and returns a normalized guest path.
    public static func validateWorkspaceCwd(_ rawCwd: String?) throws -> String? {
        guard let rawCwd else { return nil }
        let trimmed = rawCwd.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != ".", trimmed != "/workspace", trimmed != "/workspace/" else {
            return nil
        }
        guard trimmed.utf8.count <= 512 else {
            throw ARM64GuestPTYProtocolError.guestRejected("terminal_exec cwd exceeds 512 bytes.")
        }
        for scalar in trimmed.unicodeScalars {
            if scalar.value <= 0x1f || scalar.value == 0x7f {
                throw ARM64GuestPTYProtocolError.guestRejected("terminal_exec cwd contains control characters.")
            }
        }
        var rel = trimmed
        if rel.hasPrefix("/workspace/") {
            rel = String(rel.dropFirst("/workspace/".count))
        } else if rel.hasPrefix("/") {
            throw ARM64GuestPTYProtocolError.guestRejected("terminal_exec cwd must be relative to /workspace.")
        }
        let segments = rel.split(separator: "/").map(String.init)
        guard !segments.contains("..") else {
            throw ARM64GuestPTYProtocolError.guestRejected("terminal_exec cwd cannot traverse above /workspace.")
        }
        let normalized = segments.filter { !$0.isEmpty && $0 != "." }.joined(separator: "/")
        return normalized.isEmpty ? nil : "/workspace/\(normalized)"
    }

    /// Validates an optional map of environment variables and returns POSIX export lines.
    public static func buildEnvironmentPrefix(_ env: [String: String]?) throws -> String {
        guard let env, !env.isEmpty else { return "" }
        guard env.count <= 24 else {
            throw ARM64GuestPTYProtocolError.guestRejected("terminal_exec accepts at most 24 custom environment variables.")
        }
        var lines: [String] = []
        for key in env.keys.sorted() {
            let upper = key.uppercased()
            guard !blockedEnvKeys.contains(upper), !upper.hasPrefix("DYLD_") else {
                throw ARM64GuestPTYProtocolError.guestRejected("Environment variable '\(key)' is restricted.")
            }
            guard key.range(of: #"^[A-Za-z_][A-Za-z0-9_]{0,63}$"#, options: .regularExpression) != nil else {
                throw ARM64GuestPTYProtocolError.guestRejected("Invalid environment variable name '\(key)'.")
            }
            let val = env[key] ?? ""
            guard val.utf8.count <= 2_048 else {
                throw ARM64GuestPTYProtocolError.guestRejected("Environment variable '\(key)' value exceeds 2 KiB.")
            }
            for scalar in val.unicodeScalars {
                if scalar.value <= 0x1f || scalar.value == 0x7f {
                    throw ARM64GuestPTYProtocolError.guestRejected("Environment variable '\(key)' value contains control characters.")
                }
            }
            lines.append("export \(key)=\(shellSingleQuote(val))")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    public static func shellSingleQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Computes a POSIX.1-2008 `TZ` export line from the host iOS timezone (e.g. `export TZ='<+08>-8'` for UTC+8)
    /// so Alpine's musl libc displays exact local time AND accurate `+08` label (never misleading `UTC`).
    public static func posixTimeZoneExport(timeZone: TimeZone = .current) -> String {
        let secs = timeZone.secondsFromGMT()
        if secs == 0 {
            return "export TZ='UTC0'\n"
        }
        // POSIX TZ sign is inverted relative to ISO-8601: UTC+8 => offset "-8", label "<+08>".
        let labelSign = secs >= 0 ? "+" : "-"
        let posixSign = secs >= 0 ? "-" : "+"
        let absSecs = abs(secs)
        let hours = absSecs / 3600
        let mins = (absSecs % 3600) / 60
        let label = mins == 0
            ? String(format: "<%@%02d>", labelSign, hours)
            : String(format: "<%@%02d%02d>", labelSign, hours, mins)
        let offset = mins == 0
            ? "\(posixSign)\(hours)"
            : String(format: "%@%d:%02d", posixSign, hours, mins)
        return "export TZ=\(shellSingleQuote(label + offset))\n"
    }

    /// Standard POSIX shell preamble for iSH guest PTYs: disables echo, puts `/workspace/bin` on `PATH`,
    /// `/workspace/lib` on `LD_LIBRARY_PATH`, normalizes `/tmp`, `TMPDIR`, `LANG`, `/dev/shm` and `/dev/fd`
    /// stdio symlinks, syncs host local timezone via POSIX `TZ`, and ensures `/etc/resolv.conf` exists.
    public static func standardGuestEnvironmentPreamble(timeZone: TimeZone = .current) -> String {
        return "stty -echo\n"
            + "export PATH=\"/workspace/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin\"\n"
            + "export LD_LIBRARY_PATH=\"/workspace/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}\"\n"
            + "export TMPDIR=\"/tmp\"\n"
            + "export LANG=\"C.UTF-8\"\n"
            + "mkdir -p /tmp /tmp/.shm /workspace/bin /workspace/lib 2>/dev/null || true\n"
            + "chmod 1777 /tmp 2>/dev/null || true\n"
            + "[ -e /dev/shm ] || ln -s /tmp/.shm /dev/shm 2>/dev/null || true\n"
            + "[ -e /dev/fd ] || ln -s /proc/self/fd /dev/fd 2>/dev/null || true\n"
            + "[ -e /dev/stdin ] || ln -s /proc/self/fd/0 /dev/stdin 2>/dev/null || true\n"
            + "[ -e /dev/stdout ] || ln -s /proc/self/fd/1 /dev/stdout 2>/dev/null || true\n"
            + "[ -e /dev/stderr ] || ln -s /proc/self/fd/2 /dev/stderr 2>/dev/null || true\n"
            + posixTimeZoneExport(timeZone: timeZone)
            + "[ -s /etc/resolv.conf ] || printf 'nameserver 1.1.1.1\\nnameserver 8.8.8.8\\n' > /etc/resolv.conf 2>/dev/null || true\n"
    }
}

/// Runs Bot commands through a fresh, owner-scoped Linux PTY and tears down the
/// entire guest UID process tree on completion, cancellation, or timeout.
public actor ARM64GuestPTYCommandRunner {
    public static let shared = ARM64GuestPTYCommandRunner()

    private struct TurnKey: Hashable {
        let sessionID: String
        let turnID: String
    }

    private enum RaceResult: Sendable {
        case completed(Result<ARM64GuestPTYCommandResult, Error>)
        case timeout
    }

    public static let maxAllowedTimeoutSeconds: UInt64 = 180
    public static let maxBackgroundTimeoutSeconds: UInt64 = 600
    public static let defaultOutputBytes = 64 * 1024
    public static let backgroundOutputBytes = 128 * 1024

    private let runtime: any LinuxPTYRuntime
    private var activeOwners: [TurnKey: Set<ARM64GuestPTYOwner>] = [:]
    private var cancelledTurns: Set<TurnKey> = []

    public init(runtime: any LinuxPTYRuntime = LinuxPTYRuntimeRegistry.shared) {
        self.runtime = runtime
    }

    public func execute(
        command rawCommand: String,
        sessionID: String,
        turnID: String,
        timeoutSeconds: UInt64 = 120,
        allowBackgroundTimeout: Bool = false,
        cwd: String? = nil,
        environment: [String: String]? = nil,
        maxOutputBytes overrideMaxBytes: Int? = nil,
        onOutputChunk: (@Sendable (String) -> Void)? = nil
    ) async throws -> ARM64GuestPTYCommandResult {
        let cap: UInt64 = allowBackgroundTimeout ? Self.maxBackgroundTimeoutSeconds : Self.maxAllowedTimeoutSeconds
        let effectiveTimeoutSeconds = min(max(5, timeoutSeconds), cap)
        let command = try ARM64GuestPTYCommandPolicy.validate(rawCommand)
        let validatedCwd = try ARM64GuestPTYCommandPolicy.validateWorkspaceCwd(cwd)
        let envPrefix = try ARM64GuestPTYCommandPolicy.buildEnvironmentPrefix(environment)
        guard !sessionID.isEmpty, !turnID.isEmpty else {
            throw ARM64GuestPTYProtocolError.invalidOwner
        }
        let key = TurnKey(sessionID: sessionID, turnID: turnID)
        let owner = try Self.makeOwner(sessionID: sessionID)
        activeOwners[key, default: []].insert(owner)
        defer {
            activeOwners[key]?.remove(owner)
            if activeOwners[key]?.isEmpty == true {
                activeOwners.removeValue(forKey: key)
                cancelledTurns.remove(key)
            }
        }

        guard !cancelledTurns.contains(key) else { throw CancellationError() }
        let ptyOpenTimeout = max(120, effectiveTimeoutSeconds + 15)
        let stream: AsyncThrowingStream<ARM64GuestPTYEvent, Error>
        do {
            stream = try await runtime.openPTY(owner: owner, rows: 24, columns: 80, timeoutSeconds: ptyOpenTimeout)
        } catch {
            let isLimitError: Bool = {
                if case ARM64GuestPTYProtocolError.sessionLimitReached = error { return true }
                return error.localizedDescription.localizedCaseInsensitiveContains("session limit")
            }()
            if isLimitError {
                await ARM64GuestPTYAgentSessions.shared.pruneIdleSessions(forceAll: false)
                do {
                    stream = try await runtime.openPTY(owner: owner, rows: 24, columns: 80, timeoutSeconds: ptyOpenTimeout)
                } catch {
                    // Still full: evict oldest persistent session to keep one-shot commands unblocked.
                    _ = await ARM64GuestPTYAgentSessions.shared.closeOldestIfAny()
                    stream = try await runtime.openPTY(owner: owner, rows: 24, columns: 80, timeoutSeconds: ptyOpenTimeout)
                }
            } else {
                throw error
            }
        }
        guard !cancelledTurns.contains(key) else {
            await runtime.closePTY(owner: owner)
            throw CancellationError()
        }

        let boundaryToken = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12)
        let beginMarker = "__DSBOT_B_\(boundaryToken)__"
        let endMarkerPrefix = "__DSBOT_E_\(boundaryToken)__:"

        // Standard guest environment: /workspace/bin on PATH, /tmp & TMPDIR, /dev/shm fallback, POSIX TZ, resolv.conf.
        var preamble = ARM64GuestPTYCommandPolicy.standardGuestEnvironmentPreamble()
        if !envPrefix.isEmpty {
            preamble += envPrefix
        }
        if let guestCwd = validatedCwd {
            preamble += "cd -- \(ARM64GuestPTYCommandPolicy.shellSingleQuote(guestCwd)) || exit 2\n"
        }
        var input = Data(preamble.utf8)
        input.append(Data("printf '\\n%s\\n' '\(beginMarker)'\n{\n".utf8))
        input.append(Data(command.utf8))
        input.append(Data("\n} </dev/null\n__dsbot_rc=$?\nprintf '\\n%s%d\\n' '\(endMarkerPrefix)' \"$__dsbot_rc\"\nexit \"$__dsbot_rc\"\n".utf8))

        let outputLimit = overrideMaxBytes ?? (allowBackgroundTimeout ? Self.backgroundOutputBytes : Self.defaultOutputBytes)

        do {
            return try await withTaskCancellationHandler {
                try await runtime.sendInput(input, owner: owner)
                return try await withThrowingTaskGroup(of: RaceResult.self) { group in
                    group.addTask {
                        do {
                            return .completed(.success(try await Self.collectOutput(
                                from: stream,
                                maxBytes: outputLimit,
                                beginMarker: beginMarker,
                                endMarkerPrefix: endMarkerPrefix,
                                onOutputChunk: onOutputChunk
                            )))
                        } catch {
                            return .completed(.failure(error))
                        }
                    }
                    group.addTask {
                        do {
                            try await Task.sleep(nanoseconds: effectiveTimeoutSeconds * 1_000_000_000)
                            return .timeout
                        } catch {
                            return .timeout
                        }
                    }
                    let first = try await group.next() ?? .timeout
                    group.cancelAll()
                    if Task.isCancelled {
                        try? await runtime.sendInput(Data([0x03, 0x04]), owner: owner)
                        await runtime.closePTY(owner: owner)
                        throw CancellationError()
                    }
                    switch first {
                    case .completed(.success(let result)):
                        await runtime.closePTY(owner: owner)
                        return result
                    case .completed(.failure(let error)):
                        await runtime.closePTY(owner: owner)
                        throw error
                    case .timeout:
                        try? await runtime.sendInput(Data([0x03, 0x04]), owner: owner)
                        await runtime.closePTY(owner: owner)
                        throw ARM64GuestPTYProtocolError.timeout("command execution after \(effectiveTimeoutSeconds)s (command did not finish in time; iSH guest has no outbound network — for HTTP/HTTPS/DNS/TCP probes use python_exec or web_fetch)")
                    }
                }
            } onCancel: {
                Task { await runtime.closePTY(owner: owner) }
            }
        } catch {
            await runtime.closePTY(owner: owner)
            throw error
        }
    }

    public func cancel(sessionID: String, turnID: String) async {
        let key = TurnKey(sessionID: sessionID, turnID: turnID)
        cancelledTurns.insert(key)
        let owners = activeOwners[key] ?? []
        for owner in owners { await runtime.closePTY(owner: owner) }
    }

    private static func makeOwner(sessionID: String) throws -> ARM64GuestPTYOwner {
        guard let owner = ARM64GuestPTYOwner(
            kind: .bot,
            sessionID: sessionID,
            terminalID: UUID().uuidString.lowercased()
        ) else {
            throw ARM64GuestPTYProtocolError.invalidOwner
        }
        return owner
    }

    private static func extractCleanOutput(
        raw: String,
        beginMarker: String,
        endMarkerPrefix: String,
        fallbackExitCode: Int32
    ) -> (output: String, exitCode: Int32) {
        let normalized = raw.replacingOccurrences(of: "\r\n", with: "\n")
        var slice = normalized
        if let beginRange = normalized.range(of: "\(beginMarker)\n", options: .backwards) {
            slice = String(normalized[beginRange.upperBound...])
        } else if let beginRange = normalized.range(of: beginMarker, options: .backwards) {
            slice = String(normalized[beginRange.upperBound...])
        }
        var exitCode = fallbackExitCode
        if let endRange = slice.range(of: endMarkerPrefix, options: .backwards) {
            let afterEnd = slice[endRange.upperBound...]
            let rcDigits = afterEnd.prefix(while: { $0.isNumber || $0 == "-" })
            if let parsed = Int32(rcDigits) {
                exitCode = parsed
            }
            slice = String(slice[..<endRange.lowerBound])
        }
        if slice.hasSuffix("\n") {
            slice.removeLast()
        }
        return (slice, exitCode)
    }

    private static func collectOutput(
        from stream: AsyncThrowingStream<ARM64GuestPTYEvent, Error>,
        maxBytes: Int,
        beginMarker: String,
        endMarkerPrefix: String,
        onOutputChunk: (@Sendable (String) -> Void)?
    ) async throws -> ARM64GuestPTYCommandResult {
        var bytes = Data()
        var truncated = false
        var iterator = stream.makeAsyncIterator()
        while let event = try await iterator.next() {
            try Task.checkCancellation()
            switch event {
            case .output(let chunk):
                let remaining = max(0, maxBytes - bytes.count)
                if chunk.count > remaining { truncated = true }
                if remaining > 0 {
                    let slice = chunk.prefix(remaining)
                    bytes.append(contentsOf: slice)
                    if let onOutputChunk, !slice.isEmpty {
                        let text = String(decoding: slice, as: UTF8.self)
                        if !text.isEmpty { onOutputChunk(text) }
                    }
                }
            case .exited(let status):
                let rawText = String(decoding: bytes, as: UTF8.self)
                let cleaned = extractCleanOutput(
                    raw: rawText,
                    beginMarker: beginMarker,
                    endMarkerPrefix: endMarkerPrefix,
                    fallbackExitCode: status
                )
                return ARM64GuestPTYCommandResult(
                    output: cleaned.output,
                    exitCode: cleaned.exitCode,
                    truncated: truncated
                )
            }
        }
        throw ARM64GuestPTYProtocolError.transportClosed
    }
}

/// Manages persistent, stateful Alpine Linux PTY sessions for AI agents so shell
/// `cd`, environment variables, interactive stdin, and multi-step workflows survive across turns.
public actor ARM64GuestPTYAgentSessions {
    public static let shared = ARM64GuestPTYAgentSessions()

    public struct SessionInfo: Sendable {
        public let terminalID: String
        public let sessionID: String
        public let createdAt: Date
        public let lastUsedAt: Date
        public let alive: Bool
    }

    private final class ManagedSession {
        let terminalID: String
        let sessionID: String
        let owner: ARM64GuestPTYOwner
        let createdAt: Date
        var lastUsedAt: Date
        var buffer: String = ""
        var alive: Bool = true
        var exitStatus: Int32?
        var readerTask: Task<Void, Never>?

        init(terminalID: String, sessionID: String, owner: ARM64GuestPTYOwner) {
            self.terminalID = terminalID
            self.sessionID = sessionID
            self.owner = owner
            let now = Date()
            self.createdAt = now
            self.lastUsedAt = now
        }
    }

    private let runtime: any LinuxPTYRuntime
    private let maxSessions = 4
    private let maxBufferChars = 64 * 1024
    private let idleTimeoutSeconds: TimeInterval = 600
    private var sessions: [String: ManagedSession] = [:]

    public init(runtime: any LinuxPTYRuntime = LinuxPTYRuntimeRegistry.shared) {
        self.runtime = runtime
    }

    public func open(
        sessionID: String,
        cwd: String? = nil,
        environment: [String: String]? = nil
    ) async throws -> String {
        await pruneIdleSessions(forceAll: false)
        guard !sessionID.isEmpty else {
            throw ARM64GuestPTYProtocolError.invalidOwner
        }
        if sessions.count >= maxSessions {
            if let oldest = sessions.values.min(by: { $0.lastUsedAt < $1.lastUsedAt }) {
                await close(terminalID: oldest.terminalID)
            }
        }
        let validatedCwd = try ARM64GuestPTYCommandPolicy.validateWorkspaceCwd(cwd)
        let envPrefix = try ARM64GuestPTYCommandPolicy.buildEnvironmentPrefix(environment)
        let terminalID = "agt_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12).lowercased()
        guard let owner = ARM64GuestPTYOwner(kind: .bot, sessionID: sessionID, terminalID: terminalID) else {
            throw ARM64GuestPTYProtocolError.invalidOwner
        }
        let stream = try await runtime.openPTY(owner: owner, rows: 24, columns: 100, timeoutSeconds: 60)
        let managed = ManagedSession(terminalID: terminalID, sessionID: sessionID, owner: owner)
        sessions[terminalID] = managed
        managed.readerTask = Task { [weak self] in
            do {
                for try await event in stream {
                    await self?.handleEvent(event, terminalID: terminalID)
                }
                await self?.markExited(terminalID: terminalID, status: 0)
            } catch {
                await self?.markExited(terminalID: terminalID, status: -1)
            }
        }

        var initCmd = ARM64GuestPTYCommandPolicy.standardGuestEnvironmentPreamble()
        if !envPrefix.isEmpty { initCmd += envPrefix }
        if let guestCwd = validatedCwd {
            initCmd += "cd -- \(ARM64GuestPTYCommandPolicy.shellSingleQuote(guestCwd))\n"
        }
        let readyToken = "DSBOT_READY_" + UUID().uuidString.prefix(8)
        initCmd += "printf '\\n\(readyToken)\\n'\n"
        try await runtime.sendInput(Data(initCmd.utf8), owner: owner)
        _ = await waitForSentinel(terminalID: terminalID, sentinel: readyToken, timeoutSeconds: 15)
        managed.buffer = ""
        managed.lastUsedAt = Date()
        return terminalID
    }

    public func exec(
        terminalID: String,
        command rawCommand: String,
        timeoutSeconds: UInt64 = 60
    ) async throws -> (output: String, exitCode: Int32, timedOut: Bool) {
        guard let session = sessions[terminalID], session.alive else {
            throw ARM64GuestPTYProtocolError.guestRejected("Terminal session '\(terminalID)' is not active. Open a new session first.")
        }
        let command = try ARM64GuestPTYCommandPolicy.validate(rawCommand)
        let boundedTimeout = min(max(3, timeoutSeconds), 180)
        session.lastUsedAt = Date()
        session.buffer = ""
        let marker = "DSBOT_DONE_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(10)
        let payload = "\u{15}{\n\(command)\n} </dev/null\n__dsbot_rc=$?\nprintf '\\n\(marker):%d\\n' \"$__dsbot_rc\"\n"
        try await runtime.sendInput(Data(payload.utf8), owner: session.owner)

        let matched = await waitForSentinel(terminalID: terminalID, sentinel: "\(marker):", timeoutSeconds: boundedTimeout)
        let raw = session.buffer
        session.buffer = ""
        session.lastUsedAt = Date()
        if !matched {
            return (output: raw, exitCode: -1, timedOut: true)
        }
        if let range = raw.range(of: "\(marker):") {
            let outputPart = String(raw[..<range.lowerBound]).trimmingCharacters(in: .newlines)
            let tail = String(raw[range.upperBound...])
            let codeStr = tail.split(whereSeparator: { $0 == "\n" || $0 == "\r" || $0 == " " }).first.map(String.init) ?? "0"
            let rc = Int32(codeStr) ?? 0
            return (output: outputPart, exitCode: rc, timedOut: false)
        }
        return (output: raw, exitCode: 0, timedOut: false)
    }

    public func send(
        terminalID: String,
        input: String,
        waitMilliseconds: Int = 500
    ) async throws -> String {
        guard let session = sessions[terminalID], session.alive else {
            throw ARM64GuestPTYProtocolError.guestRejected("Terminal session '\(terminalID)' is not active.")
        }
        guard input.utf8.count <= 8_192 else {
            throw ARM64GuestPTYProtocolError.guestRejected("terminal_session input exceeds 8 KiB.")
        }
        session.lastUsedAt = Date()
        try await runtime.sendInput(Data(input.utf8), owner: session.owner)
        let clampedWait = max(50, min(waitMilliseconds, 10_000))
        try? await Task.sleep(nanoseconds: UInt64(clampedWait) * 1_000_000)
        let out = session.buffer
        session.buffer = ""
        session.lastUsedAt = Date()
        return out
    }

    public func read(terminalID: String) throws -> (output: String, alive: Bool) {
        guard let session = sessions[terminalID] else {
            throw ARM64GuestPTYProtocolError.guestRejected("Terminal session '\(terminalID)' not found.")
        }
        let out = session.buffer
        session.buffer = ""
        session.lastUsedAt = Date()
        return (out, session.alive)
    }

    @discardableResult
    public func close(terminalID: String) async -> Bool {
        guard let session = sessions.removeValue(forKey: terminalID) else { return false }
        session.alive = false
        session.readerTask?.cancel()
        try? await runtime.sendInput(Data([0x03, 0x04]), owner: session.owner)
        await runtime.closePTY(owner: session.owner)
        return true
    }

    @discardableResult
    public func closeAll() async -> Int {
        let ids = Array(sessions.keys)
        for id in ids {
            await close(terminalID: id)
        }
        return ids.count
    }

    @discardableResult
    public func closeOldestIfAny() async -> Bool {
        guard let oldest = sessions.values.min(by: { $0.lastUsedAt < $1.lastUsedAt }) else {
            return false
        }
        return await close(terminalID: oldest.terminalID)
    }

    public func list() -> [SessionInfo] {
        sessions.values.map {
            SessionInfo(
                terminalID: $0.terminalID,
                sessionID: $0.sessionID,
                createdAt: $0.createdAt,
                lastUsedAt: $0.lastUsedAt,
                alive: $0.alive
            )
        }.sorted { $0.createdAt < $1.createdAt }
    }

    public func pruneIdleSessions(forceAll: Bool) async {
        let now = Date()
        let toClose = sessions.values.filter { session in
            forceAll || !session.alive || now.timeIntervalSince(session.lastUsedAt) > idleTimeoutSeconds
        }.map(\.terminalID)
        for id in toClose {
            await close(terminalID: id)
        }
    }

    private func handleEvent(_ event: ARM64GuestPTYEvent, terminalID: String) {
        guard let session = sessions[terminalID] else { return }
        switch event {
        case .output(let data):
            let text = String(decoding: data, as: UTF8.self)
            session.buffer.append(text)
            if session.buffer.count > maxBufferChars {
                session.buffer = String(session.buffer.suffix(maxBufferChars))
            }
        case .exited(let status):
            session.alive = false
            session.exitStatus = status
        }
    }

    private func markExited(terminalID: String, status: Int32) {
        guard let session = sessions[terminalID] else { return }
        session.alive = false
        session.exitStatus = status
    }

    private func waitForSentinel(terminalID: String, sentinel: String, timeoutSeconds: UInt64) async -> Bool {
        let deadline = Date().addingTimeInterval(TimeInterval(timeoutSeconds))
        while Date() < deadline {
            guard let session = sessions[terminalID] else { return false }
            if session.buffer.contains(sentinel) {
                // Give a brief moment for the trailing exit code digits + newline to flush.
                try? await Task.sleep(nanoseconds: 40_000_000)
                return true
            }
            if !session.alive { return false }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return false
    }
}
