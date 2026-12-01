//
//  AntigravityLocalProbe.swift
//  Agent Ring
//

import Foundation
#if canImport(Darwin)
import Darwin
#endif

// MARK: - 错误与结果模型

nonisolated enum AntigravityLocalProbeError: LocalizedError, Sendable, Equatable {
    case sandboxRestricted
    case notRunning
    case missingCSRFToken
    case portDetectionFailed(String)
    case apiError(String)
    case parseFailed(String)
    case timedOut
    case accountMismatch(expected: String?, found: String?)

    var errorDescription: String? {
        switch self {
        case .sandboxRestricted:
            return "App Sandbox restricts inspecting local Antigravity language_server processes."
        case .notRunning:
            return "Antigravity language server not detected locally."
        case .missingCSRFToken:
            return "Antigravity local language server CSRF token not found."
        case .portDetectionFailed(let message):
            return "Antigravity local port detection failed: \(message)"
        case .apiError(let message):
            return "Antigravity local API error: \(message)"
        case .parseFailed(let message):
            return "Could not parse Antigravity local quota: \(message)"
        case .timedOut:
            return "Antigravity local probe timed out."
        case .accountMismatch(let expected, let found):
            let selected = expected ?? "selected account"
            if let found {
                return "Antigravity local session is signed in as \(found), not \(selected)."
            }
            return "Antigravity local session did not report an email matching \(selected)."
        }
    }
}

nonisolated struct AntigravityLocalProbeResult: Sendable {
    enum SourceKind: String, Sendable {
        case quotaSummary = "local-quota-summary"
        case userStatus = "local-user-status"
        case commandModelConfigs = "local-command-models"
    }

    let usageData: AntigravityUsageData
    let sourceKind: SourceKind
    let processKind: AntigravityLocalProbe.ProcessKind
    let endpointDescription: String
}

// MARK: - Localhost TLS 信任策略（仅限本机回环地址）

nonisolated enum AntigravityLocalhostTrustPolicy {
    static func shouldAcceptServerTrust(
        host: String,
        authenticationMethod: String,
        hasServerTrust: Bool
    ) -> Bool {
        #if !os(Linux)
        guard authenticationMethod == NSURLAuthenticationMethodServerTrust else { return false }
        #endif
        let normalizedHost = host.lowercased()
        guard normalizedHost == "127.0.0.1" || normalizedHost == "localhost" else { return false }
        return hasServerTrust
    }
}

nonisolated private final class AntigravityLocalhostSessionDelegate: NSObject, URLSessionDelegate, URLSessionTaskDelegate, @unchecked Sendable {
    func data(for request: URLRequest, session: URLSession) async throws -> (Data, URLResponse) {
        let state = TaskCancelState()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = session.dataTask(with: request) { data, response, error in
                    if let error {
                        continuation.resume(throwing: error)
                        return
                    }
                    guard let data, let response else {
                        continuation.resume(throwing: AntigravityLocalProbeError.apiError("Empty response"))
                        return
                    }
                    continuation.resume(returning: (data, response))
                }
                state.setTask(task)
                task.resume()
            }
        } onCancel: {
            state.cancel()
        }
    }

    private func evaluateChallenge(
        _ challenge: URLAuthenticationChallenge
    ) -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        #if os(Linux)
        return (.performDefaultHandling, nil)
        #else
        let space = challenge.protectionSpace
        let trust = space.serverTrust
        guard AntigravityLocalhostTrustPolicy.shouldAcceptServerTrust(
            host: space.host,
            authenticationMethod: space.authenticationMethod,
            hasServerTrust: trust != nil
        ), let trust else {
            return (.performDefaultHandling, nil)
        }
        return (.useCredential, URLCredential(trust: trust))
        #endif
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        let (disposition, credential) = evaluateChallenge(challenge)
        completionHandler(disposition, credential)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        let (disposition, credential) = evaluateChallenge(challenge)
        completionHandler(disposition, credential)
    }
}

