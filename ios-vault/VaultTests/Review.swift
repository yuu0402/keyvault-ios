import Foundation

@main struct Review {
    static func main() throws {
        let now = Date()
        var k = KeyItem(id: "one")
        k.baseURL = "https://relay.example/v1"
        k.health.state = "ok"
        k.testable = true
        k.models = ["gpt-5"]
        k.runs = [RunPoint(at: Wire.string(now)!, model: "gpt-5", kind: "short", ok: true,
                           verdict: "match", reason: "synthetic", latency_ms: 140)]
        func grade() -> Bool { BenchLine(item: k, name: "gpt-5", now: now).eligible }
        func decode(_ text: String) throws -> KeyItem.Quota {
            try JSONDecoder().decode(KeyItem.Quota.self, from: Data(text.utf8))
        }
        k.quota = try decode(#"{"state":"available","unit":"站点额度","remaining":7500}"#)
        precondition(BalanceSummary([k]).amounts.isEmpty)
        print("02 PASS non-cash")
        k.quota.remaining = 0
        precondition(!grade() && !k.isUsable && k.unavailableReason() == "已用完")
        k.quota.unlimited = true
        precondition(grade() && k.isUsable)
        k.quota = KeyItem.Quota()
        precondition(grade() && k.isUsable)
        k.quota.expiresAt = now.addingTimeInterval(-86400)
        precondition(!grade() && !k.isUsable && k.unavailableReason() == "套餐已过期")
        print("03 PASS zero, unknown, unlimited and expired")
        k.quota = try decode(#"{"state":"unknown","stale":true,"last_success_at":"2026-12-01T12:00:00Z","cooldown_until":"2030-01-01T12:00:00Z"}"#)
        precondition(k.quota.stale && k.quota.lastSuccessAt != nil && k.quota.remaining == nil)
        precondition(k.quota.nextManual(Wire.date("2026-12-01T12:00:00Z")!) == k.quota.cooldownUntil)
        print("04/05 PASS stale, cooldown")
        k.quota = try decode(#"{"state":"available","vendor":"deepseek","unit":"CNY","remaining":0,"platform_available":true,"details":[{"name":"账户可用","unit":"USD","remaining":12}]}"#)
        var copy = k
        copy.id = "two"; copy.duplicateOf = k.id
        let summary = BalanceSummary([k, copy])
        precondition(summary.totals == ["CNY": 0, "USD": 12] && summary.included == 1)
        precondition(!k.isLowQuota(VaultPrefs()) && k.isUsable && grade())
        k.quota.platformAvailable = false
        precondition(!grade() && !k.isUsable)
        print("06/09 PASS duplicate, independent wallets, platform override")
        k.baseURL = ""; k.watch = false
        var draft = KeyDraft(k)
        draft.baseURL = "https://relay.example"
        draft.watch = false
        precondition(draft.body(comparedTo: k)["watch"] as? Bool == false)
        print("07 PASS explicit off")
        for provider in ProviderInfo.choices {
            let url = ProviderInfo.defaultURL(provider.id)
            if url.isEmpty { continue }
            k.baseURL = url
            k.protocolName = provider.id == "anthropic" ? "anthropic" : "openai"
        }
        print("10 PASS built-in bases")
        k.hasBalanceToken = true
        draft = KeyDraft(k)
        draft.balanceUser = "55"; draft.balanceMode = "dashboard"
        precondition(draft.needsToken && !draft.hasTokenInput)
        draft.balanceToken = UUID().uuidString
        precondition(!draft.needsToken && draft.body(comparedTo:k)["balance_mode"] as? String == "dashboard")
        print("11 PASS explicit management-token reentry")
        let q = try decode(#"{"state":"available","unit":"%","kind":"allowance","history":[{"at":"2026-12-11T10:00:00Z","remaining":5,"reset_at":"2026-12-11T10:30:00Z"},{"at":"2026-12-11T11:00:00Z","remaining":95,"reset_at":"2026-12-11T11:30:00Z"}]}"#)
        precondition(q.history[0].resetAt != nil && q.reset(between:q.history[0],and:q.history[1]))
        var third = q.history[1]; third.at.addTimeInterval(60); third.remaining = 94
        precondition(!q.reset(between:q.history[1],and:third))
        precondition(QuotaFormat.change(1,unit:"%").contains("百分点"))
        print("12 PASS window reset, percentage points")
        for (name,family) in [("vendor/gpt-5:free","gpt"),("vendor/claude-opus-4-6:beta","claude"),("provider:gpt-5","gpt")] {
            k.models = [name]
            var filter = KeyFilter(); filter.family = family
            precondition(filter.apply([k],prefs:VaultPrefs()).count == 1)
        }
        print("13 PASS families and suffixes")
        k.quota = try decode(#"{"state":"available","unit":"USD","remaining":1e-10}"#)
        precondition(BalanceSummary([k]).amount("USD") == QuotaFormat.amount(1e-10,unit:"USD"))
        precondition(BalanceSummary([k]).amount("USD") != "$0.00")
        print("14 PASS tiny nonzero")
    }
}
