//
//  AntigravityColumnView.swift
//  Agent Ring
//

import SwiftUI

struct AntigravityColumnView: View {
    let provider: ProviderType
    let antigravityUsageData: AntigravityUsageData
    let showRemainingMode: Bool
    let refreshState: RefreshState
    @Binding var animationType: UsageDetailView.LoadingAnimationType
    @Binding var rotationAngle: Double
    let remainingModeAnimationTrigger: Int
    var onRefresh: (() -> Void)?
    var onAnimationHint: ((String) -> Void)?

    private var activeTypes: [LimitType] {
        UserSettings.shared.getActiveAntigravityDisplayTypes(
            antigravityUsageData: antigravityUsageData,
            provider: provider
        )
    }

    private var isRefreshing: Bool {
        refreshState.isRefreshingProvider(.antigravity)
    }

    private var primaryPercentage: Double? {
        if provider == .antigravity {
            return antigravityUsageData.geminiPrimary?.percentage ?? antigravityUsageData.primary?.percentage
        } else {
            return antigravityUsageData.thirdPartyPrimary?.percentage
        }
    }

    private var secondaryPercentage: Double? {
        if provider == .antigravity {
            return antigravityUsageData.geminiSecondary?.percentage ?? antigravityUsageData.secondary?.percentage
        } else {
            return antigravityUsageData.thirdPartySecondary?.percentage
        }
    }

    /// 仅有周级额度时自动提升到外环（与 BluetoothPayload 一致）；无任何数据时保持 nil，禁止伪造 100% 满环。
    private var outerPercentage: Double? {
        primaryPercentage ?? secondaryPercentage
    }

    private var innerPercentage: Double? {
        primaryPercentage != nil ? secondaryPercentage : nil
    }

    private var hasData: Bool {
        outerPercentage != nil
    }

    private var outerColor: Color {
        guard let outer = outerPercentage else {
            return .secondary.opacity(0.35)
        }
        if provider == .antigravity {
            return UsageColorScheme.antigravityPrimaryColorSwiftUI(outer)
        } else {
            return UsageColorScheme.antigravityThirdPartyPrimaryColorSwiftUI(outer)
        }
    }

    private var innerColor: Color {
        if provider == .antigravity {
            return UsageColorScheme.antigravityPairedInnerColorSwiftUI(innerPercentage ?? 0)
        } else {
            return UsageColorScheme.antigravityThirdPartyPairedInnerColorSwiftUI(innerPercentage ?? 0)
        }
    }

    var body: some View {
        VStack(spacing: 15) {
            ZStack {
                ActivityRingView(
                    outerPercentage: outerPercentage ?? 0,
                    innerPercentage: innerPercentage,
                    outerColor: outerColor,
                    innerColor: innerColor,
                    isRefreshing: isRefreshing,
                    rotationAngle: rotationAngle,
                    showRemainingMode: hasData ? showRemainingMode : false,
                    remainingModeAnimationTrigger: remainingModeAnimationTrigger,
                    animationType: animationType
                )
            }
            .frame(height: 114)
            .contentShape(Circle())
            .onTapGesture {
                if refreshState.canRefresh && !refreshState.isRefreshing {
                    onRefresh?()
                }
            }
            .onLongPressGesture(minimumDuration: 3.0) {
                let allTypes = UsageDetailView.LoadingAnimationType.allCases
                let currentIndex = allTypes.firstIndex(of: animationType) ?? 0
                animationType = allTypes[(currentIndex + 1) % allTypes.count]
                onAnimationHint?(animationType.name)
            }

            if activeTypes.isEmpty && !hasData {
                Text(L.Error.noData)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .padding(.horizontal, 10)
            } else {
                limitRows(for: activeTypes) { type in
                    UnifiedLimitRow(
                        type: type,
                        antigravityData: antigravityUsageData,
                        showRemainingMode: showRemainingMode
                    )
                }
                .padding(.horizontal, 10)
            }
        }
    }
}
