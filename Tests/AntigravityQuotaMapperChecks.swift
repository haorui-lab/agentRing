import Foundation

// Antigravity quota summary mapper checks against fixture JSON.
// Usage: Scripts/test-antigravity-quota-mapper.sh
// 场景覆盖：
// 1. 新版 UA（≥2.5.2）双组响应：Gemini/3P 各自正确匹配
// 2. 旧版 UA 单组（仅 3P）响应：geminiGroup/primary/secondary 必须 nil，禁止假 100%
// 3. 响应包装在 {"response": {...}} 的 ConnectRPC 形状
// 4. bucket window/bucketId/displayName 多形态归类
// 5. resetTime ISO8601（含/不含小数秒）解析
// 6. 多账号：id_token email 解析 + 用量身份切换检测（见 AntigravityAccountIdentityChecks）

@main
struct AntigravityQuotaMapperChecks {
    static func main() {
        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("Tests/Fixtures/antigravity-quota", isDirectory: true)

        checkDualGroups(root)
        checkSingleThreePGroupNoGeminiFallback(root)
        checkConnectRPCWrapper(root)
        checkBucketClassification()
        checkResetTimeParsing()
        checkNestedRemainingAndDisabledBuckets()
        checkOrdinaryGeminiPreferredOverArgon()
        checkMergeMissingGroupsPreservesDaily()
        checkLoadCodeAssistDecoding()
        checkModelQuotaFallbackAndVerification()
        checkLocalProbeProcessAndEndpoints()
        AntigravityAccountIdentityChecks.runAll()

        print("All antigravity quota mapper checks passed.")
    }

    // MARK: - Fixtures

    /// 新版 UA 响应：Gemini Models + Claude and GPT models 两组
    static func checkDualGroups(_ root: URL) {
        let data = try! Data(contentsOf: root.appendingPathComponent("dual-groups.json"))
        let response = try! JSONDecoder().decode(AntigravityQuotaResponse.self, from: data)
        let usage = response.toUsageData()

        expect(usage.groups.count == 2, "dual groups parse count")
        expect(usage.geminiGroup?.displayName == "Gemini Models", "gemini group matched by name")
        expect(usage.thirdPartyGroup?.displayName == "Claude and GPT models", "3P group matched by name")

        let gemini = usage.geminiGroup
        expect(gemini?.weeklyLimit?.remainingFraction == 0.75, "gemini weekly remaining 0.75")
        expect(gemini?.weeklyLimit?.percentage == 25.0, "gemini weekly used 25%")
        expect(gemini?.fiveHourLimit?.remainingFraction == 0.25, "gemini 5h remaining 0.25")

        let third = usage.thirdPartyGroup
        expect(third?.weeklyLimit?.remainingFraction == 1.0, "3P weekly remaining 1.0")
        expect(third?.fiveHourLimit?.remainingFraction == 1.0, "3P 5h remaining 1.0")

        // primary/secondary 与 Gemini 组一致（不再回退到第一组）
        expect(usage.primary?.remainingFraction == 0.25, "primary is gemini 5h used-25% bucket")
        expect(usage.secondary?.remainingFraction == 0.75, "secondary is gemini weekly bucket")
        expect(usage.geminiPrimary != nil, "geminiPrimary present when gemini group exists")
        expect(usage.geminiSecondary != nil, "geminiSecondary present when gemini group exists")
    }

    /// 旧版 UA / 服务端异常时只返回 3P 组：Gemini 相关字段必须全 nil
    static func checkSingleThreePGroupNoGeminiFallback(_ root: URL) {
        let data = try! Data(contentsOf: root.appendingPathComponent("single-3p-group.json"))
        let response = try! JSONDecoder().decode(AntigravityQuotaResponse.self, from: data)
        let usage = response.toUsageData()

        expect(usage.groups.count == 1, "single 3P group count")
        expect(usage.geminiGroup == nil, "no gemini group matched from 3P-only response")
        expect(usage.geminiPrimary == nil, "geminiPrimary nil — must not fake 100% from 3P data")
        expect(usage.geminiSecondary == nil, "geminiSecondary nil — must not fake 100% from 3P data")
        expect(usage.primary == nil, "primary nil without gemini group")
        expect(usage.secondary == nil, "secondary nil without gemini group")

        // 3P 自身数据仍然正确可用
        expect(usage.thirdPartyGroup?.displayName == "Claude and GPT models", "3P group still matched")
        expect(usage.thirdPartyPrimary != nil, "3P primary present")
        expect(usage.thirdPartySecondary != nil, "3P secondary present")
    }

