import Foundation
import OpenAI

struct AISearchRoot: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable { case location, userPath, candidateID }
    let kind: Kind
    let value: String
}

struct AISearchConcept: Codable, Equatable, Sendable {
    enum Scope: String, Codable, Sendable { case name, directory, nameOrDirectory }
    let terms: [String]
    let scope: Scope
}

struct AISearchConditions: Codable, Equatable, Sendable {
    enum ItemType: String, Codable, Sendable { case any, file, folder }
    let exactFilename: String?
    let filenameGroups: [[String]]
    let roots: [AISearchRoot]
    let pathFragments: [String]
    let extensions: [String]
    let itemType: ItemType
    let modifiedAfter: String?
    let modifiedBefore: String?
    var concepts: [AISearchConcept] = []
    var addedAfter: String? = nil
    var addedBefore: String? = nil
    var createdAfter: String? = nil
    var createdBefore: String? = nil
    var sizeMin: UInt64? = nil
    var sizeMax: UInt64? = nil
    var sourceTerms: [String] = []


    func validate(timeZone: TimeZone) throws {
        guard concepts.allSatisfy({ !$0.terms.isEmpty && $0.terms.allSatisfy(AISearchTools.validText) }),
              exactFilename.map({ AISearchTools.validText($0) && !$0.contains("/") }) ?? true,
              filenameGroups.allSatisfy({ !$0.isEmpty && $0.allSatisfy(AISearchTools.validText) }),
              pathFragments.allSatisfy(AISearchTools.validText),
              extensions.allSatisfy({ !$0.isEmpty && $0.unicodeScalars.allSatisfy(CharacterSet.alphanumerics.contains) }),
              itemType != .folder || extensions.isEmpty else { throw AISearchError.invalidPlan }
        for root in roots {
            guard AISearchTools.validText(root.value) else { throw AISearchError.invalidPlan }
            switch root.kind {
            case .location:
                guard AISearchLocations.available.contains(where: { $0.token == root.value }) else { throw AISearchError.invalidPlan }
            case .userPath:
                guard root.value.hasPrefix("/") || root.value.hasPrefix("~/") else { throw AISearchError.invalidPlan }
            case .candidateID: break // The session resolves IDs and verifies the user explicitly supplied paths.
            }
        }
        for (after, before) in [(addedAfter, addedBefore), (createdAfter, createdBefore)] {
            let start = try Self.date(after, timeZone: timeZone), end = try Self.date(before, timeZone: timeZone)
            if let start, let end, start >= end { throw AISearchError.invalidPlan }
        }
        guard sizeMin.map({ lower in sizeMax.map { lower <= $0 } ?? true }) ?? true,
              sourceTerms.allSatisfy(AISearchTools.validText) else { throw AISearchError.invalidPlan }
        let start = try Self.date(modifiedAfter, timeZone: timeZone)
        let end = try Self.date(modifiedBefore, timeZone: timeZone)
        if let start, let end, start >= end { throw AISearchError.invalidPlan }
    }

    static func date(_ value: String?, timeZone: TimeZone) throws -> Date? {
        guard let value else { return nil }
        let parts = value.split(separator: "-", omittingEmptySubsequences: false)
        guard value.utf8.allSatisfy({ $0 == 45 || (48...57).contains($0) }),
              parts.count == 3, parts[0].count == 4, parts[1].count == 2, parts[2].count == 2,
              let year = Int(parts[0]), year > 0, let month = Int(parts[1]), let day = Int(parts[2]) else { throw AISearchError.invalidPlan }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let components = DateComponents(year: year, month: month, day: day)
        guard let date = calendar.date(from: components),
              calendar.dateComponents([.year, .month, .day], from: date) == components else { throw AISearchError.invalidPlan }
        return date
    }
}

