// Ported and adapted from Fish Pocket (https://github.com/imsai-sh/fish-pocket)
// Original file: fish-pocket/app/DshIOS/Models/ComposerModel.swift (PendingSubmission, QueueRow, queue/steer placement)
// Copyright (c) 2026 imsai-sh — MIT License
// Adapted for DS-Bot: standalone iOS 16.4+ value types for session message queueing while streaming;
// strictly keeps private-session queued items in memory only (never written to disk, matching OPT-1).
// Intentional deviations from upstream (2026-11-29 review G5): QueueRow has no `requestId`
// (DS-Bot dispatches directly via LocalAgentHost.sendMessage, so no echo-matching is needed),
// and PendingSubmission.showsBubble only checks `placement == .transcript` (DS-Bot has no
// `stored` echo field to check).

import Foundation

/// A message sent while the agent is idle or busy (ported from Fish Pocket's `PendingSubmission`).
public struct PendingSubmission: Identifiable, Equatable, Sendable {
    public enum Placement: String, Equatable, Sendable {
        case transcript
        case queued
        case steering
    }

    public let id: String
    public var text: String
    public var attachments: [String]
    public var placement: Placement

    public init(
        id: String = UUID().uuidString,
        text: String,
        attachments: [String] = [],
        placement: Placement
    ) {
        self.id = id
        self.text = text
        self.attachments = attachments
        self.placement = placement
    }

    public var showsBubble: Bool {
        placement == .transcript
    }
}

/// A row of the queue dock: one message queued for the next turn (ported from Fish Pocket's `QueueRow`).
public struct QueueRow: Identifiable, Equatable, Sendable {
    public let id: String
    /// Full message text (including any attachment prefix) to dispatch or restore to the input when cancelled.
    public var text: String
    /// Raw user text before attachment prefixes, restored to the composer when withdrawn.
    public var rawInputText: String
    /// Model selected when queued.
    public var model: String
    /// Attached workspace image paths to forward on dispatch.
    public var imagePaths: [String]
    /// Workspace paths for restoring all files (not just images) to the composer.
    public var attachmentPaths: [String]
    /// Display preview line for the queue dock.
    public var preview: String
    /// Attachment file names for compact badges in the queue dock.
    public var attachments: [String]
    /// Whether this row belongs to a private session (in-memory only, never persisted).
    public var isPrivate: Bool
    public var createdAt: Date

    public init(
        id: String = UUID().uuidString,
        text: String,
        rawInputText: String,
        model: String,
        imagePaths: [String] = [],
        attachmentPaths: [String] = [],
        attachments: [String] = [],
        isPrivate: Bool = false,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.text = text
        self.rawInputText = rawInputText
        self.model = model
        self.imagePaths = imagePaths
        self.attachmentPaths = attachmentPaths
        let compact = rawInputText
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.preview = compact.isEmpty ? (attachments.first ?? "附件消息") : String(compact.prefix(96))
        self.attachments = attachments
        self.isPrivate = isPrivate
        self.createdAt = createdAt
    }
}
