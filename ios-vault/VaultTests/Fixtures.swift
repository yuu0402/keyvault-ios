import Foundation

/// Older fixtures say nothing about when or what was listed. This reads them as "verified just now, and the site
/// lists what has answered", which is what they meant. Fields a fixture does give are left as they are.
func freshened(_ text: String) -> Data {
    var item = try! JSONSerialization.jsonObject(with: Data(text.utf8)) as! [String: Any]
    let now = ISO8601DateFormatter().string(from: Date())
    if item["alive"] == nil { item["alive"] = ["at": now, "ok": true] }
    var named: [String] = []
    if var usable = item["usable"] as? [String: Any] {
        for field in ["models", "history"] {
            guard var rows = usable[field] as? [[String: Any]] else { continue }
            for i in rows.indices {
                if field == "models" && rows[i]["at"] == nil { rows[i]["at"] = now }
                if let name = rows[i]["name"] as? String { named.append(name) }
            }
            usable[field] = rows
        }
        item["usable"] = usable
    }
    if var stability = item["stability"] as? [String: Any], var rows = stability["models"] as? [[String: Any]] {
        for i in rows.indices where rows[i]["at"] == nil { rows[i]["at"] = now }
        stability["models"] = rows
        item["stability"] = stability
    }
    if item["models"] == nil && !named.isEmpty { item["models"] = named }
    return try! JSONSerialization.data(withJSONObject: item)
}
