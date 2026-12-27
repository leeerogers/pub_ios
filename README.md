# Concord iOS

Surge 6.11-modeled native SwiftUI + `NEPacketTunnelProvider` iOS client powered by the Rust [concord-net/concord](https://github.com/concord-net/concord) (`concord-ios` / `libconcord_ios.a`) core.

## Highlights

- **Authentic Surge 6.11 5-Tab Architecture**:
  - **首页 (Home)**: Tactile `滑动以启动` (`SGUStartSlider`) that collapses into a top-bar live uptime capsule when running, customizable dashboard cards (`自定义首页`), dual-curve live throughput sparkline with peak rate + 50 MB PacketTunnel memory gauge, 4-hop latency path (`iPhone ▸ TUN ▸ Policy ▸ Exit IP`), fastest-policy leaderboard, traffic split bar, and event feed.
  - **配置 (Configure)**: Surge-style ambient feature cards (`出站模式`, `Tailscale 私有组网`, `捕获流量`, `MitM`, `模块 · 重写与脚本`, `AI 集成 MCP`, `DNS 与用户态协议栈`) with instant toggles and capsule quick-action pills.
  - **策略 (Policy)**: Top horizontal group filter strip, 3 display modes (`双列卡片` / `大尺寸卡片` / `列表视图`), collapsible group headers, concurrent group/global latency benchmarking, regional flags, and long-press actions (`单独测速`, `探测策略出口 IP`).
  - **工具 (Utilities)**: Recent HTTP/HTTPS requests inspector with scope filters, Freeze toggle, segmented detail viewer, one-tap **Copy as cURL** & **Export HAR 1.2**, live TCP/UDP connections, automated multi-step **Network Diagnostics**, internal DNS query tool, effective rules browser, and `core.stats` subsystem memory breakdown.
  - **更多 (More)**: Profiles & subscriptions, structured warnings, AI Integration, Tailscale Mesh, Modules (`.sgmodule` / `.plugin` / `.stoverride`), MitM Root CA one-tap Safari installer, and appearance settings.
- **Built-In On-Demand Tailscale Mesh (`ConcordTsnet.framework`)**:
  - Code-signed `ConcordTsnet.framework` (`ios/arm64`) loaded strictly on-demand via `CONCORD_TSNET_LIB` (0 MB memory when disabled; `GOGC=25` + `GOMEMLIMIT=14MiB` when active), with `tailscaleInbound` port forwarding.
- **Always-On MCP Server (`/v1/mcp`)**:
  - Runs inside `PacketTunnelProvider` on `:6171/v1/mcp` supporting MCP Streamable HTTP (`2025-11-25`, `2025-06-18`, `2025-03-26`, `2024-11-05`) with 28 annotated Concord tools, `Bearer` / `X-Key` auth, and one-tap **Claude Code CLI**, **Codex TOML**, and **mcpServers JSON** exporters.

## License

GPL-3.0-or-later. See [LICENSE](LICENSE).
