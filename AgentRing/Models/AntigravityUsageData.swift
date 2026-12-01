//
//  AntigravityUsageData.swift
//  Agent Ring
//

import Foundation

// MARK: - 内部数据模型

/// Antigravity 使用量数据（应用内部使用的标准化结构）
nonisolated struct AntigravityUsageData: Sendable {
    /// 当前凭证对应的 Google 账号（来自 oauth `id_token` 或本地 `GetUserStatus`）。
    /// 多账号切换后用于识别「展示的是谁的用量」，避免把旧账号数据当成新账号。
    let accountEmail: String?
    /// 5小时主窗口用量（Gemini 核心模型）
    let primary: LimitData?
    /// 7天/周级次窗口用量（Gemini 核心模型）
    let secondary: LimitData?
    /// 所有模型分组的详细额度列表
    let groups: [ModelGroup]

    struct LimitData: Sendable {
        /// 当前使用百分比 (0-100)
        let percentage: Double
        /// 剩余比例 (0.0 - 1.0)
        let remainingFraction: Double
        /// 重置时间
        let resetsAt: Date?
        /// 描述信息
        let description: String?
    }

    struct ModelGroup: Sendable {
        let displayName: String
        let description: String?
        let fiveHourLimit: LimitData?
        let weeklyLimit: LimitData?
    }

    static func isOrdinaryGeminiGroupName(_ displayName: String) -> Bool {
        let lower = displayName.lowercased()
        guard lower.contains("gemini") else { return false }
        if lower.contains("argon") || lower.contains("carbon") {
            return false
        }
        return true
    }

    static func isThirdPartyGroupName(_ displayName: String) -> Bool {
        displayName.localizedCaseInsensitiveContains("claude")
            || displayName.localizedCaseInsensitiveContains("gpt")
    }

    /// 便捷访问 Gemini 核心模型组。
    /// 优先匹配常规 Gemini 组（避免 Argon/Carbon 等预览实验组抢占主 Gemini 环）；
    /// 找不到时返回 nil 而非回退到 3P 组——错把 3P 数据标成 Gemini（假 100%）比缺数据更糟。
    var geminiGroup: ModelGroup? {
        groups.first { Self.isOrdinaryGeminiGroupName($0.displayName) }
            ?? groups.first { $0.displayName.localizedCaseInsensitiveContains("gemini") }
    }

    /// 便捷访问 Claude 与 GPT 第三方模型组
    var thirdPartyGroup: ModelGroup? {
        groups.first { Self.isThirdPartyGroupName($0.displayName) }
    }

    /// Gemini 5小时主窗口额度
    var geminiPrimary: LimitData? { geminiGroup?.fiveHourLimit ?? primary }
    /// Gemini 周级额度
    var geminiSecondary: LimitData? { geminiGroup?.weeklyLimit ?? secondary }

    /// Claude / GPT 5小时主窗口额度
    var thirdPartyPrimary: LimitData? { thirdPartyGroup?.fiveHourLimit }
    /// Claude / GPT 周级额度
    var thirdPartySecondary: LimitData? { thirdPartyGroup?.weeklyLimit }

    var hasGeminiQuota: Bool { geminiPrimary != nil || geminiSecondary != nil }
    var hasThirdPartyQuota: Bool { thirdPartyPrimary != nil || thirdPartySecondary != nil }
    var hasAnyQuota: Bool { hasGeminiQuota || hasThirdPartyQuota }

    /// 附带账号身份（fetch 成功后由 API / 本地探测层写入）。
    func withAccountEmail(_ email: String?) -> AntigravityUsageData {
        AntigravityUsageData(
            accountEmail: email,
            primary: primary,
            secondary: secondary,
            groups: groups
        )
    }

    /// 合并缺失的分组或窗口（例如 `daily-cloudcode-pa` 只回 3P 组时，从 `cloudcode-pa` 或 `fetchAvailableModels` 补全 Gemini）。
    /// 仅填补 `self` 中缺失的分组/桶，绝不覆盖 `self` 已有数值，防止未扣量的生产桶盖掉真实的 daily 用量。
    func mergingMissingGroups(from fallback: AntigravityUsageData) -> AntigravityUsageData {
        var mergedGroups = groups

        for fallbackGroup in fallback.groups {
            let matchIndex = mergedGroups.firstIndex { existing in
                if Self.isOrdinaryGeminiGroupName(fallbackGroup.displayName) {
                    return Self.isOrdinaryGeminiGroupName(existing.displayName)
                }
                if Self.isThirdPartyGroupName(fallbackGroup.displayName) {
                    return Self.isThirdPartyGroupName(existing.displayName)
                }
                return existing.displayName.caseInsensitiveCompare(fallbackGroup.displayName) == .orderedSame
            }

            if let idx = matchIndex {
                let existing = mergedGroups[idx]
                mergedGroups[idx] = ModelGroup(
                    displayName: existing.displayName,
                    description: existing.description ?? fallbackGroup.description,
                    fiveHourLimit: existing.fiveHourLimit ?? fallbackGroup.fiveHourLimit,
                    weeklyLimit: existing.weeklyLimit ?? fallbackGroup.weeklyLimit
                )
            } else {
                mergedGroups.append(fallbackGroup)
            }
        }

        let mergedGeminiGroup = mergedGroups.first { Self.isOrdinaryGeminiGroupName($0.displayName) }
            ?? mergedGroups.first { $0.displayName.localizedCaseInsensitiveContains("gemini") }

        return AntigravityUsageData(
            accountEmail: accountEmail ?? fallback.accountEmail,
            primary: mergedGeminiGroup?.fiveHourLimit ?? primary ?? fallback.primary,
            secondary: mergedGeminiGroup?.weeklyLimit ?? secondary ?? fallback.secondary,
            groups: mergedGroups
        )
    }
}