extension AISearchConditions {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        exactFilename = try c.decodeIfPresent(String.self, forKey: .exactFilename)
        filenameGroups = try c.decodeIfPresent([[String]].self, forKey: .filenameGroups) ?? []
        roots = try c.decodeIfPresent([AISearchRoot].self, forKey: .roots) ?? []
        pathFragments = try c.decodeIfPresent([String].self, forKey: .pathFragments) ?? []
        extensions = try c.decodeIfPresent([String].self, forKey: .extensions) ?? []
        itemType = try c.decodeIfPresent(ItemType.self, forKey: .itemType) ?? .any
        modifiedAfter = try c.decodeIfPresent(String.self, forKey: .modifiedAfter)
        modifiedBefore = try c.decodeIfPresent(String.self, forKey: .modifiedBefore)
        concepts = try c.decodeIfPresent([AISearchConcept].self, forKey: .concepts) ?? []
        addedAfter = try c.decodeIfPresent(String.self, forKey: .addedAfter)
        addedBefore = try c.decodeIfPresent(String.self, forKey: .addedBefore)
        createdAfter = try c.decodeIfPresent(String.self, forKey: .createdAfter)
        createdBefore = try c.decodeIfPresent(String.self, forKey: .createdBefore)
        sizeMin = try c.decodeIfPresent(UInt64.self, forKey: .sizeMin)
        sizeMax = try c.decodeIfPresent(UInt64.self, forKey: .sizeMax)
        sourceTerms = try c.decodeIfPresent([String].self, forKey: .sourceTerms) ?? []

    }
}

struct AISearchArguments: Codable, Equatable, Sendable {
    let hardConstraints: AISearchConditions
    let clues: AISearchConditions
    let unappliedConditions: [String]
}

extension AISearchArguments {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        hardConstraints = try c.decodeIfPresent(AISearchConditions.self, forKey: .hardConstraints) ?? .empty
        clues = try c.decodeIfPresent(AISearchConditions.self, forKey: .clues) ?? .empty
        unappliedConditions = try c.decodeIfPresent([String].self, forKey: .unappliedConditions) ?? []
    }
}

struct AIFileJudgment: Codable, Equatable, Sendable {
    enum Level: String, Codable, Sendable { case high, medium, low }
    enum Match: String, Codable, Hashable, Sendable { case name, directory, type, modificationTime, addedTime, creationTime, size, source, content }
    let id: String
    let level: Level
    let matches: [Match]
    let inference: String?
}

extension AIFileJudgment {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        level = try c.decode(Level.self, forKey: .level)
        matches = try c.decodeIfPresent([Match].self, forKey: .matches) ?? []
        inference = try c.decodeIfPresent(String.self, forKey: .inference)
    }
}

struct AIFinishArguments: Codable, Equatable, Sendable {
    let judgments: [AIFileJudgment]

    init(judgments: [AIFileJudgment]) { self.judgments = judgments }
    // One judgment that does not decode, such as an unknown level, is dropped instead of failing the batch.
    init(from decoder: Decoder) throws {
        struct Item: Decodable {
            let value: AIFileJudgment?
            init(from decoder: Decoder) throws { value = try? AIFileJudgment(from: decoder) }
        }
        judgments = try decoder.container(keyedBy: CodingKeys.self).decode([Item].self, forKey: .judgments).compactMap(\.value)
    }
}

struct AIToolCall: Sendable {
    enum Arguments: Sendable { case search(AISearchArguments), finish(AIFinishArguments) }
    let id: String
    let arguments: Arguments
    let message: ChatQuery.ChatCompletionMessageParam
}

/// The full term lists are in the search conditions sent once per request; each candidate names a concept by its first term.
struct AIConceptMatch: Codable, Sendable {
    let concept: String
    let name: [String]
    let directory: [String]
}

// Only selected metadata and a short excerpt cross this boundary. Absolute paths and full local candidates stay in the session.
struct AIModelCandidate: Codable, Sendable {
    let id: String
    let name: String
    let relativeDirectory: String
    let itemType: AISearchConditions.ItemType
    let modificationTime: String?
    var addedTime: String? = nil
    var creationTime: String? = nil
    var sizeBytes: UInt64? = nil
    var sourceMatched: Bool? = nil
    var contentSnippet: String? = nil
    var conceptMatches: [AIConceptMatch]? = nil

