import Compression
import CryptoKit
import Foundation

public struct SignedApkOverlayDescriptor: Codable, Sendable, Equatable, Identifiable {
    public var id: String { "\(name)@\(version)" }
    public let name: String
    public let version: String
    public let sha256: String
    public let alpineRsaKeyId: String
    public let dependencies: [String]
    public let riskTier: String
    public let estimatedDiskMB: Double
}

public enum ApkOverlayError: Error, LocalizedError {
    case unsignedOrUnpinned(String)
    case digestMismatch(expected: String, actual: String)
    case overlayNotFound(String)

    public var errorDescription: String? {
        switch self {
        case .unsignedOrUnpinned(let name):
            return "Alpine APK \(name) 尚未完成签名与 SHA-256 锁定，拒绝装载。"
        case .digestMismatch(let expected, let actual):
            return "Alpine APK SHA-256 校验失败（期望 \(expected.prefix(12))…，实际 \(actual.prefix(12))…）。"
        case .overlayNotFound(let id):
            return "未找到叠加层目录 \(id)。"
        }
    }
}

/// P1-2: Manages read-only Alpine APK overlays under `ish-overlays/<pkg>-<ver>/`
/// without mutating the base minirootfs, with cross-session reference counting
/// and zero-residual uninstall.
@MainActor
public final class ApkOverlayManager: ObservableObject {
    @Published public private(set) var mountedOverlays: [String: Set<String>] = [:] // overlayId -> sessionIds

    private let overlayRootURL: URL
    private let fileManager: FileManager

    public init(appSupportURL: URL, fileManager: FileManager = .default) {
        self.overlayRootURL = appSupportURL.appendingPathComponent("ish-overlays", isDirectory: true)
        self.fileManager = fileManager
    }

    public func verifyDigest(data: Data, expectedSHA256: String) throws {
        let trimmed = expectedSHA256.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard trimmed.count == 64 else {
            throw ApkOverlayError.unsignedOrUnpinned(trimmed)
        }
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard digest == trimmed else {
            throw ApkOverlayError.digestMismatch(expected: trimmed, actual: digest)
        }
    }

    public func acquire(descriptor: SignedApkOverlayDescriptor, payloadData: Data?, forSession sessionId: String) throws -> URL {
        guard !descriptor.alpineRsaKeyId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ApkOverlayError.unsignedOrUnpinned(descriptor.name)
        }
        if let payloadData {
            try verifyDigest(data: payloadData, expectedSHA256: descriptor.sha256)
        } else if descriptor.sha256.count != 64 {
            throw ApkOverlayError.unsignedOrUnpinned(descriptor.name)
        }

        try fileManager.createDirectory(at: overlayRootURL, withIntermediateDirectories: true)
        let targetDir = overlayRootURL.appendingPathComponent("\(descriptor.name)-\(descriptor.version)", isDirectory: true)
        if !fileManager.fileExists(atPath: targetDir.path) {
            let stagingDir = overlayRootURL.appendingPathComponent(".staging-\(UUID().uuidString)", isDirectory: true)
            try fileManager.createDirectory(at: stagingDir, withIntermediateDirectories: true)
            defer { try? fileManager.removeItem(at: stagingDir) }
            if let payloadData {
                let archiveURL = stagingDir.appendingPathComponent("payload.apk")
                try payloadData.write(to: archiveURL, options: .atomic)
            }
            try fileManager.moveItem(at: stagingDir, to: targetDir)
        }

        var refs = mountedOverlays[descriptor.id] ?? []
        refs.insert(sessionId)
        mountedOverlays[descriptor.id] = refs
        return targetDir
    }

    public func release(overlayId: String, forSession sessionId: String) -> Int {
        guard var refs = mountedOverlays[overlayId] else { return 0 }
        refs.remove(sessionId)
        mountedOverlays[overlayId] = refs
        return refs.count
    }

    /// Removes all zero-reference overlay directories cleanly with zero base-rootfs mutation.
    @discardableResult
    public func evictZeroRefOverlays() -> [String] {
        var removed: [String] = []
        for (overlayId, refs) in mountedOverlays where refs.isEmpty {
            let folderName = overlayId.replacingOccurrences(of: "@", with: "-")
            let dir = overlayRootURL.appendingPathComponent(folderName, isDirectory: true)
            try? fileManager.removeItem(at: dir)
            mountedOverlays.removeValue(forKey: overlayId)
            removed.append(overlayId)
        }
        return removed
    }
}