/// Antigravity 账号身份解析（oauth `id_token` / 切换检测）。独立于钥匙串，便于单测。
nonisolated enum AntigravityAccountIdentity {
    /// 从 Google `id_token` JWT 取 email；缺失时退回 `sub`。
    static func email(fromIDToken token: String) -> String? {
        guard let payload = jwtPayload(token) else { return nil }
        if let email = payload["email"] as? String {
            let trimmed = email.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        if let sub = payload["sub"] as? String {
            let trimmed = sub.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        return nil
    }

    /// 两个身份是否指向不同账号（都有值且大小写不敏感不等）。
    static func didSwitch(from previous: String?, to next: String?) -> Bool {
        guard let previous, let next else { return false }
        return previous.caseInsensitiveCompare(next) != .orderedSame
    }

    static func matches(_ lhs: String?, _ rhs: String?) -> Bool {
        guard let lhs = lhs?.trimmingCharacters(in: .whitespacesAndNewlines), !lhs.isEmpty,
              let rhs = rhs?.trimmingCharacters(in: .whitespacesAndNewlines), !rhs.isEmpty else {
            return false
        }
        return lhs.caseInsensitiveCompare(rhs) == .orderedSame
    }

    private static func jwtPayload(_ token: String) -> [String: Any]? {
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count >= 2 else { return nil }
        var base64 = String(parts[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = base64.count % 4
        if remainder > 0 {
            base64.append(String(repeating: "=", count: 4 - remainder))
        }
        guard let data = Data(base64Encoded: base64) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }
}

extension AntigravityUsageData.LimitData {
    func asUsageLimitData() -> UsageLimitData {
        UsageLimitData(percentage: percentage, resetsAt: resetsAt)
    }
}

// MARK: - 日期解析辅助

nonisolated enum AntigravityDateParser {
    static func parse(_ value: String?) -> Date? {
        guard let raw = value?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: raw) {
            return date
        }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        if let date = plain.date(from: raw) {
            return date
        }
        if let seconds = Double(raw) {
            return Date(timeIntervalSince1970: seconds)
        }
        return nil
    }
}

// MARK: - API 响应模型（RetrieveUserQuotaSummary）

nonisolated enum AntigravityLocalCodeValue: Codable, Sendable, Equatable {
    case int(Int)
    case string(String)

    var isOK: Bool {
        switch self {
        case .int(let value):
            return value == 0
        case .string(let value):
            let lower = value.lowercased()
            return lower == "ok" || lower == "success" || value == "0"
        }
    }

    var rawValue: String {
        switch self {
        case .int(let value): return "\(value)"
        case .string(let value): return value
        }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let value = try? container.decode(Int.self) {
            self = .int(value)
            return
        }
        if let value = try? container.decode(String.self) {
            self = .string(value)
            return
        }
        throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported code type")
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .int(let value):
            try container.encode(value)
        case .string(let value):
            try container.encode(value)
        }
    }
}

nonisolated struct AntigravityQuotaResponse: Codable, Sendable {
    let groups: [GroupResponse]?
    let description: String?
    // 兼容本地 ConnectRPC 包装：{"response": {"groups": [...]}} / {"summary": {"groups": [...]}}
    let response: InnerResponse?
    let summary: InnerResponse?
    let code: AntigravityLocalCodeValue?

    init(
        groups: [GroupResponse]? = nil,
        description: String? = nil,
        response: InnerResponse? = nil,
        summary: InnerResponse? = nil,
        code: AntigravityLocalCodeValue? = nil
    ) {
        self.groups = groups
        self.description = description
        self.response = response
        self.summary = summary
        self.code = code
    }

    struct InnerResponse: Codable, Sendable {
        let groups: [GroupResponse]?
        let description: String?
    }

    struct GroupResponse: Codable, Sendable {
        let displayName: String?
        let name: String?
        let description: String?
        let buckets: [BucketResponse]?

        init(
            displayName: String? = nil,
            name: String? = nil,
            description: String? = nil,
            buckets: [BucketResponse]? = nil
        ) {
            self.displayName = displayName
            self.name = name
            self.description = description
            self.buckets = buckets
        }

        var effectiveDisplayName: String {
            if let value = displayName?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty {
                return value
            }
            if let value = name?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty {
                return value
            }
            return "Models"
        }
    }

    /// 兼容本地 ConnectRPC 嵌套剩余量：
    /// `{"remainingFraction": 0.94}` 或 protobuf-JSON oneof `{"case": "remainingFraction", "value": 0.94}`
    struct RemainingPayload: Codable, Sendable {
        let remainingFraction: Double?

        private enum CodingKeys: String, CodingKey {
            case remainingFraction
            case oneofCase = "case"
            case value
        }

        init(remainingFraction: Double?) {
            self.remainingFraction = remainingFraction
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            if let value = try container.decodeIfPresent(Double.self, forKey: .remainingFraction) {
                self.remainingFraction = value
                return
            }
            let oneofCase = try container.decodeIfPresent(String.self, forKey: .oneofCase)
            if oneofCase == "remainingFraction" {
                self.remainingFraction = try container.decodeIfPresent(Double.self, forKey: .value)
            } else {
                self.remainingFraction = nil
            }
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encodeIfPresent(remainingFraction, forKey: .remainingFraction)
        }
    }

    struct BucketResponse: Codable, Sendable {
        let bucketId: String?
        let id: String?
        let displayName: String?
        let name: String?
        let description: String?
        let window: String?
        let remainingFraction: Double?
        let remaining: RemainingPayload?
        let resetTime: String?
        let disabled: Bool?

        init(
            bucketId: String? = nil,
            displayName: String? = nil,
            description: String? = nil,
            window: String? = nil,
            remainingFraction: Double? = nil,
            resetTime: String? = nil,
            id: String? = nil,
            name: String? = nil,
            remaining: RemainingPayload? = nil,
            disabled: Bool? = nil
        ) {
            self.bucketId = bucketId
            self.id = id
            self.displayName = displayName
            self.name = name
            self.description = description
            self.window = window
            self.remainingFraction = remainingFraction
            self.remaining = remaining
            self.resetTime = resetTime
            self.disabled = disabled
        }

        var effectiveRemainingFraction: Double? {
            remainingFraction ?? remaining?.remainingFraction
        }
    }

    var invalidCodeDescription: String? {
        guard let code, !code.isOK else { return nil }
        return code.rawValue
    }

    var effectiveGroups: [GroupResponse] {
        response?.groups ?? summary?.groups ?? groups ?? []
    }

    func toUsageData(accountEmail: String? = nil) -> AntigravityUsageData {
        let parsedGroups: [AntigravityUsageData.ModelGroup] = effectiveGroups.compactMap { group in
            var fiveHour: AntigravityUsageData.LimitData?
            var weekly: AntigravityUsageData.LimitData?

            for bucket in group.buckets ?? [] {
                if bucket.disabled == true {
                    continue
                }
                guard let rawRemaining = bucket.effectiveRemainingFraction else {
                    continue
                }
                let remaining = max(0.0, min(1.0, rawRemaining))
                let usedPercent = max(0.0, min(100.0, (1.0 - remaining) * 100.0))
                let resetsAt = AntigravityDateParser.parse(bucket.resetTime)
                let limit = AntigravityUsageData.LimitData(
                    percentage: usedPercent,
                    remainingFraction: remaining,
                    resetsAt: resetsAt,
                    description: bucket.description
                )

                let window = bucket.window?.lowercased() ?? ""
                let bucketId = (bucket.bucketId ?? bucket.id)?.lowercased() ?? ""
                let displayName = (bucket.displayName ?? bucket.name)?.lowercased() ?? ""

                let isFiveHour = window.contains("5h")
                    || window.contains("5 hour")
                    || bucketId.contains("5h")
                    || displayName.contains("5 hour")
                    || displayName.contains("five hour")
                    || displayName.contains("5小时")

                let isWeekly = window.contains("week")
                    || window.contains("7d")
                    || window.contains("7 day")
                    || bucketId.contains("week")
                    || bucketId.contains("7d")
                    || displayName.contains("week")
                    || displayName.contains("7 day")
                    || displayName.contains("7天")
                    || displayName.contains("周")

                if isFiveHour {
                    fiveHour = limit
                } else if isWeekly {
                    weekly = limit
                }
            }

            guard fiveHour != nil || weekly != nil else { return nil }

            return AntigravityUsageData.ModelGroup(
                displayName: group.effectiveDisplayName,
                description: group.description,
                fiveHourLimit: fiveHour,
                weeklyLimit: weekly
            )
        }

        // 主菜单栏 primary/secondary 仅在能明确识别 Gemini 组时填充；
        // 优先常规 Gemini 组，避免 Argon/Carbon 等预览组抢占，且禁止回退到 3P 组。
        let primaryGroup = parsedGroups.first { AntigravityUsageData.isOrdinaryGeminiGroupName($0.displayName) }
            ?? parsedGroups.first { $0.displayName.localizedCaseInsensitiveContains("gemini") }

        return AntigravityUsageData(
            accountEmail: accountEmail,
            primary: primaryGroup?.fiveHourLimit,
            secondary: primaryGroup?.weeklyLimit,
            groups: parsedGroups
        )
    }
}

// MARK: - 云端 loadCodeAssist 响应模型（CodexBar 路线）

nonisolated struct AntigravityLoadCodeAssistResponse: Decodable, Sendable {
    let cloudaicompanionProject: ProjectReference?
    let currentTier: TierInfo?
    let paidTier: TierInfo?
    let allowedTiers: [AllowedTier]?
    let ineligibleTiers: [IneligibleTier]?

    struct ProjectReference: Decodable, Sendable {
        let value: String?

        init(from decoder: Decoder) throws {
            let single = try decoder.singleValueContainer()
            if let stringValue = try? single.decode(String.self) {
                self.value = stringValue
                return
            }
            let keyed = try decoder.container(keyedBy: CodingKeys.self)
            self.value = try keyed.decodeIfPresent(String.self, forKey: .id)
                ?? keyed.decodeIfPresent(String.self, forKey: .projectId)
        }

        private enum CodingKeys: String, CodingKey {
            case id
            case projectId
        }
    }

    struct TierInfo: Decodable, Sendable {
        let id: String?
        let name: String?
    }

    struct AllowedTier: Decodable, Sendable {
        let id: String?
        let isDefault: Bool?
    }

    struct IneligibleTier: Decodable, Sendable {
        let reasonCode: String?
        let reasonMessage: String?
    }

    var projectID: String? {
        guard let raw = cloudaicompanionProject?.value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }
        return raw
    }

    var tierDisplayName: String? {
        for candidate in [paidTier?.name, paidTier?.id, currentTier?.name, currentTier?.id] {
            if let trimmed = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
                return trimmed
            }
        }
        return nil
    }

    /// 当 OAuth 客户端不被消费者套餐认可时，loadCodeAssist 会返回此拒绝原因。
    var rejectsClientForConsumerTier: Bool {
        currentTier == nil
            && projectID == nil
            && (ineligibleTiers?.contains { $0.reasonCode == "GOOGLE_TOS_NOT_SUPPORTED_BY_CLIENT" } == true)
    }
}

