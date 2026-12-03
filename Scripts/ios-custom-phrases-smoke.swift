import Foundation

@main
struct IOSCustomPhrasesSmoke {
    static func check(
        _ condition: @autoclosure () throws -> Bool,
        file: StaticString = #fileID,
        line: UInt = #line
    ) throws {
        let result = try condition()
        precondition(result, file: file, line: line)
    }

    static func main() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        if let dictionary = CommandLine.arguments.dropFirst().first {
            try FileManager.default.copyItem(
                at: URL(fileURLWithPath: dictionary), to: root.appendingPathComponent("fy.dict.yaml")
            )
        } else {
            try "字\tzz\t1\tflypy\t0\n字\tzi\t1\tpinyin\t1\n".write(
                to: root.appendingPathComponent("fy.dict.yaml"), atomically: true, encoding: .utf8
            )
        }
        let paths = InputServicePaths.temporary(root: root, sharedData: root)
        let store = CustomWordsStore(fileURL: paths.userData.appendingPathComponent("custom_words.tsv"))
        var document = try store.save(CustomWordsDocument(comments: [], entries: [
            CustomWordEntry(text: "测试专属词组", code: " ZZ ")
        ]))
        precondition(document.entries[0].code == "zz")
        try check(store.load().entries[0].text == "测试专属词组")

        // A file exported on Windows (or saved by Notepad): BOM, CRLF, header, weights.
        let windowsFile = root.appendingPathComponent("windows_export.tsv")
        try Data(("\u{FEFF}# 词条<Tab>编码<Tab>可选权重\r\n测试专属词组\tzz\r\n新词组\tabc\t5\r\n").utf8)
            .write(to: windowsFile)
        let imported = try CustomWordsStore(fileURL: windowsFile).load()
        try check(imported.entries.map(\.text) == ["测试专属词组", "新词组"] && imported.entries[1].weight == 5)
        // Importing replaces the whole list.
        let previous = try store.load()
        try store.save(imported)
        try check(store.load().entries.map(\.text) == ["测试专属词组", "新词组"])
        // Exported text reads back on every platform: same header, UTF-8, LF.
        let exported = try CustomWordsStore.contents(for: imported)
        try check(exported.hasPrefix(CustomWordsStore.header + "\n") && exported.contains("新词组\tabc\t5\n"))
        try store.save(previous)

        func candidates(_ schema: FengYuSchema, code: String = "zz") throws -> [String] {
            let service = try InputService(paths: paths, enabledSchemas: [schema], candidateLimit: nil)
            let session = try service.makeSession()
            session.selectSchema(identifier: schema.rawValue)
            session.simulate(sequence: code)
            let snapshot = try session.readSnapshot()
            return snapshot.menu.candidates.map(\.text) + [snapshot.commitText].compactMap { $0 }
        }
        try check(candidates(.flypy).contains("测试专属词组"))
        try check(!candidates(.flypyPhonetic).contains("测试专属词组"))
        try check(!candidates(.fullPinyin).contains("测试专属词组"))
        var duplicate = document
        duplicate.entries.append(CustomWordEntry(text: "测试专属词组", code: "zz"))
        do {
            try store.save(duplicate)
            fatalError("Duplicate should be rejected")
        } catch CustomWordsStoreError.duplicateEntry { }
        document.entries[0].text = "修改后的专属词组"
        try store.save(document)
        let edited = try candidates(.flypy)
        precondition(edited.contains("修改后的专属词组") && !edited.contains("测试专属词组"))
        // Keep both the service and composition alive while the file changes.
        let liveService = try InputService(paths: paths, enabledSchemas: [.flypy], candidateLimit: nil)
        let liveSession = try liveService.makeSession()
        liveSession.simulate(sequence: "zz")
        _ = try liveSession.readSnapshot()
        document.entries[0].text = "实时更新词组"
        try store.save(document)
        try liveService.reloadCustomWords()
        liveSession.refreshCandidates()
        let liveSnapshot = try liveSession.readSnapshot()
        precondition(liveSnapshot.composition?.text == "zz")
        precondition(liveSnapshot.menu.candidates.first?.text == "实时更新词组")
        try store.save(.empty)
        try liveService.reloadCustomWords()
        liveSession.refreshCandidates()
        try check(!liveSession.readSnapshot().menu.candidates.contains { $0.text == "实时更新词组" })
        document.entries[0].text = "修改后的专属词组"
        // Exercise the reported four-key code against the actual iOS dictionary.
        document.entries[0].code = "sdiy"
        try store.save(document)
        let session = try InputService(paths: paths, enabledSchemas: [.flypy], candidateLimit: nil).makeSession()
        session.simulate(sequence: "sdiy")
        let snapshot = try session.readSnapshot()
        precondition(snapshot.commitText == "修改后的专属词组"
            || snapshot.menu.candidates.contains { $0.text == "修改后的专属词组" })
        try store.save(.empty)
        try check(!candidates(.flypy, code: "sdiy").contains("修改后的专属词组"))
        try store.save(CustomWordsDocument(comments: [], entries: [
            CustomWordEntry(text: "𰻞𠮷★", code: "zz")
        ]))
        try check(candidates(.flypy).first == "𰻞𠮷★")

