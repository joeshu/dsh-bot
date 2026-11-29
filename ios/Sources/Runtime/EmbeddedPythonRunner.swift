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

    private static func resolvePythonHome() -> String? {
        guard let frameworksURL = Bundle.main.privateFrameworksURL else { return nil }
        let fw = frameworksURL.appendingPathComponent("Python.framework", isDirectory: true)
        if FileManager.default.fileExists(atPath: fw.path) {
            return fw.path
        }
        return nil
    }

    public func execute(
        code: String,
        sessionID: String,
        turnID: String,
        timeoutMilliseconds: Int = 45_000,
        workspace: URL? = nil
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
        guard let pythonHome = Self.resolvePythonHome() else {
            throw IPCFrameError.remoteError(
                code: -32000,
                message: "App Bundle 中缺少 Frameworks/Python.framework（请确认 Embed optional native Python.xcframework stdlib 构建阶段已执行）。"
            )
        }

        let key = ActiveKey(sessionID: sessionID, turnID: turnID)
        activeKey = key
        defer {
            if activeKey == key { activeKey = nil }
        }

        let boundedTimeout = Int32(max(1_000, min(timeoutMilliseconds, 120_000)))
        let workspacePath = workspace?.appendingPathComponent("files", isDirectory: true).path ?? ""

        let execution: (output: String, error: String?, exitCode: Int32) = await Task.detached(priority: .userInitiated) {
            let utf8 = Array(code.utf8)
            let res = utf8.withUnsafeBufferPointer { buf -> DSBotPythonResult in
                pythonHome.withCString { homePtr in
                    workspacePath.withCString { wsPtr in
                        dsbot_execute_python(
                            UnsafeRawPointer(buf.baseAddress)?.assumingMemoryBound(to: CChar.self),
                            utf8.count,
                            boundedTimeout,
                            homePtr,
                            wsPtr
                        )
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
}
