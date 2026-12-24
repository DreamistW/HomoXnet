# HomoXnet

[中文](README.md) | [English](README_EN.md)

HomoXnet 是一款面向 OpenHarmony 的开源 VPN 客户端，适用于手机、平板和二合一电脑。你可以用它连接 Tailscale 网络，或连接 WireGuard 隧道，来实现虚拟局域网或在朋友之间共享服务。

## 功能特性

### Tailscale

- 通过浏览器登录或使用授权码添加账号。可勾选多个账号，同时访问不同的 tailnet。
- 各配置保留自己的节点身份和已公布路由。根据用户启用的路由接收设置分流，路由冲突会单独展示和处理。
- 查看节点在线状态和地址，使用内置 Ping 检查连通性。可选择出口节点，配置 MagicDNS、自定义 DNS 和子网路由。
- 通过 Taildrop 向同账号的设备发送文件。优先显示在线且可接收的设备，在收件箱中查看和保存收到的文件。
- 登录与连接能力受 tailnet 控制面、账号策略、peer 在线状态及对端 Taildrop 设置约束。

### WireGuard

- 支持手动填写、导入配置文件和在电脑上拖放导入。可在本地编辑多个隧道，并勾选需要同时启用的隧道。
- 一个系统 VPN TUN 承载已选隧道。核心按各隧道的 `AllowedIPs` 路由选择出口，并按配置的 DNS 域名规则选择 DNS 隧道。
- 支持 IPv4 / IPv6 地址、AllowedIPs、DNS、MTU、keepalive 和端点配置，并显示各隧道的连接与握手状态。
- WireGuard 私钥和预共享密钥仅用于本地连接配置。请妥善保护设备上的应用数据。

### PC、桌面卡片与后台连接

- 支持手机、平板和 2-in-1 设备布局。支持桌面卡片，并在卡片上开启和关闭连接。
- 卡片显示当前 VPN 状态和协议。连接时可断开，断开时可连接最近配置，需先完成配置时会进入相应设置流程。
- 系统 VPN Extension 使用后台数据传输能力维持已授权的隧道。具体运行时长仍受系统后台策略与用户授权影响。
- 首次连接需要系统 VPN 授权。用户可在应用的“生效范围”设置中选择按名单允许或排除应用，并管理常用应用与自定义包名。

## 项目结构

```text
.
├── AppScope/                         # 应用级配置和资源
├── entry/
│   └── src/main/
│       ├── ets/
│       │   ├── components/           # UI 组件
│       │   ├── device/               # 设备能力适配
│       │   ├── entryability/         # 应用入口与后台连接入口
│       │   ├── localization/         # 本地化资源和工具
│       │   ├── models/               # 应用状态模型
│       │   ├── network/              # VPN 运行时与网络状态
│       │   ├── pages/                # ArkUI 页面
│       │   ├── recovery/             # 连接恢复和本地状态
│       │   ├── services/             # 应用服务，包括 Taildrop
│       │   ├── vpncard/              # VPN 桌面卡片
│       │   ├── vpnextension/         # 系统 VPN Extension 和协议引擎
│       │   └── wireguard/            # WireGuard 配置及隧道管理
│       ├── cpp/                      # Native NAPI 桥接
│       └── resources/
│           └── rawfile/              # LLVM 运行库告知文本及核心依赖许可证
├── vpn-cores.lock.json               # 核心发行包及文件摘要锁
└── scripts/
    ├── install-core.py               # 唯一核心安装入口
    └── core-build-gate.cjs           # 构建时校验核心和许可证
```

## 依赖与核心来源

ArkTS / ArkUI 应用面向 OpenHarmony 的 `arm64-v8a` 与 `x86_64` 构建，并分别发布对应 ABI 的未签名 HAP。Tailscale 和 WireGuard 核心由独立公开仓库 [`DreamistW/ohos-vpn-cores`](https://github.com/DreamistW/ohos-vpn-cores) 提供。产品侧的 ArkTS VPN Extension 通过 Native NAPI 使用统一的 `libvpncore.so`。

核心安装入口为 `scripts/install-core.py`。`vpn-cores.lock.json` 使用 `schema: 2`，锁定 `arm64-v8a` 和 `x86_64` 两份核心归档与各自的 manifest。安装时通过 `--abi arm64-v8a|x86_64` 选择 ABI，脚本从锁定的 GitHub Release 下载对应 `ohos-vpn-cores-<abi>.tar.gz`，核对归档摘要、清单、成员清单和逐文件摘要，再安装核心库、C 头文件及第三方许可证到产品目录。可用 `--archive <file>` 指定本地归档。该归档仍须通过同一锁定校验。

## 本地构建

准备 Python 3、JDK、DevEco 命令行工具、OHPM 和 OpenHarmony SDK（最低 API 等级为23）。配置 `JAVA_HOME` 和 `DEVECO_CLI_CLT_PATH`，将 `OHOS_BASE_SDK_HOME` 指向包含 `ets` 和 `native` 的 SDK 根目录。

```bash
git clone --branch openharmony https://github.com/DreamistW/HomoXnet.git
cd HomoXnet
python3 scripts/install-core.py --abi arm64-v8a
python3 scripts/install-core.py --abi x86_64
ohpm install
devecocli build --modules entry
```

GitHub Release 将两个 ABI 分开构建和发布为两个未签名 HAP（文件名分别包含 `-arm64-v8a-` 与 `-x86_64-`），避免单个 HAP 同时携带两套原生库。本地也可只保留一个 ABI 的核心并把 `entry/build-profile.json5` 的 `externalNativeOptions.abiFilters` 调整为对应 ABI。


## 注意事项

- HomoXnet 是独立的非官方客户端，不隶属于 Tailscale 或 WireGuard。Tailscale 使用受 tailnet 策略约束。WireGuard 连接依赖有效的 peer 配置、可达端点和密钥匹配。
- 两种协议不可同时运行。可在选定的单一协议中多选配置，由对应核心按该协议的路由规则分配流量。
- VPN 启动需要系统授权。后台连接、桌面卡片及应用范围由 OpenHarmony API 和设备系统策略共同决定。PC 桌面卡片需由用户添加。
- 本地配置和凭据应按敏感数据保护。反馈问题前，请从日志和截图中移除账号、节点地址、私钥及登录链接。

## 赞助

如果 HomoXnet 对你有帮助，欢迎支持后续开发。

- [Ko-fi](https://ko-fi.com/dreamist)
- [爱发电](https://afdian.com/a/dreamist_w)

## 许可

本项目自有部分按 Apache License 2.0 许可，完整文本见 [LICENSE](LICENSE)。第三方组件遵循各自许可证。[NOTICE](NOTICE) 用于说明归属，不改变其许可证条款。
