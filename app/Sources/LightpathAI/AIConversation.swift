import Foundation
import Combine
import LightpathCore

struct AISearchCandidate: Sendable {
    let id: String
    var row: FileSearchRow
    var judgment: AIFileJudgment?
    var sourceTerms: Set<String>
    var isNew: Bool
    var unjudgedReason: String?
    /// Position in the engine's ranking for the latest query that returned this file.
    var rank = Int.max
}

enum AIConversationPhase { case idle, running, completed, failed, cancelled }

/// Implemented in source alongside the UI. Only the implementation owns prompts and turn policy.
@MainActor
protocol AIConversation: ObservableObject where ObjectWillChangePublisher == ObservableObjectPublisher {
    static func live(service: AIService, engine: SearchEngine, contentMatching: Bool) -> Self
    nonisolated static func testConnection(service: AIService, apiKey: String?) async throws

    var service: AIService { get }
    var phase: AIConversationPhase { get }
    var description: String { get }
    var draft: String { get }
    var activeDraft: String { get }
    var isEdited: Bool { get }
    var isSubmodeActive: Bool { get }
    var clues: [String] { get }
    var cluesDirty: Bool { get }
    var hardConstraints: AISearchConditions? { get }
    var unappliedConditions: [String] { get }
    var candidates: [AISearchCandidate] { get }
    var visibleCandidates: [AISearchCandidate] { get }
    var selectedIDs: Set<String> { get }
    var selectedID: String? { get }
    var previewEnabled: Bool { get set }
    var status: String { get }
    var statusAction: String? { get }
    var accessibilityStatus: String { get }
    var errorMessage: String? { get }
    var shouldSubmit: Bool { get }
    var canContinue: Bool { get }

    func edit(_ value: String)
    func submit()
    func continueSearching(clue: String?)
    func applyClueChanges()
    func enterSubmode()
    func exitSubmode()
    func removeClue(at index: Int)
    func cancel()
    func select(ids: Set<String>, primary: String?)
}

extension AIConversation {
    var isLocalService: Bool { service.isLocal }
    var serviceAddress: String? { try? service.keychainAccount }
    var isRunning: Bool { phase == .running }
    var hasContextStrip: Bool { isSubmodeActive || !clues.isEmpty }
}
