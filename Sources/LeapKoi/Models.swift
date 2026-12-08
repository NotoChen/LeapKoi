import Darwin
import Foundation

struct AppSettings: Codable, Equatable {
    static let currentSchemaVersion = 1
    var schemaVersion = 1
    var profile = ""
    var approvalGroup = "代码审批"
    var approvalGroupId = ""
    var senderGroup = "向钱冲"
    var senderGroupId = ""
    var gitlabHost = "git2.superboss.cc"
    var gitlabToken = ""
    var fallbackToken = ""
    var dwsPath = ""
    var glabPath = ""
    var processWhileLocked = false
    var lockedMessagePolicy = "discard"
    var pausedMessagePolicy = "discard"
    var queueCapacity = 100
    var queueOverflowPolicy = "drop_oldest"
    var maxQueueAgeSeconds = 0
    var maxConcurrentMrs = 3
    var maxMrsPerMessage = 30
    var parseQuotedMessages = true
    var markRead = true
    var sendReceived = true
    var receivedCondition = "all_succeeded_and_owned"
    var includeFallbackForReceived = true
    var useFallbackForOwnMr = true
    var commandTimeoutSeconds = 90
    var mergeTimeoutSeconds = 60
    var mergePollSeconds = 2
    var maxAttempts = 3
    var retryDelays = [2, 5]
    var reconnectDelays = [2, 5, 10, 20, 30]
    var notificationsEnabled = true
    var notifyOnRequest = true
    var notifyOnSuccess = true
    var notifyOnFailure = true
    var launchAtLogin = true
    var startOnLaunch = true
    var showWorkbenchOnLaunch = false
    var appearance = "system"
    var activityLimit = 300
    var debugOutput = false

