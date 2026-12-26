# Concord iOS

Surge 6-inspired native SwiftUI + `NEPacketTunnelProvider` iOS client powered by the Rust [concord-net/concord](https://github.com/concord-net/concord) (`concord-ios` / `libconcord_ios.a`) core.

## Highlights

- **Surge-Style 4-Tab Layout**:
  - **首页 (Home)**: Top-bar profile switcher capsule, master VPN switch, outbound mode strip (`Direct` / `Rule` / `Global`), dual-line real-time traffic sparkline + 50 MB PacketTunnel memory gauge, and a 2×2 Quick Function Tile grid (`MitM`, `Modules`, `HTTP Capture`, `Tailscale · MCP`).
  - **策略 (Policy)**: Compact 2-column Surge-style node grid (with list toggle), concurrent URL latency testing, and external `proxy-providers` updates.
  - **请求 (Requests)**: Unified live TCP/UDP connection inspector, MITM decrypted HTTP capture viewer (headers, rewrite actions, decoded bodies), and engine logs.
  - **更多 (More)**: Modular toolbox for profiles/subscriptions, Surge `.sgmodule` / Loon / QX / Stash modules (`#!arguments` visual forms), Root CA one-tap Safari installation, Tailscale mesh, HTTP API & MCP Server, and TUN/DNS stack diagnostics.
- **Built-In Tailscale Mesh (`ConcordTsnet.framework`)**:
  - Embeds a code-signed `ConcordTsnet.framework` (`ios/arm64`) loaded strictly **on-demand** via `CONCORD_TSNET_LIB` (0 MB idle memory when Tailscale is disabled; memory-capped Go runtime when active).
  - Supports Auth Key, interactive web login (`mesh.login`), custom Headscale `control-url`, subnet routes, Exit Nodes, live peer list with `mesh.ping` (Direct vs DERP latency), and `tailscaleInbound` loopback port forwarding.
- **Always-On MCP Server (`/v1/mcp`)**:
  - Runs inside `PacketTunnelProvider` (stays reachable while the iPhone is locked or backgrounded) on `:6171/v1/mcp` implementing MCP Streamable HTTP (`2025-03-26` / `2024-11-05`) with 25 Concord tools.
  - Supports `allow-peer-access`, Bearer / `X-Key` authentication, and automatic exposure over Tailscale `tailscaleInbound` so remote peers can securely invoke tools over the Tailnet.

## License

GPL-3.0-or-later. See [LICENSE](LICENSE).
