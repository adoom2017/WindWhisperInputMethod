import Foundation

struct CustomWordEntry: Identifiable, Equatable, Sendable {
    let id: UUID
    var text: String
    var code: String
    var weight: Int?
    var updatedAt: Int64?

    init(id: UUID = UUID(), text: String, code: String, weight: Int? = nil, updatedAt: Int64? = nil) {
        self.id = id
        self.text = text
        self.code = code
        self.weight = weight
        self.updatedAt = updatedAt
    }
}

struct CustomWordTombstone: Equatable, Sendable {
    var text: String
    var code: String
    var updatedAt: Int64
}

struct CustomWordsDocument: Equatable, Sendable {
    var comments: [String]
    var entries: [CustomWordEntry]
    var tombstones: [CustomWordTombstone]

    init(
        comments: [String],
        entries: [CustomWordEntry],
        tombstones: [CustomWordTombstone] = []
    ) {
        self.comments = comments
        self.entries = entries
        self.tombstones = tombstones
    }

    static let empty = CustomWordsDocument(comments: [], entries: [], tombstones: [])
}

enum CustomWordsStoreError: LocalizedError {
    case invalidLine(Int)
    case emptyText(Int)
    case invalidText(Int)
    case invalidCode(Int)
    case invalidWeight(Int)
    case duplicateEntry(Int, Int)

    var errorDescription: String? {
        switch self {
        case let .invalidLine(line):
            "自定义词组文件第 \(line) 行格式不正确。每行应为“词语、编码、可选权重”三列。"
        case let .emptyText(index):
            "第 \(index) 个词条的词语不能为空。"
        case let .invalidText(index):
            "第 \(index) 个词条包含制表符或换行符。"
        case let .invalidCode(index):
            "第 \(index) 个词条的编码只能包含英文字母和撇号。"
        case let .invalidWeight(index):
            "第 \(index) 个词条的权重必须是大于或等于 0 的整数。"
        case let .duplicateEntry(index, firstIndex):
            "第 \(index) 个词条与第 \(firstIndex) 个词条重复。"
        }
    }
}

struct CustomWordsStore: Sendable {
    static let header = "# 词条<Tab>编码<Tab>可选权重"
    static let syncHeader = "# 词条<Tab>编码<Tab>权重<Tab>更新时间<Tab>已删除"
    static let tombstoneRetentionSeconds: Int64 = 90 * 86_400

    let fileURL: URL

    #if !os(iOS)
    static func applicationDefaults() throws -> Self {
        let paths = try InputServicePaths.applicationDefaults()
        return Self(fileURL: paths.userData.appendingPathComponent("custom_words.tsv"))
    }
    #endif

    static func isConflictCopyFilename(_ name: String) -> Bool {
        guard name != "custom_words.tsv", name.hasSuffix(".tsv") else { return false }
        return name.hasPrefix("custom_words ") ||
               name.hasPrefix("custom_words-") ||
               name.hasPrefix("custom_words.sync-conflict-")
    }

    private struct SyncRecord {
        var text: String
        var code: String
        var weight: Int?
        var updatedAt: Int64
        var deleted: Bool
    }

    private static func recordKey(text: String, code: String) -> String {
        "\(text)\u{0}\(code.lowercased())"
    }

