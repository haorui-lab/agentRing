//
//  AntigravityDiagnosticRunner.swift
//  Agent Ring
//

import Foundation

@MainActor
final class AntigravityDiagnosticRunner: DiagnosticRunner {

    let providerType: ProviderType = .antigravity
    private let settings = UserSettings.shared

    func run() async -> ProviderDiagnosticResult {
        guard settings.antigravityEnabled else {
            return ProviderDiagnosticResult(
                providerType: .antigravity,
                credentials: ["Monitoring": "Disabled"],
                steps: [],
                success: false,
                errorType: .invalidCredentials,
                diagnosis: DiagnosticMessage.diagnosisAntigravityDisabled,
                suggestions: [DiagnosticMessage.suggestionAntigravityEnable],
                confidence: .high
            )
        }

        var steps: [DiagnosticStep] = []

        // Step 1: 本地 Antigravity language_server 探测（CodexBar 路线第一层）
        let localStep = await runLocalProbeStep()
        steps.append(localStep)

        // Step 2: OAuth 凭证解析（显式诊断允许读取钥匙串）
        AntigravityAPIService.invalidateCredentialsCache()
        let token = await resolveTokenOffMainThread()

        guard let token else {
            if localStep.success {
                return ProviderDiagnosticResult(
                    providerType: .antigravity,
                    credentials: [
                        "Local Language Server": "Connected",
                        "OAuth Token": "Not found (using local probe)",
                        "Monitoring": "Enabled"
                    ],
                    steps: steps,
                    success: true,
                    errorType: nil,
                    diagnosis: DiagnosticMessage.diagnosisAntigravitySuccess,
                    suggestions: [DiagnosticMessage.suggestionSuccess],
                    confidence: .high
                )
            }
            return ProviderDiagnosticResult(
                providerType: .antigravity,
                credentials: [
                    "Keychain (gemini/antigravity)": "Not found",
                    "File (~/.gemini/oauth_creds.json)": "Not found or expired"
                ],
                steps: steps,
                success: false,
                errorType: .invalidCredentials,
                diagnosis: DiagnosticMessage.diagnosisAntigravityNoCredentials,
                suggestions: [
                    DiagnosticMessage.suggestionAntigravityOpenApp,
                    DiagnosticMessage.suggestionAntigravityEnable
                ],
                confidence: .high
            )
        }

        let session = URLSession(configuration: .ephemeral)

        // Step 3: loadCodeAssist 解析 projectId
        let assistResult = await runCodeAssistOffMainThread(token: token, session: session)
        let assistStep = makeCodeAssistStep(from: assistResult)
        steps.append(assistStep)

        // Step 4: retrieveUserQuotaSummary（携带 project 与完整 Hub UA，缺 Gemini 时探测 prod 补全）
        let quotaStep = await runQuotaStep(
            token: token,
            projectID: assistResult.projectID,
            session: session
        )
        steps.append(quotaStep)

        let credentials: [String: String] = [
            "Access Token": SensitiveDataRedactor.redactAccessToken(token),
            "User-Agent": AntigravityAPIService.requestUserAgent,
            "Code Assist Project": assistResult.projectID != nil ? "Resolved" : "Missing",
            "App Sandbox": AntigravityLocalProbe.isRunningInAppSandbox ? "Enabled" : "Disabled",
            "Monitoring": settings.antigravityEnabled ? "Enabled" : "Disabled"
        ]

        let success = localStep.success || quotaStep.success
        let (diagnosis, suggestions, confidence) = diagnose(step: quotaStep, localSucceeded: localStep.success)

        return ProviderDiagnosticResult(
            providerType: .antigravity,
            credentials: credentials,
            steps: steps,
            success: success,
            errorType: success ? nil : (quotaStep.errorType ?? .unknown),
            diagnosis: diagnosis,
            suggestions: suggestions,
            confidence: confidence
        )
    }

    private func runLocalProbeStep() async -> DiagnosticStep {
        let stepName = "Local Language Server"
        let start = Date()
        do {
            let result = try await Task.detached(priority: .userInitiated) {
                try await AntigravityLocalProbe.fetch(expectedAccountEmail: nil, timeout: 3.0)
            }.value
            let elapsedMs = Date().timeIntervalSince(start) * 1000
            let preview = formatUsagePreview(prefix: "Local \(result.sourceKind.rawValue)", usage: result.usageData)
            return DiagnosticStep(
                name: stepName,
                success: true,
                httpStatusCode: 200,
                responseTime: elapsedMs,
                responseType: .json,
                errorType: nil,
                errorDescription: nil,
                responseHeaders: ["endpoint": result.endpointDescription],
                responseBodyPreview: preview,
                cloudflareChallenge: false,
                cfMitigated: false,
                notes: "Process kind: \(result.processKind.rawValue)"
            )
        } catch let error as AntigravityLocalProbeError {
            let elapsedMs = Date().timeIntervalSince(start) * 1000
            let note: String
            switch error {
            case .sandboxRestricted:
                note = "App Sandbox blocks cross-process inspection; falling back to remote OAuth."
            case .notRunning:
                note = "Antigravity app is not running locally; falling back to remote OAuth."
            default:
                note = "Local probe skipped; falling back to remote OAuth."
            }
            return DiagnosticStep(
                name: stepName,
                success: false,
                httpStatusCode: nil,
                responseTime: elapsedMs,
                responseType: .unknown,
                errorType: nil,
                errorDescription: error.localizedDescription,
                responseHeaders: [:],
                responseBodyPreview: nil,
                cloudflareChallenge: false,
                cfMitigated: false,
                notes: note
            )
        } catch {
            let elapsedMs = Date().timeIntervalSince(start) * 1000
            return DiagnosticStep(
                name: stepName,
                success: false,
                httpStatusCode: nil,
                responseTime: elapsedMs,
                responseType: .unknown,
                errorType: .networkError,
                errorDescription: error.localizedDescription,
                responseHeaders: [:],
                responseBodyPreview: nil,
                cloudflareChallenge: false,
                cfMitigated: false,
                notes: "Local probe failed; falling back to remote OAuth."
            )
        }
    }

