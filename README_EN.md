# HomoXnet

[中文](README.md) | [English](README_EN.md)

HomoXnet is an open-source VPN client for OpenHarmony phones, tablets, and 2-in-1 PCs. Use it to connect to a Tailscale network or a WireGuard tunnel, creating a virtual LAN or sharing services with friends.

## Features

### Tailscale

- Sign in through a browser or add an account with an auth key. Select multiple profiles to access several tailnets at once.
- Each profile keeps its own node identity and advertised routes. Traffic follows the enabled route acceptance settings. Route conflicts are surfaced and handled separately.
- Check peer status and addresses, ping a device, select an exit node, and configure MagicDNS, custom DNS and subnet routes.
- Use Tailscale Taildrop to send files to tailnet peers and receive files into the app inbox. The inbox lets users review and manage received items.
- Sign-in and connection availability depend on the tailnet control plane, account policy, peer availability, and the receiving peer's Taildrop settings.

### WireGuard

- Enter a tunnel manually, import a configuration file, or drag and drop a file on a PC. Edit tunnels locally and select several to start together.
- One system VPN TUN carries the selected tunnels. The core selects a tunnel by its `AllowedIPs` routes and selects DNS tunnels using configured DNS domain rules.
- Supports IPv4 / IPv6 addresses, AllowedIPs, DNS, MTU, keepalive, and endpoint settings, with per-tunnel connection and handshake status.
- WireGuard private and preshared keys are used by local connection configurations. Protect the app data on your device.

### PC, desktop card, and background connections

- Layouts support phones, tablets, and 2-in-1 devices. A desktop card is available and can be used to connect or disconnect.
- The card shows VPN state and protocol. It can disconnect an active connection or connect the recent configuration while disconnected. When setup is required, it opens the relevant setup flow.
- The system VPN Extension uses background data transfer capability to maintain an authorized tunnel. Actual runtime remains subject to system background policy and user authorization.
- Starting a VPN requires system authorization. In the app's App Scope settings, users can choose an allow-list or exclude-list mode and manage common apps and custom bundle names.

## Project structure

```text
.
├── AppScope/                         # app-level configuration and resources
├── entry/
│   └── src/main/
│       ├── ets/
│       │   ├── components/           # UI components
│       │   ├── device/               # device capability adapters
│       │   ├── entryability/         # app entry and background connection entry points
│       │   ├── localization/         # locale resources and helpers
│       │   ├── models/               # app state models
│       │   ├── network/              # VPN runtime and network state
│       │   ├── pages/                # ArkUI pages
│       │   ├── recovery/             # connection recovery and local state
│       │   ├── services/             # app services, including Taildrop
│       │   ├── vpncard/              # VPN desktop card
│       │   ├── vpnextension/         # system VPN Extension and protocol engines
│       │   └── wireguard/            # WireGuard configuration and tunnel management
│       ├── cpp/                      # native NAPI bridge
│       └── resources/
│           └── rawfile/              # LLVM runtime notice and core dependency licenses
├── vpn-cores.lock.json               # core release and file checksum lock
└── scripts/
    ├── install-core.py               # sole core installation entry point
    └── core-build-gate.cjs           # build-time core and license check
```

## Dependencies and core source

The ArkTS / ArkUI app builds for OpenHarmony `arm64-v8a` and `x86_64`, publishing one unsigned HAP per ABI. The Tailscale and WireGuard cores come from the separate public repository [`DreamistW/ohos-vpn-cores`](https://github.com/DreamistW/ohos-vpn-cores). The product's ArkTS VPN Extension calls the shared `libvpncore.so` through native NAPI.

The only core installation entry point is `scripts/install-core.py`. `vpn-cores.lock.json` uses `schema: 2` and pins both the `arm64-v8a` and `x86_64` core archives and manifests. Select the ABI with `--abi arm64-v8a|x86_64`; the script downloads the matching `ohos-vpn-cores-<abi>.tar.gz` from the pinned GitHub Release, checks the archive digest, manifest, member inventory, and each member digest, then installs the core library, C header, and third-party licenses into the product tree. Use `--archive <file>` to provide a local archive. It must pass the same locked checks.

## Local build

Install Python 3, a JDK, the DevEco command-line tools, OHPM, and the OpenHarmony SDK (minimum API level 23). Set `JAVA_HOME` and `DEVECO_CLI_CLT_PATH`. Point `OHOS_BASE_SDK_HOME` to the SDK directory containing `ets` and `native`.

```bash
git clone --branch openharmony https://github.com/DreamistW/HomoXnet.git
cd HomoXnet
python3 scripts/install-core.py --abi arm64-v8a
python3 scripts/install-core.py --abi x86_64
ohpm install
devecocli build --modules entry
```

GitHub Releases publish two separate unsigned HAPs per release, identified by `-arm64-v8a-` and `-x86_64-` in their filenames, instead of one HAP carrying both native ABIs. For a local single-ABI build, install only the matching core and adjust `externalNativeOptions.abiFilters` in `entry/build-profile.json5`.


## Notes

- HomoXnet is an independent, unofficial client and is not affiliated with Tailscale or WireGuard. Tailscale use is subject to tailnet policy; WireGuard connectivity depends on a valid peer configuration, reachable endpoint, and matching keys.
- The two protocols cannot run at the same time. Users can select multiple configurations within the chosen protocol, and that protocol routes traffic according to its own rules.
- Starting a VPN requires system authorization. Background connections, the desktop card, and app scope depend on OpenHarmony API and device system policy. Users must add the PC desktop card themselves.
- Protect local configuration and credentials as sensitive data. Remove account details, node addresses, keys and login links from logs and screenshots before reporting issues.

## Sponsorship

If you find HomoXnet useful, you can support its development.

- [Ko-fi](https://ko-fi.com/dreamist)
- [afdian.com](https://afdian.com/a/dreamist_w)

## License

The original parts of this project are licensed under the Apache License 2.0. See [LICENSE](LICENSE) for the complete text. Third-party components retain their respective licenses. [NOTICE](NOTICE) records attribution and does not change those license terms.
