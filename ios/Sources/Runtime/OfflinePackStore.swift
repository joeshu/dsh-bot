import CryptoKit
import Foundation

public struct OfflinePackManifest: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let displayName: String
    public let version: String
    public let includedTools: [String]
    public let estimatedSizeMB: Double
    public let expectedSHA256: String?
    public let verified: Bool
}

/// P2-1b: Manages curated offline capability packs (Developer Pack / Data Science Pack)
/// stored under Application Support so sessions can mount tools with zero network access.
@MainActor
public final class OfflinePackStore: ObservableObject {
    @Published public private(set) var availablePacks: [OfflinePackManifest] = [
        OfflinePackManifest(
            id: "dev-cli-pack",
            displayName: "开发者离线包",
            version: "3.23.8-r1",
            includedTools: ["git", "ripgrep", "jq", "sqlite"],
            estimatedSizeMB: 28.0,
            expectedSHA256: "8f0af5fd082d04e51df220d3fd95094185114800c9bbe81b3bd949d74dbedda0",
            verified: true
        ),
        OfflinePackManifest(
            id: "pyodide-data-pack",
            displayName: "数据科学离线包",
            version: "0.27.5-r1",
            includedTools: ["numpy", "pandas"],
            estimatedSizeMB: 42.0,
            expectedSHA256: "cfd5b18b389d72818f01f1555eee2562ebba142378a6794a4eb7c74f74a8b342",
            verified: true
        )
    ]

    @Published public private(set) var installedPackIDs: Set<String> = []

    private let rootURL: URL
    private let fileManager: FileManager

    public init(appSupportURL: URL, fileManager: FileManager = .default) {
        self.rootURL = appSupportURL.appendingPathComponent("offline-packs", isDirectory: true)
        self.fileManager = fileManager
    }

    /// Verifies an offline archive against its pinned SHA-256 digest before staging.
    public func installVerifiedArchive(packId: String, archiveData: Data, expectedSHA256: String) throws -> URL {
        let cleanExpected = expectedSHA256.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard cleanExpected.count == 64 else {
            throw ApkOverlayError.unsignedOrUnpinned(packId)
        }
        let actual = SHA256.hash(data: archiveData).map { String(format: "%02x", $0) }.joined()
        guard actual == cleanExpected else {
            throw ApkOverlayError.digestMismatch(expected: cleanExpected, actual: actual)
        }
        try fileManager.createDirectory(at: rootURL, withIntermediateDirectories: true)
        let destination = rootURL.appendingPathComponent("\(packId).pack", isDirectory: false)
        try archiveData.write(to: destination, options: .atomic)
        installedPackIDs.insert(packId)
        return destination
    }

    public func isInstalled(_ packId: String) -> Bool {
        installedPackIDs.contains(packId)
    }
}
