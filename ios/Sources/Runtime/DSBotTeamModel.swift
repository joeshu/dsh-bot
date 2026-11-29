// Ported and adapted from Fish Pocket (https://github.com/imsai-sh/fish-pocket)
// Original file: fish-pocket/app/BotModel.swift (BotInfo, RoomInfo, BotModel.call /api/bot, group-rows, team approvals)
// Copyright (c) 2026 imsai-sh — MIT License
// Adapted for DS-Bot (`ds-bot@0.3.8` plugin backend, Apache 2.0):
// - Converted from iOS 17 `@Observable` to iOS 16.4-compatible `ObservableObject` / `@Published`.
// - Coexists with DS-Bot's native `LocalAgentHost` (preserving DS-Bot private_vault & 4-tier redteam approvals).
// - Calls local DSH `/api/bot` (POST `{endpoint, payload}`) and `/api/bot/feed` (SSE) authenticated via
//   `LocalAgentHost.shared.rpc()?.request("web.ui.info")` loopback cookie exchange.
// - Supports both ds-bot 0.3.8 `group-rows` (`{from, anchor}` ranged ledger) and pre-0.3.8 inline `replies`.

import Foundation
import Combine

public struct DSBotTeamBot: Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let role: String
    public let sessionId: String
    public let model: String?
    public let pinned: Bool
    public let hidden: Bool
    public let avatarShape: String?

    public init(dict: [String: Any]) {
        self.id = dict["id"] as? String ?? ""
        self.name = dict["name"] as? String ?? "Bot"
        self.role = dict["role"] as? String ?? ""
        self.sessionId = dict["sessionId"] as? String ?? ""
        self.model = (dict["appliedModel"] as? String) ?? (dict["model"] as? String)
        self.pinned = dict["pinned"] as? Bool ?? false
        self.hidden = dict["hidden"] as? Bool ?? false
        let avatar = dict["avatar"] as? [String: Any]
        self.avatarShape = avatar?["shape"] as? String
    }
}

public struct DSBotTeamRoom: Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let named: Bool
    public let sessionId: String
    public let members: [String]
    public let preview: String?
    public let admin: String?
    public let mode: String
    public let notice: String
    public let pinned: Bool
    public let hidden: Bool

    public init(dict: [String: Any]) {
        self.id = dict["id"] as? String ?? ""
        self.name = dict["name"] as? String ?? ""
        self.named = dict["named"] as? Bool ?? false
        self.sessionId = dict["sessionId"] as? String ?? ""
        let rawMembers = dict["members"] as? [Any] ?? []
        self.members = rawMembers.compactMap { item in
            if let s = item as? String { return s }
            if let obj = item as? [String: Any] { return obj["id"] as? String }
            return nil
        }
        self.preview = dict["preview"] as? String
        let adminId = dict["admin"] as? String
        self.admin = adminId
        self.mode = adminId == nil ? "everyone" : (dict["mode"] as? String ?? "admin")
        self.notice = dict["notice"] as? String ?? ""
        self.pinned = dict["pinned"] as? Bool ?? false
        self.hidden = dict["hidden"] as? Bool ?? false
    }
}

/// One reply row in a group room (from 0.3.8 `group-rows` ledger or legacy inline `replies`).
public struct DSBotGroupRow: Identifiable, Equatable, Sendable {
    public let id: String
    public let botId: String
    public let senderName: String
    public let text: String
    public let role: String

    public init(id: String = UUID().uuidString, botId: String, senderName: String, text: String, role: String = "assistant") {
        self.id = id
        self.botId = botId
        self.senderName = senderName
        self.text = text
        self.role = role
    }

    public init(dict: [String: Any], fallbackIndex: Int) {
        self.id = (dict["id"] as? String) ?? "row-\(fallbackIndex)"
        self.botId = (dict["botId"] as? String) ?? (dict["from"] as? String) ?? ""
        self.senderName = (dict["name"] as? String) ?? (dict["sender"] as? String) ?? (dict["botName"] as? String) ?? self.botId
        self.text = (dict["text"] as? String) ?? (dict["content"] as? String) ?? ""
        self.role = (dict["role"] as? String) ?? (self.botId.isEmpty ? "user" : "assistant")
    }
}

/// A group relay round: 0.3.8 carries `{from, anchor}` range (read via `group-rows`);
/// pre-0.3.8 rounds carry inline `replies`. Both formats are supported.
public struct DSBotGroupRelay: Identifiable, Equatable, Sendable {
    public let id: String
    public let fromSeq: Int?
    public let anchor: String?
    public let legacyReplies: [DSBotGroupRow]

