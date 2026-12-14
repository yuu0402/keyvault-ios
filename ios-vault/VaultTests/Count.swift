import Foundation

@main struct Count {
    static func main() throws {
        let items = try JSONDecoder().decode([KeyItem].self, from: FileHandle.standardInput.readDataToEndOfFile())
        let keys = Shelf.keys(items)
        precondition(items.map(\.id) == keys.map(\.id))
        let result = keys.map { item -> [String] in
            let state = item.state
            let reason: String
            switch state.tag {
            case "过期了": reason = "已过期"
            case "已暂停": reason = "站点暂停"
            case "失效": reason = "钥匙失效"
            default: reason = "非明确拒绝"
            }
            return [Shelf.bucket(state).title, reason]
        }
        FileHandle.standardOutput.write(try JSONEncoder().encode(result))
    }
}
