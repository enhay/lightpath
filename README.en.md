# LessFinder (轻径)

[简体中文](README.md) · [English](README.en.md)

**LessFinder** (Chinese name: **轻径**, repository: `enhay/lightpath`) is a native file search tool and app launcher for macOS, built with a **Rust search engine** and a **SwiftUI / AppKit** frontend. Double-press `⌘` to find files and launch apps by abbreviations, initials, or Chinese pinyin; press `⌘G` in Open/Save dialogs to jump straight to your current Finder folder; type right in Finder or double-click empty space for a folder menu; or describe a forgotten file to optional BYOK AI Search.

If you are looking for a **Listary-style workflow on macOS**—double-tap launcher, instant folder jump inside Open/Save dialogs, type-to-search in the file manager, and quick folder menus—LessFinder brings those habits natively to Mac.

[Website (EN)](https://qingjing.zhaoyoung.me/en) · [中文官网](https://qingjing.zhaoyoung.me/) · [Download for Mac (DMG)](https://github.com/enhay/lightpath/releases/download/v0.1.9/LessFinder-0.1.9-arm64.dmg) · [ZIP Download](https://github.com/enhay/lightpath/releases/download/v0.1.9/LessFinder-0.1.9-arm64.zip) · [SHA-256](https://github.com/enhay/lightpath/releases/download/v0.1.9/SHA256SUMS.txt) · Mainland China mirror ([DMG](https://assets.yunyazu.com/public/lessfinder/v0.1.9/LessFinder-0.1.9-arm64.dmg) / [ZIP](https://assets.yunyazu.com/public/lessfinder/v0.1.9/LessFinder-0.1.9-arm64.zip) / [SHA-256](https://assets.yunyazu.com/public/lessfinder/v0.1.9/SHA256SUMS.txt)) · [All Releases](https://github.com/enhay/lightpath/releases) · [Report an Issue](https://github.com/enhay/lightpath/issues)

> Requires **macOS 26 or later** on **Apple silicon Macs (`arm64`)**. Ships in English, Simplified Chinese, and Traditional Chinese. Official downloads are signed with a Developer ID and notarized by Apple.

---

## Key Features

- **Fast Launcher with Abbreviations & Pinyin**: Double-press `⌘` from any app. Launch apps using abbreviations (`vsc` for Visual Studio Code), initials (`am` for Activity Monitor), fuzzy matches, or full/initial Chinese pinyin (`wx`, `jisuanqi`). Leave the search bar empty to pick from recent apps, files, and folders—prioritizing items recently used in the active app.
- **Dedicated File Search Window**: Press the launcher shortcut again to open the full File Search window. Multi-select file types (`⌘`-click), combine with modified-date filters, sort by column headers, preview contents with `⌥P`, and drag selected files straight into Mail or chat apps.
- **Open / Save Dialog Integration**: Press `⌘G` in any Open, Upload, or Save dialog to jump to the active Finder folder (or switch back from Finder to jump automatically by default). Open/Upload panels surface the file currently selected in Finder for quick confirmation; in Save dialogs, paste a copied file into the empty search box with `⌘V` to land in its folder while keeping your new filename.
- **Finder Integration**: Type directly in a Finder file list to search and locate files. Double-click empty space or middle-click to open the folder navigation menu—jump to the parent folder, recently visited folders, favorites, folders open in other windows, or open Terminal / copy the path here.
- **Combined Query Syntax & Local Enhanced Index**: Narrow results by folder path, exact quoted phrases, exclusions, file extensions, modified date ranges, and file size ranges, with an optional local incremental index.
- **Optional AI File Search (Beta)**: Official downloads bundle AI Search, letting you describe what you remember (time, type, purpose) using your own DeepSeek, OpenAI-compatible API, or local model (BYOK).

## Getting Started

1. Open the DMG, drag **LessFinder** into `Applications`, and launch it.
2. Follow the floating onboarding card to enable **Accessibility**; when you first use Finder integration, allow LessFinder to control Finder.
3. Double-press `⌘` and try searching for an app to complete the quick walkthrough.
4. Open **Getting Started…** from the menu bar anytime to review shortcuts and query syntax or replay the launcher practice.

## Shortcuts & Query Syntax

### Core Shortcuts

| Shortcut / Action | Context | Behavior |
|---|---|---|
| `⌘ ⌘` (customizable) | Any app | Open the launcher; press again to open the File Search window |
| `→` or `⌘O` | Selected launcher item | Open the Actions panel (Show in Finder, Copy, Prepare to Move, Copy Path, etc.) |
| `⌥P` | Launcher / File Search | Toggle content preview |
| `⌘↩` | Launcher / File Search | Show in Finder |
| `⌘C` / `⌘X` / `⌘⇧C` | Launcher / File Search | Copy / Prepare to Move (Finder `⌥⌘V`) / Copy Path |
| `⌘R` | File Search window | Refresh regular search; continue searching in AI Search |
| `⌘G` | Open / Upload / Save dialog | Jump to the current Finder folder |
| `⌘V` | Empty Save dialog search box | Jump to the copied file's folder while keeping the new filename |
| Double-click empty space / middle-click | Finder file list | Open the folder navigation menu |

### Actions and snippets in the next version

These features are available in the source tree. The current 0.1.9 download still requires macOS 26. Install the first release that includes in-app updates manually.

- **Open With** — Select a file and press `→`, or right-click in File Search. To save an action for images, open Settings → File Actions, choose Files only, enter `jpg;png`, and enable Open selected items with this app. Every selected item must match.
- **Shelf** — Press `⌘B` to collect items across searches. Click the shelf in the launcher or at the bottom of File Search to copy the files, copy their paths, or open them together. Press `⌘B` again to remove items. If you already use that shortcut, your binding takes priority. You can still add or remove items from the file actions menu. The shelf clears on quit and leaves original files in place.
- **Custom programs** — Put `{action_paths}` in its own argument to pass one argument per selected item. For single selections, use `{action_path}`, `{action_dir}`, `{action_name}`, `{action_stem}` or `{action_ext}`. LessFinder passes an argument array to the program. Avoid interpolating paths into shell code such as `sh -c`.
- **Snippets** — In Settings → Snippets, add the keyword `hi` and the text `Hi {input:Name}! Today is {date:yyyy-MM-dd}.` Type `;hi` in the launcher, press Return, fill in the name, then press Return to copy. Use `⌘↩` to copy and insert in the original text field. If the app cannot verify the same window and writable field, it only copies. Multiline text, `{time}` and `{clipboard}` are supported. Only using a snippet with that last token reads clipboard text for expansion. Snippets work inside the launcher and are stored locally in plain text. Keep passwords out.

With content matching enabled, AI Search can recognize Chinese phrases split by spaces or line breaks. Review the matching local excerpt in the result details. AI Search remains in Beta.

### Narrowing Results with Query Syntax

Exact consecutive matches rank first, while non-contiguous Chinese character sequences are still found in order. Wrap phrases in double quotes for strict consecutive matching. Repeated picks for the same query automatically move to the top.

Example combined query:

```text
projects/ "annual report" -draft ext:pdf;docx date:year size:>1mb
```

This finds PDF or Word files larger than 1 MB modified within the past 365 days under paths containing `projects`, whose names contain the exact phrase `annual report` and exclude `draft`.

| Syntax | Examples | Description |
|---|---|---|
| Type prefixes | `doc:` `pic:` `video:` `audio:` `folder:` `file:` | Restrict results to a category |
| Files only | Leading space (e.g., ` contract`) | Skip apps and search files/folders only |
| Path scope | `projects/ contract`, `proj/src main` | Require path segments |
| Exact phrase | `"annual report"` | Require contiguous phrase match in filename |
| Exclusions | `-draft`, `-"old version"` | Exclude matching words or phrases |
| Extensions | `ext:pdf;docx`, `*.pdf`, `-ext:bak` | Include or exclude file extensions |
| Date modified | `date:today`, `date:week`, `date:month`, `date:year`, `date:2026-01..2026-06` | Relative dates or calendar ranges |
| File size | `size:>1mb`, `size:1mb..10mb`, `size:<500kb` | Size comparisons or ranges |
| Built-in commands | `term`, `mkdir`, `touch`, `..`, `opt`, `rebuild` | Directory and system actions from the launcher |
| Web search | `g query`, `bing query`, `wiki query`, `so query`, `b query` | Open a web search in your browser |

### Enhanced Index & Default Exclusions

By default, file results come from macOS Spotlight—requiring no Full Disk Access—and match continuous text (and full pinyin). Enable **Enhanced Index** in Settings for abbreviations, initials, and fuzzy matching on files. If a file seems missing, click **Check File Index…** in Enhanced Index settings to inspect why.

When enabled, Enhanced Index scans your chosen folders and automatically skips:
- Hidden subdirectories starting with `.`
- Subdirectories named `build`, `target`, `dist`, or `site-packages` (case-insensitive)
- `~/Library/Caches`, `~/Library/pnpm/store`, and `~/go/pkg/mod`

To index files inside any of those directories, add that directory explicitly in Enhanced Index settings. Custom excluded folder names and ignore rules continue to apply. Everyday file additions, edits, and deletions update results immediately while persisting incremental deltas in the background before compacting into the main index. Local text excerpts (when content matching is enabled) follow the same local storage lifecycle.

[Run the local benchmark](scripts/benchmark-index.swift) to measure Rust index size, rebuild time, query latency, and how quickly file changes appear in results.

## AI Search (Beta) & Privacy

Official downloads include **AI Search (Beta)**. Type `AI: the quote I edited last month, probably a PDF` and press Return to find files by timeframe, type, and purpose.

In **Settings → AI Search**, configure **DeepSeek**, an **OpenAI-compatible service**, or a **local model** with your endpoint, API key, and model name, then test the connection before saving. Cloud requests may incur charges from your chosen provider.

- **Local by default**: Regular app search, file search, Enhanced Index, and usage history stay entirely on your Mac.
- **Web search suggestions**: Off by default. If enabled, text entered in web search mode is sent to your chosen suggestion service.
- **What AI Search sends**: Your query description, current date and time zone, search criteria, and candidate metadata (file names, relative folders, dates, and sizes). **Original files and thumbnails are never sent.**
- **“Match file contents” (off by default)**: Only if turned on does AI Search send short text excerpts from relevant documents and images (which may contain sensitive information) to your chosen AI service. With Enhanced Index enabled, excerpts are extracted and cached locally. Turning off Enhanced Index or “Match file contents” clears local excerpts; turning off AI Search pauses extraction while preserving stored excerpts and provider settings.

## macOS Permissions

| Permission | Used for | When requested |
|---|---|---|
| Accessibility (required) | Detecting dialogs and Finder UI, global hotkey, simulating Go to Folder | On first launch via Getting Started |
| Automation → Finder | Reading and switching Finder folders, reading or revealing files | First time LessFinder interacts with Finder |
| Automation → System Events | Running built-in `shutdown` and `reboot` commands | First time either command is invoked |
| Full Disk Access (optional) | Local Enhanced Index only | Only if you enable Enhanced Index |

**Input Monitoring** and **Screen Recording** are never required.

## Official Download vs. Open-Source Build

| Capability | Official Download (GitHub Releases) | Build from Public Source |
|---|---|---|
| Rust search core, Enhanced Index, pinyin/abbreviations & query syntax | Included | Included (MIT) |
| SwiftUI / AppKit launcher, File Search window, Dialog & Finder integration | Included | Included (MIT) |
| AI client layer, tool definitions, reference data & UI | Included | Included (MIT) |
| Official proprietary AI Search session orchestration & prompts | Bundled (Beta) | Not included (pluggable via `AIConversation`) |
| Apple Developer ID signing & notarization | Signed & notarized | Local cert or your own Developer ID |

The next official build uses Sparkle. Choose Check for Updates from the menu bar or enable automatic checks, which are off by default. Installation requires confirmation. Simplified Chinese uses the Alibaba Cloud mirror. Other languages use GitHub. Builds from public source stay outside the official update channel.

## Building from Source

The current source targets macOS 15.0 or later on Apple silicon. The published **0.1.9** downloads still require macOS 26. Finder, Open/Save dialogs, and Accessibility permissions still need testing on older systems.

Use Xcode 26 or later for Icon Composer support and Rust stable. Add the `aarch64-apple-darwin` target:

```sh
rustup target add aarch64-apple-darwin
```

If you do not have a Developer ID Application certificate or an existing local signing certificate, run once:

```sh
./scripts/create-signing-certificate.sh
```

If multiple Developer ID certificates exist in your Keychain, set `SIGNING_IDENTITY` to the full certificate name.

Quit any running LessFinder instance, then run from the repository root:

```sh
./scripts/build-app.sh
```

Launch the app with the command printed at the end. The script updates LessFinder in place in `/Applications` or `~/Applications` (installing to `~/Applications` on first run). To build without replacing an existing installation, run `./scripts/build-app.sh --build-only`.

## Open-Source Scope & Custom AI Orchestration

The search engine, AI client integration, tool definitions, reference dictionaries, folder mappings, and UI are open source under the [MIT License](LICENSE). Official release packages bundle proprietary session orchestration and prompts.

Builds from the public source default to regular search. To plug in your own AI Search workflow, implement [`AIConversation`](app/Sources/LightpathAI/AIConversation.swift) as `AISearchSession` in `app/Sources/LightpathAI/Orchestration/AISearchSession.swift` (ignored by Git by default) alongside your own prompts. You can reuse `AILocalFileSearch` for local retrieval and `AIQueryClient` for model calls. Any custom integration must honor the content-matching setting and file-metadata disclosure boundaries. Internal source interfaces may change across versions.

Sessions report turn progress and result updates through `run` and advertise the next step through `statusActionKind` (shared by the status bar button and `⌘R`). The UI adapts via `AISearchFeatureSession`, with localized status copy keyed in `app/Sources/LightpathAI/Resources/<lang>.lproj/AISearchStatus.strings`.

## FAQ

- **Is LessFinder a Listary alternative for Mac?** Yes, for users who rely on a Listary-style keyboard workflow on Windows—double-tap launcher, `⌘G` folder jump in Open/Save dialogs, type-to-search in Finder, and quick folder menus on empty-space double-click.
- **How does it compare to macOS Spotlight?** LessFinder can leverage Spotlight for default file lookup while adding Open/Save dialog folder jumping, Finder integration, abbreviations and pinyin initials, a filterable/draggable File Search window, and optional BYOK AI Search.
- **Are Intel Macs or older macOS versions supported?** The 0.1.9 download requires macOS 26 or later. The source for the next release targets macOS 15 or later. Both are for Apple silicon Macs (`arm64`).
