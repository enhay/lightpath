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
public enum ThemeToken {
    case primaryAccent, foregroundPrimary, foregroundSecondary, foregroundCue
    case iconSecondary, logoLightning, border, solidBackground, standaloneBackground, clear
    case divider, foregroundLabel, foregroundHotkey, backgroundLabel, highlightBackground
    case highlightForegroundPrimary, highlightForegroundSecondary, hoverBackground
    case previewBackground, previewPrimary, previewSecondary, previewDivider
    case standaloneForeground, standaloneBorder, standaloneWindowBorder, standaloneFilterSelected
    case standaloneSearchBackground, standaloneSearchSecondaryBorder, standaloneGridBackground
    case standaloneHeaderForeground, standaloneGridSecondary, standaloneHighlight, standaloneHighlightBorder

    public var nsColor: NSColor {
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

    public var color: Color { Color(nsColor: nsColor) }

    private static func rgb(_ value: UInt32, alpha: CGFloat = 1) -> NSColor {
        NSColor(srgbRed: CGFloat((value >> 16) & 255) / 255,
                green: CGFloat((value >> 8) & 255) / 255,
                blue: CGFloat(value & 255) / 255, alpha: alpha)
    }
}

extension L10n {
    static let launcher = L10n.text("启动器") // CommonLauncher
    static let launcherCue = L10n.text("搜索应用和文件") // LauncherCueBanner
    static let openLauncher = L10n.text("打开启动器") // TutorialLauncherButton
    static let fileSearch = L10n.text("文件搜索") // StandaloneWindowTitle
    static let openFileSearch = L10n.text("打开文件搜索窗口") // TutorialFileSearchButton
    static let exit = L10n.text("退出") // TrayExit
    static let noResults = L10n.text("无搜索结果") // LauncherNoResults
    static let webSearchCue = L10n.text("搜索网页") // LauncherWebSearchCueBanner
    static let showFileSearchTooltip = L10n.text("展示更多文件搜索结果") // LauncherShowFileSearchWindowTooltip

    static let action = L10n.text("动作") // LauncherAction
    static let actionCue = L10n.text("搜索动作") // LauncherActionCueBanner
    static let name = L10n.text("名称") // StandaloneNameHeader
    static let path = L10n.text("路径") // StandalonePathHeader
    static let modified = L10n.text("修改时间") // StandaloneDateModifiedHeader
    static let created = L10n.text("创建时间")
    static let fileSize = L10n.text("大小")
    static let prepareMove = L10n.text("准备移动（Finder ⌥⌘V）")
    static let movePrepared = L10n.text("已准备移动，到 Finder 按 ⌥⌘V")

    static let openSettings = L10n.text("设置…")
    static let permissions = L10n.text("轻径权限")
    static let accessibility = L10n.text("辅助功能")
    static let granted = L10n.text("已授权")
    static let notGranted = L10n.text("未授权")
    static let grant = L10n.text("去授权")
    static let permissionExplanation = L10n.text("允许轻径 读取当前窗口并响应双击 ⌘。授权后会自动启用，无需重启。")
    static let inputMonitoring = L10n.text("输入监控")
    static let inputMonitoringExplanation = L10n.text("快捷键使用辅助功能权限，无需另行开启输入监控。")
}