    static var encoder: JSONEncoder {
        let result = JSONEncoder()
        result.keyEncodingStrategy = .convertToSnakeCase
        result.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return result
    }
    static func normalizedGitlabHost(_ raw: String) -> String? {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !value.isEmpty, value.count <= 253,
              !value.hasPrefix("."), !value.hasSuffix("."), !value.contains("..") else { return nil }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789-")
        for label in value.split(separator: ".", omittingEmptySubsequences: false) {
            guard (1...63).contains(label.count),
                  label.first != "-", label.last != "-",
                  label.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return nil }
        }
        return value
    }
    static func isValidToken(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        return trimmed.unicodeScalars.allSatisfy { scalar in
            scalar.isASCII && scalar.value >= 0x20 && scalar.value != 0x7F
        }
    }
    private static func isDedicatedDataDirectory(_ folder: URL) -> Bool {
        let standardized = folder.standardizedFileURL.path
        let forbidden: Set<String> = [
            "/", "/tmp", "/private/tmp", "/var/tmp", "/private/var/tmp",
            NSHomeDirectory(),
            NSHomeDirectory() + "/Desktop",
            NSHomeDirectory() + "/Documents",
            NSHomeDirectory() + "/Downloads"
        ]
        return !forbidden.contains(standardized)
    }
    func encodedDictionary() -> [String: Any]? {
        guard let encoded = try? Self.encoder.encode(self) else { return nil }
        return (try? JSONSerialization.jsonObject(with: encoded)) as? [String: Any]
    }
    func dictionary() -> [String: Any] {
        encodedDictionary() ?? [:]
    }
    static func load(from url: URL) throws -> AppSettings {
        guard FileManager.default.fileExists(atPath: url.path) else { return AppSettings() }
        // Tighten permissions on existing installs without touching shared
        // directories such as /tmp or ~/Desktop if --config points there.
        let folder = url.deletingLastPathComponent()
        if isDedicatedDataDirectory(folder) {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        }
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        let source = try JSONSerialization.jsonObject(with: Data(contentsOf: url))
        guard let dictionary = source as? [String: Any] else {
            throw NSError(domain: "LeapKoi", code: 1, userInfo: [NSLocalizedDescriptionKey: "配置文件需要是 JSON 对象"])
        }
        let combined = AppSettings().dictionary().merging(dictionary) { _, new in new }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        var settings = try decoder.decode(AppSettings.self, from: JSONSerialization.data(withJSONObject: combined))
        guard settings.schemaVersion == AppSettings.currentSchemaVersion else {
            throw NSError(domain: "LeapKoi", code: 3, userInfo: [NSLocalizedDescriptionKey: "配置文件版本与当前应用不一致，请检查版本或迁移配置"])
        }
        settings.schemaVersion = AppSettings.currentSchemaVersion
        if let host = AppSettings.normalizedGitlabHost(settings.gitlabHost) {
            settings.gitlabHost = host
        }
        if let issue = settings.validationIssue {
            throw NSError(domain: "LeapKoi", code: 2, userInfo: [NSLocalizedDescriptionKey: issue])
        }
        return settings
    }
    func save(to url: URL) throws {
        if let issue = validationIssue {
            throw NSError(domain: "LeapKoi", code: 2, userInfo: [NSLocalizedDescriptionKey: issue])
        }
        let manager = FileManager.default
        let folder = url.deletingLastPathComponent()
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        if Self.isDedicatedDataDirectory(folder) {
            try? manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        }
        var normalized = self
        normalized.gitlabHost = Self.normalizedGitlabHost(gitlabHost) ?? gitlabHost
        let data = try Self.encoder.encode(normalized)
        // Create the temporary file with 0o600 directly before writing tokens
        // and atomically rename into place, eliminating the 0644 race window.
        let tempURL = folder.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        let fd = open(tempURL.path, O_WRONLY | O_CREAT | O_EXCL, S_IRUSR | S_IWUSR)
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno),
                          userInfo: [NSLocalizedDescriptionKey: "无法创建临时配置文件"])
        }
        var wrote = false
        do {
            try data.withUnsafeBytes { rawBuffer in
                guard let base = rawBuffer.baseAddress else { return }
                var written = 0
                while written < rawBuffer.count {
                    let chunk = Darwin.write(fd, base.advanced(by: written), rawBuffer.count - written)
                    if chunk < 0 {
                        if errno == EINTR { continue }
                        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno),
                                      userInfo: [NSLocalizedDescriptionKey: "写入配置文件失败"])
                    }
                    written += chunk
                }
            }
            _ = fchmod(fd, S_IRUSR | S_IWUSR)
            _ = fsync(fd)
            close(fd)
            wrote = true
            if Darwin.rename(tempURL.path, url.path) != 0 {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno),
                              userInfo: [NSLocalizedDescriptionKey: "替换配置文件失败"])
            }
        } catch {
            if !wrote { close(fd) }
            try? manager.removeItem(at: tempURL)
            throw error
        }
    }
    var validationIssue: String? {
        if schemaVersion != AppSettings.currentSchemaVersion { return "配置版本与当前应用不一致" }
        let options: [(String, Set<String>)] = [
            (lockedMessagePolicy, ["queue", "discard"]), (pausedMessagePolicy, ["queue", "discard"]),
            (queueOverflowPolicy, ["reject_new", "drop_oldest"]),
            (receivedCondition, ["any_owned_merge", "all_succeeded_and_owned"]),
            (appearance, ["system", "light", "dark"])
        ]
        if options.contains(where: { !$0.1.contains($0.0) }) { return "配置中包含不支持的选项值" }
        if approvalGroup.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || senderGroup.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "请填写审批群和人员来源群" }
        if AppSettings.normalizedGitlabHost(gitlabHost) == nil { return "GitLab 地址只填写主机名，例如 git2.superboss.cc" }
        if !Self.isValidToken(gitlabToken) || !Self.isValidToken(fallbackToken) { return "GitLab Token 包含无效字符（不能含换行或非 ASCII 字符）" }
        let ranges: [(Int, ClosedRange<Int>, String)] = [
            (queueCapacity, 1...10000, "队列容量"), (maxQueueAgeSeconds, 0...604800, "最长等待时间"),
            (maxConcurrentMrs, 1...16, "并发数量"), (maxMrsPerMessage, 1...200, "单条消息 MR 上限"),
            (commandTimeoutSeconds, 5...600, "命令超时"), (mergeTimeoutSeconds, 5...3600, "合并确认窗口"),
            (mergePollSeconds, 1...60, "合并查询间隔"), (maxAttempts, 1...10, "最大尝试次数"),
            (activityLimit, 50...3000, "活动保留数量")
        ]
        for (value, range, name) in ranges where !range.contains(value) { return "\(name)需在 \(range.lowerBound)–\(range.upperBound) 之间" }
        for values in [retryDelays, reconnectDelays] where values.isEmpty || values.count > 10 || values.contains(where: { !(1...300).contains($0) }) { return "等待间隔需要 1–10 个 1–300 秒的数值" }
        return nil
    }
    var connectionSignature: String {
        [profile, AppSettings.normalizedGitlabHost(gitlabHost) ?? gitlabHost,
         gitlabToken, fallbackToken, dwsPath, glabPath].joined(separator: "\u{1F}")
    }
    var accountSignature: String {
        [profile, AppSettings.normalizedGitlabHost(gitlabHost) ?? gitlabHost,
         gitlabToken, dwsPath, glabPath].joined(separator: "\u{1F}")
    }
}