// MARK: - 本地 GetUserStatus / GetCommandModelConfigs 与云端 fetchAvailableModels / retrieveUserQuota 回退模型

nonisolated struct AntigravityModelQuotaEntry: Sendable, Equatable {
    let label: String
    let modelId: String
    let remainingFraction: Double?
    let resetTime: Date?
}

nonisolated struct AntigravityLocalUserStatusResponse: Decodable, Sendable {
    let code: AntigravityLocalCodeValue?
    let message: String?
    let userStatus: UserStatus?

    struct UserStatus: Decodable, Sendable {
        let email: String?
        let cascadeModelConfigData: ModelConfigData?
    }

    struct ModelConfigData: Decodable, Sendable {
        let clientModelConfigs: [ModelConfig]?
    }

    struct ModelConfig: Decodable, Sendable {
        let label: String?
        let modelOrAlias: ModelAlias?
        let quotaInfo: QuotaInfo?
    }

    struct ModelAlias: Decodable, Sendable {
        let model: String?
    }

    struct QuotaInfo: Decodable, Sendable {
        let remainingFraction: Double?
        let resetTime: String?
    }

    var invalidCodeDescription: String? {
        guard let code, !code.isOK else { return nil }
        return code.rawValue
    }

    var accountEmail: String? {
        guard let raw = userStatus?.email?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }
        return raw
    }

    func toUsageData(fallbackEmail: String? = nil) -> AntigravityUsageData {
        let configs = userStatus?.cascadeModelConfigData?.clientModelConfigs ?? []
        let entries = AntigravityModelQuotaMapper.entries(from: configs)
        return AntigravityModelQuotaMapper.usageData(
            from: entries,
            accountEmail: accountEmail ?? fallbackEmail
        )
    }
}

