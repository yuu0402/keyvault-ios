import CryptoKit
import Foundation

// V43: the phone and the Mac are held to one table of free-read answers. All of it made up.
@main struct VerdictChecks {
    static var failures: [String] = []
    static func expect(_ ok: Bool, _ what: @autoclosure () -> String) { if !ok { failures.append(what()) } }

    static func keyItem(_ object: Any) throws -> KeyItem {
        try JSONDecoder().decode(KeyItem.self, from: JSONSerialization.data(withJSONObject: object))
    }

    /// What a verdict must do to a vendor key that was green a moment ago.
    static func check(_ item: KeyItem, _ verdict: String, beside good: KeyItem, _ name: String, grace: Bool) {
        let state = item.state
        let offered = Simple.candidates([item, good], want: .all).map(\.id)
        let shown = Simple.shown([item,good], want: .all, picked: item.id, held: item.id)
        if grace || verdict == "ok" {
            expect(shown?.id == item.id && state.usable, "\(name) should still offer current")
            if grace { expect(state.why.contains("刚才一次没读成"), "\(name) missing grace note") }
            return
        }
        expect(shown == nil && offered == [good.id], "\(name) needs explicit switch")
        switch verdict {
        case "limited":
            expect(state.kind == .limited, "\(name): expected restriction, got \(state.why)")
        case "paused":
            expect(state.kind == .dead && state.tag == "已暂停", "\(name): suspended")
        case "dead":
            expect(state.kind == .dead && !offered.contains(item.id), "\(name): should be dead, is \(state.kind) \(state.why)")
        case "arrears":
            expect(state.kind == .empty && !offered.contains(item.id), "\(name): should be out of money, is \(state.kind) \(state.why)")
        case "unconfirmed", "empty":
            expect(!state.usable && !state.broken && offered == [good.id] && state.tag == "没验证通过",
                   "\(name): should be unconfirmed, is \(state.kind) \(state.tag ?? "") \(state.why)")
        default:
            expect(state.usable, "\(name): should still be green, is \(state.kind) \(state.why)")
        }
    }

