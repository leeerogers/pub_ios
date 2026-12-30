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

/// Non-intrusive floating toast banner anchored above the bottom safe area (`allowsHitTesting(false)`),
/// so it NEVER obscures or blocks Dynamic Island / navigation bar buttons and can also render inside modal sheets.
struct ConcordToastOverlayModifier: ViewModifier {
    @EnvironmentObject private var store: ConcordStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let bottomOffset: CGFloat

    func body(content: Content) -> some View {
        ZStack(alignment: .bottom) {
            content

            if let banner = store.bannerMessage {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    Text(banner)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(.center)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(.regularMaterial, in: Capsule())
                .overlay(
                    Capsule()
                        .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5)
                )
                .shadow(color: .black.opacity(0.14), radius: 10, y: 4)
                .padding(.horizontal, 20)
                .padding(.bottom, bottomOffset)
                .allowsHitTesting(false)
                .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
                .zIndex(50)
            }
        }
        .animation(reduceMotion ? .easeOut(duration: 0.15) : .snappy(duration: 0.24), value: store.bannerMessage)
    }
}

extension View {
    func concordToastOverlay(bottomOffset: CGFloat = 62) -> some View {
        modifier(ConcordToastOverlayModifier(bottomOffset: bottomOffset))
    }
}

/// 5-Tab Bar Root View:
/// 1. 首页
/// 2. 配置
/// 3. 策略
/// 4. 工具
/// 5. 更多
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
                    Label("策略", systemImage: "point.3.filled.connected.trianglepath.dotted")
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
        .concordToastOverlay(bottomOffset: 62)
        .preferredColorScheme(preferredScheme)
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
