# LessFinder 本机构建与固定签名

适用范围：Apple 芯片、macOS 26 及以上，适用于从源码构建。应用固定安装到 `~/Applications/LessFinder.app`，bundle id 为 `dev.zhaohua.lightpath`。构建和发布共用证书选择规则：显式 `SIGNING_IDENTITY` 优先，否则选择唯一有效的 Developer ID Application；多张时停止并要求指定。没有 Developer ID 时，源码构建使用 `Lightpath Local Signing`，正式发布则停止。后续构建应复用同一证书及其私钥。

## 首次准备

安装 Xcode 并完成首次启动。如默认开发者目录仍为 CommandLineTools，构建脚本会仅在自身进程中选择 `/Applications/Xcode.app/Contents/Developer`，不改全局 `xcode-select`。

安装 Rust stable：

```sh
curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y --profile minimal --default-toolchain stable
export PATH="$HOME/.cargo/bin:$PATH"
rustup target add aarch64-apple-darwin
```

先检查已有身份：

```sh
security find-identity -v -p codesigning
```

已有唯一有效的 Developer ID Application 时，可直接构建。没有 Developer ID、也没有 `Lightpath Local Signing` 证书时，在仓库根目录执行一次：

```sh
./scripts/create-signing-certificate.sh
```

脚本在权限为仅本人可读的临时目录生成 RSA 2048 位代码签名证书，有效期十年，随后导入登录钥匙串并设置用户级代码签名信任。临时私钥和导入文件在脚本退出时删除；持久私钥留在钥匙串。此操作可能弹出钥匙串解锁或信任确认窗口，需要本人输入登录钥匙串密码；不要把密码发给代理或写进命令。首次签名如询问 `codesign` 使用私钥，可选择“始终允许”。脚本不会删除同名证书，也不会重置隐私授权。

导入用的 PKCS12 由脚本生成随机临时密码保护，与登录钥匙串密码无关；密码不会输出，和临时文件一起清理。请直接执行脚本，不开启 `bash -x`。本机 macOS 27.0.1 / LibreSSL 3.3.6 的独立临时钥匙串验证表明：空密码导入会报 `MAC verification failed`，随机非空密码可成功；分别用默认 RC2 和显式 3DES 测试结果相同，因此保留原生加密参数，只修正空密码。

如果已有同名证书但没有有效身份，打开“钥匙串访问”，在“登录 → 我的证书”找到它，确认展开后有私钥；打开证书“信任”，将“代码签名”设为“始终信任”。没有私钥时应恢复原证书及私钥备份，不要直接新建同名证书。命令的有效身份输出应恰有一项 `Lightpath Local Signing`。

在“钥匙串访问”导出该证书及私钥为受密码保护的 `.p12`，保存在仓库外的个人安全备份位置。备份密码也不得进入仓库。

## 构建与启动

更新已运行的应用前，先在菜单栏退出轻径。执行：

```sh
./scripts/build-app.sh
open "$HOME/Applications/LessFinder.app"
```

流水线依次编译 arm64 Rust release 库、从库中生成 UniFFI Swift 绑定、编译 Swift release、组装 `build/LessFinder.app`、用唯一有效的固定证书签名、安装并验证安装结果。Cargo 通过 `--locked` 使用提交的 `core/Cargo.lock`，首次构建会下载其中锁定的依赖。生成的 Swift 文件和 C 头文件由流水线维护，不手工编辑。Rust 使用 UniFFI 0.30.0；Swift 通过 `import LightpathCore` 调用 `coreVersion()`。

禁止使用 `swift run` 或直接运行 `.build/` 内的可执行文件进行权限验收，否则系统可能将授权归到终端。应用不启用沙盒，不申请屏幕录制权限。

## 验证固定身份

```sh
codesign --verify --strict --verbose=2 "$HOME/Applications/LessFinder.app"
codesign -dv --verbose=4 "$HOME/Applications/LessFinder.app"
codesign -dr - "$HOME/Applications/LessFinder.app"
plutil -p "$HOME/Applications/LessFinder.app/Contents/Info.plist"
file "$HOME/Applications/LessFinder.app/Contents/MacOS/LessFinder"
xcrun vtool -show-build "$HOME/Applications/LessFinder.app/Contents/MacOS/LessFinder"
```

检查 Identifier 为 `dev.zhaohua.lightpath`，Authority 与构建输出的签名身份一致，架构为 arm64，最低系统为 26.0。先在已安装应用内授予辅助功能，再退出、重建、用 `open` 重启；权限窗口与双击 ⌘ 实测应确认授权保留。签名校验成功本身不能证明隐私授权已经保留。

如需固定选择某张证书，使用 `SIGNING_IDENTITY="完整证书名称" ./scripts/build-app.sh`；尤其在新增 Developer ID 后，原先使用本地证书的构建应显式指定原证书以保持身份。证书更换会改变应用身份。只有明确决定更换且已备份原身份后，才人工处理旧隐私授权；构建和证书脚本均不调用 `tccutil reset`。

UniFFI 的[库模式绑定生成](https://mozilla.github.io/uniffi-rs/0.30/tutorial/foreign_language_bindings.html)与 [Swift 模块配置](https://mozilla.github.io/uniffi-rs/0.30/swift/configuration.html)使用官方接口；静态库直接链接到应用，无需另装 Rust 动态库。

只构建而不安装时运行 `./scripts/build-app.sh --build-only`，输出为 `build/LessFinder.app`。安装阶段若检测到轻径或旧版 Lightpath 正在运行会停止，退出应用后重新执行即可。

正式分发使用 Developer ID Application 签名、公证和 Gatekeeper 验证，参见 [轻径发布手册](releasing-lightpath.md)。