struct ListeningGroup: Equatable {
    var id: String
    var title: String

    init?(_ value: Any?) {
        guard let data = value as? [String: Any], let id = data["id"] as? String, !id.isEmpty,
              let title = data["title"] as? String else { return nil }
        self.id = id
        self.title = title
    }
}

struct ListeningConfiguration: Equatable {
    let settings: AppSettings
    var approvalGroup: ListeningGroup?
    var senderGroup: ListeningGroup?

    func needsRestart(for next: AppSettings) -> Bool {
        settings.connectionSignature != next.connectionSignature ||
        !matches(name: next.approvalGroup, id: next.approvalGroupId,
                 originalName: settings.approvalGroup, originalID: settings.approvalGroupId, resolved: approvalGroup) ||
        !matches(name: next.senderGroup, id: next.senderGroupId,
                 originalName: settings.senderGroup, originalID: settings.senderGroupId, resolved: senderGroup)
    }

    private func matches(name: String, id: String, originalName: String, originalID: String, resolved: ListeningGroup?) -> Bool {
        if !id.isEmpty { return id == (resolved?.id ?? originalID) }
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return name == originalName.trimmingCharacters(in: .whitespacesAndNewlines) ||
               name == resolved?.title.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

enum EngineRunStatus: String {
    case idle, ready, checking, starting, listening, paused, locked, reconnecting, stopping, stopped, error

    var isActive: Bool {
        switch self {
        case .listening, .paused, .locked, .reconnecting: true
        default: false
        }
    }

    var isTransitional: Bool {
        switch self {
        case .checking, .starting, .stopping: true
        default: false
        }
    }
}

enum AccountStatus: String { case unchecked, checking, ready, error }

struct AccountConnection: Equatable {
    var status: AccountStatus = .unchecked
    var name = ""
    var detail = ""

    var displayName: String {
        switch status {
        case .unchecked: "等待读取"
        case .checking: "正在读取…"
        case .ready: name.isEmpty ? "已登录" : name
        case .error: "读取失败"
        }
    }
    var explanation: String {
        switch status {
        case .unchecked: "打开应用后自动读取当前登录账号"
        case .checking: "正在读取当前登录账号"
        case .ready: detail
        case .error: detail.isEmpty ? "暂时无法读取账号，请刷新重试" : detail
        }
    }
}

struct MRItem: Identifiable, Equatable {
    var id: String { key }
    var key: String
    var url: String
    var title = ""
    var status = "waiting"
    var stage = ""
    var sourceBranch = ""
    var targetBranch = ""
    var changesCount = ""
    var commitCount: Int?
    var author = ""
    var actor = ""
    var mergedBy = ""
    var sha = ""
    var error = ""
    var elapsed: Double = 0
    var approved = false
    var approvers: [String] = []
    var approvalsKnown = false
    var approvedByOwn = false
    var ownedMerge = false
    var mergeOwnerKnown = false
    var createdAt = ""
    var updatedAt = ""

    func safeOpenURL(gitlabHost: String) -> URL? {
        guard let parsed = URL(string: url),
              parsed.scheme?.lowercased() == "https",
              let host = parsed.host?.lowercased(),
              parsed.user == nil, parsed.password == nil,
              parsed.port == nil || parsed.port == 443 else { return nil }
        if let trusted = AppSettings.normalizedGitlabHost(gitlabHost), host != trusted {
            return nil
        }
        return parsed
    }

    var approvalSummary: String {
        if !approvalsKnown { return "审批人：未获取" }
        if approvers.isEmpty { return "审批人：GitLab 未返回" }
        return "审批人：\(approvers.joined(separator: "、"))"
    }
    var mergeSummary: String {
        mergedBy.isEmpty ? "合并人：GitLab 未返回" : "合并人：\(mergedBy)"
    }
    var resultSummary: String {
        var parts: [String] = []
        if approvalsKnown {
            let names = approvers.isEmpty ? "未返回" : approvers.joined(separator: "、")
            parts.append("审批人 \(names)")
        } else {
            parts.append("审批人未获取")
        }
        if status == "completed" || !mergedBy.isEmpty || mergeOwnerKnown || ownedMerge {
            parts.append(mergedBy.isEmpty ? "合并人未返回" : "合并人 \(mergedBy)")
        } else if status == "failed" {
            let failedStage = ["preflight": "检查", "approval": "审批", "merge": "合并"][stage] ?? "处理"
            parts.append("\(failedStage)失败")
        } else {
            parts.append("未完成")
        }
        return "\(key)：" + parts.joined(separator: " · ")
    }

    init(_ data: [String: Any]) {
        key = data["key"] as? String ?? ""
        url = data["url"] as? String ?? ""
        merge(data)
    }
    mutating func merge(_ data: [String: Any]) {
        if let v = data["url"] as? String, !v.isEmpty,
           let parsed = URL(string: v), parsed.scheme?.lowercased() == "https" {
            url = v
        }
        if let v = data["title"] as? String { title = v }
        if let v = data["status"] as? String { status = v }
        if let v = data["stage"] as? String { stage = v }
        if let v = data["source_branch"] as? String { sourceBranch = v }
        if let v = data["target_branch"] as? String { targetBranch = v }
        if let v = data["changes_count"] as? String { changesCount = v }
        if let v = data["commit_count"] as? Int { commitCount = v }
        if let v = data["author"] as? String { author = v }
        if let v = data["actor"] as? String { actor = v }
        if let v = data["merged_by"] as? String, !v.isEmpty { mergedBy = v }
        if let v = data["sha"] as? String { sha = v }
        if let v = data["error"] as? String { error = v }
        if let v = data["elapsed"] as? Double { elapsed = v }
        if let v = data["approved"] as? Bool { approved = v }
        if let v = data["approvers"] as? [String] { approvers = v }
        if let v = data["approvals_known"] as? Bool { approvalsKnown = v }
        if let v = data["approved_by_own"] as? Bool { approvedByOwn = v }
        if let v = data["owned_merge"] as? Bool { ownedMerge = v }
        if let v = data["merge_owner_known"] as? Bool { mergeOwnerKnown = v }
        if let v = data["created_at"] as? String { createdAt = v }
        if let v = data["updated_at"] as? String { updatedAt = v }
    }
}

struct ApprovalTask: Identifiable, Equatable {
    var id: String
    var sender: String
    var senderAvatarURL = ""
    var receivedAt: Date
    var status = "queued"
    var content = ""
    var conversationTitle = ""
    var summary = ""
    var error = ""
    var mrs: [MRItem] = []
    var mrSummaries: [String] = []
    var received = false
    var quoted = false
    var elapsed: Double = 0
    var approvedCount = 0
    var mergedCount = 0
    var ownedMergeCount = 0
    var otherMergeCount = 0
    var unknownMergeCount = 0

    init(_ data: [String: Any]) {
        id = data["id"] as? String ?? UUID().uuidString
        sender = data["sender"] as? String ?? "未知发送人"
        receivedAt = Date(timeIntervalSince1970: data["received_at"] as? Double ?? Date().timeIntervalSince1970)
        content = data["content"] as? String ?? ""
        conversationTitle = data["conversation_title"] as? String ?? ""
        mrs = (data["mrs"] as? [[String: Any]] ?? []).map(MRItem.init)
        quoted = data["quoted"] as? Bool ?? false
        merge(data)
    }
    mutating func merge(_ data: [String: Any]) {
        if let v = data["sender_avatar_url"] as? String { senderAvatarURL = v }
        if let v = data["status"] as? String { status = v }
        if let v = data["conversation_title"] as? String { conversationTitle = v }
        if let v = data["summary"] as? String { summary = v }
        if let v = data["error"] as? String { error = v }
        if let v = data["mr_summaries"] as? [String] { mrSummaries = v }
        if let v = data["received"] as? Bool { received = v }
        if let v = data["elapsed"] as? Double { elapsed = v }
        if let v = data["approved_count"] as? Int { approvedCount = v }
        if let v = data["merged_count"] as? Int { mergedCount = v }
        if let v = data["owned_merge_count"] as? Int { ownedMergeCount = v }
        if let v = data["other_merge_count"] as? Int { otherMergeCount = v }
        if let v = data["unknown_merge_count"] as? Int { unknownMergeCount = v }
    }
    var hasErrors: Bool { ["failed", "partial", "invalid"].contains(status) }
    var canRetry: Bool {
        ["failed", "partial", "stopped"].contains(status) &&
        mrs.contains { $0.status != "completed" && !$0.url.isEmpty }
    }
    var canResendReceived: Bool {
        !received && (mergedCount > 0 || ownedMergeCount > 0 || mrs.contains { $0.status == "completed" })
    }
    var waiting: Bool { status == "queued" }
    var running: Bool { status == "running" }
    var resolvedMRSummaries: [String] {
        mrs.isEmpty ? mrSummaries : mrs.map(\.resultSummary)
    }
    var mrCount: Int { mrs.isEmpty ? mrSummaries.count : mrs.count }
    var mrCountText: String {
        if mrCount > 0 { return "\(mrCount) 个 MR" }
        return waiting || running ? "等待解析" : "0 个 MR"
    }
}

struct ActivityLog: Identifiable {
    let id = UUID()
    var date = Date()
    var level: String
    var message: String
    var taskId: String
    var mrKey: String
}

struct EnvironmentCheck: Identifiable {
    var id: String
    var title: String
    var status: String
    var detail: String
}

struct GroupOption: Identifiable {
    var id: String
    var title: String
    var count: Int
}

struct ProfileOption: Identifiable {
    var id: String
    var name: String
    var organization: String
    var title: String { [name, organization].filter { !$0.isEmpty }.joined(separator: " · ") }
}

enum TaskFilter: String, CaseIterable, Identifiable {
    case all, swimming, stuck, completed
    var id: String { rawValue }
    var shortTitle: String {
        switch self { case .all: "全部"; case .swimming: "进行中"; case .stuck: "异常"; case .completed: "已结束" }
    }
    func includes(_ task: ApprovalTask) -> Bool {
        switch self {
        case .all: true
        case .swimming: task.waiting || task.running
        case .stuck: task.needsAttention
        case .completed: !task.waiting && !task.running
        }
    }
}

enum TaskLane: String, CaseIterable, Identifiable {
    case stuck, waiting, running, passed, skipped
    var id: String { rawValue }
    var title: String {
        switch self { case .stuck: "异常"; case .waiting: "待处理"; case .running: "处理中"; case .passed: "已完成"; case .skipped: "已跳过" }
    }
}

func statusTitle(_ status: String) -> String {
    ["idle": "尚未监听", "ready": "准备就绪", "checking": "正在检查", "starting": "正在连接",
     "listening": "正在监听", "paused": "已手动暂停", "locked": "等待解锁", "reconnecting": "正在重连",
     "stopping": "正在停止", "stopped": "已停止", "error": "连接异常", "queued": "待处理",
     "running": "处理中", "completed": "已完成", "partial": "部分完成", "failed": "处理失败",
     "discarded": "已跳过", "invalid": "消息无效", "waiting": "待处理", "preflight": "检查 MR",
     "approving": "正在审批", "merging": "正在合并"][status] ?? status
}

extension MRItem {
    var phase: Int {
        switch status {
        case "completed": 3
        case "preflight": 0
        case "approving": 1
        case "merging": 2
        case "failed":
            switch stage {
            case "approval": 1
            case "merge": 2
            default:
                if !mergedBy.isEmpty || mergeOwnerKnown || ownedMerge { 2 }
                else if approved { 2 }
                else if approvalsKnown { 1 }
                else { 0 }
            }
        default: -1
        }
    }

    var mergeFailureText: String {
        let detail = error.lowercased()
        if error.contains("冲突") || detail.contains("conflict") || error.contains("不可合并") {
            return "合并冲突"
        }
        return "合并失败"
    }

    var flowStatusText: String {
        switch status {
        case "completed": "已完成"
        case "failed":
            switch stage { case "preflight": "检查失败"; case "approval": "审批失败"; case "merge": mergeFailureText; default: "处理失败" }
        case "preflight": "检查中"
        case "approving": "审批中"
        case "merging": "合并中"
        case "waiting": "待处理"
        default: statusTitle(status)
        }
    }
}

extension ApprovalTask {
    var needsAttention: Bool { ["failed", "partial", "invalid", "error", "stopped"].contains(status) }
    var isSwimming: Bool { waiting || running }
    var isPassed: Bool { status == "completed" }
    var isSkipped: Bool { status == "discarded" }
    var lane: TaskLane {
        if needsAttention { return .stuck }
        if waiting { return .waiting }
        if running { return .running }
        if isPassed { return .passed }
        return .skipped
    }
    var failureIndex: Int? {
        guard let failed = mrs.first(where: { $0.status == "failed" }) else { return nil }
        switch failed.stage {
        case "preflight": return 0
        case "approval": return 1
        case "merge": return 2
        default: return failed.phase >= 0 ? failed.phase : nil
        }
    }
    var phase: Int {
        if status == "completed" { return 3 }
        if status == "failed" || status == "partial" {
            let values = mrs.map(\.phase)
            if let best = values.max(), best >= 0 { return best }
            return status == "failed" ? 0 : 2
        }
        if status == "running" {
            return max(0, mrs.map(\.phase).max() ?? 0)
        }
        return -1
    }
    var mergeFailureLabel: String {
        let failed = mrs.first { $0.status == "failed" && $0.stage == "merge" }
            ?? mrs.first { $0.status == "failed" && $0.phase == 2 }
        return failed?.mergeFailureText ?? "合并失败"
    }

    var flowStatusText: String {
        switch status {
        case "completed": return "已完成"
        case "partial":
            switch failureIndex {
            case 0: return "检查失败"
            case 1: return "审批失败"
            case 2: return mergeFailureLabel
            default: return "部分完成"
            }
        case "failed":
            switch failureIndex {
            case 0: return "检查失败"
            case 1: return "审批失败"
            case 2: return mergeFailureLabel
            default: return "处理失败"
            }
        case "discarded": return "已跳过"
        case "invalid": return "消息无效"
        case "stopped": return "已停止"
        case "running": return "处理中"
        case "queued", "waiting": return "待处理"
        default: return statusTitle(status)
        }
    }
}
