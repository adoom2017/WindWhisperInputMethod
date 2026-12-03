import Foundation

@main
struct UserFrequencySmoke {
    static func check(_ condition: Bool, _ message: String = "", file: StaticString = #file, line: UInt = #line) {
        precondition(condition, message, file: file, line: line)
    }

    static func main() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let words = ["的", "地", "得", "等", "大", "到", "道", "电", "点", "东", "动", "定"]
        var rows = [String]()
        for (i, word) in words.enumerated() {
            rows += ["\(word)\tde\t\(1000 - i)\tpinyin\t\(i)",
                     "\(word)\tda\t\(1000 - i)\tflypy\t\(i)"]
        }
        rows.append("的\td\t2000\tflypy\t20")
        try rows.joined(separator: "\n").write(to: root.appendingPathComponent("fy.dict.yaml"), atomically: true, encoding: .utf8)
        for limit in [Optional(100), nil] {
            let paths = InputServicePaths.temporary(root: root.appendingPathComponent(limit == nil ? "cursor" : "bounded"), sharedData: root)
            let service = try InputService(paths: paths, candidateLimit: limit, deviceId: "smoke-a")
            // Construct the second service before any selection, as separate IME hosts do.
            let other = try InputService(paths: paths, candidateLimit: limit, deviceId: "smoke-a")
            for schema in FengYuSchema.allCases {
                func query(_ owner: InputService = service, code: String = "d", traditional: Bool = false) throws -> InputSession {
                    let session = try owner.makeSession()
                    session.selectSchema(identifier: schema.rawValue)
                    session.setOption("simplification", enabled: !traditional)
                    session.simulate(sequence: code)
                    return session
                }
                func first(_ owner: InputService = service, code: String = "d", traditional: Bool = false) throws -> String? {
                    try query(owner, code: code, traditional: traditional).readSnapshot().menu.candidates.first?.text
                }
                func choose(_ text: String, owner: InputService = service, traditional: Bool = false) throws {
                    let session = try query(owner, traditional: traditional)
                    while true {
                        let snapshot = try session.readSnapshot()
                        if let index = snapshot.menu.candidates.firstIndex(where: { $0.text == text }) {
                            precondition(limit == nil ? session.selectCandidate(atAbsoluteIndex: index, generation: snapshot.menu.queryGeneration) : session.selectCandidate(at: index))
                            let result = try session.readSnapshot()
                            precondition(result.commitText == text)
                            return
                        }
                        if limit == nil { precondition(session.loadMoreCandidates()) }
                        else { precondition(session.process(keyCode: 0xFF56)) }
                    }
                }
                check(try first() == "的", "schemas must learn independently")
                try choose("电") // Originally on the second page.
                check(try first() == "电")
                check(try first(other) == "电", "other services must observe saved selections")
                check(try first(code: "de") == (schema == .flypy ? nil : "的"), "codes must learn independently")
                try choose("地", owner: other)
                check(try first() == "地", "ties must preserve dictionary order")
                try choose("電", traditional: true)
                check(try first() == "电", "simplified/traditional must share source identity")
                check(try first(traditional: true) == "電")
                let restored = try InputService(paths: paths, candidateLimit: limit, deviceId: "smoke-a")
                check(try first(restored) == "电", "must survive engine restart")
                let history = service.userFrequencyLocalShardURL
                check(history.lastPathComponent == "user_frequency.smoke-a.tsv")
                let before = try Data(contentsOf: history)
                let cancelled = try query()
                precondition(!cancelled.selectCandidate(atAbsoluteIndex: 9999))
                precondition(cancelled.process(keyCode: 0xFF1B))
                let literal = try query(code: "vvvvvv")
                precondition(literal.process(keyCode: 0xFF0D))
                check(try Data(contentsOf: history) == before, "cancelled/invalid/literal commits must not learn")
                print("PASS learning \(schema.rawValue), \(limit == nil ? "cursor" : "bounded")")
            }
        }
        // A learned candidate beyond the initial cursor batch and the bounded
        // search's historical 20,000-row scan limit must still reach the front.
        let deep = root.appendingPathComponent("deep")
        try FileManager.default.createDirectory(at: deep, withIntermediateDirectories: true)
        let large = (0..<21_050).map { "词\($0)\tab\t\(30_000 - $0)\tflypy\t\($0)" }
        try large.joined(separator: "\n").write(to: deep.appendingPathComponent("fy.dict.yaml"), atomically: true, encoding: .utf8)
        let paths = InputServicePaths.temporary(root: deep, sharedData: deep)
        let service = try InputService(paths: paths, candidateLimit: nil)
        let session = try service.makeSession()
        session.simulate(sequence: "a")
        while try session.readSnapshot().menu.hasMoreCandidates { session.loadMoreCandidates() }
        precondition(session.selectCandidate(atAbsoluteIndex: 21_049))
        for limit in [Optional(100), nil] {
            let next = try InputService(paths: paths, candidateLimit: limit).makeSession()
            next.simulate(sequence: "a")
            check(try next.readSnapshot().menu.candidates.first?.text == "词21049")
        }
        print("PASS learning beyond cursor batches and bounded scan limit")