    /// ConnectRPC 包装形状 {"response": {"groups": [...]}}
    static func checkConnectRPCWrapper(_ root: URL) {
        let data = try! Data(contentsOf: root.appendingPathComponent("wrapper-response.json"))
        let response = try! JSONDecoder().decode(AntigravityQuotaResponse.self, from: data)
        let usage = response.toUsageData()

        expect(usage.groups.count == 2, "wrapper groups unwrapped")
        expect(usage.geminiGroup != nil, "wrapper gemini group matched")
        expect(usage.thirdPartyGroup != nil, "wrapper 3P group matched")
    }

    /// bucket 归类：window / bucketId / displayName 多形态
    static func checkBucketClassification() {
        func build(_ bucket: AntigravityQuotaResponse.BucketResponse) -> AntigravityUsageData {
            let group = AntigravityQuotaResponse.GroupResponse(
                displayName: "Gemini Models",
                description: nil,
                buckets: [bucket]
            )
            let response = AntigravityQuotaResponse(groups: [group], description: nil, response: nil)
            return response.toUsageData()
        }

        func usedOf(_ bucket: AntigravityQuotaResponse.BucketResponse) -> Double {
            build(bucket).geminiGroup.map { g in (g.fiveHourLimit ?? g.weeklyLimit)?.percentage ?? -1 } ?? -1
        }

        func classifiedAs5h(_ bucket: AntigravityQuotaResponse.BucketResponse) -> Bool {
            let g = build(bucket).geminiGroup
            return g?.fiveHourLimit != nil
        }

        expect(classifiedAs5h(AntigravityQuotaResponse.BucketResponse(
            bucketId: "gemini-5h", displayName: "Five Hour Limit Remaining",
            description: nil, window: "5h", remainingFraction: 0.9, resetTime: nil)),
            "window=5h classified as five hour")
        expect(!classifiedAs5h(AntigravityQuotaResponse.BucketResponse(
            bucketId: "gemini-weekly", displayName: "Weekly Limit Remaining",
            description: nil, window: "weekly", remainingFraction: 0.9, resetTime: nil)),
            "window=weekly classified as weekly")
        expect(!classifiedAs5h(AntigravityQuotaResponse.BucketResponse(
            bucketId: nil, displayName: "7 day limit",
            description: nil, window: nil, remainingFraction: 0.9, resetTime: nil)),
            "displayName '7 day' classified as weekly")
        expect(abs(usedOf(AntigravityQuotaResponse.BucketResponse(
            bucketId: "gemini-5h", displayName: "Five Hour Limit Remaining",
            description: nil, window: "5h", remainingFraction: 0.75, resetTime: nil)) - 25.0) < 0.001,
            "remaining 0.75 → used 25%")
    }

    /// resetTime 解析：含与不含小数秒的 ISO8601
    static func checkResetTimeParsing() {
        func resetDate(_ resetTime: String?) -> Date? {
            let group = AntigravityQuotaResponse.GroupResponse(
                displayName: "Gemini Models",
                description: nil,
                buckets: [AntigravityQuotaResponse.BucketResponse(
                    bucketId: "gemini-5h", displayName: "Five Hour Limit Remaining",
                    description: nil, window: "5h", remainingFraction: 1.0, resetTime: resetTime)]
            )
            let response = AntigravityQuotaResponse(groups: [group], description: nil, response: nil)
            return response.toUsageData().geminiGroup?.fiveHourLimit?.resetsAt
        }

        expect(resetDate("2026-10-16T07:09:59Z") != nil, "ISO8601 without fractional seconds parses")
        expect(resetDate("2026-10-16T07:09:59.123Z") != nil, "ISO8601 with fractional seconds parses")
        expect(resetDate("1792134599") != nil, "numeric epoch seconds parses")
        expect(resetDate(nil) == nil, "nil resetTime → nil date")
    }