    private static func parseFile(
        at url: URL,
        strict: Bool
    ) throws -> (comments: [String], records: [SyncRecord]) {
        var contents = try String(contentsOf: url, encoding: .utf8)
        // Files saved by Windows Notepad can start with a UTF-8 byte order mark.
        if contents.hasPrefix("\u{FEFF}") { contents.removeFirst() }
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        let mtime = Int64((attrs?[.modificationDate] as? Date ?? Date()).timeIntervalSince1970)

        var comments = [String]()
        var records = [SyncRecord]()

        for (offset, rawLine) in contents.components(separatedBy: .newlines).enumerated() {
            let lineNumber = offset + 1
            let trimmedLine = rawLine.trimmingCharacters(in: .whitespaces)
            guard !trimmedLine.isEmpty else { continue }
            if trimmedLine.hasPrefix("#") || trimmedLine.hasPrefix("-") {
                if trimmedLine != Self.header && trimmedLine != Self.syncHeader {
                    comments.append(rawLine)
                }
                continue
            }

            let fields = rawLine.components(separatedBy: "\t")
            guard fields.count == 2 || fields.count == 3 || fields.count == 5 else {
                if strict { throw CustomWordsStoreError.invalidLine(lineNumber) }
                continue
            }

            let weightField = fields.count >= 3 ? fields[2].trimmingCharacters(in: .whitespaces) : ""
            let weight: Int?
            if !weightField.isEmpty {
                guard let parsedWeight = Int(weightField) else {
                    if strict { throw CustomWordsStoreError.invalidLine(lineNumber) }
                    continue
                }
                weight = parsedWeight
            } else {
                weight = nil
            }

            let updatedAt: Int64
            let deleted: Bool
            if fields.count == 5 {
                let tsField = fields[3].trimmingCharacters(in: .whitespaces)
                let delField = fields[4].trimmingCharacters(in: .whitespaces)
                if let parsedTs = Int64(tsField), parsedTs >= 0 {
                    updatedAt = parsedTs
                } else if strict {
                    throw CustomWordsStoreError.invalidLine(lineNumber)
                } else {
                    updatedAt = mtime
                }
                if delField == "0" {
                    deleted = false
                } else if delField == "1" {
                    deleted = true
                } else if strict {
                    throw CustomWordsStoreError.invalidLine(lineNumber)
                } else {
                    deleted = false
                }
            } else {
                updatedAt = mtime
                deleted = false
            }

            let text = fields[0].trimmingCharacters(in: .whitespacesAndNewlines)
            let code = fields[1].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !strict {
                guard !text.isEmpty,
                      !text.contains("\t"), !text.contains("\n"), !text.contains("\r"),
                      !code.isEmpty,
                      code.allSatisfy({ $0.isASCII && ($0.isLetter || $0 == "'") }),
                      weight == nil || weight! >= 0
                else { continue }
            }
            records.append(SyncRecord(
                text: fields[0],
                code: fields[1],
                weight: weight,
                updatedAt: updatedAt,
                deleted: deleted
            ))
        }

        return (comments, records)
    }