        // Sharded exponential decay, multi-device linear additivity, GC pruning,
        // legacy 4-column migration, and remote shard hot-reload.
        final class MutableClock: @unchecked Sendable {
            var now: Int64
            init(_ now: Int64) { self.now = now }
        }
        let t0: Int64 = 1_700_000_000
        let day: Int64 = 86_400
        let shardRoot = root.appendingPathComponent("sharded-decay")
        try FileManager.default.createDirectory(at: shardRoot, withIntermediateDirectories: true)
        try rows.joined(separator: "\n").write(to: shardRoot.appendingPathComponent("fy.dict.yaml"), atomically: true, encoding: .utf8)
        let shardPaths = InputServicePaths.temporary(root: shardRoot, sharedData: shardRoot)

        let clockA = MutableClock(t0)
        let devA = try InputService(paths: shardPaths, candidateLimit: 100, deviceId: "macos-1111", nowProvider: { clockA.now })
        let sA = try devA.makeSession()
        sA.selectSchema(identifier: "fullPinyin")
        sA.simulate(sequence: "d")
        let snapA = try sA.readSnapshot()
        let dianIndex = try { () -> Int in
            if let i = snapA.menu.candidates.firstIndex(where: { $0.text == "电" }) { return i }
            _ = sA.process(keyCode: 0xFF56)
            return try sA.readSnapshot().menu.candidates.firstIndex(where: { $0.text == "电" })!
        }()
        check(sA.selectCandidate(at: dianIndex))

        // 15 days later on devB, record "地" twice so at t0+30d "地" beats "电" (2*2^-0.5 > 2^-1).
        let clockB = MutableClock(t0 + 15 * day)
        let devB = try InputService(paths: shardPaths, candidateLimit: 100, deviceId: "ios-2222", nowProvider: { clockB.now })
        for _ in 0..<2 {
            let sB = try devB.makeSession()
            sB.selectSchema(identifier: "fullPinyin")
            sB.simulate(sequence: "d")
            let idx = try sB.readSnapshot().menu.candidates.firstIndex(where: { $0.text == "地" })!
            check(sB.selectCandidate(at: idx))
        }

        // At t0+30d on a fresh reader, both shards aggregate linearly.
        let readerClock = MutableClock(t0 + 30 * day)
        let reader = try InputService(paths: shardPaths, candidateLimit: 100, deviceId: "win-3333", nowProvider: { readerClock.now })
        let rSession = try reader.makeSession()
        rSession.selectSchema(identifier: "fullPinyin")
        rSession.simulate(sequence: "d")
        check(try rSession.readSnapshot().menu.candidates.first?.text == "地", "sharded exponential decay must aggregate across devices")

        // Remote shard hot-reload without restarting InputService.
        let remoteURL = shardPaths.userData.appendingPathComponent("user_frequency.remote-4444.tsv")
        try "fullPinyin\td\t定\t50\t\(t0 + 30 * day)\n".write(to: remoteURL, atomically: true, encoding: .utf8)
        reader.reloadUserFrequency()
        let rSession2 = try reader.makeSession()
        rSession2.selectSchema(identifier: "fullPinyin")
        rSession2.simulate(sequence: "d")
        check(try rSession2.readSnapshot().menu.candidates.first?.text == "定", "reloadUserFrequency must pick up remote shard")

        // GC pruning (< 0.05 after 150 days) on devA local shard save.
        clockA.now = t0 + 150 * day
        let sA2 = try devA.makeSession()
        sA2.selectSchema(identifier: "fullPinyin")
        sA2.simulate(sequence: "d")
        let idxDong = try { () -> Int in
            while true {
                let snap = try sA2.readSnapshot()
                if let i = snap.menu.candidates.firstIndex(where: { $0.text == "东" }) { return i }
                check(sA2.process(keyCode: 0xFF56))
            }
        }()
        check(sA2.selectCandidate(at: idxDong))
        let devAContents = try String(contentsOf: devA.userFrequencyLocalShardURL, encoding: .utf8)
        check(!devAContents.contains("fullPinyin\td\t电\t"), "stale entries < 0.05 must be GC-pruned on save")
        check(devAContents.contains("fullPinyin\td\t东\t"))

        // Legacy 4-column user_frequency.tsv read-only migration.
        let legacyRoot = root.appendingPathComponent("legacy-migration")
        try FileManager.default.createDirectory(at: legacyRoot, withIntermediateDirectories: true)
        try rows.joined(separator: "\n").write(to: legacyRoot.appendingPathComponent("fy.dict.yaml"), atomically: true, encoding: .utf8)
        let legacyPaths = InputServicePaths.temporary(root: legacyRoot, sharedData: legacyRoot)
        try FileManager.default.createDirectory(at: legacyPaths.userData, withIntermediateDirectories: true)
        let legacyContent = "fullPinyin\td\t电\t8\n"
        try legacyContent.write(to: legacyPaths.userData.appendingPathComponent("user_frequency.tsv"), atomically: true, encoding: .utf8)
        let migrated = try InputService(paths: legacyPaths, candidateLimit: 100, deviceId: "macos-legacy")
        let mSession = try migrated.makeSession()
        mSession.selectSchema(identifier: "fullPinyin")
        mSession.simulate(sequence: "d")
        check(try mSession.readSnapshot().menu.candidates.first?.text == "电")
        check(mSession.selectCandidate(at: 1))
        check(try String(contentsOf: legacyPaths.userData.appendingPathComponent("user_frequency.tsv"), encoding: .utf8) == legacyContent)
        check(FileManager.default.fileExists(atPath: migrated.userFrequencyLocalShardURL.path))
        print("PASS sharded exponential decay, multi-device aggregation, GC pruning, legacy migration, remote reload")
    }
}