nonisolated private final class TaskCancelState: @unchecked Sendable {
    private let lock = NSLock()
    private var task: URLSessionDataTask?
    private var isCancelled = false

    func setTask(_ task: URLSessionDataTask) {
        lock.lock()
        self.task = task
        let shouldCancel = isCancelled
        lock.unlock()
        if shouldCancel {
            task.cancel()
        }
    }

    func cancel() {
        lock.lock()
        isCancelled = true
        let task = self.task
        lock.unlock()
        task?.cancel()
    }
}

// MARK: - Darwin 进程与监听端口枚举（对齐 CodexBar DarwinProcessEnumerator）

nonisolated enum AntigravityDarwinProcessEnumerator {
    private static let maxProcArgsBytes = 1_048_576

    static func isAntigravityCandidatePath(_ executablePath: String) -> Bool {
        let lowercasedPath = executablePath.lowercased()
        if lowercasedPath.contains("antigravity") {
            return true
        }
        var basename = URL(fileURLWithPath: lowercasedPath).lastPathComponent
        if basename.hasSuffix(".exe") {
            basename.removeLast(4)
        }
        return basename.hasPrefix("language_server")
            || basename.hasPrefix("language-server")
            || basename == "agy"
            || basename == "antigravity-cli"
            || basename == "antigravity_cli"
    }

    static func parseProcArgs2Arguments(_ data: Data) -> [String]? {
        let bytes = [UInt8](data)
        let argumentCountSize = MemoryLayout<Int32>.size
        guard bytes.count >= argumentCountSize else { return nil }
        let rawCount = UInt32(bytes[0])
            | (UInt32(bytes[1]) << 8)
            | (UInt32(bytes[2]) << 16)
            | (UInt32(bytes[3]) << 24)
        let argumentCount = Int(Int32(bitPattern: rawCount))
        guard argumentCount >= 0, argumentCount <= bytes.count else { return nil }

        var offset = argumentCountSize
        guard let executableTerminator = bytes[offset...].firstIndex(of: 0) else { return nil }
        offset = executableTerminator + 1
        while offset < bytes.count, bytes[offset] == 0 {
            offset += 1
        }

        var arguments: [String] = []
        arguments.reserveCapacity(argumentCount)
        for _ in 0..<argumentCount {
            guard offset < bytes.count,
                  let terminator = bytes[offset...].firstIndex(of: 0),
                  let argument = String(bytes: bytes[offset..<terminator], encoding: .utf8) else {
                return nil
            }
            arguments.append(argument)
            offset = terminator + 1
        }
        return arguments
    }

    #if canImport(Darwin)
    static func allPIDs() -> [Int32] {
        let requiredBytes = proc_listpids(UInt32(PROC_ALL_PIDS), 0, nil, 0)
        guard requiredBytes > 0 else { return [] }
        let stride = MemoryLayout<Int32>.stride
        var pids = [Int32](repeating: 0, count: Int(requiredBytes) / stride + 32)
        let actualBytes = pids.withUnsafeMutableBytes { buffer in
            proc_listpids(UInt32(PROC_ALL_PIDS), 0, buffer.baseAddress, Int32(buffer.count))
        }
        guard actualBytes > 0 else { return [] }
        return Array(pids.prefix(Int(actualBytes) / stride)).filter { $0 > 0 }
    }

    static func executablePath(pid: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let byteCount = buffer.withUnsafeMutableBytes { rawBuffer in
            proc_pidpath(pid, rawBuffer.baseAddress, UInt32(rawBuffer.count))
        }
        guard byteCount > 0 else { return nil }
        return buffer.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress else { return nil }
            let bytes = UnsafeRawBufferPointer(start: baseAddress, count: Int(byteCount))
            let pathBytes = bytes.prefix { $0 != 0 }
            guard !pathBytes.isEmpty else { return nil }
            return String(bytes: pathBytes, encoding: .utf8)
        }
    }

    static func commandLine(pid: Int32) -> String? {
        guard let data = procArgs2Data(pid: pid),
              let arguments = parseProcArgs2Arguments(data) else {
            return nil
        }
        return arguments.joined(separator: " ")
    }

    private static func procArgs2Data(pid: Int32) -> Data? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var byteCount = 0
        guard sysctl(&mib, u_int(mib.count), nil, &byteCount, nil, 0) == 0,
              byteCount >= MemoryLayout<Int32>.size,
              byteCount <= maxProcArgsBytes else {
            return nil
        }
        var data = Data(count: byteCount)
        let result = data.withUnsafeMutableBytes { rawBuffer in
            sysctl(&mib, u_int(mib.count), rawBuffer.baseAddress, &byteCount, nil, 0)
        }
        guard result == 0 else { return nil }
        if byteCount < data.count {
            data.removeSubrange(byteCount..<data.count)
        }
        return data
    }

    static func listeningTCPPorts(pid: Int32) -> [Int] {
        let requiredBytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard requiredBytes > 0 else { return [] }
        let descriptorStride = MemoryLayout<proc_fdinfo>.stride
        var descriptors = [proc_fdinfo](
            repeating: proc_fdinfo(),
            count: Int(requiredBytes) / descriptorStride + 8
        )
        let actualBytes = descriptors.withUnsafeMutableBytes { buffer in
            proc_pidinfo(pid, PROC_PIDLISTFDS, 0, buffer.baseAddress, Int32(buffer.count))
        }
        guard actualBytes > 0 else { return [] }
        let activeDescriptors = Array(descriptors.prefix(Int(actualBytes) / descriptorStride))

        var ports: Set<Int> = []
        for descriptor in activeDescriptors where descriptor.proc_fdtype == PROX_FDTYPE_SOCKET {
            var info = socket_fdinfo()
            let byteCount = proc_pidfdinfo(
                pid,
                descriptor.proc_fd,
                PROC_PIDFDSOCKETINFO,
                &info,
                Int32(MemoryLayout<socket_fdinfo>.size)
            )
            guard byteCount == MemoryLayout<socket_fdinfo>.size,
                  info.psi.soi_kind == SOCKINFO_TCP,
                  info.psi.soi_proto.pri_tcp.tcpsi_state == TSI_S_LISTEN else {
                continue
            }
            let networkPort = UInt16(truncatingIfNeeded: info.psi.soi_proto.pri_tcp.tcpsi_ini.insi_lport)
            let hostPort = Int(UInt16(bigEndian: networkPort))
            if hostPort > 0 {
                ports.insert(hostPort)
            }
        }
        return ports.sorted()
    }
    #endif
}