    func validate() throws {
        guard AISearchTools.validText(id), AISearchTools.validText(name), !name.contains("/"),
              !relativeDirectory.hasPrefix("/"), !relativeDirectory.hasPrefix("../"),
              !relativeDirectory.split(separator: "/").contains(".."),
              !relativeDirectory.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              itemType != .any else { throw AISearchError.invalidPlan }
    }
}

struct AIModelSearchResult: Codable, Sendable {
    let queryCandidateCount: Int
    let cumulativeCandidateCount: Int
    let newCandidateCount: Int
    let candidates: [AIModelCandidate]
    let remainingUnjudgedCount: Int
    let sourceTruncated: Bool
    let sourceTotalCount: Int?
    let batchLimited: Bool

    func message(callID: String) throws -> ChatQuery.ChatCompletionMessageParam {
        guard AISearchTools.validText(callID), queryCandidateCount >= 0, cumulativeCandidateCount >= queryCandidateCount,
              newCandidateCount >= 0, newCandidateCount <= queryCandidateCount,
              remainingUnjudgedCount >= 0, candidates.count <= cumulativeCandidateCount,
              Set(candidates.map(\.id)).count == candidates.count,
              sourceTotalCount.map({ $0 >= queryCandidateCount }) ?? true else { throw AISearchError.invalidPlan }
        try candidates.forEach { try $0.validate() }
        let content = String(decoding: try JSONEncoder().encode(self), as: UTF8.self)
        return .tool(.init(content: .textContent(content), toolCallId: callID))
    }
}

enum AISearchTools {
    static func validText(_ value: String) -> Bool {
        !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }

    static func decode(name: String, arguments: String, timeZone: TimeZone, cluesOnly: Bool = false) throws -> AIToolCall.Arguments {
        do {
            var data = Data(arguments.utf8)
            let schema = name == "search_files" ? (cluesOnly ? object(["clues": conditions]) : searchSchema) : finishSchema
            guard ["search_files", "finish_search"].contains(name) else { throw AISearchError.invalidPlan }
            var value = try JSONSerialization.jsonObject(with: data)
            // A zero-hit retry can replace only clues. The session keeps the other fields.
            if cluesOnly, var fields = value as? [String: Any] {
                fields["hardConstraints"] = nil; fields["unappliedConditions"] = nil
                value = fields; data = try JSONSerialization.data(withJSONObject: fields)
            }
            try validateObject(value, schema: schema)
            if name == "search_files" {
                let result = try JSONDecoder().decode(AISearchArguments.self, from: data)
                try result.hardConstraints.validate(timeZone: timeZone)
                try result.clues.validate(timeZone: timeZone)
                guard result.unappliedConditions.allSatisfy(validText) else { throw AISearchError.invalidPlan }
                return .search(result)
            }
            let result = try JSONDecoder().decode(AIFinishArguments.self, from: data)
            return .finish(result)
        } catch { throw AISearchError.invalidPlan }
    }

    static func definitions(cluesOnly: Bool = false, requiredTool: String? = nil) throws -> [ChatQuery.ChatCompletionToolParam] {
        try [("search_files", "Search local file metadata and available excerpts using hard constraints and replaceable clues.", cluesOnly ? object(["clues": conditions]) : searchSchema),
             ("finish_search", "List the high and medium candidates of the current batch; omitted candidates are low.", finishSchema)].filter { requiredTool == nil || $0.0 == requiredTool }.map { name, description, schema in
            let data = try JSONSerialization.data(withJSONObject: schema)
            return .init(function: .init(name: name, description: description,
                                        parameters: try JSONDecoder().decode(JSONSchema.self, from: data)))
        }
    }

