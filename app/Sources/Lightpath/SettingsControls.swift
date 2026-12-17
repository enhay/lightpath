import AppKit
import Combine
import SwiftUI

public struct SettingsForm<Content: View>: View {
    private let content: Content
    public init(@ViewBuilder content: () -> Content) { self.content = content() }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) { content }
                .frame(maxWidth: 740, alignment: .leading)
                .padding(.horizontal, 24)
                .padding(.top, 4)
                .padding(.bottom, 24)
                .frame(maxWidth: .infinity, alignment: .topLeading)
        }
    }
}

public struct SettingsSection<Content: View>: View {
    private let title: String
    private let content: Content
    public init(_ title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(ThemeToken.foregroundSecondary.color)
                .padding(.leading, 4)
            VStack(alignment: .leading, spacing: 12) { content }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
                .background(ThemeToken.standaloneSearchBackground.color, in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(ThemeToken.divider.color, lineWidth: 1))
        }
    }
}

public struct SettingsCard<Content: View>: View {
    let title: String?
    let subtitle: String?
    private let content: Content

    public init(_ title: String? = nil, subtitle: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.subtitle = subtitle
        self.content = content()
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if title != nil || subtitle != nil {
                VStack(alignment: .leading, spacing: 2) {
                    if let title {
                        Text(title)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(ThemeToken.foregroundSecondary.color)
                    }
                    if let subtitle {
                        Text(subtitle)
                            .font(.system(size: 11.5))
                            .foregroundStyle(ThemeToken.foregroundSecondary.color)
                    }
                }
                .padding(.leading, 4)
            }
            VStack(alignment: .leading, spacing: 0) { content }
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(ThemeToken.standaloneSearchBackground.color, in: RoundedRectangle(cornerRadius: 10))
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(ThemeToken.divider.color, lineWidth: 1))
        }
    }
}

public struct SettingsRow<Trailing: View>: View {
    let title: String
    let subtitle: String?
    private let trailing: Trailing

    public init(_ title: String, subtitle: String? = nil, @ViewBuilder trailing: () -> Trailing) {
        self.title = title
        self.subtitle = subtitle
        self.trailing = trailing()
    }

    public var body: some View {
        HStack(alignment: .center, spacing: 16) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 13))
                    .foregroundStyle(ThemeToken.standaloneForeground.color)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.system(size: 11.5))
                        .foregroundStyle(ThemeToken.foregroundSecondary.color)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            trailing
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
        .frame(minHeight: 42)
    }
}

public struct SettingsToggleRow: View {
    let title: String
    let subtitle: String?
    @Binding var isOn: Bool

    public init(_ title: String, subtitle: String? = nil, isOn: Binding<Bool>) {
        self.title = title
        self.subtitle = subtitle
        self._isOn = isOn
    }

    public var body: some View {
        SettingsRow(title, subtitle: subtitle) {
            Toggle(title, isOn: $isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
        }
    }
}

public struct SettingsCardDivider: View {
    let inset: CGFloat
    public init(inset: CGFloat = 16) { self.inset = inset }
    public var body: some View {
        Rectangle()
            .fill(ThemeToken.divider.color)
            .frame(height: 1)
            .padding(.leading, inset)
    }
}

struct SettingsStatusBadge: View {
    enum Tone {
        case positive, warning, danger, accent, neutral

        var color: Color {
            switch self {
            case .positive: Color(nsColor: .systemGreen)
            case .warning: Color(nsColor: .systemOrange)
            case .danger: Color(nsColor: .systemRed)
            case .accent: ThemeToken.primaryAccent.color
            case .neutral: ThemeToken.foregroundSecondary.color
            }
        }

        var background: Color {
            switch self {
            case .neutral: ThemeToken.standaloneFilterSelected.color
            default: color.opacity(0.14)
            }
        }
    }

    let text: String
    var icon: String? = nil
    var tone: Tone = .neutral

