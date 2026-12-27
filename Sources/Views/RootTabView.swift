import SwiftUI

enum ByteFormatter {
    static func formatBytes(_ bytes: Int64) -> String {
        let absVal = Double(max(0, bytes))
        if absVal < 1024 {
            return "\(Int(absVal)) B"
        } else if absVal < 1024 * 1024 {
            return String(format: "%.1f KB", absVal / 1024)
        } else if absVal < 1024 * 1024 * 1024 {
            return String(format: "%.2f MB", absVal / (1024 * 1024))
        } else {
            return String(format: "%.2f GB", absVal / (1024 * 1024 * 1024))
        }
    }

    static func formatRate(_ bytesPerSec: Int64) -> String {
        "\(formatBytes(bytesPerSec))/s"
    }

    static func formatUptime(_ seconds: Int) -> String {
        let h = seconds / 3600
        let m = (seconds % 3600) / 60
        let s = seconds % 60
        if h > 0 {
            return String(format: "%02d:%02d:%02d", h, m, s)
        }
        return String(format: "%02d:%02d", m, s)
    }
}

/// Authentic Surge 6.11 5-Tab Bar (`SGUTabBarController`):
/// 1. 首页 (`SGUStartV6ViewController`)
/// 2. 配置 (`SGUConfigureRootViewController`)
/// 3. 策略 (`SGUProxySelectViewController`)
/// 4. 工具 (`SGUUtilitiesRootViewController`)
/// 5. 更多 (`SGUMoreViewController`)
struct RootTabView: View {
    @EnvironmentObject private var store: ConcordStore

    private var preferredScheme: ColorScheme? {
        switch store.homeSettings.appearanceMode {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }

    var body: some View {
        ZStack(alignment: .top) {
            TabView(selection: $store.selectedTab) {
                DashboardView()
                    .tabItem {
                        Label("首页", systemImage: "gauge.with.dots.needle.67percent")
                    }
                    .tag(ConcordTab.home)

                ConfigureView()
                    .tabItem {
                        Label("配置", systemImage: "slider.horizontal.3")
                    }
                    .tag(ConcordTab.configure)

                ProxiesView()
                    .tabItem {
                        Label("策略", systemImage: "point.3.connected.trianglepath.dotted")
                    }
                    .tag(ConcordTab.policy)

                ActivityView()
                    .tabItem {
                        Label("工具", systemImage: "wrench.and.screwdriver.fill")
                    }
                    .tag(ConcordTab.utilities)

                MoreToolboxView()
                    .tabItem {
                        Label("更多", systemImage: "ellipsis.circle.fill")
                    }
                    .tag(ConcordTab.more)
            }

            if let banner = store.bannerMessage {
                Text(banner)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(.regularMaterial, in: Capsule())
                    .overlay(
                        Capsule()
                            .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
                    )
                    .shadow(color: .black.opacity(0.12), radius: 8, y: 4)
                    .padding(.top, 8)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .zIndex(10)
            }
        }
        .preferredColorScheme(preferredScheme)
        .animation(.snappy(duration: 0.25), value: store.bannerMessage)
        .alert(
            "操作提示",
            isPresented: Binding(
                get: { store.errorMessage != nil },
                set: { if !$0 { store.errorMessage = nil } }
            )
        ) {
            Button("好", role: .cancel) {
                store.errorMessage = nil
            }
        } message: {
            Text(store.errorMessage ?? "")
        }
    }
}
