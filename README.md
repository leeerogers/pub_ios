# Concord iOS

Native SwiftUI + `NEPacketTunnelProvider` iOS client powered by the Rust [concord-net/concord](https://github.com/concord-net/concord) (`concord-ios` / `libconcord_ios.a`) core.

## Features

- **Rust Userspace TUN & 50 MB Memory Guard**: Embeds `libconcord_ios.a` inside `NEPacketTunnelProvider` with duplicated `utun` descriptor adoption (`concord_adopt_fd`), BBR / CUBIC / Reno congestion control, `jemalloc` immediate page release, and `DispatchSourceMemoryPressure` wired to Concord's 44 MB watchdog.
- **Mihomo / Clash Profile Compatibility**: Imports remote YAML or Base64 subscriptions (with `Subscription-Userinfo` quota parsing), performs offline `config.validate` checks, and hot-reloads active tunnels without dropping the VPN session.
- **HTTPS MITM & Surge Module Manager**:
  - One-tap Root CA generation, shared Keychain synchronization between main app and `PacketTunnel`, and local `.mobileconfig` delivery for Safari profile installation.
  - Native parsing (`mitm.readModule`) and management of Surge `.sgmodule`, Loon `.plugin`, Quantumult X snippets, and Stash `.stoverride` files, including auto-generated forms for `#!arguments` parameters.
  - Live HTTP/HTTPS MITM capture inspector (`mitm.query`, `mitm.exchange`, `mitm.body`) showing headers, rewrite/script actions, and decoded bodies.
- **Live Telemetry & Proxy Controls**: Proxy group selection, concurrent URL delay testing, `proxy-providers` updates, active connection inspection/closing, and live kernel log streaming.

## Cloud Build Modes (`.github/workflows/build-ios.yml`)

Trigger **Build Concord iOS** via `workflow_dispatch`:

1. **`unsigned` (Default · Zero Secrets)**: Compiles `ConcordCore.xcframework` (`aarch64-apple-ios`) and uploads an unsigned `Concord-unsigned.ipa` ready for local signing tools (Feather, Sideloadly, AltStore, TrollStore, or local `codesign`).
2. **`adhoc` (Encrypted Artifact)**: Automatically registers `<APP_BUNDLE_ID>` and `<APP_BUNDLE_ID>.tunnel` with `NETWORK_EXTENSIONS` via App Store Connect API, signs the archive, and encrypts the resulting `.ipa` with AES-256-CBC (`ARTIFACT_ENC_PASSWORD`) before uploading to public Actions artifacts so provisioning metadata and device UDIDs are never exposed.
   - Decrypt locally:
     ```sh
     openssl enc -d -aes-256-cbc -pbkdf2 -iter 100000 -md sha256 \
       -in Concord-adhoc.ipa.enc -out Concord-adhoc.ipa
     ```
3. **`testflight` (Direct Upload · No Public Artifact)**: Signs for App Store Connect and uploads directly to TestFlight without publishing any downloadable Actions artifact.

### Optional Repository Secrets (Only for `adhoc` / `testflight`)

| Secret | Required For | Purpose |
|---|---|---|
| `APPLE_TEAM_ID` | `adhoc`, `testflight` | 10-character Apple Developer Team ID |
| `APP_BUNDLE_ID` | Optional | Custom main Bundle ID (defaults to `app.concord.ios`; tunnel uses `<APP_BUNDLE_ID>.tunnel`) |
| `APPLE_DISTRIBUTION_P12_BASE64` | `adhoc`, `testflight` | Base64-encoded Apple Distribution `.p12` certificate |
| `APPLE_P12_PASSWORD` | `adhoc`, `testflight` | Password for the `.p12` certificate |
| `ASC_KEY_ID` | `adhoc`, `testflight` | App Store Connect API Key ID |
| `ASC_ISSUER_ID` | `adhoc`, `testflight` | App Store Connect API Issuer ID |
| `ASC_PRIVATE_KEY_BASE64` | `adhoc`, `testflight` | Base64-encoded App Store Connect `.p8` private key |
| `ARTIFACT_ENC_PASSWORD` | `adhoc` (public repo) | Passphrase used to AES-256 encrypt `Concord-adhoc.ipa.enc` |

## License

GPL-3.0-or-later. See [LICENSE](LICENSE).