    private func siblingConflictURLs() -> [URL] {
        guard fileURL.lastPathComponent == "custom_words.tsv" else { return [] }
        let directory = fileURL.deletingLastPathComponent()
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }
        return items
            .filter { Self.isConflictCopyFilename($0.lastPathComponent) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private static func mergeRecords(
        _ lists: [[SyncRecord]],
        now: Int64
    ) -> (entries: [CustomWordEntry], tombstones: [CustomWordTombstone]) {
        let cutoff = now - tombstoneRetentionSeconds
        var byKey = [String: SyncRecord]()
        var order = [String]()

        for list in lists {
            for var rec in list {
                rec.text = rec.text.trimmingCharacters(in: .whitespacesAndNewlines)
                rec.code = rec.code.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let key = recordKey(text: rec.text, code: rec.code)
                if let existing = byKey[key] {
                    if rec.updatedAt > existing.updatedAt ||
                        (rec.updatedAt == existing.updatedAt && rec.deleted && !existing.deleted) {
                        byKey[key] = rec
                    }
                } else {
                    byKey[key] = rec
                    order.append(key)
                }
            }
        }

        var entries = [CustomWordEntry]()
        var tombstones = [CustomWordTombstone]()
        for key in order {
            guard let rec = byKey[key] else { continue }
            if rec.deleted {
                if rec.updatedAt >= cutoff {
                    tombstones.append(CustomWordTombstone(
                        text: rec.text,
                        code: rec.code,
                        updatedAt: rec.updatedAt
                    ))
                }
            } else {
                entries.append(CustomWordEntry(
                    text: rec.text,
                    code: rec.code,
                    weight: rec.weight,
                    updatedAt: rec.updatedAt
                ))
            }
        }
        return (entries, tombstones)
    }

    private static func serializeSyncContents(
        comments: [String],
        entries: [CustomWordEntry],
        tombstones: [CustomWordTombstone],
        defaultTimestamp: Int64
    ) -> String {
        var lines = [Self.syncHeader]
        lines.append(contentsOf: comments.filter { comment in
            let trimmed = comment.trimmingCharacters(in: .whitespaces)
            return (trimmed.hasPrefix("#") || trimmed.hasPrefix("-")) &&
                   trimmed != Self.header && trimmed != Self.syncHeader
        })
        for entry in entries {
            let weightText = entry.weight.map(String.init) ?? ""
            let ts = entry.updatedAt ?? defaultTimestamp
            lines.append("\(entry.text)\t\(entry.code)\t\(weightText)\t\(ts)\t0")
        }
        for tombstone in tombstones {
            lines.append("\(tombstone.text)\t\(tombstone.code)\t\t\(tombstone.updatedAt)\t1")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    func load(now: Int64 = Int64(Date().timeIntervalSince1970)) throws -> CustomWordsDocument {
        let conflicts = siblingConflictURLs()
        let mainExists = FileManager.default.fileExists(atPath: fileURL.path)
        guard mainExists || !conflicts.isEmpty else {
            return .empty
        }

        if conflicts.isEmpty {
            let parsed = try Self.parseFile(at: fileURL, strict: true)
            let active = parsed.records.filter { !$0.deleted }.map {
                CustomWordEntry(text: $0.text, code: $0.code, weight: $0.weight, updatedAt: $0.updatedAt)
            }
            let validatedActive = try Self.validated(active)
            let cutoff = now - Self.tombstoneRetentionSeconds
            let tombstones = parsed.records.filter { $0.deleted && $0.updatedAt >= cutoff }.map {
                CustomWordTombstone(
                    text: $0.text.trimmingCharacters(in: .whitespacesAndNewlines),
                    code: $0.code.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                    updatedAt: $0.updatedAt
                )
            }
            return CustomWordsDocument(
                comments: parsed.comments,
                entries: validatedActive,
                tombstones: tombstones
            )
        }

        // Absorb cloud-sync conflict copies via LWW-Element-Set merge.
        var lists = [[SyncRecord]]()
        var comments = [String]()
        var seenComments = Set<String>()
        if mainExists {
            let mainParsed = try Self.parseFile(at: fileURL, strict: false)
            lists.append(mainParsed.records)
            for c in mainParsed.comments where seenComments.insert(c).inserted {
                comments.append(c)
            }
        }
        for conflict in conflicts {
            if let conflictParsed = try? Self.parseFile(at: conflict, strict: false) {
                lists.append(conflictParsed.records)
                for c in conflictParsed.comments where seenComments.insert(c).inserted {
                    comments.append(c)
                }
            }
        }

        let merged = Self.mergeRecords(lists, now: now)
        let validatedActive = try Self.validated(merged.entries)
        let document = CustomWordsDocument(
            comments: comments,
            entries: validatedActive,
            tombstones: merged.tombstones
        )
        let serialized = Self.serializeSyncContents(
            comments: document.comments,
            entries: document.entries,
            tombstones: document.tombstones,
            defaultTimestamp: now
        )
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try serialized.write(to: fileURL, atomically: true, encoding: .utf8)
        for conflict in conflicts {
            try? FileManager.default.removeItem(at: conflict)
        }
        return document
    }

    @discardableResult
    func save(
        _ document: CustomWordsDocument,
        now: Int64 = Int64(Date().timeIntervalSince1970)
    ) throws -> CustomWordsDocument {
        var normalizedDocument = try Self.normalized(document)
        let existing = (try? load(now: now)) ?? .empty
        let cutoff = now - Self.tombstoneRetentionSeconds

        var existingEntryByKey = [String: CustomWordEntry]()
        for item in existing.entries {
            existingEntryByKey[Self.recordKey(text: item.text, code: item.code)] = item
        }

        var activeKeys = Set<String>()
        for idx in normalizedDocument.entries.indices {
            let entry = normalizedDocument.entries[idx]
            let key = Self.recordKey(text: entry.text, code: entry.code)
            activeKeys.insert(key)
            if let prior = existingEntryByKey[key], prior.weight == entry.weight {
                normalizedDocument.entries[idx].updatedAt = entry.updatedAt ?? prior.updatedAt ?? now
            } else {
                normalizedDocument.entries[idx].updatedAt = entry.updatedAt ?? now
            }
        }

        var tombstoneByKey = [String: CustomWordTombstone]()
        for t in existing.tombstones where t.updatedAt >= cutoff && !activeKeys.contains(Self.recordKey(text: t.text, code: t.code)) {
            tombstoneByKey[Self.recordKey(text: t.text, code: t.code)] = t
        }
        for t in normalizedDocument.tombstones where t.updatedAt >= cutoff && !activeKeys.contains(Self.recordKey(text: t.text, code: t.code)) {
            let key = Self.recordKey(text: t.text, code: t.code)
            if let prev = tombstoneByKey[key], prev.updatedAt > t.updatedAt {
                continue
            }
            tombstoneByKey[key] = t
        }
        for prior in existing.entries {
            let key = Self.recordKey(text: prior.text, code: prior.code)
            if !activeKeys.contains(key) {
                let ts = max(now, prior.updatedAt ?? now)
                tombstoneByKey[key] = CustomWordTombstone(text: prior.text, code: prior.code, updatedAt: ts)
            }
        }
        normalizedDocument.tombstones = tombstoneByKey.values.sorted {
            ($0.code, $0.text) < ($1.code, $1.text)
        }

        let contents = Self.serializeSyncContents(
            comments: normalizedDocument.comments,
            entries: normalizedDocument.entries,
            tombstones: normalizedDocument.tombstones,
            defaultTimestamp: now
        )

        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try contents.write(to: fileURL, atomically: true, encoding: .utf8)
        return normalizedDocument
    }

    static func normalized(_ document: CustomWordsDocument) throws -> CustomWordsDocument {
        CustomWordsDocument(
            comments: document.comments,
            entries: try validated(document.entries),
            tombstones: document.tombstones
        )
    }

    static func contents(for document: CustomWordsDocument) throws -> String {
        let normalizedDocument = try normalized(document)
        var lines = [Self.header]
        lines.append(contentsOf: normalizedDocument.comments.filter { comment in
            let trimmed = comment.trimmingCharacters(in: .whitespaces)
            return (trimmed.hasPrefix("#") || trimmed.hasPrefix("-")) &&
                   trimmed != Self.header && trimmed != Self.syncHeader
        })
        lines.append(contentsOf: normalizedDocument.entries.map { entry in
            var fields = [entry.text, entry.code]
            if let weight = entry.weight {
                fields.append(String(weight))
            }
            return fields.joined(separator: "\t")
        })
        return lines.joined(separator: "\n") + "\n"
    }

    private static func validated(_ entries: [CustomWordEntry]) throws -> [CustomWordEntry] {
        var firstIndexByKey = [String: Int]()
        return try entries.enumerated().map { offset, entry in
            let index = offset + 1
            let text = entry.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let code = entry.code.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !text.isEmpty else {
                throw CustomWordsStoreError.emptyText(index)
            }
            guard !text.contains("\t") && !text.contains("\n") && !text.contains("\r") else {
                throw CustomWordsStoreError.invalidText(index)
            }
            guard !code.isEmpty,
                code.allSatisfy({ $0.isASCII && ($0.isLetter || $0 == "'") })
            else {
                throw CustomWordsStoreError.invalidCode(index)
            }
            if let weight = entry.weight, weight < 0 {
                throw CustomWordsStoreError.invalidWeight(index)
            }

            let duplicateKey = "\(text)\u{0}\(code)"
            if let firstIndex = firstIndexByKey[duplicateKey] {
                throw CustomWordsStoreError.duplicateEntry(index, firstIndex)
            }
            firstIndexByKey[duplicateKey] = index
            return CustomWordEntry(
                id: entry.id,
                text: text,
                code: code,
                weight: entry.weight,
                updatedAt: entry.updatedAt
            )
        }
    }
}
