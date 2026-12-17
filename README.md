# 轻径 LessFinder

轻径是 Mac 上的文件搜索和应用启动工具。双击 ⌘，用名称或拼音找到文件和应用。上传附件或保存文稿时，也能直接跳到 Finder 里已经打开的文件夹。

[官网](https://qingjing.zhaoyoung.me/) · [下载 Mac 版（DMG）](https://github.com/enhay/lightpath/releases/download/v0.1.4/LessFinder-0.1.4-arm64.dmg) · [所有版本与 ZIP 下载](https://github.com/enhay/lightpath/releases)

适用于 macOS 26 及以上的 Apple 芯片 Mac，支持简体中文、繁体中文和英文。下载版已通过 Apple 公证。

## 从第一次搜索开始

打开 DMG，把 LessFinder 拖进“应用程序”并启动。开启“辅助功能”后，可跟随浮窗搜索练习文件夹、在 Finder 中返回上级，再按 ⌘G 将保存窗口切换到同一目录。随时可以关闭浮窗，也可以从菜单栏的“使用指南…”重新练习。启动器留空时，可以直接选取最近使用的应用、文件和文件夹。

## 找文件、选附件、存文稿

- **只记得部分文件名**　输入几个字或拼音首字母。结果太多时，可以在文件搜索窗口按类型和修改时间筛选，用 ⌥P 预览内容，再把选中的文件拖到需要的地方。
- **上传刚刚找到的附件**　在打开或上传窗口按 ⌘G，跳到 Finder 当前所在的文件夹。也可以在窗口底部搜索文件，或从最近访问的位置中选择。
- **在常用目录之间切换**　在 Finder 文件列表的空白处双击，打开目录菜单，回到最近访问的文件夹，或跳到收藏目录。首次使用 Finder 集成时，按 macOS 提示允许轻径控制 Finder。

## 用一句话找文件

下载版提供 AI 搜索（Beta）。例如，输入 `AI: 上周下载的采购合同 PDF` 并按回车，就能用记得的时间、文件类型和用途来找文件。

在设置的“AI 搜索”中配置自己的服务、模型和 API Key。服务商可能收取费用。提交 AI 搜索后，所选服务会收到搜索描述、候选文件名、相对目录、日期、大小等信息，也可能收到文档和图片的短文字摘录。摘录可能包含敏感信息。缩略图不会发送。

开启增强索引并首次使用 AI 搜索后，轻径会在后台提取文字并将摘录保存在本机。关闭增强索引会清除这些摘录。明确指定目录时，AI 搜索还可以按需提取其中的文件。

普通应用和文件搜索在本机完成。启用网页搜索建议后，输入的关键词会在提交前发送给所选建议服务。

## 从源码构建

安装 Xcode 和 Rust stable，并添加 `aarch64-apple-darwin` 目标。若没有 Developer ID Application 或现有的本地签名证书，先运行一次 `./scripts/create-signing-certificate.sh`。有多个 Developer ID 时，用 `SIGNING_IDENTITY` 指定完整证书名称。

退出正在运行的轻径，在仓库根目录运行 `./scripts/build-app.sh`，然后通过 `open "$HOME/Applications/LessFinder.app"` 启动。仅构建可使用 `./scripts/build-app.sh --build-only`。

## 开源与反馈

轻径的核心功能采用 [MIT 许可证](LICENSE) 开源，AI 搜索由官方安装包提供。[反馈问题](https://github.com/enhay/lightpath/issues)
