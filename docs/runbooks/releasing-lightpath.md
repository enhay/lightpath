# 轻径 LessFinder 发布手册

面向 macOS 26+、Apple 芯片的 GitHub 下载版，产物为 DMG、ZIP 和 SHA-256 校验文件。源码构建的本地签名方式见 [本地签名手册](local-signing.md)。

## 源码、分支与安装包

| 交付对象 | 保存位置 | 内容 |
|---|---|---|
| 公开源码 | GitHub `enhay/lightpath` 的 `main` 和 `v<版本>` 标签 | Rust 核心、Swift 主应用、可选搜索接口、构建脚本和文档 |
| 官方版完整源码 | 本地完整工作树 `listary-private`，发布分支 `local/full-<版本>` | 对应版本的公开代码、`app/AI` 私有源码和 Swift 依赖锁文件 |
| 官方下载 | 同一公开标签的 GitHub Release | 内置 AI 的已签名、公证 DMG、ZIP 和 SHA-256 校验文件 |

`app/Package.swift` 在本地存在 `app/AI` 时注册 `LightpathAI` 和 `LightpathAITests` 两个 SwiftPM target。公开仓的普通检出只构建核心版。`app/AI` 由完整工作树维护，目前没有独立的 `Package.swift`、Swift 包版本或已配置的私有 GitHub 远端。

### 更新与合并方向

1. 在公开 `main` 提交公开代码和文档，包括版本号。AI 提示词、工具定义、资源和私有测试提交到完整分支。
2. 从上次完整版本建立本次 `local/full-<版本>` 分支，将公开 `main` 合入完整分支，适配两个模块之间的接口。在这个工作树验证和构建官方安装包。公开主工作树保持可单独构建。
3. 向 GitHub 推送公开 `main`，并在此次公开发布提交上创建 `v<版本>` 标签。完整分支的提交历史保留在本地。`.gitignore` 只影响未跟踪文件；把完整分支反向合入公开 `main` 会把私有源码历史带进公开仓，即使最后的文件树已经删掉这些文件。
4. 将完整分支构建的安装包上传到同一标签的 Release。GitHub 自动生成的 Source code 归档对应公开标签。用户通过 DMG 或发行版 ZIP 获取带 AI 的应用。安装包发布后更新 README 和两种语言官网的直接下载链接。

### 按版本查找构建源码

| Release 标签 | GitHub 公开源码提交 | 构建 DMG 和 ZIP 的本地完整源码提交 |
|---|---|---|
| `v0.1.2` | `2b490fd` | `39cb936` |
| `v0.1.1` | `ca38f85` | `693b6f3` |

每次发布在表中记录两个提交。复查某个安装包的 AI 实现时，在完整工作树按第三列的提交读取源码，例如 `git show 39cb936:app/AI/Sources/LightpathAI/AISearchTools.swift`。分支在发布后仍可继续更新。

## 一次性准备

在 Apple Developer 的 Certificates 页面创建 Developer ID Application 证书，将证书与对应私钥导入登录钥匙串，并安装 Apple 官方 Developer ID G2 中间证书。`security find-identity -v -p codesigning` 应显示有效身份。

在 App Store Connect 的“用户和访问 → 集成”创建具有开发者权限的 API 密钥，下载并存放在仓库外。使用 `xcrun notarytool store-credentials` 将密钥、Key ID 和 Issuer ID 保存到钥匙串，配置名为 `Lightpath-Notary`。凭据和证书私钥不得提交到 Git 或上传为发布附件。

## 构建、公证与打包

在本次发布的完整工作树根目录执行：

```sh
./scripts/release-app.sh
```

默认与本机构建一样，选择唯一有效的 Developer ID Application；多张时需设置 `SIGNING_IDENTITY="完整证书名称"`。发布不接受本地签名证书。

可通过 `NOTARY_PROFILE` 指定其他钥匙串凭据配置。脚本构建应用，启用 Hardened Runtime、Apple Events 权限和安全时间戳，公证应用并附加票据，生成包含 Applications 快捷入口的 DMG，再对 DMG 签名、公证和附加票据。最终执行签名、票据与 Gatekeeper 检查。

产物位于 `build/releases/<版本>/`：

- `LessFinder-<版本>-arm64.dmg`
- `LessFinder-<版本>-arm64.zip`（内含已附加公证票据的应用）
- `SHA256SUMS.txt`

`LessFinder-notarization.zip` 仅为提交中间文件，不作为发布附件。签名或公证失败会停止流程，不应发布中间产物。

## 验收与发布

先执行 `cd core && cargo test --locked`。检查 Git 差异、许可证和发布附件，确保没有私钥、凭据或本机用户数据。依赖变化时应更新 `app/Resources/ThirdPartyNotices.txt`；声明包含 Rust 构建依赖和 UniFFI 生成绑定的许可证及来源。

在 GitHub 创建与代码提交对应的版本标签和 Release，上传上述三个最终文件。发布说明需包含系统要求、安装方式、首次权限说明和已知限制。首次版本作为预览版发布。

发布后从公开下载地址重新下载附件，核对 SHA-256；挂载 DMG 并检查其中的应用签名与公证票据。在启用 Gatekeeper 的 Mac 上完成启动及首次授权、启动器搜索、Finder／对话框跳转的实际验收。构建与公证成功不能替代系统集成验收。

## 公证排查

提交命令会输出 submission ID。超时不表示 Apple 已拒绝文件，先查询状态，避免重复提交：

```sh
xcrun notarytool info SUBMISSION_ID --keychain-profile Lightpath-Notary
xcrun notarytool log SUBMISSION_ID --keychain-profile Lightpath-Notary build/notary-log.json
```

Apple 官方参考：[公证流程](https://developer.apple.com/documentation/security/customizing-the-notarization-workflow)、[Hardened Runtime](https://developer.apple.com/documentation/security/hardened-runtime)。