// MARK: - 本地 language_server ConnectRPC 探测（CodexBar 路线第一优先层）

nonisolated enum AntigravityLocalProbe {
    enum ProcessKind: String, Sendable, Equatable {
        case app
        case ide
        case cli

        var priority: Int {
            switch self {
            case .app: return 0
            case .ide: return 1
            case .cli: return 2
            }
        }
    }

    struct ProcessEntry: Sendable, Equatable {
        let pid: Int
        let command: String
        let executablePath: String?

        init(pid: Int, command: String, executablePath: String? = nil) {
            self.pid = pid
            self.command = command
            self.executablePath = executablePath
        }
    }

    struct ProcessInfoResult: Sendable, Equatable {
        let pid: Int
        let kind: ProcessKind
        let extensionPort: Int?
        let extensionServerCSRFToken: String?
        let csrfToken: String
        let commandLine: String
        let executablePath: String?
    }

    struct ConnectionEndpoint: Sendable, Equatable {
        enum Source: String, Sendable, Equatable {
            case languageServer = "language-server"
            case extensionServer = "extension-server"
            case cliHTTPS = "cli-https"
        }

        let scheme: String
        let port: Int
        let csrfToken: String
        let source: Source

        var requiresCSRFToken: Bool {
            switch source {
            case .languageServer, .extensionServer:
                return !csrfToken.isEmpty
            case .cliHTTPS:
                return false
            }
        }

        var description: String {
            "\(scheme)://127.0.0.1:\(port) (\(source.rawValue))"
        }

        func matchesTarget(_ other: ConnectionEndpoint) -> Bool {
            scheme == other.scheme && port == other.port && csrfToken == other.csrfToken
        }
    }

    private static let quotaSummaryPath = "/exa.language_server_pb.LanguageServerService/RetrieveUserQuotaSummary"
    private static let getUserStatusPath = "/exa.language_server_pb.LanguageServerService/GetUserStatus"
    private static let commandModelConfigPath = "/exa.language_server_pb.LanguageServerService/GetCommandModelConfigs"
    private static let unleashPath = "/exa.language_server_pb.LanguageServerService/GetUnleashData"

    private static let localhostDelegate = AntigravityLocalhostSessionDelegate()
    private static let localhostSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 20
        config.httpCookieAcceptPolicy = .never
        config.httpShouldSetCookies = false
        #if !os(Linux)
        config.waitsForConnectivity = false
        #endif
        return URLSession(configuration: config, delegate: localhostDelegate, delegateQueue: nil)
    }()

    /// 当前进程是否运行在 macOS App Sandbox 内。
    /// 在沙盒内，内核通常会拒绝读取其他进程的 argv / socket fd，本层会静默降级至云端 OAuth 路径。
    static var isRunningInAppSandbox: Bool {
        ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] != nil
    }

    static func isRunning() -> Bool {
        (try? detectProcessInfos()).map { !$0.isEmpty } ?? false
    }

    static func fetch(
        expectedAccountEmail: String? = nil,
        timeout: TimeInterval = 4.0
    ) async throws -> AntigravityLocalProbeResult {
        let deadline = Date().addingTimeInterval(timeout)
        let processInfos = try detectProcessInfos()

        var results: [AntigravityLocalProbeResult] = []
        var lastError: Error?

        for processInfo in processInfos {
            try Task.checkCancellation()
            guard deadline.timeIntervalSinceNow > 0 else {
                lastError = lastError ?? AntigravityLocalProbeError.timedOut
                break
            }
            do {
                let result = try await fetch(processInfo: processInfo, timeout: timeout, deadline: deadline)
                results.append(result)
            } catch {
                lastError = error
            }
        }

        if let selected = try selectPreferredResult(results, matchingAccountEmail: expectedAccountEmail) {
            return selected
        }

        throw lastError ?? AntigravityLocalProbeError.notRunning
    }

    // MARK: - 进程发现与分类

    static func detectProcessInfos() throws -> [ProcessInfoResult] {
        #if canImport(Darwin)
        let entries = AntigravityDarwinProcessEnumerator.allPIDs().compactMap { pid -> ProcessEntry? in
            guard let executablePath = AntigravityDarwinProcessEnumerator.executablePath(pid: pid),
                  AntigravityDarwinProcessEnumerator.isAntigravityCandidatePath(executablePath) else {
                return nil
            }
            let command = AntigravityDarwinProcessEnumerator.commandLine(pid: pid) ?? executablePath
            return ProcessEntry(pid: Int(pid), command: command, executablePath: executablePath)
        }
        do {
            return try processInfos(fromEntries: entries)
        } catch AntigravityLocalProbeError.notRunning where isRunningInAppSandbox {
            throw AntigravityLocalProbeError.sandboxRestricted
        } catch AntigravityLocalProbeError.missingCSRFToken where isRunningInAppSandbox {
            throw AntigravityLocalProbeError.sandboxRestricted
        }
        #else
        throw AntigravityLocalProbeError.notRunning
        #endif
    }

    static func processInfos(fromEntries entries: [ProcessEntry]) throws -> [ProcessInfoResult] {
        var sawTokenlessDesktop = false
        var results: [ProcessInfoResult] = []

        for entry in entries {
            guard let kind = antigravityProcessKind(entry.command) else { continue }
            guard let token = resolvedCSRFToken(forKind: kind, command: entry.command) else {
                sawTokenlessDesktop = true
                continue
            }
            let extensionPort = extractPort("--extension_server_port", from: entry.command)
            let extensionServerCSRFToken = extractFlag("--extension_server_csrf_token", from: entry.command)
            results.append(
                ProcessInfoResult(
                    pid: entry.pid,
                    kind: kind,
                    extensionPort: extensionPort,
                    extensionServerCSRFToken: extensionServerCSRFToken,
                    csrfToken: token,
                    commandLine: entry.command,
                    executablePath: entry.executablePath
                )
            )
        }

        if !results.isEmpty {
            return results.sorted { lhs, rhs in
                if lhs.kind.priority != rhs.kind.priority {
                    return lhs.kind.priority < rhs.kind.priority
                }
                return lhs.pid < rhs.pid
            }
        }
        if sawTokenlessDesktop {
            throw AntigravityLocalProbeError.missingCSRFToken
        }
        throw AntigravityLocalProbeError.notRunning
    }

    static func antigravityProcessKind(_ command: String) -> ProcessKind? {
        let lower = command.lowercased()
        if isLanguageServerCommandLine(lower), isAntigravityCommandLine(lower) {
            return isAntigravityIDECommandLine(lower) ? .ide : .app
        }
        if isAntigravityCLICommandLine(lower) {
            return .cli
        }
        return nil
    }

    static func resolvedCSRFToken(forKind kind: ProcessKind, command: String) -> String? {
        if let token = extractFlag("--csrf_token", from: command) {
            return token
        }
        switch kind {
        case .app, .ide:
            return nil
        case .cli:
            return ""
        }
    }

    private static func isLanguageServerCommandLine(_ lowerCommand: String) -> Bool {
        let pattern = #"(^|[/\\])language(?:_|-)server(?:[_-][a-z0-9]+)*(?:\.exe)?(\s|$)"#
        return lowerCommand.range(of: pattern, options: .regularExpression) != nil
    }

    private static func isAntigravityCLICommandLine(_ lowerCommand: String) -> Bool {
        let cliPathPattern = #"(^|[/\\])(antigravity-cli|antigravity_cli)([\s/\\]|$)"#
        if lowerCommand.range(of: cliPathPattern, options: .regularExpression) != nil {
            return true
        }
        let agyPattern = #"(^|[/\\])agy(\s|$)"#
        return lowerCommand.range(of: agyPattern, options: .regularExpression) != nil
    }

    private static func isAntigravityCommandLine(_ lowerCommand: String) -> Bool {
        if lowerCommand.contains("--app_data_dir") && lowerCommand.contains("antigravity") { return true }
        if lowerCommand.contains("antigravity.app/") || lowerCommand.contains("antigravity.app\\") { return true }
        if lowerCommand.contains("/gemini.app/") || lowerCommand.contains("\\gemini.app\\") { return true }
        if lowerCommand.contains("antigravity ide.app/") || lowerCommand.contains("antigravity ide.app\\") { return true }
        if lowerCommand.contains("/antigravity/") || lowerCommand.contains("\\antigravity\\") { return true }
        return false
    }

    private static func isAntigravityIDECommandLine(_ lowerCommand: String) -> Bool {
        let markers = [
            "antigravity ide.app/",
            "antigravity ide.app\\",
            "--app_data_dir antigravity-ide",
            "--app_data_dir=antigravity-ide",
            "/extensions/antigravity/bin/language_server",
            "\\extensions\\antigravity\\bin\\language_server"
        ]
        return markers.contains { lowerCommand.contains($0) }
    }

    static func extractFlag(_ flag: String, from command: String) -> String? {
        let pattern = "\(NSRegularExpression.escapedPattern(for: flag))[=\\s]+([^\\s]+)"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else {
            return nil
        }
        let range = NSRange(command.startIndex..<command.endIndex, in: command)
        guard let match = regex.firstMatch(in: command, options: [], range: range),
              let tokenRange = Range(match.range(at: 1), in: command) else {
            return nil
        }
        return String(command[tokenRange])
    }

    static func extractPort(_ flag: String, from command: String) -> Int? {
        guard let raw = extractFlag(flag, from: command) else { return nil }
        return Int(raw)
    }

    // MARK: - 候选端点构建

    static func connectionCandidates(
        listeningPorts: [Int],
        languageServerCSRFToken: String,
        extensionServerPort: Int?,
        extensionServerCSRFToken: String?,
        processKind: ProcessKind = .app
    ) -> [ConnectionEndpoint] {
        var endpoints: [ConnectionEndpoint] = []

        if processKind == .cli && languageServerCSRFToken.isEmpty {
            for port in listeningPorts {
                endpoints.append(ConnectionEndpoint(scheme: "https", port: port, csrfToken: "", source: .cliHTTPS))
                endpoints.append(ConnectionEndpoint(scheme: "http", port: port, csrfToken: "", source: .cliHTTPS))
            }
        } else {
            for port in listeningPorts {
                endpoints.append(
                    ConnectionEndpoint(
                        scheme: "https",
                        port: port,
                        csrfToken: languageServerCSRFToken,
                        source: .languageServer
                    )
                )
                endpoints.append(
                    ConnectionEndpoint(
                        scheme: "http",
                        port: port,
                        csrfToken: languageServerCSRFToken,
                        source: .languageServer
                    )
                )
            }
        }

        if let extensionServerPort {
            var extEndpoints: [ConnectionEndpoint] = []
            if let extensionServerCSRFToken, !extensionServerCSRFToken.isEmpty {
                extEndpoints.append(
                    ConnectionEndpoint(
                        scheme: "http",
                        port: extensionServerPort,
                        csrfToken: extensionServerCSRFToken,
                        source: .extensionServer
                    )
                )
            }
            if extensionServerCSRFToken != languageServerCSRFToken {
                extEndpoints.append(
                    ConnectionEndpoint(
                        scheme: "http",
                        port: extensionServerPort,
                        csrfToken: languageServerCSRFToken,
                        source: .extensionServer
                    )
                )
            }
            for candidate in extEndpoints {
                if !endpoints.contains(where: { $0.matchesTarget(candidate) }) {
                    endpoints.append(candidate)
                }
            }
        }

        return endpoints
    }

    // MARK: - 多进程/多账号优选（防串号）

    static func selectPreferredResult(
        _ results: [AntigravityLocalProbeResult],
        matchingAccountEmail expectedAccountEmail: String?
    ) throws -> AntigravityLocalProbeResult? {
        guard !results.isEmpty else { return nil }

        let sorted = results.sorted { lhs, rhs in
            let lScore = score(lhs)
            let rScore = score(rhs)
            if lScore != rScore {
                return lScore > rScore
            }
            return lhs.processKind.priority < rhs.processKind.priority
        }

        guard let expected = expectedAccountEmail?.trimmingCharacters(in: .whitespacesAndNewlines),
              !expected.isEmpty else {
            return sorted.first
        }

        if let matched = sorted.first(where: { AntigravityAccountIdentity.matches($0.usageData.accountEmail, expected) }) {
            return matched
        }

        let foundEmail = sorted.compactMap(\.usageData.accountEmail).first
        throw AntigravityLocalProbeError.accountMismatch(expected: expected, found: foundEmail)
    }

    private static func score(_ result: AntigravityLocalProbeResult) -> Int {
        var points = 0
        switch result.sourceKind {
        case .quotaSummary:
            points += 1000
        case .userStatus:
            points += 200
        case .commandModelConfigs:
            points += 100
        }
        if result.usageData.hasGeminiQuota { points += 100 }
        if result.usageData.hasThirdPartyQuota { points += 50 }
        if result.usageData.geminiPrimary != nil { points += 20 }
        if result.usageData.geminiSecondary != nil { points += 20 }
        if result.usageData.accountEmail != nil { points += 5 }
        return points
    }

    // MARK: - 单进程探测与 ConnectRPC 拉取

    private static func fetch(
        processInfo: ProcessInfoResult,
        timeout: TimeInterval,
        deadline: Date
    ) async throws -> AntigravityLocalProbeResult {
        #if canImport(Darwin)
        let ports = AntigravityDarwinProcessEnumerator.listeningTCPPorts(pid: Int32(processInfo.pid))
        #else
        let ports: [Int] = []
        #endif

        let candidates = connectionCandidates(
            listeningPorts: ports,
            languageServerCSRFToken: processInfo.csrfToken,
            extensionServerPort: processInfo.extensionPort,
            extensionServerCSRFToken: processInfo.extensionServerCSRFToken,
            processKind: processInfo.kind
        )
        guard !candidates.isEmpty else {
            throw AntigravityLocalProbeError.portDetectionFailed("no listening ports found")
        }

        let orderedEndpoints = await prioritizeWorkingEndpoint(candidates: candidates, deadline: deadline)

        // 1. 首选 RetrieveUserQuotaSummary（与客户端面板完全一致的双窗口摘要）
        if let summaryResult = try? await requestFirstSuccessful(
            endpoints: orderedEndpoints,
            path: quotaSummaryPath,
            body: ["forceRefresh": true],
            timeout: min(timeout, 2.5),
            deadline: deadline,
            parse: { data -> AntigravityUsageData in
                let decoded = try JSONDecoder().decode(AntigravityQuotaResponse.self, from: data)
                if let invalid = decoded.invalidCodeDescription {
                    throw AntigravityLocalProbeError.apiError(invalid)
                }
                let usage = decoded.toUsageData()
                guard usage.hasAnyQuota else {
                    throw AntigravityLocalProbeError.parseFailed("Quota summary has no usable buckets")
                }
                return usage
            }
        ) {
            // 顺带调一次快速 GetUserStatus 补全当前登录账号邮箱，供多账号防串号校验
            let identityEmail: String? = (try? await requestFirstSuccessful(
                endpoints: [summaryResult.endpoint],
                path: getUserStatusPath,
                body: defaultMetadataBody(),
                timeout: 1.0,
                deadline: deadline,
                parse: { data -> String? in
                    let decoded = try JSONDecoder().decode(AntigravityLocalUserStatusResponse.self, from: data)
                    if let invalid = decoded.invalidCodeDescription {
                        throw AntigravityLocalProbeError.apiError(invalid)
                    }
                    return decoded.accountEmail
                }
            ).value) ?? nil
            let enriched = summaryResult.value.withAccountEmail(identityEmail)
            return AntigravityLocalProbeResult(
                usageData: enriched,
                sourceKind: .quotaSummary,
                processKind: processInfo.kind,
                endpointDescription: summaryResult.endpoint.description
            )
        }

        // 2. 回退 GetUserStatus（解析 clientModelConfigs[].quotaInfo）
        if let userStatusResult = try? await requestFirstSuccessful(
            endpoints: orderedEndpoints,
            path: getUserStatusPath,
            body: defaultMetadataBody(),
            timeout: min(timeout, 2.0),
            deadline: deadline,
            parse: { data -> AntigravityUsageData in
                let decoded = try JSONDecoder().decode(AntigravityLocalUserStatusResponse.self, from: data)
                if let invalid = decoded.invalidCodeDescription {
                    throw AntigravityLocalProbeError.apiError(invalid)
                }
                let usage = decoded.toUsageData()
                guard usage.hasAnyQuota else {
                    throw AntigravityLocalProbeError.parseFailed("GetUserStatus has no usable model quotas")
                }
                return usage
            }
        ) {
            return AntigravityLocalProbeResult(
                usageData: userStatusResult.value,
                sourceKind: .userStatus,
                processKind: processInfo.kind,
                endpointDescription: userStatusResult.endpoint.description
            )
        }

        // 3. 回退 GetCommandModelConfigs
        let commandModelsResult = try await requestFirstSuccessful(
            endpoints: orderedEndpoints,
            path: commandModelConfigPath,
            body: defaultMetadataBody(),
            timeout: min(timeout, 2.0),
            deadline: deadline,
            parse: { data -> AntigravityUsageData in
                let decoded = try JSONDecoder().decode(AntigravityLocalCommandModelResponse.self, from: data)
                if let invalid = decoded.invalidCodeDescription {
                    throw AntigravityLocalProbeError.apiError(invalid)
                }
                let usage = decoded.toUsageData()
                guard usage.hasAnyQuota else {
                    throw AntigravityLocalProbeError.parseFailed("GetCommandModelConfigs has no usable model quotas")
                }
                return usage
            }
        )
        return AntigravityLocalProbeResult(
            usageData: commandModelsResult.value,
            sourceKind: .commandModelConfigs,
            processKind: processInfo.kind,
            endpointDescription: commandModelsResult.endpoint.description
        )
    }

    private static func prioritizeWorkingEndpoint(
        candidates: [ConnectionEndpoint],
        deadline: Date
    ) async -> [ConnectionEndpoint] {
        for (index, endpoint) in candidates.enumerated() {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0.1 else { break }
            let probeTimeout = min(1.0, remaining / Double(max(1, candidates.count - index)))
            if await isEndpointReachable(endpoint, timeout: probeTimeout) {
                var reordered = [endpoint]
                for other in candidates where !other.matchesTarget(endpoint) {
                    reordered.append(other)
                }
                return reordered
            }
        }
        return candidates
    }

    private static func isEndpointReachable(_ endpoint: ConnectionEndpoint, timeout: TimeInterval) async -> Bool {
        do {
            _ = try await sendLocalRequest(
                endpoint: endpoint,
                path: unleashPath,
                body: unleashRequestBody(),
                timeout: timeout
            )
            return true
        } catch let error as AntigravityLocalProbeError {
            if case .apiError(let message) = error, message.hasPrefix("HTTP ") {
                return true
            }
            return false
        } catch {
            return false
        }
    }

    private static func requestFirstSuccessful<T>(
        endpoints: [ConnectionEndpoint],
        path: String,
        body: [String: Any],
        timeout: TimeInterval,
        deadline: Date,
        parse: (Data) throws -> T
    ) async throws -> (value: T, endpoint: ConnectionEndpoint) {
        var lastError: Error?
        for endpoint in endpoints {
            try Task.checkCancellation()
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else {
                lastError = lastError ?? AntigravityLocalProbeError.timedOut
                break
            }
            let attemptTimeout = min(timeout, remaining)
            do {
                let data = try await sendLocalRequest(
                    endpoint: endpoint,
                    path: path,
                    body: body,
                    timeout: attemptTimeout
                )
                let parsed = try parse(data)
                return (parsed, endpoint)
            } catch {
                lastError = error
            }
        }
        throw lastError ?? AntigravityLocalProbeError.apiError("No local endpoint succeeded")
    }

    private static func sendLocalRequest(
        endpoint: ConnectionEndpoint,
        path: String,
        body: [String: Any],
        timeout: TimeInterval
    ) async throws -> Data {
        guard let url = URL(string: "\(endpoint.scheme)://127.0.0.1:\(endpoint.port)\(path)") else {
            throw AntigravityLocalProbeError.apiError("Invalid local URL")
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = max(0.5, timeout)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("1", forHTTPHeaderField: "Connect-Protocol-Version")
        if endpoint.requiresCSRFToken {
            request.setValue(endpoint.csrfToken, forHTTPHeaderField: "X-Codeium-Csrf-Token")
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await localhostDelegate.data(for: request, session: localhostSession)
        guard let http = response as? HTTPURLResponse else {
            throw AntigravityLocalProbeError.apiError("Non-HTTP response")
        }
        guard http.statusCode == 200 else {
            throw AntigravityLocalProbeError.apiError("HTTP \(http.statusCode)")
        }
        return data
    }

    private static func defaultMetadataBody() -> [String: Any] {
        [
            "metadata": [
                "ideName": "antigravity",
                "extensionName": "antigravity",
                "ideVersion": "unknown",
                "locale": "en"
            ]
        ]
    }

    private static func unleashRequestBody() -> [String: Any] {
        [
            "context": [
                "properties": [
                    "devMode": "false",
                    "extensionVersion": "unknown",
                    "hasAnthropicModelAccess": "true",
                    "ide": "antigravity",
                    "ideVersion": "unknown",
                    "installationId": "agentring",
                    "language": "UNSPECIFIED",
                    "os": "macos",
                    "requestedModelId": "MODEL_UNSPECIFIED"
                ]
            ]
        ]
    }
}