    private static func object(_ properties: [String: Any]) -> [String: Any] {
        ["type": "object", "properties": properties, "required": properties.keys.sorted(), "additionalProperties": false]
    }
    private static func array(_ items: [String: Any]) -> [String: Any] { ["type": "array", "items": items] }
    private static var text: [String: Any] { ["type": "string", "minLength": 1] }
    private static var date: [String: Any] { ["type": ["string", "null"], "description": "YYYY-MM-DD in user timezone; lower inclusive, upper exclusive"] }
    private static var conditions: [String: Any] {
        object(["concepts": array(object(["terms": array(text), "scope": ["type": "string", "enum": ["name", "directory", "nameOrDirectory"]]])), "exactFilename": ["type": ["string", "null"], "description": "Full filename including extension, exact equality; null for uncertain names"], "filenameGroups": array(array(text)),
                "roots": array(object(["kind": ["type": "string", "enum": ["location", "userPath", "candidateID"]], "value": text])),
                "pathFragments": array(text), "extensions": array(["type": "string", "description": "Single alphanumeric suffix without a dot; for tar.gz use gz"]),
                "itemType": ["type": "string", "enum": ["any", "file", "folder"]],
                "modifiedAfter": date, "modifiedBefore": date, "addedAfter": date, "addedBefore": date, "createdAfter": date, "createdBefore": date, "sizeMin": ["type": ["integer", "null"], "minimum": 0], "sizeMax": ["type": ["integer", "null"], "minimum": 0], "sourceTerms": array(text)])
    }
    private static var searchSchema: [String: Any] {
        object(["hardConstraints": conditions, "clues": conditions, "unappliedConditions": ["type": "array", "items": text, "description": "Only explicit user requirements this tool cannot apply. Empty when all requirements are supported. Never list missing clues, guesses, soft time uncertainty or progress. Negative filters have no supported field: record them here instead of replacing an exclusion with a guessed list of positive alternatives."]])
    }
    private static var finishSchema: [String: Any] {
        // Low is implied by omission, so it is not offered; a model that still sends it is decoded and kept.
        object(["judgments": array(object(["id": text, "level": ["type": "string", "enum": ["high", "medium"]],
                                          "matches": array(["type": "string", "enum": ["name", "directory", "type", "modificationTime", "addedTime", "creationTime", "size", "source", "content"]]),
                                          "inference": ["type": ["string", "null"], "description": "One short sentence not repeating the shown metadata; null when nothing to add"]]))])
    }

    // JSONDecoder ignores unknown keys, so they are rejected here: an unknown field may carry a condition the app cannot apply.
    // An unknown key whose value is null carries nothing and is ignored.
    // Models without strict schemas sometimes omit an empty field; decoding fills those with the empty value.
    private static func validateObject(_ value: Any, schema: [String: Any]) throws {
        if let properties = schema["properties"] as? [String: [String: Any]] {
            guard let value = value as? [String: Any],
                  Set(value.filter { !($0.value is NSNull) }.keys).isSubset(of: properties.keys) else { throw AISearchError.invalidPlan }
            for (key, field) in properties { if let item = value[key] { try validateObject(item, schema: field) } }
        } else if let items = schema["items"] as? [String: Any] {
            guard let values = value as? [Any] else { throw AISearchError.invalidPlan }
            try values.forEach { try validateObject($0, schema: items) }
        }
    }

    struct ReferenceEntry: Decodable { let triggers: [String]; let topic: String?; let note: String }
    private static let referenceEntries: [ReferenceEntry] = {
        guard let url = Bundle.module.url(forResource: "AISearchReference", withExtension: "json"),
              let data = try? Data(contentsOf: url) else { return [] }
        return (try? JSONDecoder().decode([ReferenceEntry].self, from: data)) ?? []
    }()

    static func reference(for description: String) -> [ReferenceEntry] {
        let text = description.lowercased()
        return referenceEntries.filter { entry in entry.triggers.contains { text.contains($0.lowercased()) } }
    }
}
