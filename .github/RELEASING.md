# 发布维护说明

## HomoXnet 正式版

- 默认分支为 `openharmony`。仓库只使用 `.github/workflows/openharmony-release.yml`：推送默认分支只触发构建，不发布。
- 正式发布前，先在 `AppScope/app.json5` 更新 `versionName` 和 `versionCode`。创建 `oh-v1.1.0` 这类标签时，标签版本必须与 AppScope 版本一致，标签必须来自 `openharmony`，且对应的 `.github/release-notes/<版本>.md` 必须存在并非空；满足这些条件后才发布 GitHub Latest Release。
- 发布说明按中英文维护。正式版使用已审查并提交到分支的 `vpn-cores.lock.json`。发布 HAP 未签名，使用者需自行签名。

## 核心更新候选

- 工作流每 6 小时运行一次，也可在 GitHub Actions 手动运行。手动运行默认选择 `check-core`；选择 `build` 只用当前锁定版本构建，不检查或更新上游核心。
- `check-core` 检查 `DreamistW/ohos-vpn-cores` 中高于当前锁定版本的发布（包括预发布），但只选择同时提供 `ohos-vpn-cores-arm64-v8a.tar.gz` 和 `ohos-vpn-cores-x86_64.tar.gz` 的版本。发现候选时在临时工作区更新双 ABI 锁和展示信息，分别构建两个 ABI 后发布预发布版本，例如核心 `v0.1.5-pre.1` 对应标签 `oh-v1.1.0-core.0.1.5-pre.1`，附上两个未签名 HAP、各自 `.sha256` 和候选 `vpn-cores.lock.json`。候选构建标记其源提交，不回写仓库分支；已处理的候选会跳过。也可手动推送 `oh-v1.1.0-core.0.1.5-pre.1` 这类指向已提交双 ABI 锁的标签，按分支锁构建并发布预发布。
- 正式版本只使用经过审查并已提交的锁，且要求核心版本为稳定版。要更新锁定核心，先在干净源码中用可信归档和摘要运行：

  ```bash
  python3 .github/scripts/update-core.py v0.1.5 \
    --archive arm64-v8a <arm64.tar.gz> <arm64-64hex> \
    --archive x86_64 <x86_64.tar.gz> <x86_64-64hex>
  ```

  检查锁、展示信息及生成的变更，并完成所需审查和验证后，再手动将批准的变更纳入 `openharmony`。候选发布不会替代这一步。
- 工作流按 ABI 分别构建和校验两个未签名 HAP；每个 HAP 只能包含自身 ABI 的 `libentry.so` 与 `libvpncore.so`。发布前会核对锁、剥离后的核心库、许可证、ELF 架构及签名状态。

## GitHub Actions 配置

- 在仓库设置中启用 Actions，保留默认只读权限。工作流仅为发布作业申请 `contents: write`，仓库及组织策略需允许创建标签和发布版本。
- 不需要 Personal Access Token，也不需要跨仓库写权限。核心仓库只需供工作流读取发行版信息与下载归档。
- 不配置签名密钥：工作流发布的 HAP 未签名，使用者自行签名。
