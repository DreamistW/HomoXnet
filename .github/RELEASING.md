# 发布维护说明

## HomoXnet 正式版

- 默认分支为 `openharmony`。仓库只使用 `.github/workflows/openharmony-release.yml`：推送默认分支只触发构建，不发布。
- 正式发布前，先在 `AppScope/app.json5` 更新 `versionName` 和 `versionCode`。创建 `oh-v1.1.0` 这类标签时，标签版本必须与 AppScope 版本一致，标签必须来自 `openharmony`，且对应的 `.github/release-notes/<版本>.md` 必须存在并非空；满足这些条件后才发布 GitHub Latest Release。
- 发布说明按中英文维护。正式版使用已审查并提交到分支的 `vpn-cores.lock.json`。发布 HAP 未签名，使用者需自行签名。

## 核心更新候选

- 工作流每 6 小时运行一次，也可在 GitHub Actions 手动运行。手动运行默认选择 `check-core`；选择 `build` 只用当前锁定版本构建，不检查或更新上游核心。
- `check-core` 检查 `DreamistW/ohos-vpn-cores` 的最新稳定版。只有发现高于当前锁定版本的稳定版时，才在临时工作区更新锁和展示信息并构建。构建成功后发布预发布版本，例如核心 `v0.1.3` 对应标签 `oh-v1.1.0-core.0.1.3`，附上 HAP、`.sha256` 和候选 `vpn-cores.lock.json`。候选构建标记其源提交，不回写仓库分支；已处理的候选会跳过。
- 正式版本只使用经过审查并已提交的锁。要更新锁定核心，先在干净源码中用可信归档和摘要运行：

  ```bash
  python3 .github/scripts/update-core.py v0.1.3 --archive <file> --sha256 <64hex>
  ```

  检查锁、展示信息及生成的变更，并完成所需审查和验证后，再手动将批准的变更纳入 `openharmony`。候选发布不会替代这一步。

## GitHub Actions 配置

- 在仓库设置中启用 Actions，保留默认只读权限。工作流仅为发布作业申请 `contents: write`，仓库及组织策略需允许创建标签和发布版本。
- 不需要 Personal Access Token，也不需要跨仓库写权限。核心仓库只需供工作流读取发行版信息与下载归档。
- 不配置签名密钥：工作流发布的 HAP 未签名，使用者自行签名。