    /// 本地 ConnectRPC 嵌套 remaining、summary 包装、disabled 桶过滤、nil remainingFraction 不伪造 100%
    static func checkNestedRemainingAndDisabledBuckets() {
        let json = """
        {
          "code": 0,
          "summary": {
            "groups": [
              {
                "name": "Gemini Models",
                "buckets": [
                  {
                    "id": "gemini-5h",
                    "name": "Five Hour Limit",
                    "window": "5h",
                    "remaining": { "remainingFraction": 0.94 },
                    "resetTime": "2026-10-16T07:12:05Z"
                  },
                  {
                    "id": "gemini-weekly",
                    "name": "Weekly Limit",
                    "window": "weekly",
                    "remaining": { "case": "remainingFraction", "value": 0.99 },
                    "resetTime": "1792721525"
                  }
                ]
              },
              {
                "displayName": "Claude and GPT models",
                "buckets": [
                  {
                    "bucketId": "3p-5h",
                    "displayName": "Five Hour Limit",
                    "window": "5h",
                    "disabled": true,
                    "remainingFraction": 0.5
                  },
                  {
                    "bucketId": "3p-weekly",
                    "displayName": "Weekly Limit",
                    "window": "weekly"
                  }
                ]
              }
            ]
          }
        }
        """.data(using: .utf8)!

        let decoded = try! JSONDecoder().decode(AntigravityQuotaResponse.self, from: json)
        expect(decoded.invalidCodeDescription == nil, "code 0 is OK")
        let usage = decoded.toUsageData()
        expect(abs((usage.geminiPrimary?.remainingFraction ?? -1) - 0.94) < 0.0001, "nested remaining.remainingFraction parses 0.94")
        expect(abs((usage.geminiSecondary?.remainingFraction ?? -1) - 0.99) < 0.0001, "protobuf oneof remaining parses 0.99")
        expect(usage.geminiSecondary?.resetsAt != nil, "numeric epoch resetTime parsed on weekly bucket")
        expect(usage.thirdPartyPrimary == nil, "disabled 3P bucket is skipped")
        expect(usage.thirdPartySecondary == nil, "nil remainingFraction bucket does NOT fabricate 100%")
        expect(!usage.hasThirdPartyQuota, "group with only disabled/nil buckets yields no thirdParty quota")
    }

    /// Argon/Carbon 预览组排在前面时，不抢占常规 Gemini Models 主环
    static func checkOrdinaryGeminiPreferredOverArgon() {
        let json = """
        {
          "groups": [
            {
              "displayName": "Gemini 4 Argon",
              "buckets": [
                { "bucketId": "argon-5h", "window": "5h", "remainingFraction": 0.2 }
              ]
            },
            {
              "displayName": "Gemini Models",
              "buckets": [
                { "bucketId": "gemini-5h", "window": "5h", "remainingFraction": 0.94 },
                { "bucketId": "gemini-weekly", "window": "weekly", "remainingFraction": 0.99 }
              ]
            }
          ]
        }
        """.data(using: .utf8)!

        let usage = try! JSONDecoder().decode(AntigravityQuotaResponse.self, from: json).toUsageData()
        expect(usage.geminiGroup?.displayName == "Gemini Models", "ordinary Gemini Models preferred over Gemini 4 Argon")
        expect(abs((usage.primary?.remainingFraction ?? -1) - 0.94) < 0.0001, "primary comes from ordinary Gemini Models")
        expect(abs((usage.secondary?.remainingFraction ?? -1) - 0.99) < 0.0001, "secondary comes from ordinary Gemini Models")
    }