        // LWW tombstone persistence, conflict-copy absorption, and 90-day expiry.
        let syncDir = root.appendingPathComponent("lww-sync")
        try FileManager.default.createDirectory(at: syncDir, withIntermediateDirectories: true)
        let syncStore = CustomWordsStore(fileURL: syncDir.appendingPathComponent("custom_words.tsv"))
        let nowTs: Int64 = 1_764_681_600
        let syncDoc = try syncStore.save(CustomWordsDocument(comments: [], entries: [
            CustomWordEntry(text: "保留词", code: "blc", updatedAt: nowTs),
            CustomWordEntry(text: "待删词", code: "dsc", updatedAt: nowTs)
        ]), now: nowTs)
        try check(syncDoc.entries.count == 2)

        // Delete "待删词" locally -> emits tombstone.
        let afterDelete = try syncStore.save(CustomWordsDocument(comments: [], entries: [
            syncDoc.entries[0]
        ]), now: nowTs + 100)
        try check(afterDelete.entries.map(\.text) == ["保留词"])
        try check(afterDelete.tombstones.map(\.text) == ["待删词"])

        // Simulate cloud conflict copies: older add of "待删词" must NOT resurrect it;
        // newer add of "复活词" vs older tombstone MUST keep it; expired tombstone (>90d) is pruned.
        let conflict1 = syncDir.appendingPathComponent("custom_words 2.tsv")
        let conflict2 = syncDir.appendingPathComponent("custom_words.sync-conflict-20261203.tsv")
        let oldTs = nowTs - 95 * 86_400
        try "待删词\tdsc\t\t\(nowTs + 50)\t0\n复活词\tfhc\t\t\(nowTs + 200)\t0\n过期墓碑\tgqmb\t\t\(oldTs)\t1\n"
            .write(to: conflict1, atomically: true, encoding: .utf8)
        try "复活词\tfhc\t\t\(nowTs + 120)\t1\n"
            .write(to: conflict2, atomically: true, encoding: .utf8)

        let reconciled = try syncStore.load(now: nowTs + 300)
        try check(reconciled.entries.map(\.text) == ["保留词", "复活词"])
        try check(reconciled.tombstones.map(\.text) == ["待删词"])
        try check(!FileManager.default.fileExists(atPath: conflict1.path))
        try check(!FileManager.default.fileExists(atPath: conflict2.path))

        print("PASS: persistence, normalization, duplicate rejection, schema isolation, edit, delete, LWW conflict absorption, and unrestricted custom characters")
    }
}