    var body: some View {
        HStack(spacing: 4) {
            if let icon {
                Image(systemName: icon)
                    .font(.system(size: 10.5, weight: .semibold))
            }
            Text(text)
                .font(.system(size: 11.5, weight: .medium))
                .lineLimit(1)
        }
        .foregroundStyle(tone.color)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(tone.background, in: Capsule())
        .fixedSize()
    }
}

struct KeycapBadge: View {
    let text: String

    var body: some View {
        let parts = text.components(separatedBy: " / ")
        HStack(spacing: 5) {
            ForEach(Array(parts.enumerated()), id: \.offset) { index, part in
                if index > 0 {
                    Text("/")
                        .font(.system(size: 11))
                        .foregroundStyle(ThemeToken.foregroundSecondary.color)
                }
                Text(part)
                    .font(.system(size: 11.5, weight: .medium, design: .rounded))
                    .foregroundStyle(ThemeToken.standaloneForeground.color)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(ThemeToken.standaloneFilterSelected.color, in: RoundedRectangle(cornerRadius: 5))
                    .overlay(RoundedRectangle(cornerRadius: 5).stroke(ThemeToken.divider.color, lineWidth: 1))
                    .fixedSize()
            }
        }
    }
}

@MainActor
private final class ShortcutRecorderSession: ObservableObject {
    @Published var isRecording = false
    @Published var validationMessage: String?

    var allowClear = true
    var requireModifiersOrFunctionKey = true
    var onCommit: ((String) -> Void)?

    private let token = UUID()
    private var monitor: Any?
    private static let modifierKeyCodes: Set<UInt16> = [54, 55, 56, 58, 59, 60, 61, 62, 63]

    func start() {
        validationMessage = nil
        isRecording = true
        ShortcutRecording.begin(token) { [weak self] in
            self?.teardownMonitor()
            self?.isRecording = false
        }
        teardownMonitor()
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let keyCode = event.keyCode
            let modifierRaw = event.modifierFlags.rawValue
            let consumed = MainActor.assumeIsolated {
                self?.handleKey(keyCode: keyCode, modifierFlags: NSEvent.ModifierFlags(rawValue: modifierRaw)) ?? false
            }
            return consumed ? nil : event
        }
    }

    func stop() {
        teardownMonitor()
        if isRecording {
            isRecording = false
            ShortcutRecording.end(token)
        }
    }

    private func teardownMonitor() {
        if let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
    }

    private func handleKey(keyCode: UInt16, modifierFlags: NSEvent.ModifierFlags) -> Bool {
        guard isRecording else { return false }
        if Self.modifierKeyCodes.contains(keyCode) { return true }
        let modifiers = modifierFlags.intersection([.control, .option, .shift, .command])
        if keyCode == 53 && modifiers.isEmpty {
            validationMessage = nil
            stop()
            return true
        }
        if (keyCode == 51 || keyCode == 117) && modifiers.isEmpty {
            if allowClear {
                validationMessage = nil
                stop()
                onCommit?("")
            } else {
                validationMessage = L10n.text("组合键需包含修饰键（如 ⌘、⌥、⌃）或使用 F1–F20。")
            }
            return true
        }
        guard let config = ShortcutBinding.configString(keyCode: keyCode, modifierFlags: modifiers),
              let parsed = ShortcutBinding.parse(config) else {
            validationMessage = L10n.text("不支持该按键，请尝试其他组合键。")
            return true
        }
        if requireModifiersOrFunctionKey && !parsed.isSuitableForLauncher {
            validationMessage = L10n.text("组合键需包含修饰键（如 ⌘、⌥、⌃）或使用 F1–F20。")
            return true
        }
        validationMessage = nil
        stop()
        onCommit?(config)
        return true
    }
}