/// Host-side Alpine Linux aarch64 APK downloader + offline iSH guest installer.
/// Because iSH guest has no working outbound network, iOS host URLSession downloads
/// the requested `.apk` packages (and their pinned/declared dependencies) from
/// `dl-cdn.alpinelinux.org` into `files/.apk-cache/` (`/workspace/.apk-cache/`),
/// then runs `apk add --no-network --allow-untrusted` inside iSH so Alpine's fakefs
/// and SQLite `meta.db` install them natively and persistently.
public enum HostAlpineAPKInstaller {
    public struct InstallResult: Sendable {
        public let installed: [String]
        public let cachedFiles: [String]
        public let output: String
    }

    public static let alpineBranch = "v3.23"
    public static let defaultToolboxPackages = ["jq", "ripgrep", "sqlite", "file", "patch", "diffutils"]

    /// Curated Alpine v3.23 aarch64 package -> direct non-baseline dependencies fallback.
    private static let knownDependencies: [String: [String]] = [
        "jq": ["oniguruma"],
        "ripgrep": ["libgcc", "pcre2"],
        "sqlite": ["sqlite-libs", "readline", "libncursesw", "ncurses-terminfo-base"],
        "git": ["libcurl", "libexpat", "pcre2", "nghttp2-libs", "brotli-libs", "libidn2", "libunistring", "libpsl", "zstd-libs", "c-ares"],
        "curl": ["libcurl", "nghttp2-libs", "brotli-libs", "libidn2", "libunistring", "libpsl", "zstd-libs", "c-ares"],
        "file": ["libmagic"],
        "openssl": [],
        "patch": [],
        "diffutils": [],
        "bc": ["readline", "libncursesw", "ncurses-terminfo-base"],
        "tree": [],
    ]

    /// Base packages / virtuals already provided by the embedded Alpine rootfs.
    private static let baseRootfsProvides: Set<String> = [
        "so:libc.musl-aarch64.so.1", "musl", "busybox", "/bin/sh", "alpine-baselayout",
        "alpine-baselayout-data", "alpine-keys", "apk-tools", "scanelf", "libc-utils",
    ]

