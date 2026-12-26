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

struct RootTabView: View {
    @EnvironmentObject private var store: ConcordStore
    @State private var selectedTab: Int = 0

    var body: some View {
        ZStack(alignment: .top) {
            TabView(selection: $selectedTab) {
                DashboardView(selectedTab: $selectedTab)
                    .tabItem {
                        Label("隧道", systemImage: "bolt.shield.fill")
                    }
                    .tag(0)

                ProxiesView()
                    .tabItem {
                        Label("策略", systemImage: "point.3.connected.trianglepath.dotted")
                    }
                    .tag(1)

                MitmModulesView()
                    .tabItem {
                        Label("模块", systemImage: "wand.and.stars")
                    }
                    .tag(2)

                ProfilesView()
                    .tabItem {
                        Label("配置", systemImage: "doc.text.fill")
                    }
                    .tag(3)

                ActivityView()
                    .tabItem {
                        Label("活动", systemImage: "waveform.path.ecg")
                    }
                    .tag(4)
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
