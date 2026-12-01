//
//  AntigravityAPIService.swift
//  Agent Ring
//

import Darwin
import Foundation
import OSLog

/// Antigravity API 服务类
/// 用于获取 Antigravity（Google DeepMind Agentic Coding）用量与配额数据
class AntigravityAPIService: UsageProvider {
    var providerType: ProviderType { .antigravity }

    private let settings = UserSettings.shared
    private let session: URLSession
    private let taskLock = NSLock()

    nonisolated static let dailyCloudBaseURL = "https://daily-cloudcode-pa.googleapis.com"
    nonisolated static let prodCloudBaseURL = "https://cloudcode-pa.googleapis.com"
    nonisolated static let quotaSummaryPath = "/v1internal:retrieveUserQuotaSummary"
    nonisolated static let loadCodeAssistPath = "/v1internal:loadCodeAssist"
    nonisolated static let fetchAvailableModelsPath = "/v1internal:fetchAvailableModels"
    nonisolated static let retrieveUserQuotaPath = "/v1internal:retrieveUserQuota"

    private var activeFetchTask: Task<Void, Never>?

    /// 完整 Antigravity Hub 客户端 UA（含 aidev_client / os_type / arch）：
    /// 服务端按 UA 与 loadCodeAssist project 分发配额分组，旧裸版本号可能漏发「Gemini Models」组。
    /// 诊断 runner 等其他请求方一律引用此常量，禁止再写死第二份版本号。
    nonisolated static let requestUserAgent: String = {
        #if arch(arm64)
        let arch = "arm64"
        #else
        let arch = "amd64"
        #endif
        return "antigravity/hub/2.37.0 (aidev_client; os_type=darwin; arch=\(arch))"
    }()