    public var isRanged: Bool { fromSeq != nil || anchor != nil }

    public var rangePayload: [String: Any]? {
        guard isRanged else { return nil }
        var out: [String: Any] = [:]
        if let fromSeq { out["from"] = fromSeq }
        if let anchor { out["anchor"] = anchor }
        return out
    }

    public init(id: String, fromSeq: Int? = nil, anchor: String? = nil, legacyReplies: [DSBotGroupRow] = []) {
        self.id = id
        self.fromSeq = fromSeq
        self.anchor = anchor
        self.legacyReplies = legacyReplies
    }
}

public struct DSBotGroupRowsView: Equatable, Sendable {
    public let rows: [DSBotGroupRow]
    public let open: Bool
    public let active: Bool
    public let speaking: [String]

    public init(dict: [String: Any]) {
        let rawRows = dict["rows"] as? [[String: Any]] ?? []
        self.rows = rawRows.enumerated().map { DSBotGroupRow(dict: $0.element, fallbackIndex: $0.offset) }
        self.open = dict["open"] as? Bool ?? false
        self.active = dict["active"] as? Bool ?? false
        self.speaking = dict["speaking"] as? [String] ?? []
    }
}

/// Unified representation of ds-bot's 3 team approval request types (`secret` / `connector` / `mail`)
/// plus room tool approvals (`work.approvals`).
public struct DSBotTeamApprovalItem: Identifiable, Equatable, Sendable {
    public enum Kind: String, Sendable {
        case secret
        case connector
        case mail
        case roomTool
    }

    public let id: String
    public let kind: Kind
    public let botId: String
    public let roomId: String?
    public let title: String
    public let detail: String
    public let status: String

    public init(id: String, kind: Kind, botId: String, roomId: String? = nil, title: String, detail: String, status: String = "pending") {
        self.id = id
        self.kind = kind
        self.botId = botId
        self.roomId = roomId
        self.title = title
        self.detail = detail
        self.status = status
    }
}

public enum DSBotPluginError: LocalizedError {
    case runtimeNotReady
    case pluginUnreachable
    case pluginError(String)

    public var errorDescription: String? {
        switch self {
        case .runtimeNotReady:
            return "DSH 运行时尚未就绪，请稍候重试。"
        case .pluginUnreachable:
            return "ds-bot 插件未响应（/api/bot 返回 404），请确认已在插件管理器中启用 ds-bot 0.3.8。"
        case .pluginError(let msg):
            return msg
        }
    }
}

/// App-side client for the embedded `ds-bot@0.3.8` plugin (`POST /api/bot` + SSE `GET /api/bot/feed`).
/// Coexists cleanly with DS-Bot's native `LocalAgentHost` (private_vault & 4-tier approvals remain untouched).
@MainActor
public final class DSBotTeamStore: ObservableObject {
    public static let shared = DSBotTeamStore()
    public static let packageName = "ds-bot"
    public static let pinnedVersion = "0.3.8"

    @Published public var reachable: Bool = false
    @Published public var bots: [DSBotTeamBot] = []
    @Published public var rooms: [DSBotTeamRoom] = []
    @Published public var secretRequests: [DSBotTeamApprovalItem] = []
    @Published public var connectorRequests: [DSBotTeamApprovalItem] = []
    @Published public var mailRequests: [DSBotTeamApprovalItem] = []
    @Published public var roomApprovals: [DSBotTeamApprovalItem] = []
    @Published public var relayRowsByCallId: [String: DSBotGroupRowsView] = [:]
    @Published public var activeRoomSpeaking: [String] = []
    @Published public var lastError: String?

    private var cachedOrigin: URL?
    private var cachedCookieHeader: String?
    private var cachedRuntimeGeneration: Int = -1
    private var lastRevision: Double?

    public init() {}

    public var pendingApprovalCount: Int {
        secretRequests.count + connectorRequests.count + mailRequests.count + roomApprovals.count
    }

    public func bot(for id: String) -> DSBotTeamBot? {
        bots.first(where: { $0.id == id })
    }

    public func displayName(for room: DSBotTeamRoom) -> String {
        if room.named && !room.name.isEmpty { return room.name }
        let names = room.members.compactMap { bot(for: $0)?.name }
        return names.isEmpty ? (room.name.isEmpty ? "群聊房间" : room.name) : names.joined(separator: "、")
    }

    // MARK: - Loopback Session & `/api/bot` Call

