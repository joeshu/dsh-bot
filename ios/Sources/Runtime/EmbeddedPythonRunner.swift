import Foundation

/// Thread-safe Swift wrapper over `EmbeddedPythonBridge.c` (BeeWare `Python.xcframework`).
/// Provides isolated, bounded, cancellable native ARM64 CPython execution with zero WASM/JIT dependency.
public actor EmbeddedPythonRunner {
    public static let shared = EmbeddedPythonRunner()

    public static var isAvailable: Bool {
        dsbot_python_runtime_available() == 1
    }

    private struct ActiveKey: Hashable {
        let sessionID: String
        let turnID: String
    }

    private var activeKey: ActiveKey?

    private static func resolvePythonHome() -> (home: String?, missingReason: String?) {
        guard let frameworksURL = Bundle.main.privateFrameworksURL else {
            return (nil, "App Bundle 缺少 PrivateFrameworks 目录。")
        }
        let fw = frameworksURL.appendingPathComponent("Python.framework", isDirectory: true)
        let fm = FileManager.default
        guard fm.fileExists(atPath: fw.path) else {
            return (nil, "App Bundle 中缺少 Frameworks/Python.framework（请确认 Embed optional native Python.xcframework stdlib 构建阶段已执行）。")
        }
        let encodingsInit = fw
            .appendingPathComponent("lib", isDirectory: true)
            .appendingPathComponent("python3.15", isDirectory: true)
            .appendingPathComponent("encodings", isDirectory: true)
            .appendingPathComponent("__init__.py")
        guard fm.fileExists(atPath: encodingsInit.path) else {
            return (nil, "Frameworks/Python.framework 缺少 PEP 730 stdlib（lib/python3.15/encodings/__init__.py），请重新打包包含 stdlib 与 lib-dynload 的 Route C IPA。")
        }
        // m2: 只查 encodings 不够——扩展模块全丢时 encodings 还在，探针纯 Python 能过，
        // import _json/_socket 才会炸；PEP 730 使用 .fwork 重定向到顶层 Frameworks/pyext_*.framework。
        let dynloadDir = fw
            .appendingPathComponent("lib", isDirectory: true)
            .appendingPathComponent("python3.15", isDirectory: true)
            .appendingPathComponent("lib-dynload", isDirectory: true)
        let dynloadContents = (try? fm.contentsOfDirectory(atPath: dynloadDir.path)) ?? []
        guard dynloadContents.contains(where: { $0.hasSuffix(".fwork") || $0.hasSuffix(".so") }) else {
            return (nil, "Frameworks/Python.framework 缺少 PEP 730 lib-dynload 扩展模块（lib/python3.15/lib-dynload/*.fwork），请重新打包包含 68 个扩展模块的 Route C IPA。")
        }
        return (fw.path, nil)
    }

    /// Returns (and creates if needed) the persistent writable pure-Python site-packages directory.
    public static func resolvedSitePackagesURL() -> URL? {
        let fm = FileManager.default
        guard let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        let dir = appSupport
            .appendingPathComponent("DSBot", isDirectory: true)
            .appendingPathComponent("Python", isDirectory: true)
            .appendingPathComponent("site-packages", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    public func execute(
        code: String,
        sessionID: String,
        turnID: String,
        timeoutMilliseconds: Int = 45_000,
        workspace: URL? = nil,
        stateful: Bool = false,
        resetState: Bool = false
    ) async throws -> String {
        guard Self.isAvailable else {
            throw IPCFrameError.remoteError(
                code: -32000,
                message: "本机构建未链接原生 Python.xcframework（DSBOT_PYTHON_NATIVE_ENABLED=0）。请按 docs/PYTHON-XCFRAMEWORK-RUNBOOK.md 拉取 BeeWare Python-Apple-support 并启用静态链接。"
            )
        }
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, code.utf8.count <= 64_000, !code.unicodeScalars.contains(where: { $0.value == 0 }) else {
            throw IPCFrameError.remoteError(code: -32602, message: "Python 代码不能为空、不能包含 NUL，且不能超过 64 KiB。")
        }
        let resolvedHome = Self.resolvePythonHome()
        guard let pythonHome = resolvedHome.home else {
            throw IPCFrameError.remoteError(
                code: -32000,
                message: resolvedHome.missingReason ?? "App Bundle 中缺少 Python.framework 或 PEP 730 stdlib。"
            )
        }

        let key = ActiveKey(sessionID: sessionID, turnID: turnID)
        activeKey = key
        defer {
            if activeKey == key { activeKey = nil }
        }

        let boundedTimeout = Int32(max(1_000, min(timeoutMilliseconds, 180_000)))
        let workspacePath: String = {
            guard let ws = workspace else { return "" }
            let filesDir = ws.appendingPathComponent("files", isDirectory: true)
            try? FileManager.default.createDirectory(at: filesDir, withIntermediateDirectories: true)
            return filesDir.path
        }()
        let sitePackagesPath = Self.resolvedSitePackagesURL()?.path ?? ""
        let statefulFlag: Int32 = stateful ? 1 : 0
        let resetFlag: Int32 = resetState ? 1 : 0

        let execution: (output: String, error: String?, exitCode: Int32) = await Task.detached(priority: .userInitiated) {
            let utf8 = Array(code.utf8)
            let res = utf8.withUnsafeBufferPointer { buf -> DSBotPythonResult in
                pythonHome.withCString { homePtr in
                    workspacePath.withCString { wsPtr in
                        sitePackagesPath.withCString { spPtr in
                            sessionID.withCString { sidPtr in
                                dsbot_execute_python_session(
                                    UnsafeRawPointer(buf.baseAddress)?.assumingMemoryBound(to: CChar.self),
                                    utf8.count,
                                    boundedTimeout,
                                    homePtr,
                                    wsPtr,
                                    spPtr,
                                    sidPtr,
                                    statefulFlag,
                                    resetFlag
                                )
                            }
                        }
                    }
                }
            }
            defer { dsbot_free_python_result(res) }
            let outStr = res.output.map { String(cString: $0) } ?? ""
            let errStr = res.error.map { String(cString: $0) }
            return (outStr, errStr, res.exit_code)
        }.value

        if let err = execution.error, !err.isEmpty {
            let combined = execution.output.isEmpty ? err : "\(execution.output)\n\(err)"
            throw IPCFrameError.remoteError(code: -32000, message: combined)
        }
        return execution.output.isEmpty ? "(无输出)" : execution.output
    }

    public func cancel(sessionID: String, turnID: String) async {
        let key = ActiveKey(sessionID: sessionID, turnID: turnID)
        if activeKey == nil || activeKey == key {
            dsbot_cancel_python_execution()
        }
    }

    /// Best-effort non-blocking GC relief invoked by TriEngineMemoryArbiter under Jetsam pressure.
    public func triggerMemoryRelief(clearSessions: Bool) async {
        guard Self.isAvailable else { return }
        let flag: Int32 = clearSessions ? 1 : 0
        await Task.detached(priority: .utility) {
            dsbot_python_gc(flag)
        }.value
    }
}
