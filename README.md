# 轻径 LessFinder

快速找到，轻松直达。

Mac 上的文件搜索与应用启动工具：常驻菜单栏，双击 ⌘ 呼出启动器，用拼音、拼音首字母或英文缩写打开应用、文件和文件夹；接管打开 / 保存对话框和 Finder，一键跳到 Finder 当前所在的文件夹。

支持 macOS 26 及以上的 Apple 芯片 Mac。你可以下载安装包，也可以从源码构建。

## 下载与安装

从 [GitHub Releases](https://github.com/enhay/lightpath/releases) 下载最新的 `LessFinder-版本-arm64.dmg`，打开后将 LessFinder 拖入 Applications，再从应用程序中启动。也提供 ZIP，解压后将应用移入 Applications。

首次启动会显示使用指南：按说明授予辅助功能，再双击 ⌘ 呼出启动器，输入应用名或文件名，按回车打开；也可直接打开文件搜索窗口，无需先授权辅助功能。授权后自动生效，欢迎窗口会保留，方便继续了解用法。指南只自动显示一次，可随时从菜单栏的“使用指南…”重新打开。

指南按步骤介绍各个使用场景，可用“上一步”和“下一步”切换：空输入继续访问最近文件、目录和 App；打开／上传／保存时使用底部搜索条或 ⌘G 跳转；在 Finder 文件列表空白处双击或按鼠标中键，呼出目录导航菜单；记不清准确名称时用 AI 描述线索寻找。

需要 Finder 集成时，macOS 会询问是否允许控制 Finder；完全磁盘访问仅在按需开启增强索引时引导申请，不需要输入监控和屏幕录制。

使用指南也提供 AI 搜索说明及配置入口，直接打开设置的“AI 搜索”页。配置自己的服务、模型和 API Key 后，输入 `AI:` 和文件描述，再按回车搜索。AI 搜索为 Beta 功能，服务商可能收取模型费用；描述和所选候选的文件名、相对目录等元数据会发送给服务商，不发送文件正文或缩略图。AI 可稍后配置，不影响本机应用和文件搜索。

更新前退出轻径，再用新版替换 Applications 中的应用，配置与历史会保留。下载版使用 Developer ID 签名并经 Apple 公证。

如需自行编译，继续阅读下方“源码构建与安装”。

## 功能

- **启动器**：双击 ⌘ 呼出。空输入显示最近使用的 App 和最近访问的文件、目录，按时间合并、去重，共用最多 8 项，排除当前 App 和失效路径；应用记录来自运行期间的系统激活事件，不限通过 LessFinder 打开。文件、目录复用 Finder 与打开／保存对话框的访问记录，以及通过轻径成功打开的记录；不代表系统中所有应用的完整文件访问历史。支持中文全拼、拼音首字母、英文缩写和子序列模糊匹配；同样的非空输入再打一次，上次选中的条目排第一；其余结果中应用先于文件、低优先级文件（如 ~/Library、node_modules）在后，同层优先比较名称匹配，一般使用历史不再整组前置。晚到结果也参与重排，并保持当前选中的项目。
- **查询语法**：`doc:`、`pic:`、`video:`、`audio:`、`folder:`、`file:` 过滤类型；`proj/ 关键词` 限定路径片段；查询以空格开头时只搜文件。
- **关键字**：`g 关键词` 用 Google 搜索（另有 `b` 百度、`bing`、`wiki`、`so` 等）；`opt`、`term`、`mkdir`、`touch`、`..`、`rebuild`、`shutdown`、`reboot` 等命令。
- **动作与预览**：→ 或 ⌘O 进入动作面板；⌘↩ 打开所在文件夹，⌘C 复制，⌘X 准备移动（在 Finder 按 ⌥⌘V 完成），⌘⇧C 复制路径；⌥P 切换预览；结果可以直接拖出去。
- **打开 / 保存对话框**：⌘G 跳到 Finder 当前文件夹，窗口停在“最近使用”等没有文件夹的位置时，跳到选中项所在的位置；从 Finder 切回对话框时自动跳转；搜索条空着时，Finder 当前位置之后列出最近访问的文件和文件夹（保存对话框只列文件夹），⌘1–⌘9 直达；在文件列表里直接打字即可搜索并跳转。
- **Finder**：文件列表里直接打字搜索；鼠标中键或双击空白处弹出目录导航菜单：返回上级、最近目录（最多 10 个，前 3 个直接显示）、其他已打开目录、收藏和当前目录操作。具体目录点击即跳转。
- **文件搜索窗口**：大窗口，按类型和修改时间筛选，无关键词时也可按修改时间或图片、文档等类型浏览（“文件”“文件夹”需配合关键词或时间）；可同时开多个。支持多选复制文件、复制路径和拖出，多选时不执行打开、移动或删除等单项动作，批量操作也不计入搜索学习；启动器显示时再按一次热键即切换到这里。右侧使用系统 Quick Look 预览文件内容，具体排版、翻页和播放能力由系统及已启用的预览扩展提供；预览栏默认宽 420，可在 200–700 之间拖动调整。
- **增强索引**（可选，默认关闭）：为指定目录建本地索引，让拼音首字母和模糊输入也能命中文件；需要“完全磁盘访问”。

文件召回默认走 Spotlight，匹配、拼音和排序在 Rust 引擎里完成。

## 源码构建要求

- macOS 26 或更高版本，Apple 芯片
- Xcode（构建脚本用其中的 Swift 6 工具链和 `actool`；不需要改动 `xcode-select`）
- Rust stable，目标 `aarch64-apple-darwin`

## 源码构建与安装

辅助功能授权绑定在代码签名上，后续构建应复用同一签名身份。构建脚本默认使用钥匙串中唯一有效的 Developer ID Application 证书；没有此类证书时，先创建固定的本地签名证书：

```sh
./scripts/create-signing-certificate.sh   # 仅没有 Developer ID 时执行一次，生成 “Lightpath Local Signing”
./scripts/build-app.sh                    # 编译 Rust 与 Swift，签名后安装到 ~/Applications/LessFinder.app
open ~/Applications/LessFinder.app
```

- 更新已经在运行的应用前，先从菜单栏退出轻径。
- 一定要用 `open` 启动。用 `swift run` 或直接运行 `.build/` 里的可执行文件时，系统会把授权记到终端名下。
- 证书的创建、备份和校验见 [docs/runbooks/local-signing.md](docs/runbooks/local-signing.md)。

## 权限

| 权限 | 用途 | 何时需要 |
|---|---|---|
| 辅助功能（必需） | 识别对话框和 Finder 的界面、全局热键、模拟“前往文件夹” | 首次启动时弹窗引导 |
| 自动化 → Finder | 读取和切换 Finder 窗口的文件夹、选中文件 | 首次读取 Finder 时系统询问 |
| 自动化 → System Events | 执行 `shutdown`、`reboot` | 第一次执行这两个命令时 |
| 完全磁盘访问 | 仅增强索引 | 打开增强索引时引导 |

不需要输入监控和屏幕录制。缺少辅助功能时，菜单栏图标变成警示状态，启动器不可用，文件搜索窗口和配置文件仍能打开；授权后无需重启。

## 界面语言

支持简体中文、繁体中文和英文，跟随 macOS 的语言偏好；没有匹配的语言时默认英文。可在系统设置的“语言与地区”中为 LessFinder 指定应用语言，重新打开应用后生效。命令关键词和配置值不随语言改变，用户自定义名称保留原样。

## 配置

从菜单栏选择“设置…”或在启动器输入 `opt`，打开原生设置面板。面板覆盖通用、快捷键、搜索过滤器、搜索优先级、增强索引、网页搜索、命令、文件动作、收藏目录和应用集成。开关立即保存，条目编辑通过校验后保存；编辑期间同一设置被其他地方修改时会提示冲突。登录时启动由 macOS 管理，必要时可从面板进入系统登录项完成授权。

面板左下角保留“打开配置文件”入口，供高级编辑使用。启动器空输入时仍固定显示最多 8 条最近项目。

配置文件在 `~/Library/Application Support/Lightpath/config.json`，首次启动写入默认值。保存即生效，不用重启；JSON 写错时继续使用上一份有效配置，并在菜单栏里显示出错的行号。

常用配置项：

- `general.theme`：`light`、`dark` 或 `system`（跟随系统）
- `general.hideOnBlur`：失去焦点时隐藏启动器（默认开启）
- `general.repeatAction`：启动器已显示时再按热键，`fileSearch` 切到文件搜索窗口，`hide` 隐藏
- `general.terminal`：`term` 命令使用的终端 bundle id，默认系统 Terminal（`com.apple.Terminal`），Ghostty 填 `com.mitchellh.ghostty`
- `general.autoQuickSwitch`：从 Finder 切回对话框时自动跳转
- `hotkeys.launcher`：`doubleCommand`，或者一个组合键
- `webSearch`、`commands`、`actions`、`favorites`：网页搜索、命令、动作和收藏夹；自定义命令的参数可以用 `{current_folder}`、`{selected_file}`、`{query}`
- `fileSearch`：过滤器、优先级规则、增强索引的开关和目录
- `applications`：按 bundle id 单独关闭某个应用的集成、中键菜单、双击空白菜单或直接打字搜索

同一目录下的 `SearchHistory.json`、`PathHistory.json` 分别保存搜索历史和访问过的路径，`recent-applications.json` 独立保存应用激活记录，`index/` 存放增强索引的快照。搜索排除规则也用于最近历史列表，过滤后再取数量上限；原历史不会被删除，明确收藏的目录入口仍保留。

## 项目结构

```
core/                  Rust workspace
  lightpath-core/        查询解析、匹配器、拼音、排序、搜索与路径历史、目录索引；以 UniFFI 导出
  uniffi-bindgen/      生成 Swift 绑定
app/                   SwiftPM 包
  Sources/Lightpath/     系统集成（Spotlight、AX、事件监听、AppleScript）与全部界面
  Resources/           应用图标（Icon Composer 文档）
scripts/               构建、签名证书、拼音表生成脚本
docs/runbooks/         本机签名与构建手册
```

系统调用都放在 Swift 层，Rust 层不碰系统 API，可以单独测试。Swift 绑定和 C 头文件由 `build-app.sh` 生成，不进仓库。

## 测试

```sh
cd core && cargo test
```

算法层（匹配器、查询解析、分桶排序、历史清理）有自动化测试；界面和系统集成靠冒烟检查和实际使用验收。

## 隐私与使用说明

应用与文件搜索在本机处理。新配置的网页搜索建议默认关闭，已有配置保留原来的建议服务设置；在设置中开启后，进入对应网页搜索模式时，输入内容会在提交前发送给所选建议服务（Google、Bing 或百度）。执行网页搜索会在浏览器中打开配置的网址。

搜索内容、命令参数、访问路径和应用激活记录保存在上述 Application Support 目录中。`SearchHistory.json` 或 `PathHistory.json` 损坏时会保留为同目录的 `*.json.corrupt-*` 文件，并自动恢复空历史；文件读取或备份失败仍会显示错误。

`shutdown` 和 `reboot` 执行前需要确认。自定义可执行文件启动成功即完成本次操作，不等待进程退出；之后的退出状态不在启动器中显示。`term` 默认通过系统 Terminal 打开当前 Finder 目录。

## 构建验证、升级与卸载

仅生成已签名应用而不安装：`./scripts/build-app.sh --build-only`。结果在 `build/LessFinder.app`，仍需先创建本地签名证书。完整构建会生成 Rust 库、Swift 绑定及应用图标；单独运行 `swift build` 不会生成这些文件。

升级时先退出轻径，拉取源码后重新运行构建安装脚本，继续复用原签名证书。首次使用按权限章节授权；文件召回依赖 Spotlight，未被 Spotlight 收录的位置可能没有结果。

卸载前关闭设置中的登录时启动并退出应用，再删除 `~/Applications/LessFinder.app`。若安装在系统 Applications 目录，则删除 `/Applications/LessFinder.app`。若需清除配置和历史，可另外删除 `~/Library/Application Support/Lightpath/`；仅清除搜索学习和访问历史时，退出后删除 `SearchHistory.json`、`PathHistory.json` 和 `recent-applications.json` 即可。增强索引快照在 `index/`，损坏历史的备份也需单独清理。

## 从旧版迁移

英文产品名已由 Lightpath 改为 LessFinder，中文仍为“轻径”。Bundle ID `dev.zhaohua.lightpath`、配置目录 `~/Library/Application Support/Lightpath/`、内部模块名称和现有签名凭据配置保持不变，以保留授权和数据。升级时退出旧版 Lightpath，再使用 LessFinder；安装新应用不会自动删除旧应用。GitHub 仓库地址暂保持不变。旧 Lightpath 的公证提交仅对应旧安装包，LessFinder 需另行签名、公证。


首次启动前退出旧版 Listary。若 `~/Library/Application Support/Lightpath/` 尚不存在，轻径会将同级 `Listary/` 中的配置、历史与索引复制过来，保留旧目录；已有 Lightpath 数据时不会合并或覆盖。迁移先复制到临时目录，成功后再启用；旧数据保持不变。

与 Listary 相比，应用标识已改为 `dev.zhaohua.lightpath`，需要重新授予辅助功能、自动化及按需使用的完全磁盘访问权限。旧版登录启动项需手动关闭；在轻径设置中重新开启登录时启动。确认迁移完成后，可自行移除旧应用与旧数据目录。

源码构建默认选择唯一有效的 Developer ID Application，没有时使用 `Lightpath Local Signing`；多张 Developer ID 需明确选择。可通过 `SIGNING_IDENTITY="证书名称" ./scripts/build-app.sh --build-only` 指定；这只执行签名，不代表已完成公证。本地证书流程用于源码构建；正式分发流程见 [发布手册](docs/runbooks/releasing-lightpath.md)。

## 许可与反馈

项目代码采用 [MIT](LICENSE) 许可证。第三方组件保留各自许可证，声明见 [ThirdPartyNotices.txt](app/Resources/ThirdPartyNotices.txt)，安装包内也包含相同文件。

使用问题和缺陷请通过 [GitHub Issues](https://github.com/enhay/lightpath/issues) 反馈，附上轻径版本、macOS 版本、操作步骤和预期结果。提交前请移除截图和日志中的个人文件路径及搜索内容。