    /// Downloads the requested Alpine aarch64 packages + full transitive dependencies into `files/.apk-cache/`
    /// via iOS host `URLSession`, then installs them offline inside iSH.
    public static func install(
        packages rawPackages: [String],
        workspaceFilesURL: URL,
        sessionID: String = "apk-install"
    ) async throws -> InstallResult {
        let requested = rawPackages
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty && $0.range(of: #"^[a-z0-9._+-]{1,48}$"#, options: .regularExpression) != nil }
        guard !requested.isEmpty else {
            throw ARM64GuestPTYProtocolError.guestRejected("请至少指定一个有效的 Alpine 软件包名（如 jq、ripgrep、sqlite、git）。")
        }

        let cacheDir = workspaceFilesURL.appendingPathComponent(".apk-cache", isDirectory: true)
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)

        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 20
        cfg.timeoutIntervalForResource = 60
        let session = URLSession(configuration: cfg)
        defer { session.invalidateAndCancel() }

        // Resolve exact package filenames + D:/p: dependency graph from Alpine v3.23 main/community APKINDEX via host.
        let index = try await fetchPackageIndex(session: session)

        // Expand transitive dependencies in topological order (deps first), capped at 36 packages for safety.
        var ordered: [String] = []
        var seen: Set<String> = []
        let maxPackages = 36
        func addWithDeps(_ pkgName: String) {
            guard ordered.count < maxPackages else { return }
            let resolved = index.entries[pkgName] != nil ? pkgName : (index.provides[pkgName] ?? pkgName)
            guard !baseRootfsProvides.contains(resolved), seen.insert(resolved).inserted else { return }
            for dep in knownDependencies[resolved] ?? [] {
                addWithDeps(dep)
            }
            if let entry = index.entries[resolved] {
                for rawDep in entry.depends {
                    let depToken = stripVersionConstraint(rawDep)
                    guard !depToken.isEmpty, !depToken.hasPrefix("!"), !baseRootfsProvides.contains(depToken) else { continue }
                    if let provider = index.entries[depToken] != nil ? depToken : index.provides[depToken] {
                        addWithDeps(provider)
                    }
                }
            }
            if ordered.count < maxPackages {
                ordered.append(resolved)
            }
        }
        for pkg in requested { addWithDeps(pkg) }

        var downloadedNames: [String] = []
        var missingNames: [String] = []

        for pkg in ordered {
            guard let entry = index.entries[pkg] else {
                missingNames.append(pkg)
                continue
            }
            let localURL = cacheDir.appendingPathComponent(entry.filename)
            if !FileManager.default.fileExists(atPath: localURL.path) {
                let (data, resp) = try await session.data(from: entry.url)
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                guard code == 200, !data.isEmpty, data.count <= 32 * 1024 * 1024 else {
                    throw ARM64GuestPTYProtocolError.guestRejected("宿主下载 \(entry.filename) 失败（HTTP \(code)）。")
                }
                try data.write(to: localURL, options: .atomic)
            }
            downloadedNames.append(entry.filename)
        }

        guard !downloadedNames.isEmpty else {
            throw ARM64GuestPTYProtocolError.guestRejected("未在 Alpine \(alpineBranch) aarch64 仓库中找到包：\(missingNames.joined(separator: ", "))。")
        }

        let guestPaths = downloadedNames.map { "/workspace/.apk-cache/\($0)" }.joined(separator: " ")
        let installCmd = "apk add --no-network --allow-untrusted \(guestPaths)"
        let res = try await ARM64GuestPTYCommandRunner.shared.execute(
            command: installCmd,
            sessionID: sessionID,
            turnID: "apk-\(Int(Date().timeIntervalSince1970))",
            timeoutSeconds: 90
        )
        var note = res.output
        if !missingNames.isEmpty {
            note += "\n[提示] 未在索引中匹配到的包：\(missingNames.joined(separator: ", "))"
        }
        return InstallResult(installed: requested, cachedFiles: downloadedNames, output: note)
    }

    private struct IndexEntry {
        let filename: String
        let url: URL
        let depends: [String]
    }

    private struct PackageIndex {
        let entries: [String: IndexEntry]
        let provides: [String: String]
    }

    private static func stripVersionConstraint(_ token: String) -> String {
        for sep in ["=", "<", ">", "~"] {
            if let idx = token.firstIndex(of: Character(sep)) {
                return String(token[..<idx])
            }
        }
        return token
    }

    /// Fetches Alpine `APKINDEX.tar.gz` from `main` and `community` repositories via host URLSession
    /// and extracts `P:<name>`, `V:<version>`, `D:<depends>`, and `p:<provides>` for aarch64.
    private static func fetchPackageIndex(session: URLSession) async throws -> PackageIndex {
        var entries: [String: IndexEntry] = [:]
        var provides: [String: String] = [:]
        for repo in ["main", "community"] {
            let base = "https://dl-cdn.alpinelinux.org/alpine/\(alpineBranch)/\(repo)/aarch64"
            guard let indexURL = URL(string: "\(base)/APKINDEX.tar.gz") else { continue }
            let (gzData, resp) = try await session.data(from: indexURL)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard code == 200, !gzData.isEmpty else { continue }
            if let indexText = decompressAPKIndex(gzData) {
                var curName: String?
                var curVer: String?
                var curDeps: [String] = []
                var curProvides: [String] = []
                for rawLine in indexText.split(separator: "\n", omittingEmptySubsequences: false) {
                    if rawLine.isEmpty {
                        if let n = curName, let v = curVer, entries[n] == nil,
                           let pkgURL = URL(string: "\(base)/\(n)-\(v).apk") {
                            entries[n] = IndexEntry(filename: "\(n)-\(v).apk", url: pkgURL, depends: curDeps)
                            for prov in curProvides {
                                let key = stripVersionConstraint(prov)
                                if !key.isEmpty && provides[key] == nil {
                                    provides[key] = n
                                }
                            }
                        }
                        curName = nil
                        curVer = nil
                        curDeps = []
                        curProvides = []
                    } else if rawLine.hasPrefix("P:") {
                        curName = String(rawLine.dropFirst(2))
                    } else if rawLine.hasPrefix("V:") {
                        curVer = String(rawLine.dropFirst(2))
                    } else if rawLine.hasPrefix("D:") {
                        curDeps = rawLine.dropFirst(2).split(separator: " ").map(String.init)
                    } else if rawLine.hasPrefix("p:") {
                        curProvides = rawLine.dropFirst(2).split(separator: " ").map(String.init)
                    }
                }
            }
        }
        return PackageIndex(entries: entries, provides: provides)
    }

