# 轻径 LessFinder

[简体中文](README.md) · [English](README.en.md)

**轻径（LessFinder）** 是面向 macOS 的原生文件搜索与应用启动工具，采用 **Rust 检索引擎 + SwiftUI / AppKit 前端** 构建。双击 `⌘` 用中文、全拼、拼音首字母或英文缩写快速找到文件和应用；在打开、上传或保存对话框中按 `⌘G` 直达 Finder 当前目录；在 Finder 中直接打字定位并双击空白处呼出目录菜单；记不清文件名时，还能用一句话让 AI 帮你找。

如果你习惯 Windows 上 Listary 的高频键盘工作流（双击热键呼出、对话框一键跳目录、文件列表直接打字与空白处双击菜单），轻径在 macOS 上提供了原生体验的对应方案。

[官网（中文）](https://qingjing.zhaoyoung.me/) · [Website (EN)](https://qingjing.zhaoyoung.me/en) · [国内下载 DMG](https://assets.yunyazu.com/public/lessfinder/v0.1.9/LessFinder-0.1.9-arm64.dmg) · [ZIP](https://assets.yunyazu.com/public/lessfinder/v0.1.9/LessFinder-0.1.9-arm64.zip) · [SHA-256](https://assets.yunyazu.com/public/lessfinder/v0.1.9/SHA256SUMS.txt) · GitHub 备用下载（[DMG](https://github.com/enhay/lightpath/releases/download/v0.1.9/LessFinder-0.1.9-arm64.dmg) / [ZIP](https://github.com/enhay/lightpath/releases/download/v0.1.9/LessFinder-0.1.9-arm64.zip)） · [所有版本](https://github.com/enhay/lightpath/releases) · [反馈问题](https://github.com/enhay/lightpath/issues)

> 适用于 **macOS 26 及以上**的 **Apple 芯片 Mac（arm64）**，支持简体中文、繁体中文和英文。官方下载版已通过 Developer ID 签名与 Apple 公证。

---

## 核心特性

- **极速启动器与拼音匹配**：双击 `⌘` 在任意应用中呼出，支持中文名、英文名、全拼（如 `jisuanqi`）、拼音首字母（如 `wx`、`jsq`）和英文缩写（如 `vsc`、`am`）。留空时直接列出最近用过的应用、文件和文件夹（优先显示当前应用最近用过的项目）。
- **独立文件搜索窗口**：启动器打开时再按一次呼出热键展开完整窗口。支持按住 `⌘` 多选文件类型并叠加修改时间筛选、点列头排序、用 `⌥P` 实时预览内容，以及直接把选中的文件拖进邮件或聊天窗口。
- **打开 / 保存对话框集成**：在系统打开、上传或保存对话框按 `⌘G` 跳到 Finder 当前文件夹（从 Finder 切回时默认自动跳转）。打开/上传时优先推荐 Finder 当前选中的文件，点选后再在系统窗口确认；复制旧文件后，在保存窗口空搜索框按 `⌘V` 可跳到其所在目录并保留新文件名。
- **Finder 内直接打字与目录菜单**：在 Finder 文件列表里直接打字搜索；在空白处双击或按鼠标中键打开目录菜单，快速回到上级、最近访问、收藏目录或其他已打开窗口的目录，也能在此处打开终端或复制路径。
- **组合查询语法与本地增强索引**：支持路径限定、精确短语、排除词、扩展名、修改日期与文件大小范围过滤，并可按需开启本地增量增强索引。
- **可选 AI 自然语言找文件（Beta）**：官方下载版内置 AI 搜索，支持连接 DeepSeek、OpenAI 兼容服务或本地模型（BYOK），用时间、类型和用途描述找到忘记名字的文件。

## 快速上手

1. 打开 DMG，把 **LessFinder** 拖进「应用程序」并启动。
2. 按浮卡提示开启「辅助功能」；首次使用 Finder 集成时，按 macOS 提示允许轻径控制 Finder。
3. 双击 `⌘` 试搜一个本机应用即可上手，并了解对话框与 Finder 快捷用法。
4. 可随时从菜单栏的「使用指南…」查看快捷键与语法，或重新练习启动器。

## 常用快捷键与搜索语法

### 快捷键

| 快捷键 / 操作 | 使用场景 | 说明 |
|---|---|---|
| `⌘ ⌘`（可自定义） | 任意应用 | 呼出启动器；再按一次切换到文件搜索窗口 |
| `→` 或 `⌘O` | 启动器选中结果 | 打开动作面板（打开所在文件夹、复制、准备移动、复制路径等） |
| `⌥P` | 启动器 / 文件搜索窗口 | 切换右侧内容预览 |
| `⌘↩` | 启动器 / 文件搜索窗口 | 在 Finder 中打开所在文件夹 |
| `⌘C` / `⌘X` / `⌘⇧C` | 启动器 / 文件搜索窗口 | 复制 / 准备移动（Finder `⌥⌘V`）/ 复制完整路径 |
| `⌘R` | 文件搜索窗口 | 普通搜索刷新结果；AI 搜索继续搜索 |
| `⌘G` | 打开 / 上传 / 保存对话框 | 跳转到 Finder 当前打开的文件夹 |
| `⌘V` | 保存对话框空搜索框 | 跳转到剪贴板文件所在文件夹并保留新文件名 |
| 双击空白处 / 鼠标中键 | Finder 文件列表 | 打开目录导航菜单 |

### 缩小搜索范围与组合语法

中文文件名漏记了中间的字，也能按顺序搜到。例如输入 `抽屉对比`，会先列出含“抽屉对比”的文件，再列出“抽屉化对比”。用双引号包住词组可限定连续匹配。同一个词搜过多次时，经常选中的结果会排在前面。

试试组合示例：

```text
项目/ "年度 报告" -草稿 ext:pdf;docx date:year size:>1mb
```

它会在路径含「项目」的目录下，查找最近 365 天内修改过、大于 1 MB 的 PDF 或 Word 文档，且文件名必须连续包含「年度 报告」并且不能包含「草稿」。

| 语法类型 | 示例 | 说明 |
|---|---|---|
| 类型前缀 | `doc:` `pic:` `video:` `audio:` `folder:` `file:` | 仅匹配指定类别 |
| 仅搜文件 | 前导空格（如 ` 合同`） | 跳过应用，只搜文件和文件夹 |
| 路径限定 | `项目/ 合同`、`proj/src main` | 限定路径包含指定目录片段 |
| 精确连续短语 | `"年度 报告"` | 要求文件名连续包含该词组 |
| 排除关键词 | `-草稿`、`-"旧 版本"` | 排除含指定词或短语的项目 |
| 扩展名 | `ext:pdf;docx`、`*.pdf`、`-ext:bak` | 按扩展名筛选或排除 |
| 修改日期 | `date:today`、`date:week`、`date:month`、`date:year`、`date:2026-01..2026-06` | 按相对时间或日期范围筛选 |
| 文件大小 | `size:>1mb`、`size:1mb..10mb`、`size:<500kb` | 按文件大小或区间筛选 |
| 内置命令 | `term`、`mkdir`、`touch`、`..`、`opt`、`rebuild` | 键盘直接处理目录与常用命令 |
| 网页搜索 | `g 词`、`b 词`、`bing 词`、`wiki 词`、`so 词` | 用指定搜索引擎在浏览器打开 |

### 增强索引与排除规则

默认文件搜索由 Spotlight 提供，支持文件名和全拼，无需完全磁盘访问权限。在设置的「增强索引」中开启本地索引后，支持拼音首字母、模糊匹配与漏字顺序匹配；漏搜时可点击「检查文件索引…」，选择文件或文件夹查看原因。

增强索引首次开启时会扫描所选目录，默认跳过以下位置：
- 以点（`.`）开头的隐藏子目录
- 名为 `build`、`target`、`dist`、`site-packages` 的子目录（不区分大小写）
- `~/Library/Caches`、`~/Library/pnpm/store` 和 `~/go/pkg/mod`

要索引上述目录中的文件，请在增强索引中单独添加该目录。手动设置的排除目录名称和「不索引」规则仍然生效。日常新增、修改和删除文件后，搜索结果会先更新，后台分批保存变化，积累到一定数量后再合并到主索引。启用内容匹配时，文字摘录也按这个方式保存在本机。

**Rust 文件名索引实测**　Apple M5、32 GB 内存、macOS 27.3，Xcode Contents 和一个空测试目录共 166,253 个条目。重建含写盘 3 次，中位数 0.37 秒。5 个关键词预热后各查 20 次，读取前 50 条，查询中位数 2.1 毫秒，P95 为 3.5 毫秒。新建、改名和删除各 10 次，从操作到搜索结果反映变化的中位数 0.30 秒，包含 FSEvents 等待。未清空系统缓存，未调用 Spotlight 或 AI，不含界面绘制。[复测脚本](scripts/benchmark-index.swift)

## AI 搜索（Beta）与隐私说明

官方下载版提供 **AI 搜索（Beta）**。例如，输入 `AI: 上周下载的采购合同 PDF` 并按回车，即可按记得的时间、文件类型和用途来找文件。

在设置的「AI 搜索」中选择 **DeepSeek**、**OpenAI 兼容服务** 或 **本地模型**，填写服务地址、API Key 和模型。可以先测试连接，再保存并使用。云端测试和搜索可能由所选服务商计收费用。

- **普通搜索留在本机**：应用搜索、文件搜索、增强索引和使用历史全部在 Mac 本机完成。
- **网页搜索建议**：默认关闭；开启后，输入的关键词会在提交前发送给所选建议服务。
- **AI 搜索发送范围**：向所选服务发送搜索描述、日期与时区、搜索条件，以及候选文件名、相对目录、日期、大小等信息，**不发送文件原件或缩略图**。
- **「匹配文件内容」（默认关闭）**：开启后，AI 搜索会向所选服务发送相关文档和图片的短文字摘录，其中可能包含敏感信息。启用增强索引时，轻径会在后台提取文字并将摘录保存在本机；关闭增强索引会清除摘录（仍可按需提取指定目录或搜索结果中的文件）；关闭「匹配文件内容」会停止提取并清除本地摘录；关闭 AI 搜索会暂停提取，保留已存摘录和服务配置。

## macOS 权限说明

| 权限 | 用途 | 何时需要 |
|---|---|---|
| 辅助功能（必需） | 识别对话框和 Finder 界面、全局热键、模拟「前往文件夹」 | 首次启动时在使用指南中开启 |
| 自动化 → Finder | 读取和切换 Finder 窗口文件夹、读取或选中文件 | 首次读取 Finder 时系统询问 |
| 自动化 → System Events | 执行内置 `shutdown`、`reboot` 命令 | 首次执行这两个命令时 |
| 完全磁盘访问（可选） | 仅用于本地增强索引 | 开启增强索引时引导 |

不需要「输入监控」和「屏幕录制」权限。

## 官方下载版 vs 开源源码构建

| 对比项 | 官方下载版（GitHub Releases） | 公开源码自行构建 |
|---|---|---|
| Rust 检索引擎、增强索引、拼音/缩写与组合语法 | 包含 | 包含（MIT 开源） |
| SwiftUI / AppKit 启动器、文件窗口、对话框与 Finder 集成 | 包含 | 包含（MIT 开源） |
| AI 服务接入层、工具定义、参考词库与展示界面 | 包含 | 包含（MIT 开源） |
| 官方私有 AI 搜索会话编排与提示词 | 内置（Beta） | 不包含（可按下方接口自行接入） |
| Apple Developer ID 签名与公证 | 已签名公证 | 使用本地证书或自有 Developer ID |

## 从源码构建

当前源码的部署目标是 Apple 芯片、macOS 15.0 及以上。已发布的 **0.1.9** 安装包仍需 macOS 26。旧系统上的 Finder、打开与保存对话框和辅助功能授权还需实机验证。

构建需要支持 Icon Composer 的 Xcode 26 或更高版本和 Rust stable。添加 `aarch64-apple-darwin` 目标：

```sh
rustup target add aarch64-apple-darwin
```

若没有 Developer ID Application 或现有的本地签名证书，先运行一次：

```sh
./scripts/create-signing-certificate.sh
```

有多个 Developer ID 时，用 `SIGNING_IDENTITY` 指定完整证书名称。

退出正在运行的轻径，在仓库根目录运行：

```sh
./scripts/build-app.sh
```

按输出的命令启动。脚本在原位置更新 `/Applications` 或 `~/Applications` 中的 LessFinder，首次安装到 `~/Applications`。只想构建或保留已安装的官方版时，运行 `./scripts/build-app.sh --build-only`。

## 开源边界与自定义 AI 会话接入

检索引擎、AI 服务接入、工具定义、参考词库、目录映射和界面采用 [MIT 许可证](LICENSE) 开源。官方安装包内置私有会话编排和提示词。

从公开源码构建时默认使用普通搜索。要接入自己的 AI 搜索，在 `app/Sources/LightpathAI/Orchestration/AISearchSession.swift` 中提供实现 [`AIConversation`](app/Sources/LightpathAI/AIConversation.swift) 的 `AISearchSession`，与自有提示词一起编译。该目录默认由 Git 忽略。可复用 `AILocalFileSearch` 检索本机文件、用 `AIQueryClient` 发送模型请求。接入代码须遵守内容匹配设置和文件信息披露范围。源码接口会随版本变化。

会话通过 `run` 提供本轮进度与结果变化，通过 `statusActionKind` 指定下一步操作。状态栏按钮和 `⌘R` 共用该操作。界面由 `AISearchFeatureSession` 适配，状态文案按相同的键维护在 `app/Sources/LightpathAI/Resources/<语言>.lproj/AISearchStatus.strings`。

## 常见问题

- **适合从 Windows Listary 转到 Mac 的用户吗？** 适合。双击热键呼出启动器、打开/保存对话框按 `⌘G` 直达当前文件夹、Finder 直接打字定位以及空白处双击目录菜单等核心习惯均已原生适配 macOS。
- **和 macOS 自带的 Spotlight 有什么区别？** 轻径可复用 Spotlight 查找文件，并在其之外补齐了打开/保存对话框目录跳转、Finder 内直接打字与目录菜单、拼音首字母和跳字缩写、可多选筛选并实时预览拖拽的文件搜索窗口，以及可选 BYOK AI 搜索。
- **支持 Intel Mac 或旧版 macOS 吗？** 当前仅支持 macOS 26 及以上的 Apple 芯片 Mac（`arm64`）。