struct ShortcutRecorderView: View {
    let value: String
    var placeholder: String = L10n.text("点击录制快捷键")
    var allowClear: Bool = true
    var requireModifiersOrFunctionKey: Bool = true
    var alignment: HorizontalAlignment = .trailing
    let onChange: (String) -> Void

    @StateObject private var session = ShortcutRecorderSession()
    @State private var isHovered = false

    var body: some View {
        let _ = syncSession()
        VStack(alignment: alignment, spacing: 4) {
            HStack(spacing: 6) {
                Button {
                    if session.isRecording { session.stop() } else { session.start() }
                } label: {
                    HStack(spacing: 6) {
                        if session.isRecording {
                            Circle()
                                .fill(ThemeToken.primaryAccent.color)
                                .frame(width: 6, height: 6)
                            Text(L10n.text("按下组合键…"))
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(ThemeToken.primaryAccent.color)
                        } else if !value.isEmpty {
                            Text(ShortcutBinding.displayName(value))
                                .font(.system(size: 12, weight: .medium, design: .rounded))
                                .foregroundStyle(ThemeToken.standaloneForeground.color)
                        } else {
                            Text(placeholder)
                                .font(.system(size: 12))
                                .foregroundStyle(ThemeToken.foregroundSecondary.color)
                        }
                    }
                    .frame(minWidth: 124, minHeight: 26)
                    .padding(.horizontal, 10)
                    .background(recorderBackground, in: RoundedRectangle(cornerRadius: 6))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6)
                            .stroke(session.isRecording ? ThemeToken.primaryAccent.color : ThemeToken.divider.color,
                                    lineWidth: session.isRecording ? 1.5 : 1)
                    )
                    .contentShape(RoundedRectangle(cornerRadius: 6))
                }
                .buttonStyle(.plain)
                .onHover { isHovered = $0 }
                .help(session.isRecording ? L10n.text("按 Esc 取消录制") : L10n.text("点击后按下快捷键"))
                .accessibilityLabel(value.isEmpty ? placeholder : ShortcutBinding.displayName(value))

                if session.isRecording {
                    Button {
                        session.stop()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 13))
                            .foregroundStyle(ThemeToken.foregroundSecondary.color)
                    }
                    .buttonStyle(.plain)
                    .help(L10n.text("取消"))
                    .accessibilityLabel(L10n.text("取消"))
                } else if allowClear && !value.isEmpty {
                    Button {
                        session.validationMessage = nil
                        onChange("")
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 13))
                            .foregroundStyle(ThemeToken.foregroundSecondary.color)
                    }
                    .buttonStyle(.plain)
                    .help(L10n.text("清除快捷键"))
                    .accessibilityLabel(L10n.text("清除快捷键"))
                }
            }
            if let validationMessage = session.validationMessage {
                Text(validationMessage)
                    .font(.system(size: 11))
                    .foregroundStyle(Color(nsColor: .systemOrange))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .onDisappear { session.stop() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in
            if session.isRecording { session.stop() }
        }
    }

    private func syncSession() {
        session.allowClear = allowClear
        session.requireModifiersOrFunctionKey = requireModifiersOrFunctionKey
        session.onCommit = onChange
    }

    private var recorderBackground: Color {
        if session.isRecording { return ThemeToken.primaryAccent.color.opacity(0.10) }
        if isHovered { return ThemeToken.hoverBackground.color }
        return ThemeToken.standaloneFilterSelected.color
    }
}

struct SettingsFlowLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var usedWidth: CGFloat = 0

        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > 0 && x + size.width > maxWidth {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            rowHeight = max(rowHeight, size.height)
            x += size.width + spacing
            usedWidth = max(usedWidth, x - spacing)
        }
        return CGSize(width: proposal.width ?? usedWidth, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0

        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > bounds.minX && x + size.width > bounds.maxX {
                x = bounds.minX
                y += rowHeight + spacing
                rowHeight = 0
            }
            view.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            rowHeight = max(rowHeight, size.height)
            x += size.width + spacing
        }
    }
}
