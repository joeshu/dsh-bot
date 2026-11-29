// Ported and adapted from Fish Pocket (https://github.com/imsai-sh/fish-pocket)
// Original file: fish-pocket/app/DshIOS/AppShortcuts.swift
// Copyright (c) 2026 imsai-sh — MIT License
// Adapted for DS-Bot: registers DS-Bot Siri & Shortcuts phrases using `.applicationName` without Fish Pocket branding.

import AppIntents

/// Siri and Shortcuts phrases offered automatically once DS-Bot is installed.
/// Bot-parameterized phrases refresh via `DSBotShortcuts.updateAppShortcutParameters()` when the bot list changes.
public struct DSBotShortcuts: AppShortcutsProvider {
    public static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: NewDSBotConversationIntent(),
            phrases: [
                "用 \(.applicationName) 新建对话",
                "在 \(.applicationName) 里开始新对话",
                "\(.applicationName) 新对话",
            ],
            shortTitle: "新对话",
            systemImageName: "square.and.pencil"
        )
        AppShortcut(
            intent: OpenDSBotIntent(),
            phrases: [
                "用 \(.applicationName) 打开 \(\.$bot)",
                "在 \(.applicationName) 里和 \(\.$bot) 聊天",
                "打开 \(.applicationName) 的 Bot",
            ],
            shortTitle: "打开 Bot",
            systemImageName: "person.crop.circle"
        )
        AppShortcut(
            intent: OpenDSBotWorkbenchIntent(),
            phrases: [
                "用 \(.applicationName) 打开工作台",
                "打开 \(.applicationName) 工作台",
            ],
            shortTitle: "打开工作台",
            systemImageName: "square.grid.2x2"
        )
        AppShortcut(
            intent: OpenDSBotUsageIntent(),
            phrases: [
                "查看 \(.applicationName) 用量",
                "打开 \(.applicationName) 设置",
            ],
            shortTitle: "查看用量",
            systemImageName: "chart.bar"
        )
    }
}