    private func resolveSession() async throws -> (origin: URL, cookieHeader: String?) {
        let host = LocalAgentHost.shared
        let gen = host.runtimeGeneration
        if let origin = cachedOrigin, cachedRuntimeGeneration == gen {
            return (origin, cachedCookieHeader)
        }
        guard let rpc = host.rpc() else {
            throw DSBotPluginError.runtimeNotReady
        }
        let info = try await rpc.request("web.ui.info", timeoutSeconds: 15)
        guard info["ready"] as? Bool == true,
              let raw = info["url"] as? String,
              let entryURL = URL(string: raw),
              let port = info["port"] as? Int, port > 0,
              entryURL.scheme == "http",
              entryURL.host == "127.0.0.1" else {
            throw DSBotPluginError.pluginUnreachable
        }
        let cleanBase = (info["baseUrl"] as? String).flatMap(URL.init(string:))
            ?? URL(string: "http://127.0.0.1:\(port)/")!

        var cookieHeader: String?
        let config = URLSessionConfiguration.ephemeral
        let storage = HTTPCookieStorage()
        config.httpCookieStorage = storage
        let session = URLSession(configuration: config)
        var exchangeReq = URLRequest(url: entryURL)
        exchangeReq.timeoutInterval = 15
        _ = try? await session.data(for: exchangeReq)
        if let cookies = storage.cookies(for: cleanBase), !cookies.isEmpty {
            cookieHeader = cookies.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
        }
        cachedOrigin = cleanBase
        cachedCookieHeader = cookieHeader
        cachedRuntimeGeneration = gen
        return (cleanBase, cookieHeader)
    }