nonisolated struct AntigravityLocalCommandModelResponse: Decodable, Sendable {
    let code: AntigravityLocalCodeValue?
    let message: String?
    let clientModelConfigs: [AntigravityLocalUserStatusResponse.ModelConfig]?

    var invalidCodeDescription: String? {
        guard let code, !code.isOK else { return nil }
        return code.rawValue
    }

    func toUsageData(accountEmail: String? = nil) -> AntigravityUsageData {
        let entries = AntigravityModelQuotaMapper.entries(from: clientModelConfigs ?? [])
        return AntigravityModelQuotaMapper.usageData(from: entries, accountEmail: accountEmail)
    }
}

nonisolated struct AntigravityFetchAvailableModelsResponse: Decodable, Sendable {
    let models: [String: RemoteModel]?

    struct RemoteModel: Decodable, Sendable {
        let displayName: String?
        let label: String?
        let isInternal: Bool?
        let quotaInfo: AntigravityLocalUserStatusResponse.QuotaInfo?
    }

    func modelQuotaEntries() -> [AntigravityModelQuotaEntry] {
        guard let models else { return [] }
        return models.compactMap { modelID, model in
            if model.isInternal == true { return nil }
            guard let quotaInfo = model.quotaInfo else { return nil }
            let rawLabel = model.displayName ?? model.label ?? modelID
            let label = rawLabel.trimmingCharacters(in: .whitespacesAndNewlines)
            return AntigravityModelQuotaEntry(
                label: label.isEmpty ? modelID : label,
                modelId: modelID,
                remainingFraction: quotaInfo.remainingFraction,
                resetTime: AntigravityDateParser.parse(quotaInfo.resetTime)
            )
        }
    }
}

