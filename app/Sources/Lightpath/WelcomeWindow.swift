import AppKit
import Combine
import SwiftUI

@MainActor
final class WelcomeWindow {
    private var window: NSWindow?
    private var appearanceObserver: AnyCancellable?

    var isVisible: Bool { window?.isVisible == true }

    func show(configuration: ConfigurationStore, permissions: PermissionState,
              openLauncher: @escaping () -> Void, openFileSearch: @escaping () -> Void,
              openFeatureSettings: @escaping () -> Void) {
        if window == nil {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 680, height: 520),
                                  styleMask: [.titled, .closable, .miniaturizable, .resizable],
                                  backing: .buffered, defer: false)
            window.title = L10n.text("使用指南")
            window.minSize = NSSize(width: 600, height: 460)
            window.isReleasedWhenClosed = false
            window.backgroundColor = ThemeToken.standaloneBackground.nsColor
            window.contentView = NSHostingView(rootView: WelcomeContent(
                configuration: configuration, permissions: permissions,
                openLauncher: { [weak window] in window?.orderOut(nil); openLauncher() },
                openFileSearch: { [weak window] in window?.orderOut(nil); openFileSearch() },
                openFeatureSettings: { [weak window] in window?.orderOut(nil); openFeatureSettings() },
                close: { [weak window] in window?.close() }))
            window.center()
            self.window = window
            appearanceObserver = configuration.$value.sink { [weak window] value in
                window?.appearance = (AppTheme(rawValue: value.general.theme) ?? .light).appearance
            }
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}

private struct WelcomeContent: View {
    @ObservedObject var configuration: ConfigurationStore
    @ObservedObject var permissions: PermissionState
    let openLauncher: () -> Void
    let openFileSearch: () -> Void
    let openFeatureSettings: () -> Void
    let close: () -> Void

    private var launcherReady: Bool { permissions.accessibility && permissions.eventTapRunning }
    @State private var step = 0
    private var stepCount: Int { SearchFeatures.current == nil ? 4 : 5 }
    private var hotkey: String { ShortcutBinding.displayName(configuration.value.hotkeys.launcher) }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                Text(L10n.text("第 %1$@ 步，共 %2$@ 步", String(step + 1), String(stepCount)))
                    .font(.callout).foregroundStyle(.secondary)
                ProgressView(value: Double(step + 1), total: Double(stepCount))
                    .accessibilityLabel(L10n.text("使用指南"))
            }.padding(.horizontal, 28).padding(.top, 20)
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(L10n.text("欢迎使用轻径")).font(.largeTitle.weight(.semibold))
                        Text(L10n.text("快速找到，轻松直达。"))
                            .font(.title3).foregroundStyle(.secondary)
                    }

                    if step == 0 {
                        GroupBox {
                            VStack(alignment: .leading, spacing: 10) {
                                Text(L10n.text("开启后，即可使用全局快捷键和窗口跳转。"))
                                HStack {
                                    Label(launcherReady ? L10n.text("已就绪") : L10n.text("需要授权"),
                                          systemImage: launcherReady ? "checkmark.circle.fill" : "lock")
                                    Spacer()
                                    Button(L10n.text("打开辅助功能设置…")) { PermissionWindow.requestAccessibility() }
                                        .disabled(launcherReady)
                                }
                                if permissions.accessibility && !permissions.eventTapRunning {
                                    Text(L10n.text("快捷键暂不可用，请在系统设置中重新开启 LessFinder 的辅助功能权限。"))
                                        .font(.callout).foregroundStyle(.secondary)
                                }
                                if !permissions.accessibility {
                                    Text(L10n.text("在系统设置中开启 LessFinder。若未列出，点击 +，从应用程序中添加。"))
                                        .font(.callout).foregroundStyle(.secondary)
                                }
                            }.frame(maxWidth: .infinity, alignment: .leading).padding(8)
                        } label: {
                            Label(L10n.text("允许辅助功能"), systemImage: "hand.raised")
                        }

                        DisclosureGroup(L10n.text("其他 Mac 权限按需开启")) {
                            VStack(alignment: .leading, spacing: 10) {
                                Text(L10n.text("自动化 → Finder：使用 Finder 集成时，按系统提示允许访问。"))
                                Text(L10n.text("完全磁盘访问：在设置中开启增强索引后，按提示授权。"))
                            }.font(.callout).foregroundStyle(.secondary).padding(.top, 8)
                        }
                    }

                    if step == 1 {
                        GroupBox {
                            VStack(alignment: .leading, spacing: 10) {
                                Text(L10n.text("%1$@ 呼出，输入名称、拼音或首字母，按回车打开。", hotkey))
                                Text(L10n.text("留空可直接选择最近访问的文件、目录和 App。"))
                                    .foregroundStyle(.secondary)
                                HStack {
                                    Button(L10n.openLauncher, action: openLauncher).disabled(!launcherReady)
                                    Button(L10n.openFileSearch, action: openFileSearch)
                                }
                            }.frame(maxWidth: .infinity, alignment: .leading).padding(8)
                        } label: {
                            Label(L10n.text("快速找到，接着使用"), systemImage: "magnifyingglass")
                        }
                    }

                    if step == 2 {
                        GroupBox {
                            VStack(alignment: .leading, spacing: 10) {
                                Text(L10n.text("打开、上传或保存时，在底部搜索条输入文件或目录名。"))
                                Text(L10n.text("搜索条空着时，列出最近访问的文件和文件夹，⌘1–⌘9 直达。"))
                                    .foregroundStyle(.secondary)
                                Text(L10n.text("按 ⌘G，跳到 Finder 当前目录。"))
                                    .font(.callout).foregroundStyle(.secondary)
                            }.frame(maxWidth: .infinity, alignment: .leading).padding(8)
                        } label: {
                            Label(L10n.text("打开与保存，少翻目录"), systemImage: "arrow.turn.down.right")
                        }
                    }

                    if step == 3 {
                        GroupBox {
                            VStack(alignment: .leading, spacing: 10) {
                                Text(L10n.text("双击文件列表空白处，或按鼠标中键，呼出目录菜单。"))
                                Text(L10n.text("直达上级、最近、已打开或收藏的目录；直接打字即可搜索。"))
                                    .foregroundStyle(.secondary)
                            }.frame(maxWidth: .infinity, alignment: .leading).padding(8)
                        } label: {
                            Label(L10n.text("Finder 里，双击空白处直达"), systemImage: "folder")
                        }
                    }

                    if step == 4, let feature = SearchFeatures.current {
                        feature.welcomeView(openSettings: openFeatureSettings)
                    }
                }.padding(28)
            }
            Divider()
            HStack {
                Text(L10n.text("可随时从菜单栏的“使用指南…”重新查看。"))
                    .font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button(L10n.text("上一步")) { step -= 1 }
                    .disabled(step == 0)
                Button(step == stepCount - 1 ? L10n.text("开始使用") : L10n.text("下一步")) {
                    if step == stepCount - 1 { close() } else { step += 1 }
                    }.keyboardShortcut(.defaultAction)
                }.padding(16)
            }
            .foregroundStyle(ThemeToken.standaloneForeground.color)
            .background(ThemeToken.standaloneBackground.color)
            .tint(ThemeToken.primaryAccent.color)
        }
    }
