import Foundation

@main
struct DynamicCommandsSwiftTest {
    static func check(_ cond: Bool, _ msg: String = "", file: StaticString = #file, line: UInt = #line) {
        precondition(cond, msg, file: file, line: line)
    }

    static func main() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("fy-swift-dyn-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let dict = """
        但\tdan\t1000\tpinyin\t0
        单\tdan\t900\tpinyin\t1
        你\tni\t1000\tpinyin\t2
        再\tzai\t1000\tpinyin\t3
        """
        try dict.write(to: root.appendingPathComponent("fy.dict.yaml"), atomically: true, encoding: .utf8)

        for limit in [Optional(100), nil] {
            let paths = InputServicePaths.temporary(root: root.appendingPathComponent(limit == nil ? "ios" : "macos"), sharedData: root)
            let service = try InputService(paths: paths, candidateLimit: limit, deviceId: "swift-dyn")
            let session = try service.makeSession()
            check(session.selectSchema(identifier: "fullPinyin"))

            // 1. Calculator: =1024*16
            session.simulate(sequence: "=1024*16")
            var snap = try session.readSnapshot()
            check(snap.status.isComposing)
            check(snap.menu.candidates.count >= 5)
            check(snap.menu.candidates[0].text == "16384")
            check(snap.menu.candidates[1].text == "1024*16=16384")
            check(snap.menu.candidates[2].text == "16,384")
            check(snap.menu.candidates[3].text == "壹万陆仟叁佰捌拾肆元整")
            check(snap.menu.candidates[4].text == "0x4000")
            check(session.process(keyCode: 0x20))
            snap = try session.readSnapshot()
            check(snap.commitText == "16384" && !snap.status.isComposing)

            // 2. Calculator: percentage + function + shifted uppercase
            session.simulate(sequence: "=200*15%+sqrt(16)")
            snap = try session.readSnapshot()
            check(snap.menu.candidates.first?.text == "34")
            check(session.process(keyCode: 0xFF1B))

            session.simulate(sequence: "=0xFF+1")
            snap = try session.readSnapshot()
            check(snap.menu.candidates.first?.text == "256")
            check(session.process(keyCode: 0x3D)) // '=' commits result
            snap = try session.readSnapshot()
            check(snap.commitText == "256")

            // 3. Double '=' -> "=="
            session.simulate(sequence: "==")
            snap = try session.readSnapshot()
            check(snap.commitText == "==")

            // 4. Prefix commands: ;date, ;ts, ;uuid, ;help
            session.simulate(sequence: ";date")
            snap = try session.readSnapshot()
            check(snap.menu.candidates.count >= 4)
            let dateStr = snap.menu.candidates[0].text
            check(dateStr.count == 10 && dateStr.contains("-"))
            check(session.process(keyCode: 0x31))
            snap = try session.readSnapshot()
            check(snap.commitText == dateStr)

            session.simulate(sequence: ";ts")
            snap = try session.readSnapshot()
            check(snap.menu.candidates.count >= 2 && snap.menu.candidates[0].text.count >= 10)
            check(session.process(keyCode: 0xFF0D))
            snap = try session.readSnapshot()
            check((snap.commitText ?? "").count >= 10)

            session.simulate(sequence: ";uuid")
            snap = try session.readSnapshot()
            let uuidStr = snap.menu.candidates[0].text
            check(uuidStr.count == 36 && uuidStr.contains("-"))
            if limit == nil {
                check(session.selectCandidate(atAbsoluteIndex: 0, generation: snap.menu.queryGeneration))
            } else {
                check(session.selectCandidate(at: 0))
            }
            snap = try session.readSnapshot()
            check(snap.commitText == uuidStr)

            // 5. Smart Chinese prose fallback: ;dan -> commits "；" and composes "dan" -> "但"
            session.simulate(sequence: ";dan")
            snap = try session.readSnapshot()
            check(snap.commitText == "；")
            check(snap.composition?.text == "dan")
            check(snap.menu.candidates.first?.text == "但", "got \(snap.menu.candidates.map(\.text)) for limit=\(String(describing: limit))")
            check(session.process(keyCode: 0xFF1B))

            // 6. Dynamic commands must not pollute user_frequency
            let shardExists = FileManager.default.fileExists(atPath: service.userFrequencyLocalShardURL.path)
            let shardContents = (try? String(contentsOf: service.userFrequencyLocalShardURL, encoding: .utf8)) ?? ""
            check(!shardExists, "unexpected shard contents: \(shardContents)")
        }

        print("swift dynamic commands tests passed")
    }
}