    /// Extracts the `APKINDEX` text entry from an Alpine `APKINDEX.tar.gz` (concatenated gzip streams).
    private static func decompressAPKIndex(_ gzData: Data) -> String? {
        // Alpine APKINDEX.tar.gz contains 2 concatenated gzip streams (signature + data tar).
        // Scan for gzip magic 0x1f 0x8b and inflate each member via zlib, then locate "APKINDEX" in tar.
        let bytes = [UInt8](gzData)
        var offsets: [Int] = []
        for i in 0..<(max(0, bytes.count - 10)) {
            if bytes[i] == 0x1f && bytes[i + 1] == 0x8b && bytes[i + 2] == 0x08 {
                offsets.append(i)
            }
        }
        for start in offsets.reversed() {
            let slice = Data(bytes[start...])
            if let tar = gunzipSingleMember(slice), let text = extractTarEntry(named: "APKINDEX", from: tar) {
                return text
            }
        }
        return nil
    }

    private static func gunzipSingleMember(_ data: Data) -> Data? {
        guard data.count > 18 else { return nil }
        let b = [UInt8](data)
        guard b[0] == 0x1f, b[1] == 0x8b, b[2] == 0x08 else { return nil }
        let flg = b[3]
        var pos = 10
        if (flg & 0x04) != 0 {
            guard pos + 2 <= b.count else { return nil }
            let xlen = Int(b[pos]) | (Int(b[pos + 1]) << 8)
            pos += 2 + xlen
        }
        if (flg & 0x08) != 0 {
            while pos < b.count && b[pos] != 0 { pos += 1 }
            pos += 1
        }
        if (flg & 0x10) != 0 {
            while pos < b.count && b[pos] != 0 { pos += 1 }
            pos += 1
        }
        if (flg & 0x02) != 0 { pos += 2 }
        guard pos < b.count - 8 else { return nil }
        let rawDeflate = Array(b[pos..<(b.count - 8)])
        var capacity = max(rawDeflate.count * 6, 262_144)
        let maxCapacity = 16 * 1024 * 1024
        while capacity <= maxCapacity {
            var out = [UInt8](repeating: 0, count: capacity)
            let decoded = rawDeflate.withUnsafeBufferPointer { srcPtr -> Int in
                guard let base = srcPtr.baseAddress else { return 0 }
                return compression_decode_buffer(&out, capacity, base, rawDeflate.count, nil, COMPRESSION_ZLIB)
            }
            if decoded > 0 && decoded < capacity {
                return Data(out[0..<decoded])
            }
            capacity *= 2
        }
        return nil
    }

    private static func extractTarEntry(named target: String, from tar: Data) -> String? {
        let bytes = [UInt8](tar)
        var offset = 0
        while offset + 512 <= bytes.count {
            let nameBytes = bytes[offset..<(offset + 100)].prefix { $0 != 0 }
            let name = String(decoding: nameBytes, as: UTF8.self)
            let sizeBytes = bytes[(offset + 124)..<(offset + 136)].prefix { $0 != 0 && $0 != 32 }
            let sizeStr = String(decoding: sizeBytes, as: UTF8.self)
            let size = Int(sizeStr, radix: 8) ?? 0
            offset += 512
            if name.isEmpty && size == 0 { break }
            if name == target || name == "./\(target)" {
                guard offset + size <= bytes.count else { return nil }
                return String(decoding: bytes[offset..<(offset + size)], as: UTF8.self)
            }
            let padded = ((size + 511) / 512) * 512
            offset += padded
        }
        return nil
    }
}