    static func main() async throws {
        let table = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))) as! [[String: Any]]
        let wire = try JSONSerialization.jsonObject(with: FileHandle.standardInput.readDataToEndOfFile()) as! [String: Any]

        // 1. The same words on both sides.
        let data = try JSONSerialization.jsonObject(with: Data(ReadVerdict.rawRules.utf8)) as! NSDictionary
        expect(data.isEqual(wire["rules"] as! NSDictionary), "shared rules differ")

        // 2. The same verdict for every row.
        for row in table {
            let status = row["status"] as! Int, body = row["body"] as? [String: Any] ?? [:]
            let read = ReadVerdict.read(status, body)
            let got = read.kind.rawValue
            if let why = row["why"] as? String { expect(read.why == why, "\(row["name"]!) expected \(why), got \(read.why)") }
            expect(got == row["expect"] as! String, "\(row["name"]!) \(status): table says \(row["expect"]!), phone says \(got)")
        }
        let rows = table.count
        print("table: \(rows) rows read")

        // The same generated documents go through both engines. Do not use the
        // Mac's observed result as the expectation on the phone.
        let properties = wire["properties"] as! [String: Any]
        let variants = properties["cases"] as! [[Any]]
        let mutations = properties["mutations"] as! Int, inverses = properties["inverses"] as! Int
        precondition(mutations > 0 && inverses > 0 && variants.count == mutations + inverses)
        var results = [ReadVerdict.Read]()
        for (index, test) in variants.enumerated() {
            let read = ReadVerdict.read(test[1] as! Int, test[2] as! [String: Any])
            results.append(read)
            let kind = read.kind
            let expected = test[3] as! String
            let passed = expected == "not-red" ? [.limited, .unconfirmed].contains(kind) : kind.rawValue == expected
            expect(passed, "property \(index) from \(test[0]): \(kind) instead of \(expected)")
        }
        let groups = properties["groups"] as! [[Int]]
        let moved = properties["moved"] as! Int
        precondition(moved > 0 && groups.count * 20 == moved)
        for pair in groups {
            let start = pair[0], end = pair[1]
            expect(end - start == 20 && results[start..<end].allSatisfy { $0 == results[start] },
                   "order or field changed verdict at \(start)")
        }
        print("property: \(moved) reordered or split; \(properties["positives"]!) positives, \(mutations) mutations, \(inverses) inverse, \(variants.count) total, \(properties["distinct"]!) distinct; Mac + Swift")

        // 3. What the Mac really sent after each row, judged by the phone.
        let now = ISO8601DateFormatter().string(from: Date())
        let good = try keyItem(["id": "beside", "kind": "api_key", "label": "b", "base_url": "https://api.anthropic.com",
                                "masked_key": "sk-a…side", "models": ["claude-sonnet-5"], "alive": ["at": now, "ok": true],
                                "usable": ["ok": true, "listed": true, "at": now]])
        func checkReason(_ row: [String: Any], _ item: KeyItem) {
            guard let why = row["why"] as? String else { return }
            if let title = ReadVerdict.scopeTitles[why] {
                expect(item.state.why == title && item.lastTry?.result == why, "\(row["name"]!) restriction label")
                expect(Simple.shown([item], want: .all, picked: item.id, held: item.id) == nil, "no implicit backup")
            } else if why.hasPrefix("paused") {
                let expected = "站点已暂停这把钥匙" + (why == "paused_resume" ? "，可到控制台恢复" : "")
                expect(item.state.why == expected, "\(row["name"]!) resume instructions")
            }
        }
        let official = wire["rows"] as! [[String: Any]]
        expect(official.count == rows, "official coverage")
        for (spec, row) in zip(table, official) {
            checkReason(spec, try keyItem(row["item"]!))
            check(try keyItem(row["item"]!), row["expect"] as! String, beside: good, "wire \(row["name"]!) \(row["status"]!)", grace: row["grace"] as! Bool)
        }
        let relays = wire["relay"] as! [[String: Any]]
        expect(relays.count == rows, "relay coverage")
        for (row,raw) in zip(table,relays) {
            let item = try keyItem(raw)
            checkReason(row, item)
            if row["expect"] as! String == "ok" {
                expect(item.alive?.ok == true && item.lastTry?.misses == 0, "valid relay read")
            } else {
                check(item, row["expect"] as! String, beside: good, "relay \(row["name"]!)", grace: row["grace"] as! Bool)
            }
        }
        let recovered = wire["recoveries"] as! [[String: Any]]
        let recoveryCount = table.filter { ($0["name"] as! String).hasPrefix("review4") && $0["expect"] as? String == "limited" }.count
        expect(recovered.count == recoveryCount && recoveryCount > 0, "all scoped review rows recovered")
        for raw in recovered {
            let restored = try keyItem(raw)
            expect(restored.state.usable && restored.lastTry?.misses == 0, "Mac scope recovery")
        }
        let seriesKinds = try (wire["sequence"] as! [[String: Any]]).map { try keyItem($0).state.kind }
        expect(seriesKinds == [.good,.good,.unverified,.unverified,.good,.dead,.dead,.good,.limited,.good], "Mac history to Swift")
        print("wire: \(rows) official and \(relays.count) relay rows plus history")

        // 4. The phone asking by itself meets the same answers the same way.
        final class Answer: @unchecked Sendable { var status = 200; var body = Data() }
        let answer = Answer(), list = Data(#"{"data":[{"id":"gpt-5"}]}"#.utf8)
        let checker = LocalCheck(fetch: { request in
            precondition(request.httpMethod == "GET" && request.httpBody == nil)
            if request.url!.path.contains("/billing/") { return (404,Data()) }
            if answer.status == 0 { throw VaultFault.network(-1004) }
            return (answer.status, answer.body)
        })
        let file = FileManager.default.temporaryDirectory.appending(path: "v43-" + UUID().uuidString + "/vault.bin")
        let vault = LocalVault(store: LocalStore(file: file, key: FixedKey(value: SymmetricKey(size: .bits256))), checker: checker)
        for row in table {
            let secret = "sk-" + UUID().uuidString.replacingOccurrences(of: "-", with: "")
            let made = try await vault.create(["kind": "api_key", "base_url": "https://api.openai.com/v1", "api_key": secret])
            try vault.authorize(id: made.id)
            answer.status = 200; answer.body = list
            _ = try await vault.check(id: made.id, what: ["usable"], model: nil)
            answer.status = row["status"] as! Int
            if let page = row["body"] as? String { answer.body = Data(page.utf8) }
            else { answer.body = try JSONSerialization.data(withJSONObject: row["body"] as! [String: Any]) }
            let after = try await vault.check(id: made.id, what: ["usable"], model: nil)
            check(after, row["expect"] as! String, beside: good, "phone \(row["name"]!) \(row["status"]!)", grace: row["grace"] as! Bool)
            checkReason(row, after)
            if (row["name"] as! String).hasPrefix("review4"), row["expect"] as? String == "limited" {
                let previousStatus = answer.status, previousBody = answer.body
                answer.status = 200; answer.body = list
                let restored = try await vault.check(id: made.id, what: ["usable"], model: nil)
                expect(restored.state.usable && restored.lastTry?.misses == 0, "phone scope recovery")
                answer.status = previousStatus; answer.body = previousBody
            }
            try await vault.delete(id: made.id)
            var relay = LocalItem()
            relay.url = "https://relay.example/v1"; relay.secret = UUID().uuidString
            let seed: [String: Any] = ["alive":["ok":true,"at":now],"models":["gpt-5"],
                                       "usable":["ok":true,"at":now,"models":[["name":"gpt-5","ms":150,"at":now]]]]
            relay.checked = try JSONSerialization.data(withJSONObject: seed)
            let reply = await checker.run(relay)
            relay.checked = try JSONSerialization.data(withJSONObject: LocalVault.merged(relay.checked, reply))
            let viewed = try relay.view()
            checkReason(row, viewed)
            if row["expect"] as! String == "ok" {
                expect(viewed.alive?.ok == true && viewed.lastTry?.misses == 0, "phone relay success")
            } else {
                check(viewed,row["expect"] as! String,beside:good,"phone relay \(row["name"]!)",grace:row["grace"] as! Bool)
            }
        }
        print("phone: every row through its own official and relay checks")

        // Replay sequential observations across encrypted-store reopenings.
        func step(_ code: Int, _ text: String) async throws -> KeyItem {
            answer.status = code; answer.body = Data(text.utf8)
            let reopened = LocalVault(store: LocalStore(file: sequenceFile, key: sequenceKey), checker: checker)
            return try await reopened.check(id: seqID, what: ["usable"], model: nil)
        }
        let sequenceFile = file.deletingLastPathComponent().appending(path: "round.bin")
        let sequenceKey = FixedKey(value: SymmetricKey(size: .bits256))
        let series = LocalVault(store: LocalStore(file: sequenceFile, key: sequenceKey), checker: checker)
        let seqID = try await series.create(["kind":"api_key", "base_url":"https://api.openai.com/v1",
                                             "api_key":"sk-" + UUID().uuidString]).id
        try series.authorize(id: seqID)
        let valid = #"{"data":[{"id":"gpt-5"}]}"#
        let first = try await step(0, "")
        expect(!first.state.usable && first.lastTry?.misses == 1, "first timeout")
        let start = try await step(200, valid), once = try await step(504, "{}")
        expect(once.state.usable && once.lastTry?.proof == start.alive?.at, "first failure retains proof")
        if let at = once.lastTry?.proof {
            expect(once.state(now: at.addingTimeInterval(7200)).usable && !once.state(now: at.addingTimeInterval(7201)).usable, "boundary")
        }
        let twice = try await step(504, "{}"), bad = try await step(200, "{}")
        expect(twice.state.kind == .unverified && bad.lastTry?.misses == 3 && !bad.state.usable, "two misses and invalid response")
        let restored = try await step(200, valid)
        expect(restored.state.usable && restored.lastTry?.misses == 0, "restored")
        let paused = try await step(401, #"{"message":"此 key 已暂停，请到控制台恢复"}"#)
        let still = try await step(503, "{}")
        expect(paused.state.why.contains("可到控制台恢复") && still.state.kind == .dead, "sticky pause")
        let cleared = try await step(200, valid)
        expect(cleared.state.usable, "successful authenticated list clears pause")

        let restricted = try await step(403, #"{"message":"API key is disabled for listing models"}"#)
        let again = try await step(200, valid)
        expect(restricted.state.kind == .limited && restricted.lastTry?.proof == cleared.lastTry?.proof, "scope retains prior proof")
        expect(again.state.usable && again.lastTry?.misses == 0, "authentication clears scope refusal")

        let accountCases: [(Int,String,String)] = [
            (200, #"{"success":false,"error":{"code":"invalid_api_key"},"data":{"usage":0}}"#, "dead"),
            (200, #"{"data":{}}"#, "unconfirmed"), (200, #"{"data":{"usage":true}}"#, "unconfirmed"),
            (200, #"{"data":{"usage":2,"ok":false}}"#, "unconfirmed"),
            (200, #"{"data":{"usage":0}}"#, "ok"), (503, "{}", "unconfirmed")]
        for (code, json, expected) in accountCases {
            var local = LocalItem()
            local.url = "https://openrouter.ai/api/v1"; local.secret = UUID().uuidString; local.tags = ["付费"]
            let remote = LocalCheck(fetch: { request in
                precondition(request.httpMethod == "GET" && request.httpBody == nil)
                if request.url!.path.hasSuffix("/key") { return (code,Data(json.utf8)) }
                if request.url!.path.hasSuffix("/models") { return (200,Data(valid.utf8)) }
                return (503,Data())
            })
            local.checked = try JSONSerialization.data(withJSONObject: await remote.run(local))
            let item = try local.view()
            expect((item.alive?.ok == true ? "ok" : item.state.kind == .dead ? "dead" : "unconfirmed") == expected,
                   "router account \(code) \(expected)")
        }
        let zero = try keyItem(["id":"zero", "kind":"api_key", "base_url":"https://api.siliconflow.cn/v1",
                                "models":["gpt-5"],"alive":["ok":true,"at":now],"quota":["state":"available","remaining":0,"unit":"CNY"]])
        expect(zero.state.why == "付费余额为 0，免费额度待确认", "unknown plan with zero balance")
        try await series.delete(id: seqID)
        try? FileManager.default.removeItem(at: file.deletingLastPathComponent())
        for line in failures.prefix(15) { FileHandle.standardError.write(Data((line + "\n").utf8)) }
        precondition(failures.isEmpty, "\(failures.count) disagreements")
        print("PASS v43: one table, the same conclusion on the Mac and on the phone")
    }
}