    /// daily（仅 3P 且已扣量）+ prod（含 Gemini 与未扣量 100% 3P）合并：保留 daily 3P，补全缺失 Gemini
    static func checkMergeMissingGroupsPreservesDaily() {
        let daily3P5h = AntigravityUsageData.LimitData(percentage: 42.0, remainingFraction: 0.58, resetsAt: nil, description: nil)
        let daily = AntigravityUsageData(
            accountEmail: "user@example.com",
            primary: nil,
            secondary: nil,
            groups: [
                AntigravityUsageData.ModelGroup(
                    displayName: "Claude and GPT models",
                    description: nil,
                    fiveHourLimit: daily3P5h,
                    weeklyLimit: nil
                )
            ]
        )

        let prodGemini5h = AntigravityUsageData.LimitData(percentage: 6.0, remainingFraction: 0.94, resetsAt: nil, description: nil)
        let prodGeminiWk = AntigravityUsageData.LimitData(percentage: 1.0, remainingFraction: 0.99, resetsAt: nil, description: nil)
        let prod3P5h = AntigravityUsageData.LimitData(percentage: 0.0, remainingFraction: 1.0, resetsAt: nil, description: nil)
        let prod3PWk = AntigravityUsageData.LimitData(percentage: 0.0, remainingFraction: 1.0, resetsAt: nil, description: nil)
        let prod = AntigravityUsageData(
            accountEmail: nil,
            primary: prodGemini5h,
            secondary: prodGeminiWk,
            groups: [
                AntigravityUsageData.ModelGroup(
                    displayName: "Gemini Models",
                    description: nil,
                    fiveHourLimit: prodGemini5h,
                    weeklyLimit: prodGeminiWk
                ),
                AntigravityUsageData.ModelGroup(
                    displayName: "Claude and GPT models",
                    description: nil,
                    fiveHourLimit: prod3P5h,
                    weeklyLimit: prod3PWk
                )
            ]
        )

        let merged = daily.mergingMissingGroups(from: prod)
        expect(merged.accountEmail == "user@example.com", "merged preserves daily accountEmail")
        expect(abs((merged.geminiPrimary?.percentage ?? -1) - 6.0) < 0.001, "merged fills missing Gemini 5h from prod")
        expect(abs((merged.geminiSecondary?.percentage ?? -1) - 1.0) < 0.001, "merged fills missing Gemini weekly from prod")
        expect(abs((merged.thirdPartyPrimary?.percentage ?? -1) - 42.0) < 0.001, "merged preserves daily 3P 5h (42% used), not overwritten by prod 0%")
        expect(merged.thirdPartySecondary != nil, "merged fills missing 3P weekly from prod")
    }

    /// loadCodeAssist 解析：字符串 / 对象 cloudaicompanionProject 与 GOOGLE_TOS_NOT_SUPPORTED_BY_CLIENT
    static func checkLoadCodeAssistDecoding() {
        let stringProjectJSON = #"{"cloudaicompanionProject":"projects/demo-123","paidTier":{"id":"g1-pro-tier","name":"Google AI Pro"}}"#.data(using: .utf8)!
        let r1 = try! JSONDecoder().decode(AntigravityLoadCodeAssistResponse.self, from: stringProjectJSON)
        expect(r1.projectID == "projects/demo-123", "loadCodeAssist parses string projectID")
        expect(r1.tierDisplayName == "Google AI Pro", "loadCodeAssist parses paidTier name")
        expect(!r1.rejectsClientForConsumerTier, "valid project does not reject consumer tier")

        let objectProjectJSON = #"{"cloudaicompanionProject":{"id":"demo-obj-456"}}"#.data(using: .utf8)!
        let r2 = try! JSONDecoder().decode(AntigravityLoadCodeAssistResponse.self, from: objectProjectJSON)
        expect(r2.projectID == "demo-obj-456", "loadCodeAssist parses object {id} projectID")

        let rejectedJSON = #"{"ineligibleTiers":[{"reasonCode":"GOOGLE_TOS_NOT_SUPPORTED_BY_CLIENT"}]}"#.data(using: .utf8)!
        let r3 = try! JSONDecoder().decode(AntigravityLoadCodeAssistResponse.self, from: rejectedJSON)
        expect(r3.projectID == nil, "rejected loadCodeAssist has nil projectID")
        expect(r3.rejectsClientForConsumerTier, "detects GOOGLE_TOS_NOT_SUPPORTED_BY_CLIENT")
    }