    private func resolveTokenOffMainThread() async -> String? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: AntigravityAPIService.resolveAccessToken(allowInteractiveKeychain: true))
            }
        }
    }

    private func runCodeAssistOffMainThread(
        token: String,
        session: URLSession
    ) async -> AntigravityAPIService.CodeAssistLookupResult {
        await Task.detached(priority: .userInitiated) {
            await AntigravityAPIService.fetchCodeAssistProject(token: token, session: session)
        }.value
    }

    private func makeCodeAssistStep(from result: AntigravityAPIService.CodeAssistLookupResult) -> DiagnosticStep {
        let stepName = "Code Assist Project (loadCodeAssist)"
        let resolved = result.projectID != nil
        var parts: [String] = [
            "project=\(resolved ? "resolved" : "missing")"
        ]
        if let tier = result.tierDisplayName {
            parts.append("tier=\(tier)")
        }
        if result.rejectsClientForConsumerTier {
            parts.append("consumerTierRejected=true")
        }
        return DiagnosticStep(
            name: stepName,
            success: resolved,
            httpStatusCode: result.httpStatusCode,
            responseTime: result.responseTimeMs,
            responseType: result.httpStatusCode != nil ? .json : .unknown,
            errorType: resolved ? nil : (result.httpStatusCode == 401 ? .accessTokenExpired : nil),
            errorDescription: resolved ? nil : result.errorDescription,
            responseHeaders: ["endpoint": result.endpointUsed],
            responseBodyPreview: parts.joined(separator: ", "),
            cloudflareChallenge: false,
            cfMitigated: false,
            notes: result.rejectsClientForConsumerTier
                ? "OAuth client rejected for consumer tier (GOOGLE_TOS_NOT_SUPPORTED_BY_CLIENT)"
                : (resolved ? nil : "Proceeding with empty project payload")
        )
    }

    private func runQuotaStep(
        token: String,
        projectID: String?,
        session: URLSession
    ) async -> DiagnosticStep {
        let stepName = "Quota Summary API"

        do {
            let (http, data, responseTime) = try await Task.detached(priority: .userInitiated) {
                try await AntigravityAPIService.fetchQuotaSummaryEndpoint(
                    baseURL: AntigravityAPIService.dailyCloudBaseURL,
                    token: token,
                    projectID: projectID,
                    session: session
                )
            }.value

            let headers = extractSafeHeaders(from: http)
            if http.statusCode == 401 || http.statusCode == 403 {
                return DiagnosticStep(
                    name: stepName, success: false,
                    httpStatusCode: http.statusCode, responseTime: responseTime,
                    responseType: .unknown, errorType: .accessTokenExpired,
                    errorDescription: "Quota endpoint rejected the access token (HTTP \(http.statusCode))",
                    responseHeaders: headers, responseBodyPreview: nil,
                    cloudflareChallenge: false, cfMitigated: false,
                    notes: "Open Antigravity and sign in again so Keychain can refresh the token"
                )
            }

            guard (200..<300).contains(http.statusCode) else {
                return DiagnosticStep(
                    name: stepName, success: false,
                    httpStatusCode: http.statusCode, responseTime: responseTime,
                    responseType: .unknown, errorType: .usageEndpointFailed,
                    errorDescription: "Quota endpoint failed (HTTP \(http.statusCode))",
                    responseHeaders: headers,
                    responseBodyPreview: String(data: data, encoding: .utf8).map { String($0.prefix(500)) },
                    cloudflareChallenge: false, cfMitigated: false, notes: nil
                )
            }

            do {
                let decoded = try JSONDecoder().decode(AntigravityQuotaResponse.self, from: data)
                var usage = decoded.toUsageData()
                var notes: [String] = []
                if projectID != nil {
                    notes.append("Sent project from loadCodeAssist")
                }

                // 若 daily 缺 Gemini，诊断里同步验证 prod 补全是否可用
                if !usage.hasGeminiQuota {
                    let prodPair = try? await Task.detached(priority: .userInitiated) {
                        try await AntigravityAPIService.fetchQuotaSummaryEndpoint(
                            baseURL: AntigravityAPIService.prodCloudBaseURL,
                            token: token,
                            projectID: projectID,
                            session: session
                        )
                    }.value
                    if let prodPair,
                       (200..<300).contains(prodPair.http.statusCode),
                       let prodDecoded = try? JSONDecoder().decode(AntigravityQuotaResponse.self, from: prodPair.data) {
                        let prodUsage = prodDecoded.toUsageData()
                        usage = usage.mergingMissingGroups(from: prodUsage)
                        if prodUsage.hasGeminiQuota {
                            notes.append("Filled missing Gemini group from cloudcode-pa fallback")
                        }
                    }
                }

                if usage.groups.isEmpty {
                    notes.append("Response parsed but contained no usable groups")
                }

                return DiagnosticStep(
                    name: stepName, success: true,
                    httpStatusCode: http.statusCode, responseTime: responseTime,
                    responseType: .json, errorType: nil, errorDescription: nil,
                    responseHeaders: headers,
                    responseBodyPreview: formatUsagePreview(prefix: "Quota OK", usage: usage),
                    cloudflareChallenge: false, cfMitigated: false,
                    notes: notes.isEmpty ? nil : notes.joined(separator: "; ")
                )
            } catch {
                return DiagnosticStep(
                    name: stepName, success: false,
                    httpStatusCode: http.statusCode, responseTime: responseTime,
                    responseType: .unknown, errorType: .decodingError,
                    errorDescription: "Quota response could not be parsed: \(error.localizedDescription)",
                    responseHeaders: headers,
                    responseBodyPreview: String(data: data, encoding: .utf8).map { String($0.prefix(500)) },
                    cloudflareChallenge: false, cfMitigated: false, notes: nil
                )
            }
        } catch {
            return DiagnosticStep(
                name: stepName, success: false,
                httpStatusCode: nil, responseTime: 0,
                responseType: .unknown, errorType: .networkError,
                errorDescription: error.localizedDescription,
                responseHeaders: [:], responseBodyPreview: nil,
                cloudflareChallenge: false, cfMitigated: false, notes: nil
            )
        }
    }

    private func formatUsagePreview(prefix: String, usage: AntigravityUsageData) -> String {
        let groupNames = usage.groups.map(\.displayName).joined(separator: ", ")
        let gemini5hPct = usage.geminiPrimary.map { String(format: "%.1f%%", $0.percentage) } ?? "n/a"
        let geminiWkPct = usage.geminiSecondary.map { String(format: "%.1f%%", $0.percentage) } ?? "n/a"
        let tp5hPct = usage.thirdPartyPrimary.map { String(format: "%.1f%%", $0.percentage) } ?? "n/a"
        let tpWkPct = usage.thirdPartySecondary.map { String(format: "%.1f%%", $0.percentage) } ?? "n/a"
        return "\(prefix) — groups=[\(groupNames)] (\(usage.groups.count)), gemini=\(gemini5hPct)/\(geminiWkPct), thirdParty=\(tp5hPct)/\(tpWkPct)"
    }

    private func diagnose(
        step: DiagnosticStep,
        localSucceeded: Bool
    ) -> (String, [String], ProviderDiagnosticResult.ConfidenceLevel) {
        if localSucceeded || step.success {
            return (DiagnosticMessage.diagnosisAntigravitySuccess, [DiagnosticMessage.suggestionSuccess], .high)
        }
        switch step.errorType {
        case .accessTokenExpired:
            return (DiagnosticMessage.diagnosisAntigravityUnauthorized, [
                DiagnosticMessage.suggestionAntigravityOpenApp,
                DiagnosticMessage.suggestionRetryLater
            ], .high)
        case .networkError:
            return (DiagnosticMessage.diagnosisNetwork, [
                DiagnosticMessage.suggestionCheckInternet,
                DiagnosticMessage.suggestionCheckFirewall
            ], .high)
        case .decodingError:
            return (DiagnosticMessage.diagnosisDecoding, [
                DiagnosticMessage.suggestionExportAndShare,
                DiagnosticMessage.suggestionRetryLater
            ], .medium)
        default:
            return (DiagnosticMessage.diagnosisUnknown, [
                DiagnosticMessage.suggestionExportAndShare,
                DiagnosticMessage.suggestionContactSupport
            ], .low)
        }
    }

    private func extractSafeHeaders(from response: HTTPURLResponse) -> [String: String] {
        let allowedHeaders = [
            "content-type", "content-length", "server", "date", "cache-control", "x-request-id"
        ]
        var safeHeaders: [String: String] = [:]
        for (key, value) in response.allHeaderFields {
            let keyStr = (key as? String ?? "").lowercased()
            if allowedHeaders.contains(keyStr) {
                safeHeaders[keyStr] = value as? String ?? ""
            }
        }
        return safeHeaders
    }
}