    /// Calls `POST /api/bot` with `{endpoint, payload}` (ported from `fish-pocket/app/BotModel.swift:411-426`).
    @discardableResult
    public func call(_ endpoint: String, payload: [String: Any] = [:]) async throws -> Any {
        let (origin, cookieHeader) = try await resolveSession()
        let url = origin.appendingPathComponent("api/bot")
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 60
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if let cookieHeader, !cookieHeader.isEmpty {
            req.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
        }
        req.httpBody = try JSONSerialization.data(withJSONObject: [
            "endpoint": endpoint,
            "payload": payload,
        ])
        let (data, resp) = try await URLSession.shared.data(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if status == 401 {
            cachedOrigin = nil
            cachedCookieHeader = nil
        }
        guard let reply = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let ok = reply["ok"] as? Bool else {
            if status == 404 { throw DSBotPluginError.pluginUnreachable }
            throw DSBotPluginError.pluginError("Bot 插件返回无法解析的响应（HTTP \(status)）")
        }
        if ok { return reply["value"] ?? [:] }
        let err = reply["error"] as? [String: Any]
        let msg = (err?["message"] as? String) ?? "Bot 操作失败"
        throw DSBotPluginError.pluginError(msg)
    }

    // MARK: - State & Approvals

    public func refreshState() async {
        do {
            var payload: [String: Any] = ["locale": "zh-CN"]
            if let lastRevision { payload["since"] = lastRevision }
            let raw = try await call("state", payload: payload)
            guard let dict = raw as? [String: Any] else { return }
            reachable = true
            lastError = nil

            if (dict["unchanged"] as? Bool) != true {
                if let botList = dict["bots"] as? [[String: Any]] {
                    bots = botList.map(DSBotTeamBot.init(dict:)).filter { !$0.hidden }
                }
                if let roomList = dict["rooms"] as? [[String: Any]] {
                    rooms = roomList.map(DSBotTeamRoom.init(dict:)).filter { !$0.hidden }
                }
                secretRequests = Self.parseRequests(dict["secretRequests"], kind: .secret)
                connectorRequests = Self.parseRequests(dict["connectorRequests"], kind: .connector)
                mailRequests = Self.parseRequests(dict["mailRequests"], kind: .mail)
            }

            if let work = dict["work"] as? [String: Any],
               let approvals = work["approvals"] as? [[String: Any]] {
                roomApprovals = approvals.compactMap { row in
                    guard (row["answerable"] as? Bool) != false,
                          let id = row["id"] as? String else { return nil }
                    return DSBotTeamApprovalItem(
                        id: id,
                        kind: .roomTool,
                        botId: row["botId"] as? String ?? "",
                        roomId: row["roomId"] as? String,
                        title: row["tool"] as? String ?? "工具调用审批",
                        detail: row["reason"] as? String ?? ""
                    )
                }
            }
            if let rev = dict["revision"] as? Double { lastRevision = rev }
        } catch DSBotPluginError.pluginUnreachable {
            reachable = false
            lastRevision = nil
            lastError = DSBotPluginError.pluginUnreachable.errorDescription
        } catch {
            lastError = error.localizedDescription
        }
    }

    private static func parseRequests(_ raw: Any?, kind: DSBotTeamApprovalItem.Kind) -> [DSBotTeamApprovalItem] {
        guard let byBot = raw as? [String: [[String: Any]]] else { return [] }
        var out: [DSBotTeamApprovalItem] = []
        for (botId, list) in byBot {
            for row in list where (row["status"] as? String) == "pending" {
                let id = (row["id"] as? String) ?? UUID().uuidString
                let title: String
                let detail: String
                switch kind {
                case .secret:
                    title = (row["name"] as? String) ?? "密钥访问请求"
                    detail = (row["purpose"] as? String) ?? "Bot 请求读取团队凭据"
                case .connector:
                    title = (row["connectorName"] as? String) ?? (row["name"] as? String) ?? "连接器授权请求"
                    detail = (row["reason"] as? String) ?? (row["purpose"] as? String) ?? "Bot 请求连接外部服务"
                case .mail:
                    let subject = (row["subject"] as? String) ?? "无主题"
                    let to = (row["to"] as? String) ?? ""
                    title = "发送邮件：\(subject)"
                    detail = to.isEmpty ? "待批准的外发邮件草稿" : "收件人：\(to)"
                case .roomTool:
                    title = (row["tool"] as? String) ?? "工具审批"
                    detail = (row["reason"] as? String) ?? ""
                }
                out.append(DSBotTeamApprovalItem(id: id, kind: kind, botId: botId, title: title, detail: detail))
            }
        }
        return out
    }

    // MARK: - Bot Chat & Group Rooms (`group-rows`)

    @discardableResult
    public func send(_ text: String, to bot: DSBotTeamBot) async -> Bool {
        do {
            _ = try await call("send", payload: ["sessionId": bot.sessionId, "text": text])
            return true
        } catch {
            lastError = error.localizedDescription
            return false
        }
    }

    @discardableResult
    public func sendToRoom(_ text: String, room: DSBotTeamRoom) async -> Bool {
        do {
            _ = try await call("send", payload: ["sessionId": room.sessionId, "text": text])
            return true
        } catch {
            lastError = error.localizedDescription
            return false
        }
    }

    /// Loads group chat rows from ds-bot's ledger via `group-rows`
    /// (supports 0.3.8 `{from, anchor}` ranged rounds; ported from `fish-pocket/app/BotModel.swift:606-616`).
    public func loadRows(of relay: DSBotGroupRelay, roomId: String) async {
        guard var payload = relay.rangePayload else { return }
        payload["roomId"] = roomId
        if let raw = try? await call("group-rows", payload: payload) as? [String: Any] {
            let view = DSBotGroupRowsView(dict: raw)
            relayRowsByCallId[relay.id] = view
            if view.active {
                activeRoomSpeaking = view.speaking
            }
        }
    }

    /// Loads latest room ledger rows directly (`group-rows` with `from: 0`) for the open room.
    public func loadLatestRoomRows(roomId: String) async -> DSBotGroupRowsView? {
        guard let raw = try? await call("group-rows", payload: ["roomId": roomId, "from": 0]) as? [String: Any] else {
            return nil
        }
        let view = DSBotGroupRowsView(dict: raw)
        activeRoomSpeaking = view.active ? view.speaking : []
        return view
    }

    /// Returns replies for either a 0.3.8 ranged round (`group-rows`) or a pre-0.3.8 inline-replies round.
    public func replies(of relay: DSBotGroupRelay) -> [DSBotGroupRow] {
        relay.isRanged ? (relayRowsByCallId[relay.id]?.rows ?? []) : relay.legacyReplies
    }

    // MARK: - Team Approval Actions (`secret` / `connector` / `mail` / `roomTool`)

    public func resolveApproval(_ item: DSBotTeamApprovalItem, allow: Bool) async {
        do {
            switch item.kind {
            case .secret:
                _ = try await call(allow ? "secret-allow" : "secret-cancel", payload: ["id": item.id, "botId": item.botId])
            case .connector:
                _ = try await call(allow ? "connector-connect" : "connector-request-cancel", payload: ["id": item.id, "botId": item.botId])
            case .mail:
                _ = try await call("mail-send-answer", payload: ["id": item.id, "botId": item.botId, "choice": allow ? "allow" : "reject"])
            case .roomTool:
                _ = try await call("approval-answer", payload: ["id": item.id, "choice": allow ? "allow" : "reject"])
            }
            DSHaptics.notify(.success)
            await refreshState()
        } catch {
            lastError = error.localizedDescription
        }
    }
}