    /// 本地 GetUserStatus / 云端 fetchAvailableModels + retrieveUserQuota 真值校验
    static func checkModelQuotaFallbackAndVerification() {
        let userStatusJSON = """
        {
          "code": "ok",
          "userStatus": {
            "email": "alice@example.com",
            "cascadeModelConfigData": {
              "clientModelConfigs": [
                {
                  "label": "Gemini 3 Pro (High)",
                  "modelOrAlias": { "model": "gemini-3-pro-high" },
                  "quotaInfo": { "remainingFraction": 0.94, "resetTime": "2026-10-16T07:12:05Z" }
                },
                {
                  "label": "Gemini 3 Flash",
                  "modelOrAlias": { "model": "gemini-3-flash" },
                  "quotaInfo": { "remainingFraction": 0.98, "resetTime": "2026-10-16T07:12:05Z" }
                },
                {
                  "label": "Claude Sonnet 4.6",
                  "modelOrAlias": { "model": "claude-sonnet-4-6" },
                  "quotaInfo": { "remainingFraction": 1.0, "resetTime": "2026-10-16T07:12:05Z" }
                }
              ]
            }
          }
        }
        """.data(using: .utf8)!
        let localStatus = try! JSONDecoder().decode(AntigravityLocalUserStatusResponse.self, from: userStatusJSON)
        let localUsage = localStatus.toUsageData()
        expect(localUsage.accountEmail == "alice@example.com", "GetUserStatus extracts accountEmail")
        expect(abs((localUsage.geminiPrimary?.remainingFraction ?? -1) - 0.94) < 0.0001, "GetUserStatus picks most constrained Gemini model (0.94)")
        expect(abs((localUsage.thirdPartyPrimary?.remainingFraction ?? -1) - 1.0) < 0.0001, "GetUserStatus extracts 3P model quota")

        let availJSON = """
        {
          "models": {
            "gemini-internal-tab": {
              "displayName": "Gemini Pro Internal",
              "isInternal": true,
              "quotaInfo": { "remainingFraction": 0.1 }
            },
            "gemini-3-pro": {
              "displayName": "Gemini 3 Pro",
              "isInternal": false,
              "quotaInfo": { "remainingFraction": 1.0 }
            }
          }
        }
        """.data(using: .utf8)!
        let avail = try! JSONDecoder().decode(AntigravityFetchAvailableModelsResponse.self, from: availJSON)
        let availEntries = avail.modelQuotaEntries()
        expect(availEntries.count == 1, "fetchAvailableModels skips isInternal models")
        expect(AntigravityModelQuotaMapper.shouldVerifyFullRemoteQuotas(availEntries), "all-100% fetchAvailableModels triggers retrieveUserQuota verification")

        let quotaJSON = #"{"buckets":[{"modelId":"gemini-3-pro","remainingFraction":0.82,"resetTime":"2026-10-16T07:12:05Z"}]}"#.data(using: .utf8)!
        let verified = try! JSONDecoder().decode(AntigravityRetrieveUserQuotaResponse.self, from: quotaJSON).modelQuotaEntries()
        let merged = AntigravityModelQuotaMapper.mergeVerifiedQuotas(modelQuotas: availEntries, verifiedQuotas: verified)
        expect(abs((merged.first?.remainingFraction ?? -1) - 0.82) < 0.0001, "verified retrieveUserQuota replaces fake 100% with 0.82")
    }

