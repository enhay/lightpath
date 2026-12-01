# 轻径 LessFinder 发布手册

面向 macOS 26+、Apple 芯片的 GitHub 下载版，产物为 DMG、ZIP 和 SHA-256 校验文件。源码构建的本地签名方式见 [本地签名手册](local-signing.md)。

## 一次性准备

在 Apple Developer 的 Certificates 页面创建 Developer ID Application 证书，将证书与对应私钥导入登录钥匙串，并安装 Apple 官方 Developer ID G2 中间证书。`security find-identity -v -p codesigning` 应显示有效身份。

在 App Store Connect 的“用户和访问 → 集成”创建具有开发者权限的 API 密钥，下载并存放在仓库外。使用 `xcrun notarytool store-credentials` 将密钥、Key ID 和 Issuer ID 保存到钥匙串，配置名为 `Lightpath-Notary`。凭据和证书私钥不得提交到 Git 或上传为发布附件。

## 构建、公证与打包

在仓库根目录执行：

```sh
./scripts/release-app.sh
```

默认与本机构建一样，选择唯一有效的 Developer ID Application；多张时需设置 `SIGNING_IDENTITY="完整证书名称"`。发布不接受本地签名证书。

可通过 `NOTARY_PROFILE` 指定其他钥匙串凭据配置。脚本构建应用，启用 Hardened Runtime、Apple Events 权限和安全时间戳，公证应用并附加票据，生成包含 Applications 快捷入口的 DMG，再对 DMG 签名、公证和附加票据。最终执行签名、票据与 Gatekeeper 检查。

产物位于 `build/releases/0.1.1/`：

- `LessFinder-0.1.1-arm64.dmg`
- `LessFinder-0.1.1-arm64.zip`（内含已附加公证票据的应用）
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
