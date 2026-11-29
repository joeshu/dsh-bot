// Ported and adapted from Fish Pocket (https://github.com/imsai-sh/fish-pocket)
// Original file: fish-pocket/app/DshIOS/ShortcutIntents.swift
// Copyright (c) 2026 imsai-sh — MIT License
// Adapted for DS-Bot: uses App Group `group.io.github.dsbot.shared` when signed and available,
// with graceful fallback to Application Support for unsigned IPAs (CODE_SIGNING_ALLOWED: NO);
// private bots (`isPrivate == true`) are strictly excluded from the shortcut index.

import AppIntents
import Foundation

/// Lightweight bot index shared with Shortcuts and Siri without booting the Node engine.
public struct ShortcutTargets: Codable, Sendable {
    public struct Bot: Codable, Identifiable, Equatable, Sendable {
        public let id: String
        public let name: String
        public let role: String

        public init(id: String, name: String, role: String) {
            self.id = id
            self.name = name
            self.role = role
        }
    }

    public var bots: [Bot]
    public var updatedAt: Date

    public init(bots: [Bot] = [], updatedAt: Date = Date()) {
        self.bots = bots
        self.updatedAt = updatedAt
    }

    /// App Group identifier for signed builds (must match `ios/project.yml` entitlements when enabled).
    public static let appGroupIdentifier = "group.io.github.dsbot.shared"
    private static let fileName = "shortcut-targets.json"

    /// Resolves the App Group container first; degrades cleanly to Application Support on unsigned IPAs.
    public static func storageURL(createDirectory: Bool = false) -> URL? {
        let fm = FileManager.default
        let baseDir: URL?
        if let groupURL = fm.containerURL(forSecurityApplicationGroupIdentifier: appGroupIdentifier) {
            baseDir = groupURL.appendingPathComponent("dsbot-shortcuts", isDirectory: true)
        } else if let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            baseDir = appSupport.appendingPathComponent("dsbot-shortcuts", isDirectory: true)
        } else {
            baseDir = nil
        }
        guard let dir = baseDir else { return nil }
        if createDirectory {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir.appendingPathComponent(fileName)
    }

    /// Reads the latest index safely; never throws or crashes when missing (e.g. unsigned IPA before first launch).
    public static func read() -> ShortcutTargets {
        guard let url = storageURL(createDirectory: false),
              let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(ShortcutTargets.self, from: data) else {
            return ShortcutTargets()
        }
        return decoded
    }

    /// Writes non-private bots atomically so Siri/Shortcuts can list them without starting the engine.
    public static func write(bots: [Bot]) {
        guard let url = storageURL(createDirectory: true) else { return }
        let payload = ShortcutTargets(bots: bots, updatedAt: Date())
        guard let data = try? JSONEncoder().encode(payload) else { return }
        try? data.write(to: url, options: .atomic)
    }
}

/// Bridge from App Intents into `MainTabView` once the app is foregrounded.
public enum DSBotIntentAction: Equatable, Sendable {
    case newConversation
    case bot(String)
    case webWorkbench
    case usage
}

@MainActor
public enum DSBotIntentBridge {
    public static var onOpen: ((DSBotIntentAction) -> Void)?
    public static var pendingAction: DSBotIntentAction?

    public static func dispatch(_ action: DSBotIntentAction) {
        if let onOpen {
            onOpen(action)
        } else {
            pendingAction = action
        }
    }

    public static func consumePending() -> DSBotIntentAction? {
        defer { pendingAction = nil }
        return pendingAction
    }
}

/// A DS-Bot assistant as Shortcuts and Siri see it. Reading the index needs no engine.
public struct DSBotEntity: AppEntity {
    public static var typeDisplayRepresentation = TypeDisplayRepresentation(name: "Bot")
    public static var defaultQuery = DSBotEntityQuery()

    public let id: String
    public let name: String
    public let role: String

    public init(_ bot: ShortcutTargets.Bot) {
        self.id = bot.id
        self.name = bot.name
        self.role = bot.role
    }

    public var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(
            title: LocalizedStringResource(stringLiteral: name),
            subtitle: role.isEmpty ? nil : LocalizedStringResource(stringLiteral: role)
        )
    }
}

public struct DSBotEntityQuery: EntityStringQuery {
    public init() {}

    public func entities(for identifiers: [String]) async throws -> [DSBotEntity] {
        let bots = ShortcutTargets.read().bots
        return identifiers.compactMap { id in
            bots.first(where: { $0.id == id }).map(DSBotEntity.init)
        }
    }

    public func entities(matching string: String) async throws -> [DSBotEntity] {
        ShortcutTargets.read().bots
            .filter { $0.name.localizedCaseInsensitiveContains(string) }
            .map(DSBotEntity.init)
    }

    public func suggestedEntities() async throws -> [DSBotEntity] {
        ShortcutTargets.read().bots.map(DSBotEntity.init)
    }
}

/// Opens a specific DS-Bot conversation.
public struct OpenDSBotIntent: AppIntent {
    public static var title: LocalizedStringResource = "打开 Bot"
    public static var description = IntentDescription("打开与指定 DS-Bot 智能体的对话。")
    public static var openAppWhenRun = true

    @Parameter(title: "Bot")
    public var bot: DSBotEntity

    public static var parameterSummary: some ParameterSummary {
        Summary("打开 \(\.$bot)")
    }

    public init() {}

    public init(bot: DSBotEntity) {
        self.bot = bot
    }

    @MainActor
    public func perform() async throws -> some IntentResult {
        DSBotIntentBridge.dispatch(.bot(bot.id))
        return .result()
    }
}

/// Starts a fresh conversation in DS-Bot.
public struct NewDSBotConversationIntent: AppIntent {
    public static var title: LocalizedStringResource = "新建对话"
    public static var description = IntentDescription("打开 DS-Bot 对话列表并准备开始新对话。")
    public static var openAppWhenRun = true

    public init() {}

    @MainActor
    public func perform() async throws -> some IntentResult {
        DSBotIntentBridge.dispatch(.newConversation)
        return .result()
    }
}

/// Opens the local Web Workbench tab in DS-Bot.
public struct OpenDSBotWorkbenchIntent: AppIntent {
    public static var title: LocalizedStringResource = "打开工作台"
    public static var description = IntentDescription("打开 DS-Bot 的工作台与工具页。")
    public static var openAppWhenRun = true

    public init() {}

    @MainActor
    public func perform() async throws -> some IntentResult {
        DSBotIntentBridge.dispatch(.webWorkbench)
        return .result()
    }
}

/// Opens Settings / Usage view in DS-Bot.
public struct OpenDSBotUsageIntent: AppIntent {
    public static var title: LocalizedStringResource = "查看用量与设置"
    public static var description = IntentDescription("打开 DS-Bot 的设置与用量面板。")
    public static var openAppWhenRun = true

    public init() {}

    @MainActor
    public func perform() async throws -> some IntentResult {
        DSBotIntentBridge.dispatch(.usage)
        return .result()
    }
}