nonisolated struct AntigravityRetrieveUserQuotaResponse: Decodable, Sendable {
    let buckets: [QuotaBucket]?

    struct QuotaBucket: Decodable, Sendable {
        let modelId: String?
        let remainingFraction: Double?
        let resetTime: String?
    }

    func modelQuotaEntries() -> [AntigravityModelQuotaEntry] {
        guard let buckets else { return [] }
        var byModelID: [String: (fraction: Double?, resetTime: Date?)] = [:]
        for bucket in buckets {
            guard let rawID = bucket.modelId?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !rawID.isEmpty else { continue }
            let reset = AntigravityDateParser.parse(bucket.resetTime)
            if let existing = byModelID[rawID],
               (existing.fraction ?? .greatestFiniteMagnitude) <= (bucket.remainingFraction ?? .greatestFiniteMagnitude) {
                continue
            }
            byModelID[rawID] = (bucket.remainingFraction, reset)
        }
        return byModelID.sorted { $0.key < $1.key }.map { modelID, info in
            AntigravityModelQuotaEntry(
                label: modelID,
                modelId: modelID,
                remainingFraction: info.fraction,
                resetTime: info.resetTime
            )
        }
    }
}

nonisolated enum AntigravityModelQuotaMapper {
    static func entries(
        from configs: [AntigravityLocalUserStatusResponse.ModelConfig]
    ) -> [AntigravityModelQuotaEntry] {
        configs.compactMap { config in
            guard let quotaInfo = config.quotaInfo else { return nil }
            let modelId = config.modelOrAlias?.model?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let label = config.label?.trimmingCharacters(in: .whitespacesAndNewlines) ?? modelId
            guard !label.isEmpty || !modelId.isEmpty else { return nil }
            return AntigravityModelQuotaEntry(
                label: label.isEmpty ? modelId : label,
                modelId: modelId.isEmpty ? label : modelId,
                remainingFraction: quotaInfo.remainingFraction,
                resetTime: AntigravityDateParser.parse(quotaInfo.resetTime)
            )
        }
    }

    /// CodexBar 规则：当 `fetchAvailableModels` 全部报 100% 时，不能盲信它，需要用 `retrieveUserQuota` 做真值校验。
    static func shouldVerifyFullRemoteQuotas(_ entries: [AntigravityModelQuotaEntry]) -> Bool {
        let known = entries.compactMap(\.remainingFraction)
        guard !known.isEmpty else { return false }
        return known.allSatisfy { $0 >= 0.999 }
    }

    static func mergeVerifiedQuotas(
        modelQuotas: [AntigravityModelQuotaEntry],
        verifiedQuotas: [AntigravityModelQuotaEntry]
    ) -> [AntigravityModelQuotaEntry] {
        var verifiedByKey: [String: AntigravityModelQuotaEntry] = [:]
        for quota in verifiedQuotas {
            verifiedByKey[quota.modelId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()] = quota
        }

        var merged = modelQuotas.compactMap { entry -> AntigravityModelQuotaEntry? in
            let key = entry.modelId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard let verified = verifiedByKey.removeValue(forKey: key) else { return nil }
            return AntigravityModelQuotaEntry(
                label: entry.label,
                modelId: entry.modelId,
                remainingFraction: verified.remainingFraction ?? entry.remainingFraction,
                resetTime: verified.resetTime ?? entry.resetTime
            )
        }

        let unmatched = verifiedByKey.values
            .filter { $0.remainingFraction != nil }
            .sorted { $0.modelId.localizedCaseInsensitiveCompare($1.modelId) == .orderedAscending }
        merged.append(contentsOf: unmatched)
        return merged
    }

    static func usageData(
        from entries: [AntigravityModelQuotaEntry],
        accountEmail: String?
    ) -> AntigravityUsageData {
        let geminiRep = representative(forGemini: true, in: entries)
        let thirdPartyRep = representative(forGemini: false, in: entries)

        var groups: [AntigravityUsageData.ModelGroup] = []
        var geminiLimit: AntigravityUsageData.LimitData?

        if let rep = geminiRep, let rawRemaining = rep.remainingFraction {
            let remaining = max(0.0, min(1.0, rawRemaining))
            let limit = AntigravityUsageData.LimitData(
                percentage: max(0.0, min(100.0, (1.0 - remaining) * 100.0)),
                remainingFraction: remaining,
                resetsAt: rep.resetTime,
                description: rep.label
            )
            geminiLimit = limit
            groups.append(
                AntigravityUsageData.ModelGroup(
                    displayName: "Gemini Models",
                    description: rep.label,
                    fiveHourLimit: limit,
                    weeklyLimit: nil
                )
            )
        }

        if let rep = thirdPartyRep, let rawRemaining = rep.remainingFraction {
            let remaining = max(0.0, min(1.0, rawRemaining))
            let limit = AntigravityUsageData.LimitData(
                percentage: max(0.0, min(100.0, (1.0 - remaining) * 100.0)),
                remainingFraction: remaining,
                resetsAt: rep.resetTime,
                description: rep.label
            )
            groups.append(
                AntigravityUsageData.ModelGroup(
                    displayName: "Claude and GPT models",
                    description: rep.label,
                    fiveHourLimit: limit,
                    weeklyLimit: nil
                )
            )
        }

        return AntigravityUsageData(
            accountEmail: accountEmail,
            primary: geminiLimit,
            secondary: nil,
            groups: groups
        )
    }

    private static func representative(
        forGemini: Bool,
        in entries: [AntigravityModelQuotaEntry]
    ) -> AntigravityModelQuotaEntry? {
        let candidates = entries.filter { entry in
            guard entry.remainingFraction != nil else { return false }
            let combined = "\(entry.modelId) \(entry.label)".lowercased()
            if combined.contains("image") || combined.contains("autocomplete") || combined.contains("tab_") {
                return false
            }
            if forGemini {
                if combined.contains("argon") || combined.contains("carbon") {
                    return false
                }
                return combined.contains("gemini") && (combined.contains("pro") || combined.contains("flash"))
            } else {
                return combined.contains("claude") || combined.contains("gpt") || combined.contains("openai")
            }
        }

        return candidates.min { lhs, rhs in
            let lFrac = lhs.remainingFraction ?? 1.0
            let rFrac = rhs.remainingFraction ?? 1.0
            if abs(lFrac - rFrac) > 0.0001 {
                return lFrac < rFrac
            }
            switch (lhs.resetTime, rhs.resetTime) {
            case (.some(let lDate), .some(let rDate)) where lDate != rDate:
                return lDate < rDate
            case (.some, .none):
                return true
            case (.none, .some):
                return false
            default:
                return lhs.label.localizedCaseInsensitiveCompare(rhs.label) == .orderedAscending
            }
        }
    }
}
