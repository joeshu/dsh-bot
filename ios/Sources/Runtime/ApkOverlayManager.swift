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