    /// 本地探活纯逻辑：KERN_PROCARGS2 解析、进程分类、CSRF/端口提取、localhost TLS 策略与防串号校验
    static func checkLocalProbeProcessAndEndpoints() {
        // 1. KERN_PROCARGS2 缓冲区解析
        var payload = Data()
        var argc: Int32 = 3
        withUnsafeBytes(of: &argc) { payload.append(contentsOf: $0) }
        payload.append(contentsOf: "/Applications/Antigravity.app/Contents/language_server_macos_arm\0\0\0".utf8)
        payload.append(contentsOf: "language_server_macos_arm\0--csrf_token\0abc123\0".utf8)
        let args = AntigravityDarwinProcessEnumerator.parseProcArgs2Arguments(payload)
        expect(args == ["language_server_macos_arm", "--csrf_token", "abc123"], "KERN_PROCARGS2 argv parses cleanly")

        // 2. 进程分类与优先级（.app 优先于 .ide）
        let ideEntry = AntigravityLocalProbe.ProcessEntry(
            pid: 101,
            command: "/Applications/Antigravity IDE.app/Contents/Resources/app/extensions/antigravity/bin/language_server_macos_arm --csrf_token ide-tok --extension_server_port 42100"
        )
        let appEntry = AntigravityLocalProbe.ProcessEntry(
            pid: 202,
            command: "/Applications/Antigravity.app/Contents/Resources/app/language_server_macos_arm --csrf_token app-tok --extension_server_port 42200 --extension_server_csrf_token ext-tok"
        )
        let tokenlessEntry = AntigravityLocalProbe.ProcessEntry(
            pid: 303,
            command: "/Applications/Antigravity.app/Contents/Resources/app/language_server_macos_arm --app_data_dir antigravity"
        )
        let infos = try! AntigravityLocalProbe.processInfos(fromEntries: [ideEntry, tokenlessEntry, appEntry])
        expect(infos.count == 2, "tokenless desktop process skipped while valid processes kept")
        expect(infos[0].kind == .app && infos[0].csrfToken == "app-tok", ".app sorted before .ide with CSRF extracted")
        expect(infos[0].extensionPort == 42200 && infos[0].extensionServerCSRFToken == "ext-tok", "extension port and CSRF extracted")
        expect(infos[1].kind == .ide && infos[1].csrfToken == "ide-tok", ".ide process classified")

        // 3. 候选端点顺序与去重
        let endpoints = AntigravityLocalProbe.connectionCandidates(
            listeningPorts: [51234],
            languageServerCSRFToken: "app-tok",
            extensionServerPort: 42200,
            extensionServerCSRFToken: "ext-tok",
            processKind: .app
        )
        expect(endpoints.first?.scheme == "https" && endpoints.first?.port == 51234, "first endpoint is HTTPS language_server port")
        expect(endpoints.contains(where: { $0.source == .extensionServer && $0.port == 42200 && $0.csrfToken == "ext-tok" }), "extension server fallback endpoint included")

        // 4. Localhost TLS 信任策略仅放行本机回环
        expect(AntigravityLocalhostTrustPolicy.shouldAcceptServerTrust(
            host: "127.0.0.1", authenticationMethod: NSURLAuthenticationMethodServerTrust, hasServerTrust: true),
            "127.0.0.1 self-signed cert accepted")
        expect(!AntigravityLocalhostTrustPolicy.shouldAcceptServerTrust(
            host: "example.com", authenticationMethod: NSURLAuthenticationMethodServerTrust, hasServerTrust: true),
            "remote host self-signed cert rejected")

        // 5. 多账号防串号校验
        let sampleLimit = AntigravityUsageData.LimitData(percentage: 6, remainingFraction: 0.94, resetsAt: nil, description: nil)
        let aliceResult = AntigravityLocalProbeResult(
            usageData: AntigravityUsageData(
                accountEmail: "alice@example.com",
                primary: sampleLimit,
                secondary: nil,
                groups: [AntigravityUsageData.ModelGroup(displayName: "Gemini Models", description: nil, fiveHourLimit: sampleLimit, weeklyLimit: nil)]
            ),
            sourceKind: .quotaSummary,
            processKind: .app,
            endpointDescription: "https://127.0.0.1:51234"
        )
        let matched = try! AntigravityLocalProbe.selectPreferredResult([aliceResult], matchingAccountEmail: "ALICE@EXAMPLE.COM")
        expect(matched?.usageData.accountEmail == "alice@example.com", "case-insensitive account email match succeeds")

        var mismatchThrown = false
        do {
            _ = try AntigravityLocalProbe.selectPreferredResult([aliceResult], matchingAccountEmail: "bob@example.com")
        } catch AntigravityLocalProbeError.accountMismatch {
            mismatchThrown = true
        } catch {}
        expect(mismatchThrown, "mismatched local account email rejected to prevent cross-account leak")
    }

    // MARK: - Helpers

    static func expect(_ condition: Bool, _ label: String) {
        if condition {
            print("PASS: \(label)")
        } else {
            print("FAIL: \(label)")
            exit(1)
        }
    }
}
