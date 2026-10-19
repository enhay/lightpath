import AppKit
import SwiftUI

enum AppTheme: String, CaseIterable {
    case light, dark, system

    var appearance: NSAppearance? {
        switch self {
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        case .system: nil
        }
    }
}

// Values are from docs/design-rules.md. Views only refer to these semantic tokens.
enum ThemeToken {
    case primaryAccent, foregroundPrimary, foregroundSecondary, foregroundCue
    case iconSecondary, logoLightning, border, solidBackground, standaloneBackground, clear
    case divider, foregroundLabel, foregroundHotkey, backgroundLabel, highlightBackground
    case highlightForegroundPrimary, highlightForegroundSecondary, hoverBackground
    case previewBackground, previewPrimary, previewSecondary, previewDivider
    case standaloneForeground, standaloneBorder, standaloneWindowBorder, standaloneFilterSelected
    case standaloneSearchBackground, standaloneSearchSecondaryBorder, standaloneGridBackground
    case standaloneHeaderForeground, standaloneGridSecondary, standaloneHighlight, standaloneHighlightBorder

    var nsColor: NSColor {
        NSColor(name: nil) { appearance in
            let dark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            switch self {
            case .primaryAccent: return Self.rgb(dark ? 0x389CFF : 0x2090FF)
            case .foregroundPrimary: return Self.rgb(dark ? 0xFFFFFF : 0x000000, alpha: dark ? 1 : 0.9)
            case .foregroundSecondary: return Self.rgb(dark ? 0xFFFFFF : 0x000000, alpha: dark ? 0.6 : 136.0 / 255)
            case .foregroundCue: return Self.rgb(dark ? 0xFFFFFF : 0x000000, alpha: (dark ? 0.4 : 80.0 / 255) * 0.8)
            case .iconSecondary: return Self.rgb(dark ? 0xEEEEEE : 0xCCCCCC, alpha: dark ? 0.9 : 1)
            case .logoLightning: return Self.rgb(0xF2B183)
            case .border: return Self.rgb(0x757575, alpha: 0.2)
            case .solidBackground: return Self.rgb(dark ? 0x161C24 : 0xF5F8FC)
            case .standaloneBackground: return Self.rgb(dark ? 0x202020 : 0xEAF0F8)
            case .standaloneForeground: return Self.rgb(dark ? 0xFFFFFF : 0, alpha: 230.0 / 255)
            case .standaloneBorder: return Self.rgb(dark ? 0xFFFFFF : 0, alpha: 13.0 / 255)
            case .standaloneWindowBorder: return Self.rgb(0x757575, alpha: (dark ? 51.0 : 100.0) / 255)
            case .standaloneFilterSelected: return Self.rgb(dark ? 0xFFFFFF : 0, alpha: 10.0 / 255)
            case .standaloneSearchBackground: return Self.rgb(dark ? 0x181818 : 0xFFFFFF, alpha: 153.0 / 255)
            case .standaloneSearchSecondaryBorder: return Self.rgb(0x9D9EA1)
            case .standaloneGridBackground: return Self.rgb(dark ? 0x181818 : 0xFFFFFF, alpha: 128.0 / 255)
            case .standaloneHeaderForeground: return Self.rgb(dark ? 0xFFFFFF : 0, alpha: (dark ? 153.0 : 170.0) / 255)
            case .standaloneGridSecondary: return Self.rgb(dark ? 0xFFFFFF : 0, alpha: 178.0 / 255)
            case .standaloneHighlight: return Self.rgb(dark ? 0x389CFF : 0x34ACFF, alpha: (dark ? 51.0 : 38.0) / 255)
            case .standaloneHighlightBorder: return Self.rgb(dark ? 0x389CFF : 0x24ACFF, alpha: (dark ? 51.0 : 68.0) / 255)
            case .divider: return Self.rgb(dark ? 0xFFFFFF : 0, alpha: 26.0 / 255)
            case .foregroundLabel: return Self.rgb(dark ? 0xEEEEEE : 0x444444)
            case .foregroundHotkey: return Self.rgb(dark ? 0xFFFFFF : 0, alpha: dark ? 0.4 : 80.0 / 255)
            case .backgroundLabel: return Self.rgb(dark ? 0xFFFFFF : 0, alpha: dark ? 0.4 : 1)
            case .hoverBackground: return Self.rgb(0x6D86A4, alpha: 18.0 / 255)
            case .highlightBackground: return Self.rgb(0x6D86A4, alpha: 38.0 / 255)
            case .highlightForegroundPrimary: return Self.rgb(dark ? 0xFFFFFF : 0)
            case .highlightForegroundSecondary: return Self.rgb(dark ? 0xFFFFFF : 0, alpha: 0.6)
            case .previewBackground: return Self.rgb(0, alpha: 204.0 / 255)
            case .previewPrimary: return Self.rgb(0xFFFFFF)
            case .previewSecondary: return Self.rgb(0xFFFFFF, alpha: 112.0 / 255)
            case .previewDivider: return Self.rgb(0xFFFFFF, alpha: 51.0 / 255)
            case .clear: return Self.rgb(0, alpha: 0)
            }
        }
    }

    var color: Color { Color(nsColor: nsColor) }

    private static func rgb(_ value: UInt32, alpha: CGFloat = 1) -> NSColor {
        NSColor(srgbRed: CGFloat((value >> 16) & 255) / 255,
                green: CGFloat((value >> 8) & 255) / 255,
                blue: CGFloat(value & 255) / 255, alpha: alpha)
    }
}

// Selected verbatim from .scratchpad/loc_zh.tsv; platform-only copy follows separately.
enum L10n {
    static let launcher = "启动器" // CommonLauncher
    static let launcherCue = "搜索应用和文件" // LauncherCueBanner
    static let openLauncher = "打开启动器" // TutorialLauncherButton
    static let fileSearch = "文件搜索" // StandaloneWindowTitle
    static let openFileSearch = "打开文件搜索窗口" // TutorialFileSearchButton
    static let exit = "退出" // TrayExit
    static let noResults = "无搜索结果" // LauncherNoResults
    static let webSearchCue = "搜索网页" // LauncherWebSearchCueBanner
    static let showFileSearchTooltip = "展示更多文件搜索结果" // LauncherShowFileSearchWindowTooltip

    static let action = "动作" // LauncherAction
    static let actionCue = "搜索动作" // LauncherActionCueBanner
    static let name = "名称" // StandaloneNameHeader
    static let path = "路径" // StandalonePathHeader
    static let modified = "修改时间" // StandaloneDateModifiedHeader
    static let created = "创建时间"
    static let fileSize = "大小"
    static let prepareMove = "准备移动（Finder ⌥⌘V）"
    static let movePrepared = "已准备移动，到 Finder 按 ⌥⌘V"

    static let openConfiguration = "打开配置文件"
    static let permissions = "Listary 权限"
    static let accessibility = "辅助功能"
    static let granted = "已授权"
    static let notGranted = "未授权"
    static let grant = "去授权"
    static let permissionExplanation = "允许 Listary 读取当前窗口并响应双击 ⌘。授权后会自动启用，无需重启。"
    static let inputMonitoring = "输入监控"
    static let inputMonitoringPending = "是否需要此权限，待平台验证确认"
    static let platformDiagnostics = "平台验证"
}