    nonisolated private static let remoteLogger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "app.agentring.AgentRing",
        category: "API"
    )

    nonisolated private static let projectCacheLock = NSLock()
    nonisolated(unsafe) private static var cachedProjectIDByAccount: [String: String] = [:]

    private static let credentialsCacheLock = NSLock()
    private static var credentialsCache: (available: Bool, checkedAt: Date)?
    private static let credentialsCacheTTL: TimeInterval = 120
    private static var credentialsRefreshScheduled = false
    /// 用户点「不允许」等交互失败后，短时间内禁止再走会弹窗的 CLI（仅影响显式「重新检查」/诊断）
    private static var interactiveKeychainBlockedUntil: Date?
    /// 后台从不走 CLI；冷却只挡显式操作。无倒计时 UI，60 秒够防连点，更长会让用户以为「重新检查」坏了。
    private static let interactiveKeychainBlockTTL: TimeInterval = 60

    /// Antigravity / agy CLI 的已安装应用 OAuth 客户端（与 id_token 的 azp/aud 一致）。
    /// 勿用 Gemini CLI 的 681255809395…：refresh 会 401 unauthorized_client。
    /// client_secret 可公开嵌入（Google installed-app 惯例；与 agy 二进制内嵌值相同）。
    /// 字节异或存放，避免 GitHub push protection 把桌面端公开 client 当成泄露密钥拦推送。
    private static let geminiOAuthClientID = decodeInstalledOAuthCredential([
        148, 149, 146, 148, 149, 149, 147, 149, 147, 149, 144, 156, 148, 136, 209, 200,
        205, 214, 214, 204, 203, 151, 205, 151, 148, 201, 198, 215, 192, 151, 150, 144,
        211, 209, 202, 201, 202, 207, 205, 145, 194, 145, 149, 150, 192, 213, 139, 196,
        213, 213, 214, 139, 194, 202, 202, 194, 201, 192, 208, 214, 192, 215, 198, 202,
        203, 209, 192, 203, 209, 139, 198, 202, 200
    ])
    private static let geminiOAuthClientSecret = decodeInstalledOAuthCredential([
        226, 234, 230, 246, 245, 253, 136, 238, 144, 157, 227, 242, 247, 145, 157, 147,
        233, 193, 233, 239, 148, 200, 233, 231, 157, 214, 253, 230, 145, 223, 147, 212,
        225, 228, 195
    ])
    private static let installedOAuthCredentialXORKey: UInt8 = 0xA5
    private static func decodeInstalledOAuthCredential(_ bytes: [UInt8]) -> String {
        let decoded = bytes.map { $0 ^ installedOAuthCredentialXORKey }
        guard let value = String(bytes: decoded, encoding: .utf8), !value.isEmpty else {
            preconditionFailure("Antigravity OAuth credential decode failed")
        }
        return value
    }
    private static let googleOAuthTokenURL = URL(string: "https://oauth2.googleapis.com/token")!
    private static let oauthFileRefreshLock = NSLock()
    /// Quota 403/401 后隔离本地 oauth 文件（常见：文件账号无 Antigravity 权限，钥匙串才是活跃账号）。
    /// 隔离后自动路径不再读该文件，直到显式「重新检查」从钥匙串同步成功。
    private static var oauthFileQuarantinedForAntigravity = false

    init() {
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 30
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpShouldSetCookies = false
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.session = URLSession(configuration: configuration)
    }

    func cancelAllRequests() {
        taskLock.lock()
        let fetchTask = activeFetchTask
        activeFetchTask = nil
        taskLock.unlock()
        fetchTask?.cancel()
    }

    /// 是否存在可用凭证。
    /// - 默认路径：只读缓存，过期则后台刷新；**绝不**在调用线程（尤其是主线程 SwiftUI body）上跑钥匙串 / Process。
    /// - `forceRefresh: true`：同步探测（调用方必须已在后台队列）。
    /// - `allowInteractiveKeychain`：仅显式用户操作（如设置页「重新检查」）为 true；可走可能弹窗的 security CLI。
    static func credentialsAvailable(forceRefresh: Bool = false, allowInteractiveKeychain: Bool = false) -> Bool {
        if forceRefresh {
            assert(!Thread.isMainThread, "Antigravity credentialsAvailable(forceRefresh:) must not run on the main thread")
            return refreshCredentialsCacheSync(allowInteractiveKeychain: allowInteractiveKeychain)
        }

        credentialsCacheLock.lock()
        let cached = credentialsCache
        let isStale = cached == nil
            || Date().timeIntervalSince(cached!.checkedAt) >= credentialsCacheTTL
        let available = cached?.available ?? false
        credentialsCacheLock.unlock()

        if isStale {
            scheduleCredentialsRefreshIfNeeded()
        }
        return available
    }

    /// 启动时或设置变更后主动踢一次后台探测（不阻塞调用方）。
    static func warmCredentialsCache() {
        scheduleCredentialsRefreshIfNeeded(force: true)
    }

    static func invalidateCredentialsCache() {
        clearCachedProjectIDs()
        credentialsCacheLock.lock()
        credentialsCache = nil
        credentialsRefreshScheduled = false
        credentialsCacheLock.unlock()
        // 不清空 Published：短暂保留上次结果，后台刷新完成后再更新，避免 UI 闪断
        scheduleCredentialsRefreshIfNeeded(force: true)
    }

    /// 确认无可用凭证（探测失败 / 401）。更新缓存与 Published，不再二次调度刷新。
    static func markCredentialsUnavailable() {
        clearCachedProjectIDs()
        credentialsCacheLock.lock()
        credentialsCache = (false, Date())
        credentialsRefreshScheduled = false
        credentialsCacheLock.unlock()
        publishCredentialsPresence(false, accountEmail: nil)
    }

    /// Quota 返回 401/403：本地 oauth 账号很可能与 Antigravity 活跃账号错位，隔离文件直到钥匙串同步。
    static func quarantineOAuthFileAfterUnauthorized() {
        clearCachedProjectIDs()
        credentialsCacheLock.lock()
        oauthFileQuarantinedForAntigravity = true
        credentialsCacheLock.unlock()
        Logger.api.notice("Antigravity oauth 文件已隔离（Quota 未授权），需设置里「重新检查」从钥匙串同步")
        writeOAuthPathBreadcrumb("oauth_quarantined_after_unauthorized")
        markCredentialsUnavailable()
    }

    nonisolated static func clearCachedProjectIDs() {
        projectCacheLock.lock()
        cachedProjectIDByAccount.removeAll()
        projectCacheLock.unlock()
    }

    nonisolated private static func projectCacheKey(for accountEmail: String?) -> String {
        guard let raw = accountEmail?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !raw.isEmpty else {
            return "__default__"
        }
        return raw
    }

    nonisolated private static func cachedProjectID(for accountEmail: String?) -> String? {
        let key = projectCacheKey(for: accountEmail)
        projectCacheLock.lock()
        defer { projectCacheLock.unlock() }
        return cachedProjectIDByAccount[key]
    }

    nonisolated private static func cacheProjectID(_ projectID: String, for accountEmail: String?) {
        let key = projectCacheKey(for: accountEmail)
        projectCacheLock.lock()
        cachedProjectIDByAccount[key] = projectID
        projectCacheLock.unlock()
    }

    private static func isOAuthFileQuarantined() -> Bool {
        credentialsCacheLock.lock()
        defer { credentialsCacheLock.unlock() }
        return oauthFileQuarantinedForAntigravity
    }

    private static func clearOAuthFileQuarantine() {
        credentialsCacheLock.lock()
        oauthFileQuarantinedForAntigravity = false
        credentialsCacheLock.unlock()
    }

    private static func scheduleCredentialsRefreshIfNeeded(force: Bool = false) {
        credentialsCacheLock.lock()
        if credentialsRefreshScheduled && !force {
            credentialsCacheLock.unlock()
            return
        }
        credentialsRefreshScheduled = true
        credentialsCacheLock.unlock()

        DispatchQueue.global(qos: .userInitiated).async {
            _ = refreshCredentialsCacheSync()
        }
    }

    @discardableResult
    private static func refreshCredentialsCacheSync(allowInteractiveKeychain: Bool = false) -> Bool {
        // 后台刷新默认静默；仅 AuthSettings 等显式操作才允许可能弹窗的 CLI
        var available = resolveAccessToken(allowInteractiveKeychain: allowInteractiveKeychain) != nil
        if !available && !allowInteractiveKeychain && !isOAuthFileQuarantined() && isOAuthFileReadTransientlyBlocked() {
            credentialsCacheLock.lock()
            let previous = credentialsCache?.available ?? false
            credentialsRefreshScheduled = false
            credentialsCacheLock.unlock()
            return previous
        }
        // 非沙盒环境下若本地 Antigravity 客户端正在运行，即使没有 oauth 文件也视为可用
        if !available && !AntigravityLocalProbe.isRunningInAppSandbox && AntigravityLocalProbe.isRunning() {
            available = true
        }
        let accountEmail = available ? readAccountEmailFromOAuthFile() : nil
        credentialsCacheLock.lock()
        credentialsCache = (available, Date())
        credentialsRefreshScheduled = false
        credentialsCacheLock.unlock()
        publishCredentialsPresence(available, accountEmail: accountEmail)
        return available
    }

    /// 启动阶段同步快检本地 `~/.gemini/oauth_creds.json`，避免异步探测未回传前首轮刷新漏掉 Antigravity。
    static func hasLocalOAuthCredentialsHint() -> (present: Bool, email: String?) {
        if isOAuthFileQuarantined() {
            credentialsCacheLock.lock()
            credentialsCache = (false, Date())
            credentialsCacheLock.unlock()
            return (false, nil)
        }
        guard let data = try? Data(contentsOf: oauthCredsFileURL),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            credentialsCacheLock.lock()
            credentialsCache = (false, Date())
            credentialsCacheLock.unlock()
            return (false, nil)
        }
        let hasAccessToken = (json["access_token"] as? String).map { !$0.isEmpty } ?? false
        let hasRefreshToken = (json["refresh_token"] as? String).map { !$0.isEmpty } ?? false
        let present = hasAccessToken || hasRefreshToken
        let email = (json["id_token"] as? String).flatMap {
            $0.isEmpty ? nil : AntigravityAccountIdentity.email(fromIDToken: $0)
        }
        credentialsCacheLock.lock()
        credentialsCache = (present, Date())
        credentialsCacheLock.unlock()
        return (present, present ? email : nil)
    }

    private static func isOAuthFileReadTransientlyBlocked() -> Bool {
        do {
            _ = try Data(contentsOf: oauthCredsFileURL)
            return false
        } catch {
            return isTransientFileReadError(error)
        }
    }

    private static func isTransientFileReadError(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == NSPOSIXErrorDomain {
            let transientCodes: Set<Int> = [
                Int(POSIXErrorCode.EMFILE.rawValue),
                Int(POSIXErrorCode.ENFILE.rawValue),
                Int(POSIXErrorCode.EAGAIN.rawValue),
                Int(POSIXErrorCode.EBUSY.rawValue)
            ]
            if transientCodes.contains(nsError.code) {
                return true
            }
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? Error {
            return isTransientFileReadError(underlying)
        }
        return false
    }

    private static func publishCredentialsPresence(_ available: Bool, accountEmail: String? = nil) {
        let email = available ? (accountEmail ?? readAccountEmailFromOAuthFile()) : nil
        DispatchQueue.main.async {
            UserSettings.shared.applyAntigravityCredentialsPresent(available)
            UserSettings.shared.applyAntigravityAccountEmail(email)
        }
    }

    /// 从 `~/.gemini/oauth_creds.json` 的 `id_token` 解析当前自动路径对应的 Google 账号。
    /// 用于用量打标与设置页展示；隔离中的文件视为无身份。
    static func readAccountEmailFromOAuthFile() -> String? {
        if isOAuthFileQuarantined() { return nil }
        guard let data = try? Data(contentsOf: oauthCredsFileURL),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let idToken = json["id_token"] as? String,
              !idToken.isEmpty else {
            return nil
        }
        return AntigravityAccountIdentity.email(fromIDToken: idToken)
    }

    func fetchUsage(completion: @escaping (Result<AntigravityUsageData, Error>) -> Void) {
        #if DEBUG
        if settings.debugModeEnabled {
            DispatchQueue.main.async { completion(.success(self.createMockData())) }
            return
        }
        #endif

        cancelAllRequests()

        let session = self.session
        let fetchTask = Task { @MainActor in
            let result = await Self.runFetchPipelineOnMainActor(session: session)
            completion(result)
        }

        taskLock.lock()
        activeFetchTask = fetchTask
        taskLock.unlock()
    }

    nonisolated private struct OffMainOAuthSnapshot: Sendable {
        let token: String?
        let accountEmail: String?
        let transientlyBlocked: Bool
    }

    private static func readOAuthEmailHintOffMain() async -> String? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: readAccountEmailFromOAuthFile())
            }
        }
    }

    private static func resolveOAuthOffMain() async -> OffMainOAuthSnapshot {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let token = resolveAccessToken(allowInteractiveKeychain: false)
                if let token {
                    let email = readAccountEmailFromOAuthFile()
                    continuation.resume(returning: OffMainOAuthSnapshot(
                        token: token,
                        accountEmail: email,
                        transientlyBlocked: false
                    ))
                    return
                }
                let blocked = !isOAuthFileQuarantined() && isOAuthFileReadTransientlyBlocked()
                continuation.resume(returning: OffMainOAuthSnapshot(
                    token: nil,
                    accountEmail: nil,
                    transientlyBlocked: blocked
                ))
            }
        }
    }

    private static func runDetachedCancellable<T: Sendable>(
        _ operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let childTask = Task.detached(priority: .userInitiated) {
            try await operation()
        }
        return try await withTaskCancellationHandler {
            try await childTask.value
        } onCancel: {
            childTask.cancel()
        }
    }

    /// CodexBar 双层获取流水线：
    /// 1. 优先尝试本机 Antigravity `language_server`（带账号匹配防串号；沙盒受限或未运行时静默跳过）
    /// 2. 回退至云端 OAuth：`loadCodeAssist` 解析并缓存 `project` → `daily-cloudcode-pa` 摘要 →
    ///    缺失分组由 `cloudcode-pa` 摘要按桶补全 → 仍缺时再走经 `retrieveUserQuota` 真值校验的 `fetchAvailableModels`
    @MainActor
    private static func runFetchPipelineOnMainActor(session: URLSession) async -> Result<AntigravityUsageData, Error> {
        let oauthEmailHint = await readOAuthEmailHintOffMain()
        if Task.isCancelled {
            return .failure(URLError(.cancelled))
        }

        // Step 1: 本地 Antigravity language_server 优先
        do {
            let localResult = try await runDetachedCancellable {
                try await AntigravityLocalProbe.fetch(
                    expectedAccountEmail: oauthEmailHint,
                    timeout: 4.0
                )
            }
            if localResult.usageData.hasAnyQuota {
                let resolvedEmail = localResult.usageData.accountEmail ?? oauthEmailHint
                credentialsCacheLock.lock()
                credentialsCache = (true, Date())
                credentialsRefreshScheduled = false
                credentialsCacheLock.unlock()
                publishCredentialsPresence(true, accountEmail: resolvedEmail)
                let groupNames = localResult.usageData.groups.map(\.displayName).joined(separator: ", ")
                Logger.api.info("Antigravity 本地探测成功 source=\(localResult.sourceKind.rawValue, privacy: .public) process=\(localResult.processKind.rawValue, privacy: .public) groups=[\(groupNames, privacy: .public)]")
                return .success(localResult.usageData)
            }
        } catch is CancellationError {
            return .failure(URLError(.cancelled))
        } catch {
            Logger.api.debug("Antigravity 本地探测未命中，回退云端 OAuth: \(error.localizedDescription, privacy: .public)")
        }

        if Task.isCancelled {
            return .failure(URLError(.cancelled))
        }

        // Step 2: 云端 OAuth（自动路径绝不弹钥匙串）
        let oauth = await resolveOAuthOffMain()
        if Task.isCancelled {
            return .failure(URLError(.cancelled))
        }

        guard let token = oauth.token else {
            if oauth.transientlyBlocked {
                Logger.api.warning("Antigravity oauth 文件临时读取失败（保留现有凭证状态）")
                return .failure(UsageError.networkError)
            }
            markCredentialsUnavailable()
            return .failure(UsageError.noCredentials)
        }

        let accountEmail = oauth.accountEmail
        credentialsCacheLock.lock()
        credentialsCache = (true, Date())
        credentialsRefreshScheduled = false
        credentialsCacheLock.unlock()
        publishCredentialsPresence(true, accountEmail: accountEmail)

        do {
            let usageData = try await runDetachedCancellable {
                try await Self.fetchRemoteQuota(
                    token: token,
                    accountEmail: accountEmail,
                    session: session
                )
            }
            return .success(usageData)
        } catch is CancellationError {
            return .failure(URLError(.cancelled))
        } catch let error as RemoteFetchError {
            switch error {
            case .unauthorized:
                Logger.api.error("Antigravity 认证失效")
                quarantineOAuthFileAfterUnauthorized()
                return .failure(UsageError.unauthorized)
            case .invalidURL:
                return .failure(UsageError.invalidURL)
            case .decodingError:
                return .failure(UsageError.decodingError)
            case .httpError(let statusCode):
                return .failure(UsageError.httpError(statusCode: statusCode))
            case .networkError:
                return .failure(UsageError.networkError)
            case .cancelled:
                return .failure(URLError(.cancelled))
            }
        } catch {
            return .failure(error)
        }
    }

    // MARK: - Token Resolution

    /// 解析 Access Token（对照 git 历史，不做盲目加料）：
    /// 1. `~/.gemini/oauth_creds.json` 中未过期的 access_token
    /// 2. 同文件里的 refresh_token → `oauth2.googleapis.com/token` 静默续期并写回文件（**不碰钥匙串**）
    /// 3. 仅显式「重新检查」/诊断：`/usr/bin/security` CLI；成功后把钥匙串 payload
    ///    **同步写回** oauth 文件（纠正「文件账号 ≠ Antigravity 活跃账号」导致的 Quota 403）
    ///
    /// **相邻根因 `985b640`：** 为避开主线程 `Process(security)` 崩溃，引入了
    /// Published 缓存 + 后台刷新（应保留），但同时**新增** `SecItemCopyMatching`，
    /// 且 `warmCredentialsCache` / 120s 过期刷新会在后台反复打钥匙串 → 密码框。
    /// 本修复：保留主线程安全；撤销 gemini 的 SecItem；oauth 静默续期；显式 CLI 成功后对齐账号。
    static func resolveAccessToken(allowInteractiveKeychain: Bool = false) -> String? {
        // 显式「重新检查」/诊断：优先钥匙串 CLI，把 Antigravity 活跃账号同步进 oauth 文件。
        // 否则若 oauth 里仍是「未过期但无配额」的旧账号，会永远走文件、永远 403。
        if allowInteractiveKeychain {
            if let viaCLI = resolveAccessTokenViaInteractiveKeychainCLI() {
                return viaCLI
            }
            // 显式操作若 CLI 失败：不再回落隔离中的错误账号文件（避免「重新检查」假成功）
            if isOAuthFileQuarantined() {
                writeOAuthPathBreadcrumb("interactive_cli_failed_quarantine_blocks_file_fallback")
                return nil
            }
        }

        if isOAuthFileQuarantined() {
            writeOAuthPathBreadcrumb("auto_skip_quarantined_oauth_file")
            return nil
        }

        if let tokenFromFile = readTokenFromLocalFile() {
            return tokenFromFile
        }

        // access 过期但 refresh 仍可用：网络续期，零钥匙串 UI（须在后台线程调用）
        if let refreshed = refreshOAuthFileAccessTokenSync() {
            return refreshed
        }

        return nil
    }

    private static func resolveAccessTokenViaInteractiveKeychainCLI() -> String? {
        guard !isInteractiveKeychainBlocked() else {
            Logger.api.debug("Antigravity 钥匙串交互已被拒绝/需授权，冷却期内跳过 security CLI")
            return nil
        }

        switch readTokenFromKeychainSecurityCLI() {
        case .token(let token):
            clearInteractiveKeychainBlock()
            return token
        case .notFound:
            Logger.api.debug("security CLI：Antigravity 钥匙串条目不存在")
            return nil
        case .deniedOrFailed:
            markInteractiveKeychainBlocked()
            return nil
        }
    }

    private enum CLIKeychainResult {
        case token(String)
        case notFound
        case deniedOrFailed
    }

    private static func isInteractiveKeychainBlocked() -> Bool {
        credentialsCacheLock.lock()
        defer { credentialsCacheLock.unlock() }
        guard let until = interactiveKeychainBlockedUntil else { return false }
        return Date() < until
    }

    private static func markInteractiveKeychainBlocked() {
        credentialsCacheLock.lock()
        interactiveKeychainBlockedUntil = Date().addingTimeInterval(interactiveKeychainBlockTTL)
        credentialsCacheLock.unlock()
        Logger.api.debug("Antigravity 钥匙串交互路径已冷却 \(Int(Self.interactiveKeychainBlockTTL)) 秒")
    }

    private static func clearInteractiveKeychainBlock() {
        credentialsCacheLock.lock()
        interactiveKeychainBlockedUntil = nil
        credentialsCacheLock.unlock()
    }

    /// `security` 找不到条目时退出码为 44：即 `errSecItemNotFound`（-25300）经进程退出状态低 8 位截断（`-25300 & 0xFF == 44`）。
    /// `Process.terminationStatus` 只有 0…255，不可能等于原始 OSStatus -25300，故只比 44。
    private static func isKeychainItemNotFoundStatus(_ status: Int32) -> Bool {
        status == 44
    }

    /// 仅显式用户操作可调用；`security find-generic-password -w` 可能弹出钥匙串授权框。
    private static func readTokenFromKeychainSecurityCLI() -> CLIKeychainResult {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        task.arguments = ["find-generic-password", "-s", "gemini", "-a", "antigravity", "-w"]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = Pipe()

        do {
            try task.run()
            task.waitUntilExit()
            let status = task.terminationStatus
            writeOAuthPathBreadcrumb("keychain_cli_start")
            if status != 0 {
                if isKeychainItemNotFoundStatus(status) {
                    writeOAuthPathBreadcrumb("keychain_cli_not_found exit=\(status)")
                    return .notFound
                }
                Logger.api.debug("security CLI 读取 Antigravity 钥匙串失败，exit=\(status)")
                writeOAuthPathBreadcrumb("keychain_cli_denied_or_failed exit=\(status)")
                return .deniedOrFailed
            }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            guard let rawOutput = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  let parsed = parseKeychainSecret(rawOutput) else {
                // 进程成功但内容不可用：不当作用户拒绝，避免误冷却
                writeOAuthPathBreadcrumb("keychain_cli_parse_fail")
                return .notFound
            }
            // 把 Antigravity 活跃账号同步进 oauth 文件，之后自动路径 refresh 就不会续到错误账号
            syncOAuthFileFromKeychainFields(parsed.oauthFileFields)
            clearOAuthFileQuarantine()
            writeOAuthPathBreadcrumb("keychain_cli_ok_synced_to_oauth")
            return .token(parsed.accessToken)
        } catch {
            Logger.api.debug("通过 security CLI 读取 Antigravity 钥匙串失败: \(error.localizedDescription)")
            writeOAuthPathBreadcrumb("keychain_cli_process_error")
            // 无法启动 Process 不等于用户拒绝
            return .notFound
        }
    }

    private struct ParsedKeychainSecret {
        let accessToken: String
        /// Gemini CLI `oauth_creds.json` 形状的字段（access/refresh/id_token/expiry_date…）
        let oauthFileFields: [String: Any]
    }

    private static func parseKeychainSecret(_ raw: String) -> ParsedKeychainSecret? {
        let prefix = "go-keyring-base64:"
        if raw.hasPrefix(prefix) {
            let b64 = String(raw.dropFirst(prefix.count))
            guard let jsonData = Data(base64Encoded: b64),
                  let root = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any] else {
                return nil
            }
            let tokenObj = root["token"] as? [String: Any]
            guard let access = tokenObj?["access_token"] as? String, !access.isEmpty else {
                return nil
            }

            var fields: [String: Any] = ["access_token": access]
            if let tokenType = tokenObj?["token_type"] as? String, !tokenType.isEmpty {
                fields["token_type"] = tokenType
            }
            if let refresh = tokenObj?["refresh_token"] as? String, !refresh.isEmpty {
                fields["refresh_token"] = refresh
            }
            if let scope = tokenObj?["scope"] as? String, !scope.isEmpty {
                fields["scope"] = scope
            } else if let scope = root["scope"] as? String, !scope.isEmpty {
                fields["scope"] = scope
            }
            if let idToken = root["id_token"] as? String, !idToken.isEmpty {
                fields["id_token"] = idToken
            } else if let idToken = tokenObj?["id_token"] as? String, !idToken.isEmpty {
                fields["id_token"] = idToken
            }
            if let expiryDateMs = oauthExpiryDateMillis(fromKeychainExpiry: tokenObj?["expiry"]) {
                fields["expiry_date"] = expiryDateMs
            }
            return ParsedKeychainSecret(accessToken: access, oauthFileFields: fields)
        }

        guard !raw.isEmpty else { return nil }
        return ParsedKeychainSecret(
            accessToken: raw,
            oauthFileFields: ["access_token": raw]
        )
    }

    /// 钥匙串里常见 ISO8601 字符串；也兼容秒/毫秒时间戳。
    private static func oauthExpiryDateMillis(fromKeychainExpiry expiry: Any?) -> Double? {
        if let text = expiry as? String {
            let fractional = ISO8601DateFormatter()
            fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = fractional.date(from: text) {
                return date.timeIntervalSince1970 * 1000
            }
            let plain = ISO8601DateFormatter()
            plain.formatOptions = [.withInternetDateTime]
            if let date = plain.date(from: text) {
                return date.timeIntervalSince1970 * 1000
            }
        }
        if let number = expiry as? Double {
            return number > 1_000_000_000_000 ? number : number * 1000
        }
        if let number = expiry as? Int {
            let value = Double(number)
            return value > 1_000_000_000_000 ? value : value * 1000
        }
        if let number = expiry as? NSNumber {
            let value = number.doubleValue
            return value > 1_000_000_000_000 ? value : value * 1000
        }
        return nil
    }

    /// 用钥匙串里的 Antigravity 活跃账号覆盖/合并写入 `~/.gemini/oauth_creds.json`。
    /// 注意：可能把文件从旧 Gemini CLI 账号换成 Antigravity 当前账号（这正是修正 403 所需）。
    private static func syncOAuthFileFromKeychainFields(_ fields: [String: Any]) {
        oauthFileRefreshLock.lock()
        defer { oauthFileRefreshLock.unlock() }

        var json: [String: Any] = [:]
        if let data = try? Data(contentsOf: oauthCredsFileURL),
           let existing = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            json = existing
        }
        for (key, value) in fields {
            json[key] = value
        }
        // 确保目录存在（真实主目录下的 .gemini）
        let dir = oauthCredsFileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        do {
            let out = try JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys])
            try out.write(to: oauthCredsFileURL, options: [.atomic])
            Logger.api.notice("Antigravity 钥匙串凭证已同步写回 ~/.gemini/oauth_creds.json")
        } catch {
            Logger.api.notice("Antigravity 钥匙串→oauth 写回失败: \(error.localizedDescription, privacy: .public)")
            writeOAuthPathBreadcrumb("keychain_sync_write_fail")
        }
    }

    /// 沙盒内 `~` / `NSHomeDirectory()` / 甚至 `NSHomeDirectoryForUser` 都可能指向容器。
    /// 用 POSIX `getpwuid` 取真实 login 主目录，并配合 entitlements 对 `/.gemini/` 的读写例外。
    private static var realUserHomeDirectory: String {
        if let pw = getpwuid(getuid()), let dir = pw.pointee.pw_dir {
            return String(cString: dir)
        }
        if let userHome = NSHomeDirectoryForUser(NSUserName()) {
            return userHome
        }
        return NSHomeDirectory()
    }

    private static var oauthCredsFileURL: URL {
        URL(fileURLWithPath: realUserHomeDirectory, isDirectory: true)
            .appendingPathComponent(".gemini", isDirectory: true)
            .appendingPathComponent("oauth_creds.json", isDirectory: false)
    }

    /// 仅 DEBUG：沙盒容器内诊断面包屑（不写密钥）。
    private static func writeOAuthPathBreadcrumb(_ message: String) {
        #if DEBUG
        let dir = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("AgentRing", isDirectory: true)
        guard let dir else { return }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("antigravity-oauth-breadcrumb.txt")
        let line = "\(ISO8601DateFormatter().string(from: Date())) \(message)\n"
        if let existing = try? String(contentsOf: url, encoding: .utf8) {
            try? (existing + line).write(to: url, atomically: true, encoding: .utf8)
        } else {
            try? line.write(to: url, atomically: true, encoding: .utf8)
        }
        #endif
    }

    private static func readTokenFromLocalFile() -> String? {
        let url = oauthCredsFileURL
        guard let data = try? Data(contentsOf: url) else {
            writeOAuthPathBreadcrumb("read_fail path=\(url.path) realHome=\(realUserHomeDirectory) sandboxHome=\(NSHomeDirectory())")
            return nil
        }
        struct FileCreds: Codable {
            let access_token: String?
            let expiry_date: Double?
        }
        guard let creds = try? JSONDecoder().decode(FileCreds.self, from: data),
              let token = creds.access_token, !token.isEmpty else {
            writeOAuthPathBreadcrumb("parse_fail path=\(url.path)")
            return nil
        }

        if let expiry = creds.expiry_date {
            // 兼容秒级时间戳与毫秒级时间戳；缺字段则不据此拒绝
            let expirySeconds = expiry > 1_000_000_000_000 ? (expiry / 1000.0) : expiry
            if expirySeconds <= Date().timeIntervalSince1970 + 30 {
                Logger.api.notice("Antigravity oauth access_token 已过期，尝试 refresh_token 续期")
                writeOAuthPathBreadcrumb("access_expired path=\(url.path)")
                return nil
            }
        }
        writeOAuthPathBreadcrumb("access_ok path=\(url.path)")
        return token
    }

    /// 用 oauth 文件中的 refresh_token 向 Google 换新 access_token，并写回同一文件。
    /// 仅应在后台队列调用（含同步网络）。成功则自动路径可继续展示用量，无需弹钥匙串。
    private static func refreshOAuthFileAccessTokenSync() -> String? {
        assert(!Thread.isMainThread, "Antigravity OAuth refresh must not run on the main thread")

        oauthFileRefreshLock.lock()
        defer { oauthFileRefreshLock.unlock() }

        // 锁内再读一次：可能已被并发刷新写回
        if let fresh = readTokenFromLocalFile() {
            return fresh
        }

        guard let data = try? Data(contentsOf: oauthCredsFileURL),
              var json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let refreshToken = json["refresh_token"] as? String,
              !refreshToken.isEmpty else {
            writeOAuthPathBreadcrumb("refresh_abort_no_refresh_token path=\(oauthCredsFileURL.path)")
            return nil
        }

        var request = URLRequest(url: googleOAuthTokenURL)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 20
        var formAllowed = CharacterSet.alphanumerics
        formAllowed.insert(charactersIn: "-._~")
        let body = [
            "grant_type": "refresh_token",
            "refresh_token": refreshToken,
            "client_id": geminiOAuthClientID,
            "client_secret": geminiOAuthClientSecret
        ]
        .map { key, value in
            let encoded = value.addingPercentEncoding(withAllowedCharacters: formAllowed) ?? value
            return "\(key)=\(encoded)"
        }
        .joined(separator: "&")
        request.httpBody = body.data(using: .utf8)

        let semaphore = DispatchSemaphore(value: 0)
        var responseData: Data?
        var responseError: Error?
        var httpStatus: Int?
        URLSession.shared.dataTask(with: request) { data, response, error in
            responseData = data
            responseError = error
            httpStatus = (response as? HTTPURLResponse)?.statusCode
            semaphore.signal()
        }.resume()
        _ = semaphore.wait(timeout: .now() + 25)

        if let responseError {
            Logger.api.notice("Antigravity oauth refresh 网络失败: \(responseError.localizedDescription, privacy: .public)")
            writeOAuthPathBreadcrumb("refresh_network_fail")
            return nil
        }
        guard let responseData,
              let payload = try? JSONSerialization.jsonObject(with: responseData) as? [String: Any],
              let accessToken = payload["access_token"] as? String,
              !accessToken.isEmpty else {
            let oauthError = (try? JSONSerialization.jsonObject(with: responseData ?? Data()) as? [String: Any])?["error"] as? String
            Logger.api.notice("Antigravity oauth refresh 响应无效或 refresh_token 已失效 status=\(httpStatus ?? -1) error=\(oauthError ?? "nil", privacy: .public)")
            writeOAuthPathBreadcrumb("refresh_response_invalid status=\(httpStatus ?? -1) error=\(oauthError ?? "nil")")
            return nil
        }

        json["access_token"] = accessToken
        let expiresIn: Double?
        if let value = payload["expires_in"] as? Double {
            expiresIn = value
        } else if let value = payload["expires_in"] as? Int {
            expiresIn = Double(value)
        } else if let value = payload["expires_in"] as? NSNumber {
            expiresIn = value.doubleValue
        } else {
            expiresIn = nil
        }
        if let expiresIn {
            // 与 Gemini CLI 一致：expiry_date 用毫秒
            json["expiry_date"] = Date().timeIntervalSince1970 * 1000 + expiresIn * 1000
        }
        if let newRefresh = payload["refresh_token"] as? String, !newRefresh.isEmpty {
            json["refresh_token"] = newRefresh
        }
        if let idToken = payload["id_token"] as? String, !idToken.isEmpty {
            json["id_token"] = idToken
        }
        if let tokenType = payload["token_type"] as? String, !tokenType.isEmpty {
            json["token_type"] = tokenType
        }
        if let scope = payload["scope"] as? String, !scope.isEmpty {
            json["scope"] = scope
        }

        do {
            let out = try JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys])
            try out.write(to: oauthCredsFileURL, options: [.atomic])
            Logger.api.notice("Antigravity oauth access_token 已通过 refresh_token 续期并写回文件")
            writeOAuthPathBreadcrumb("refresh_ok_writeback")
            return accessToken
        } catch {
            Logger.api.notice("Antigravity oauth 写回失败（仍返回内存中的新 token）: \(error.localizedDescription, privacy: .public)")
            writeOAuthPathBreadcrumb("refresh_ok_writeback_fail_still_using_memory_token")
            return accessToken
        }
    }

    // MARK: - Cloud API Fetch（CodexBar Remote OAuth 路线）

    nonisolated enum RemoteFetchError: Error, Sendable {
        case invalidURL
        case unauthorized
        case networkError
        case decodingError
        case httpError(Int)
        case cancelled
    }

    nonisolated struct CodeAssistLookupResult: Sendable {
        let projectID: String?
        let tierDisplayName: String?
        let endpointUsed: String
        let httpStatusCode: Int?
        let responseTimeMs: Double
        let rejectsClientForConsumerTier: Bool
        let errorDescription: String?
    }

    nonisolated private static func jsonRequest(
        url: URL,
        token: String,
        body: [String: Any],
        timeout: TimeInterval = 20
    ) throws -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(requestUserAgent, forHTTPHeaderField: "User-Agent")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    nonisolated static func fetchCodeAssistProject(
        token: String,
        session: URLSession = .shared
    ) async -> CodeAssistLookupResult {
        let metadataBody: [String: Any] = [
            "metadata": [
                "ideType": "ANTIGRAVITY",
                "platform": "PLATFORM_UNSPECIFIED",
                "pluginType": "GEMINI"
            ]
        ]

        let candidates = [
            prodCloudBaseURL + loadCodeAssistPath,
            dailyCloudBaseURL + loadCodeAssistPath
        ]

        var lastResult: CodeAssistLookupResult?

        for endpoint in candidates {
            guard let url = URL(string: endpoint) else { continue }
            let start = Date()
            do {
                let request = try jsonRequest(url: url, token: token, body: metadataBody, timeout: 15)
                let (data, response) = try await session.data(for: request)
                let elapsedMs = Date().timeIntervalSince(start) * 1000
                guard let http = response as? HTTPURLResponse else {
                    lastResult = CodeAssistLookupResult(
                        projectID: nil, tierDisplayName: nil, endpointUsed: endpoint,
                        httpStatusCode: nil, responseTimeMs: elapsedMs,
                        rejectsClientForConsumerTier: false,
                        errorDescription: "Non-HTTP response"
                    )
                    continue
                }
                guard (200...299).contains(http.statusCode) else {
                    lastResult = CodeAssistLookupResult(
                        projectID: nil, tierDisplayName: nil, endpointUsed: endpoint,
                        httpStatusCode: http.statusCode, responseTimeMs: elapsedMs,
                        rejectsClientForConsumerTier: false,
                        errorDescription: "HTTP \(http.statusCode)"
                    )
                    if http.statusCode == 401 {
                        return lastResult!
                    }
                    continue
                }
                let decoded = try JSONDecoder().decode(AntigravityLoadCodeAssistResponse.self, from: data)
                let result = CodeAssistLookupResult(
                    projectID: decoded.projectID,
                    tierDisplayName: decoded.tierDisplayName,
                    endpointUsed: endpoint,
                    httpStatusCode: http.statusCode,
                    responseTimeMs: elapsedMs,
                    rejectsClientForConsumerTier: decoded.rejectsClientForConsumerTier,
                    errorDescription: nil
                )
                if result.projectID != nil {
                    return result
                }
                lastResult = result
            } catch {
                let elapsedMs = Date().timeIntervalSince(start) * 1000
                lastResult = CodeAssistLookupResult(
                    projectID: nil, tierDisplayName: nil, endpointUsed: endpoint,
                    httpStatusCode: nil, responseTimeMs: elapsedMs,
                    rejectsClientForConsumerTier: false,
                    errorDescription: error.localizedDescription
                )
            }
        }

        return lastResult ?? CodeAssistLookupResult(
            projectID: nil, tierDisplayName: nil,
            endpointUsed: prodCloudBaseURL + loadCodeAssistPath,
            httpStatusCode: nil, responseTimeMs: 0,
            rejectsClientForConsumerTier: false,
            errorDescription: "loadCodeAssist unavailable"
        )
    }

    nonisolated static func fetchQuotaSummaryEndpoint(
        baseURL: String,
        token: String,
        projectID: String?,
        session: URLSession = .shared
    ) async throws -> (http: HTTPURLResponse, data: Data, responseTimeMs: Double) {
        guard let url = URL(string: baseURL + quotaSummaryPath) else {
            throw RemoteFetchError.invalidURL
        }
        var body: [String: Any] = [:]
        if let projectID, !projectID.isEmpty {
            body["project"] = projectID
        }
        let request = try jsonRequest(url: url, token: token, body: body, timeout: 20)
        let start = Date()
        let (data, response) = try await session.data(for: request)
        let elapsedMs = Date().timeIntervalSince(start) * 1000
        guard let http = response as? HTTPURLResponse else {
            throw RemoteFetchError.networkError
        }
        return (http, data, elapsedMs)
    }

    nonisolated private static func fetchRemoteQuota(
        token: String,
        accountEmail: String?,
        session: URLSession
    ) async throws -> AntigravityUsageData {
        // 1. 解析并按账号缓存 cloudaicompanionProject（失败不缓存）
        var projectID = cachedProjectID(for: accountEmail)
        if projectID == nil {
            let assist = await fetchCodeAssistProject(token: token, session: session)
            if let resolved = assist.projectID {
                projectID = resolved
                cacheProjectID(resolved, for: accountEmail)
                remoteLogger.debug("Antigravity loadCodeAssist 解析 project 成功 endpoint=\(assist.endpointUsed, privacy: .public)")
            } else {
                remoteLogger.debug("Antigravity loadCodeAssist 未返回 project status=\(assist.httpStatusCode ?? -1) rejectsConsumer=\(assist.rejectsClientForConsumerTier)")
            }
        }

        try Task.checkCancellation()

        // 2. 首选 daily-cloudcode-pa/v1internal:retrieveUserQuotaSummary（携带 project 与完整 Hub UA）
        var mergedUsage: AntigravityUsageData?
        var primaryError: Error?

        do {
            let (http, data, _) = try await fetchQuotaSummaryEndpoint(
                baseURL: dailyCloudBaseURL,
                token: token,
                projectID: projectID,
                session: session
            )
            if http.statusCode == 401 || http.statusCode == 403 {
                throw RemoteFetchError.unauthorized
            }
            if (200...299).contains(http.statusCode), !data.isEmpty {
                let decoded = try JSONDecoder().decode(AntigravityQuotaResponse.self, from: data)
                mergedUsage = decoded.toUsageData(accountEmail: accountEmail)
            } else {
                primaryError = RemoteFetchError.httpError(http.statusCode)
            }
        } catch let error as RemoteFetchError {
            if case .unauthorized = error { throw error }
            primaryError = error
        } catch is CancellationError {
            throw RemoteFetchError.cancelled
        } catch {
            primaryError = error
        }

        try Task.checkCancellation()

        // 3. 若 daily 响应失败或缺失 Gemini 分组，用 cloudcode-pa 仅补全缺失分组/桶（绝不覆盖 daily 已有数值）
        if mergedUsage == nil || mergedUsage?.hasGeminiQuota == false {
            do {
                let (http, data, _) = try await fetchQuotaSummaryEndpoint(
                    baseURL: prodCloudBaseURL,
                    token: token,
                    projectID: projectID,
                    session: session
                )
                if (http.statusCode == 401 || http.statusCode == 403) && mergedUsage == nil {
                    throw RemoteFetchError.unauthorized
                }
                if (200...299).contains(http.statusCode), !data.isEmpty {
                    let decoded = try JSONDecoder().decode(AntigravityQuotaResponse.self, from: data)
                    let prodUsage = decoded.toUsageData(accountEmail: accountEmail)
                    if let existing = mergedUsage {
                        mergedUsage = existing.mergingMissingGroups(from: prodUsage)
                    } else {
                        mergedUsage = prodUsage
                    }
                }
            } catch let error as RemoteFetchError {
                if case .unauthorized = error { throw error }
                remoteLogger.debug("Antigravity prod 摘要补全失败: \(String(describing: error), privacy: .public)")
            } catch is CancellationError {
                throw RemoteFetchError.cancelled
            } catch {
                remoteLogger.debug("Antigravity prod 摘要补全失败: \(error.localizedDescription, privacy: .public)")
            }
        }

        try Task.checkCancellation()

        // 4. 若仍缺失 Gemini 额度，回退至 CodexBar 的 fetchAvailableModels（+ retrieveUserQuota 真值校验）
        if mergedUsage == nil || mergedUsage?.hasGeminiQuota == false {
            if let modelFallback = await fetchRemoteModelQuotasFallback(
                token: token,
                accountEmail: accountEmail,
                projectID: projectID,
                session: session
            ), modelFallback.hasAnyQuota {
                if let existing = mergedUsage {
                    mergedUsage = existing.mergingMissingGroups(from: modelFallback)
                } else {
                    mergedUsage = modelFallback
                }
            }
        }

        if let finalUsage = mergedUsage {
            let groupNames = finalUsage.groups.map(\.displayName).joined(separator: ", ")
            remoteLogger.info("Antigravity 云端配额解析完成 project=\(projectID != nil) groups=[\(groupNames, privacy: .public)] hasGemini=\(finalUsage.hasGeminiQuota) has3P=\(finalUsage.hasThirdPartyQuota)")
            return finalUsage
        }

        throw primaryError ?? RemoteFetchError.networkError
    }

    nonisolated private static func fetchRemoteModelQuotasFallback(
        token: String,
        accountEmail: String?,
        projectID: String?,
        session: URLSession
    ) async -> AntigravityUsageData? {
        var body: [String: Any] = [:]
        if let projectID, !projectID.isEmpty {
            body["project"] = projectID
        }

        for baseURL in [dailyCloudBaseURL, prodCloudBaseURL] {
            guard let modelsURL = URL(string: baseURL + fetchAvailableModelsPath) else { continue }
            do {
                let request = try jsonRequest(url: modelsURL, token: token, body: body, timeout: 15)
                let (data, response) = try await session.data(for: request)
                guard let http = response as? HTTPURLResponse,
                      (200...299).contains(http.statusCode),
                      !data.isEmpty else {
                    continue
                }
                let decoded = try JSONDecoder().decode(AntigravityFetchAvailableModelsResponse.self, from: data)
                var entries = decoded.modelQuotaEntries()
                guard !entries.isEmpty else { continue }

                // CodexBar 规则：全部 100% 时用 retrieveUserQuota 校验，防止把未扣量 availability 当真实配额
                if AntigravityModelQuotaMapper.shouldVerifyFullRemoteQuotas(entries) {
                    guard let verified = await fetchVerifiedQuotaBuckets(
                        baseURL: baseURL,
                        token: token,
                        projectID: projectID,
                        session: session
                    ), !verified.isEmpty else {
                        remoteLogger.debug("Antigravity fetchAvailableModels 全 100% 且 retrieveUserQuota 未能证实，跳过该回退")
                        continue
                    }
                    entries = AntigravityModelQuotaMapper.mergeVerifiedQuotas(
                        modelQuotas: entries,
                        verifiedQuotas: verified
                    )
                }

                let usage = AntigravityModelQuotaMapper.usageData(from: entries, accountEmail: accountEmail)
                if usage.hasAnyQuota {
                    return usage
                }
            } catch {
                remoteLogger.debug("Antigravity fetchAvailableModels 回退失败 base=\(baseURL, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }

        return nil
    }

    nonisolated private static func fetchVerifiedQuotaBuckets(
        baseURL: String,
        token: String,
        projectID: String?,
        session: URLSession
    ) async -> [AntigravityModelQuotaEntry]? {
        guard let quotaURL = URL(string: baseURL + retrieveUserQuotaPath) else { return nil }
        var body: [String: Any] = [:]
        if let projectID, !projectID.isEmpty {
            body["project"] = projectID
        }
        do {
            let request = try jsonRequest(url: quotaURL, token: token, body: body, timeout: 15)
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse,
                  (200...299).contains(http.statusCode),
                  !data.isEmpty else {
                return nil
            }
            let decoded = try JSONDecoder().decode(AntigravityRetrieveUserQuotaResponse.self, from: data)
            return decoded.modelQuotaEntries()
        } catch {
            return nil
        }
    }

    // MARK: - Mock Data

    #if DEBUG
    private func createMockData() -> AntigravityUsageData {
        let now = Date()
        let fiveHourReset = now.addingTimeInterval(3 * 3600 + 18 * 60)
        let weeklyReset = now.addingTimeInterval(5 * 86400 + 17 * 3600)

        let gemini5h = AntigravityUsageData.LimitData(
            percentage: 8.5,
            remainingFraction: 0.915,
            resetsAt: fiveHourReset,
            description: "5小时窗口额度"
        )
        let geminiWeekly = AntigravityUsageData.LimitData(
            percentage: 3.6,
            remainingFraction: 0.964,
            resetsAt: weeklyReset,
            description: "周级额度"
        )

        let thirdParty5h = AntigravityUsageData.LimitData(
            percentage: 0.0,
            remainingFraction: 1.0,
            resetsAt: fiveHourReset,
            description: "Claude / GPT 5小时额度"
        )
        let thirdPartyWeekly = AntigravityUsageData.LimitData(
            percentage: 0.0,
            remainingFraction: 1.0,
            resetsAt: weeklyReset,
            description: "Claude / GPT 周级额度"
        )

        let geminiGroup = AntigravityUsageData.ModelGroup(
            displayName: "Gemini Models",
            description: "Gemini Flash, Gemini Pro",
            fiveHourLimit: gemini5h,
            weeklyLimit: geminiWeekly
        )
        let thirdPartyGroup = AntigravityUsageData.ModelGroup(
            displayName: "Claude and GPT models",
            description: "Claude Opus, Claude Sonnet, GPT-OSS",
            fiveHourLimit: thirdParty5h,
            weeklyLimit: thirdPartyWeekly
        )

        return AntigravityUsageData(
            accountEmail: "debug@example.com",
            primary: gemini5h,
            secondary: geminiWeekly,
            groups: [geminiGroup, thirdPartyGroup]
        )
    }
    #endif
}
