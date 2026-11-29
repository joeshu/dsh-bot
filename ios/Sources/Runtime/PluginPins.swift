// Ported and adapted from Fish Pocket (https://github.com/imsai-sh/fish-pocket)
// Original file: fish-pocket/app/DshIOS/Core/PluginPins.swift
// Copyright (c) 2026 imsai-sh — MIT License
// Adapted for DS-Bot: reads staged `DSHRuntime/ios-host-package/pins.json` from the app bundle
// (with fallback to pinned `dsh-image-gen: 0.11.4`), uses DS Bot wording, and supports iOS 16.4+.

import Foundation

/// Plugins the app keeps at one tested version (`pins.json`, shipped inside `DSHRuntime/ios-host-package/`).
/// The engine refuses every other version; the app reads the same file to surface a clear explanation.
public enum PluginPins {
    private static let fallbackVersions: [String: String] = [
        "dsh-image-gen": "0.11.4",
    ]

    private static let versions: [String: String] = {
        let bundled = Bundle.main.url(
            forResource: "pins",
            withExtension: "json",
            subdirectory: "DSHRuntime/ios-host-package"
        )
        guard let url = bundled,
              let data = try? Data(contentsOf: url),
              let pins = try? JSONSerialization.jsonObject(with: data) as? [String: [String: Any]] else {
            return fallbackVersions
        }
        let parsed = pins.compactMapValues { $0["version"] as? String }
        return parsed.isEmpty ? fallbackVersions : parsed
    }()

    /// The version a pinned package is kept at; nil for any other package.
    public static func version(of package: String) -> String? {
        versions[package]
    }

    /// The note for installing `version` of `package`, when the app keeps it at another one.
    public static func note(package: String, version: String) -> String? {
        guard let pinned = self.version(of: package), version != pinned else { return nil }
        return "DS Bot 目前固定使用 \(package) \(pinned)，不能安装 \(version)。"
    }

    /// Translates the engine's `pinRefusal` text into a user-facing Chinese sentence.
    public static func refusal(_ text: String?) -> String? {
        guard let text else { return nil }
        let pattern = "^(\\S+) is pinned to (\\S+) in DS Bot; (.+) cannot be installed\\.$"
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length)),
              match.numberOfRanges == 4,
              let r1 = Range(match.range(at: 1), in: text),
              let r2 = Range(match.range(at: 2), in: text),
              let r3 = Range(match.range(at: 3), in: text) else {
            return nil
        }
        let pkg = String(text[r1])
        let ver = String(text[r2])
        let rawWanted = String(text[r3])
        let wanted = rawWanted == "default branch" ? "默认分支" : rawWanted
        return "DS Bot 目前固定使用 \(pkg) \(ver)，不能安装 \(wanted)。"
    }
}
