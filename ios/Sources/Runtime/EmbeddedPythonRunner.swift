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
        let execution = try await executeDetailed(
            code: code,
            sessionID: sessionID,
            turnID: turnID,
            timeoutMilliseconds: timeoutMilliseconds,
            workspace: workspace,
            stateful: stateful,
            resetState: resetState
        )
        if let err = execution.error, !err.isEmpty {
            let combined = execution.output.isEmpty ? err : "\(execution.output)\n\(err)"
            throw IPCFrameError.remoteError(code: -32000, message: combined)
        }
        return execution.output.isEmpty ? "(无输出)" : execution.output
    }

    /// Runs Python and returns structured `(output, error, exitCode)` without throwing `-32000`
    /// on normal Python runtime exceptions, so callers can present clean tracebacks instead of
    /// confusing them with IPC bridge crashes.
    public func executeDetailed(
        code: String,
        sessionID: String,
        turnID: String,
        timeoutMilliseconds: Int = 45_000,
        workspace: URL? = nil,
        stateful: Bool = false,
        resetState: Bool = false
    ) async throws -> (output: String, error: String?, exitCode: Int32) {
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
        Self.ensureToolkitInstalled(sitePackagesPath: sitePackagesPath)
        let statefulFlag: Int32 = stateful ? 1 : 0
        let resetFlag: Int32 = resetState ? 1 : 0

        return await Task.detached(priority: .userInitiated) {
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

    private static let toolkitVersionMarker = "# dsbot_toolkit v2"

    /// Idempotently writes the pure-Python `dsbot_toolkit.py` helper module into `site-packages/`
    /// so `python_exec` and `python_job_start` have zero-dependency host HTTP/HTTPS, DNS, concurrent
    /// TCP/HTTP probing, `/workspace` path mapping, and local timezone helpers out of the box.
    public static func ensureToolkitInstalled(sitePackagesPath: String) {
        guard !sitePackagesPath.isEmpty else { return }
        let targetURL = URL(fileURLWithPath: sitePackagesPath, isDirectory: true)
            .appendingPathComponent("dsbot_toolkit.py")
        if let existing = try? String(contentsOf: targetURL, encoding: .utf8),
           existing.contains(toolkitVersionMarker) {
            return
        }
        let source = """
        \(toolkitVersionMarker)
        import concurrent.futures
        import datetime
        import os
        import re
        import socket
        import ssl
        import urllib.error
        import urllib.request

        WORKSPACE = os.environ.get("WORKSPACE") or os.getcwd()

        def resolve_path(p="."):
            raw = str(p or ".").strip() or "."
            if raw == "/workspace":
                return WORKSPACE
            if raw.startswith("/workspace/"):
                raw = raw[len("/workspace/"):]
            elif raw.startswith("files/"):
                raw = raw[len("files/"):]
            return raw if os.path.isabs(raw) else os.path.join(WORKSPACE, raw)

        def local_time():
            return datetime.datetime.now().astimezone().isoformat(timespec="seconds")

        def dns_resolve(host):
            infos = socket.getaddrinfo(str(host), None)
            addrs = sorted({info[4][0] for info in infos if info and len(info) > 4})
            return {"host": str(host), "addresses": addrs}

        def _build_ssl_context(verify=True):
            if not verify:
                return ssl._create_unverified_context()
            cafile = os.environ.get("SSL_CERT_FILE") or None
            if not cafile:
                try:
                    import certifi
                    cafile = certifi.where()
                except Exception:
                    cafile = "/etc/ssl/cert.pem" if os.path.exists("/etc/ssl/cert.pem") else None
            return ssl.create_default_context(cafile=cafile) if cafile else ssl.create_default_context()

        def http_request(url, method="GET", headers=None, data=None, timeout=15, verify=True, max_bytes=262144):
            req_headers = {"User-Agent": "DS-Bot-iOS/2.6 Python-Toolkit"}
            if isinstance(headers, dict):
                req_headers.update(headers)
            payload = data.encode("utf-8") if isinstance(data, str) else data
            req = urllib.request.Request(str(url), data=payload, headers=req_headers, method=str(method or "GET").upper())
            ctx = _build_ssl_context(verify=verify)
            try:
                with urllib.request.urlopen(req, timeout=float(timeout), context=ctx) as resp:
                    raw = resp.read(int(max_bytes))
                    return {
                        "ok": True,
                        "status": resp.status,
                        "url": resp.geturl(),
                        "headers": dict(resp.headers.items()),
                        "body": raw.decode("utf-8", errors="replace"),
                    }
            except urllib.error.HTTPError as exc:
                raw = exc.read(int(max_bytes)) if hasattr(exc, "read") else b""
                return {
                    "ok": False,
                    "status": exc.code,
                    "url": str(url),
                    "headers": dict(exc.headers.items()) if exc.headers else {},
                    "body": raw.decode("utf-8", errors="replace"),
                    "error": str(exc),
                }
            except Exception as exc:
                err_str = str(exc)
                out = {"ok": False, "status": 0, "url": str(url), "headers": {}, "body": "", "error": err_str}
                if verify and ("CERTIFICATE_VERIFY_FAILED" in err_str or "SSLCertVerificationError" in err_str):
                    out["tls_verify_failed"] = True
                    out["hint"] = "Install certifi via python_pkg or pass verify=False explicitly if behind a local MITM proxy."
                return out

        def http_head(url, headers=None, timeout=10, verify=True):
            return http_request(url, method="HEAD", headers=headers, timeout=timeout, verify=verify, max_bytes=0)

        def dir_probe(base_url, paths, timeout=8, concurrency=10, verify=True):
            base = str(base_url).rstrip("/")
            path_list = [("/" + str(p).lstrip("/")) for p in paths if str(p).strip()]
            def _probe(rel):
                res = http_request(base + rel, method="GET", timeout=timeout, verify=verify, max_bytes=8192)
                m = re.search(r"<title[^>]*>(.*?)</title>", res.get("body", ""), re.I | re.S)
                title = re.sub(r"\\s+", " ", m.group(1)).strip()[:120] if m else ""
                return {"path": rel, "status": res.get("status", 0), "length": len(res.get("body", "")), "title": title}
            workers = max(1, min(int(concurrency), len(path_list) or 1, 20))
            with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as pool:
                rows = list(pool.map(_probe, path_list))
            return {"base_url": base, "checked": len(rows), "hits": [r for r in rows if r["status"] and r["status"] != 404], "results": rows}

        def tcp_probe(host, ports, timeout=2.0, concurrency=20, grab_banner=False):
            port_list = [int(p) for p in ports if 1 <= int(p) <= 65535]
            def _check(port):
                try:
                    with socket.create_connection((str(host), port), timeout=float(timeout)) as sock:
                        banner = ""
                        if grab_banner:
                            sock.settimeout(min(1.0, float(timeout)))
                            try:
                                banner = sock.recv(256).decode("utf-8", errors="replace").strip()
                            except Exception:
                                banner = ""
                        return {"port": port, "open": True, "banner": banner}
                except Exception:
                    return None
            open_ports = []
            workers = max(1, min(int(concurrency), len(port_list) or 1, 64))
            with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as pool:
                for res in pool.map(_check, port_list):
                    if res:
                        open_ports.append(res)
            open_ports.sort(key=lambda item: item["port"])
            return {"host": str(host), "checked": len(port_list), "open": open_ports}
        """
        try? FileManager.default.createDirectory(atPath: sitePackagesPath, withIntermediateDirectories: true)
        try? source.write(to: targetURL, atomically: true, encoding: .utf8)
    }
}
