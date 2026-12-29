import SwiftUI

struct FileShelfMenu: View {
    @ObservedObject private var shelf: FileShelf
    private let executor: ItemExecutor
    private let fileResults: LauncherFileResultsModel?
    private let onFinish: (Result<CommandDefinition, Error>) -> Void
    private var compact: Bool { fileResults == nil }

    init(executor: ItemExecutor, fileResults: LauncherFileResultsModel? = nil,
         onFinish: @escaping (Result<CommandDefinition, Error>) -> Void) {
        self.executor = executor
        self.shelf = executor.shelf
        self.fileResults = fileResults
        self.onFinish = onFinish
    }

    var body: some View {
        if !compact || !shelf.entries.isEmpty {
            let revision = shelf.revision
            let count = String(shelf.entries.count)
            let label = L10n.text("暂存区 %1$@", count)
            let hasShortcut = executor.canUseShelfShortcut
            Menu {
                if let fileResults, let action = fileResults.availableActions().first(where: \.editsShelf) {
                    Button(action.displayTitle) { fileResults.executeAction(action) }
                    Divider()
                }
                if shelf.entries.isEmpty {
                    Text(hasShortcut ? L10n.text("选中文件后按 ⌘B 加入暂存区") : L10n.text("从文件动作菜单选择「加入暂存区」"))
                } else {
                    Section(L10n.text("对暂存的 %1$@ 项执行", count)) {
                        ForEach(executor.availableActions(for: shelf.items, contextProvider: nil).filter { !$0.editsShelf }, id: \.id) { action in
                            Button(action.displayTitle) { run(action, revision: revision) }
                        }
                    }
                    Divider()
                    Menu(L10n.text("从暂存区移除")) {
                        ForEach(shelf.entries) { entry in
                            let parent = (entry.id as NSString).deletingLastPathComponent
                            Button(entry.item.title + "  ·  " + (parent as NSString).abbreviatingWithTildeInPath) {
                                shelf.remove([entry.item])
                            }
                        }
                    }
                    Button(L10n.text("清空暂存区")) { shelf.clear() }
                    Text(L10n.text("仅保留到退出，不移动原文件"))
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: shelf.entries.isEmpty ? "tray" : "tray.full")
                    Text(compact ? count : label).monospacedDigit()
                }
            }
            .font(.system(size: 12))
            .menuStyle(.borderlessButton)
            .fixedSize()
            .accessibilityLabel(label)
            .help(hasShortcut ? L10n.text("暂存不同搜索中的文件，再一起处理。按 ⌘B 加入或移除。") : L10n.text("仅保留到退出，不移动原文件"))
        }
    }

    private func run(_ action: CommandDefinition, revision: UUID) {
        Task { @MainActor in
            do {
                try await executor.executeShelfAction(action, revision: revision)
                onFinish(.success(action))
            } catch is CancellationError {
                return
            } catch {
                onFinish(.failure(error))
            }
        }
    }
}
