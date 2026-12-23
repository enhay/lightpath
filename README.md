# 轻径 LessFinder

轻径是 Mac 上的文件搜索和应用启动工具。双击 ⌘，用名称或拼音找到文件和应用。上传附件或保存文稿时，也能直接跳到 Finder 里已经打开的文件夹。

[官网](https://qingjing.zhaoyoung.me/) · [下载 Mac 版（DMG）](https://github.com/enhay/lightpath/releases/download/v0.1.7/LessFinder-0.1.7-arm64.dmg) · [所有版本与 ZIP 下载](https://github.com/enhay/lightpath/releases)

适用于 macOS 26 及以上的 Apple 芯片 Mac，支持简体中文、繁体中文和英文。下载版已通过 Apple 公证。

## 从第一次搜索开始

打开 DMG，把 LessFinder 拖进“应用程序”并启动。按浮卡提示开启“辅助功能”后，双击 ⌘ 试搜一个本机应用即可上手，并了解对话框与 Finder 快捷用法。可随时从菜单栏的“使用指南…”查看快捷键与语法，或重新练习启动器。启动器留空时，可以直接选取最近使用的应用、文件和文件夹。

## 找文件、选附件、存文稿

- **只记得部分文件名**　输入几个字或拼音首字母。结果太多时，可以在文件搜索窗口按类型和修改时间筛选，用 ⌥P 预览内容，再把选中的文件拖到需要的地方。
- **上传刚刚找到的附件**　在打开或上传窗口按 ⌘G，跳到 Finder 当前所在的文件夹。也可以在窗口底部搜索文件，或从最近访问的位置中选择。
- **在常用目录之间切换**　在 Finder 文件列表的空白处双击，打开目录菜单，回到最近访问的文件夹，或跳到收藏目录。首次使用 Finder 集成时，按 macOS 提示允许轻径控制 Finder。

### 缩小搜索范围（源码版）

启动器留空时，优先显示当前应用最近用过的文件和文件夹。在打开或上传窗口，点选推荐的 Finder 选中文件，再在系统窗口确认。⌘G 仍然跳到文件夹。

中文文件名漏记了中间的字，也能按顺序搜到。比如输入 `抽屉对比`，会先列出含“抽屉对比”的文件，再列出“抽屉化对比”。用双引号包住词组可以限定连续匹配。

试试 `项目/ "年度 报告" -草稿 ext:pdf;docx date:year size:>1mb`。它会在路径中含“项目”的目录下，找最近 365 天修改过、大于 1 MB 的 PDF 或 Word 文档。文件名必须连续包含“年度 报告”，并且不能有“草稿”。扩展名也能写成 `*.pdf`，日期和大小可以写范围，如 `date:2026-01..2026-06`、`size:1mb..10mb`。

同一个词搜过多次时，经常选的结果会排在前面。文件窗口里按住 ⌘ 可多选文件类型，再叠加修改时间。点列头按名称、路径、修改时间或大小排序。普通搜索按 ⌘R 刷新，AI 搜索按 ⌘R 继续搜索。漏搜时，在设置的增强索引中点“检查文件索引…”，选择文件或文件夹查看原因。

增强索引首次开启时会扫描所选目录。默认跳过以点开头的子目录、名为 `build`、`target`、`dist`、`site-packages` 的子目录（不区分大小写），以及 `~/Library/Caches`、`~/Library/pnpm/store` 和 `~/go/pkg/mod`。要索引其中的文件，请在增强索引中单独添加该目录。手动设置的排除目录名称和“不索引”规则仍然生效。日常新增、修改和删除文件后，搜索结果会先更新，后台分批保存变化，积累到一定数量后再合并到主索引。启用内容匹配时，文字摘录也按这个方式保存在本机。

## 用一句话找文件

下载版提供 AI 搜索（Beta）。例如，输入 `AI: 上周下载的采购合同 PDF` 并按回车，就能用记得的时间、文件类型和用途来找文件。

在设置的“AI 搜索”中选择 OpenAI 兼容服务、DeepSeek 或本地模型，填写服务地址、API Key 和模型。可以先测试连接，再保存并使用。云端测试和搜索可能产生费用。AI 搜索会向所选服务发送搜索描述、候选文件名、相对目录、日期、大小等信息，不发送文件原件或缩略图。

“匹配文件内容”默认关闭。开启后，AI 搜索会向所选服务发送相关文档和图片的短文字摘录，其中可能包含敏感信息。启用增强索引时，轻径会在后台提取文字并将摘录保存在本机。关闭增强索引会清除摘录，仍可按需提取指定目录或搜索结果中的文件。关闭“匹配文件内容”会停止提取并清除本地摘录。关闭 AI 搜索会暂停提取，保留已存摘录和服务配置。

普通应用和文件搜索在本机完成。启用网页搜索建议后，输入的关键词会在提交前发送给所选建议服务。

## 从源码构建

安装 Xcode 和 Rust stable，并添加 `aarch64-apple-darwin` 目标。若没有 Developer ID Application 或现有的本地签名证书，先运行一次 `./scripts/create-signing-certificate.sh`。有多个 Developer ID 时，用 `SIGNING_IDENTITY` 指定完整证书名称。

退出正在运行的轻径，在仓库根目录运行 `./scripts/build-app.sh`，按输出的命令启动。脚本在原位置更新 `/Applications` 或 `~/Applications` 中的 LessFinder，首次安装到 `~/Applications`。只想构建或保留已安装的官方版时，运行 `./scripts/build-app.sh --build-only`。

## 开源与反馈

检索引擎、AI 服务接入、工具定义、参考词库、目录映射和界面采用 [MIT 许可证](LICENSE) 开源。官方安装包内置私有会话编排和提示词。

从公开源码构建时默认使用普通搜索。要接入自己的 AI 搜索，在 `app/Sources/LightpathAI/Orchestration/AISearchSession.swift` 中提供实现 [`AIConversation`](app/Sources/LightpathAI/AIConversation.swift) 的 `AISearchSession`，与自有提示词一起编译。该目录默认由 Git 忽略。可复用 `AILocalFileSearch` 检索本机文件、用 `AIQueryClient` 发送模型请求。接入代码须遵守内容匹配设置和文件信息披露范围。源码接口会随版本变化。

会话通过 `run` 提供本轮进度与结果变化，通过 `statusActionKind` 指定下一步操作。状态栏按钮和 ⌘R 共用该操作。界面由 `AISearchFeatureSession` 适配，状态文案按相同的键维护在 `app/Sources/LightpathAI/Resources/<语言>.lproj/AISearchStatus.strings`。

[反馈问题](https://github.com/enhay/lightpath/issues)
