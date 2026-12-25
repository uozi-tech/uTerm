import Foundation

/// Mac 这头：`agentd` 的消息排着等设备来取。同一轮的快照只留最新的一份，并且只发和上一份不同的那一段：快照是整轮的样子，
/// 每次都全发的话流量随回复长度平方增长，手机在外面用不起。
///
/// 流里每行开头一个字节：`M` 后面是完整的一条消息；`P` 后面是一个补丁 `{h, s, p, x, m}`：会话 `s` 上一份快照留前 `p` 个字节、
/// 后 `x` 个字节，中间换成 `m`，再套上消息的其余部分 `h`（`AgentdRelayExpander` 还原）。`seq` 按发出去的重新编。
nonisolated struct AgentdRelayOutbox {
    private struct Item {
        var message: [String: Any]
        /// 同一轮的快照：后来的顶掉还没发的。nil = 不能丢的消息。
        var updateOf: String?
    }

    private var items: [Item] = []
    /// 已经编好、还没发完的字节。
    private var pending = Data()
    private var sequence: UInt64 = 0
    /// 每个会话上一份发出去的快照。
    private var bases: [String: Data] = [:]

    var isEmpty: Bool { items.isEmpty && pending.isEmpty }
    /// 有不能等的（审批、一轮结束、答复）。
    var isUrgent: Bool { !pending.isEmpty || items.contains { $0.updateOf == nil } }

    mutating func push(_ message: [String: Any]) {
        guard message["type"] as? String == "turn.updated", let session = message["sessionId"] as? String else {
            items.append(Item(message: message))
            return
        }
        let turn = session + "/" + (message["turnId"] as? String ?? "")
        if let index = items.lastIndex(where: { $0.updateOf == turn }) {
            items[index].message = message
        } else {
            items.append(Item(message: message, updateOf: turn))
        }
    }

    /// 取下一段（没压缩的）。没有为 nil。
    mutating func take(limit: Int = RemoteAgentLimits.chunkBytes) -> Data? {
        while pending.count < limit, !items.isEmpty { pending.append(encode(items.removeFirst())) }
        guard !pending.isEmpty else { return nil }
        let chunk = Data(pending.prefix(limit))
        pending = Data(pending.dropFirst(limit))
        return chunk
    }

    private mutating func encode(_ item: Item) -> Data {
        sequence += 1
        var message = item.message
        message["seq"] = sequence
        if item.updateOf != nil, let session = message["sessionId"] as? String, let data = message["data"],
           let body = try? JSONSerialization.data(withJSONObject: data, options: [.sortedKeys, .withoutEscapingSlashes]) {
            message["data"] = nil
            let (prefix, suffix) = Self.common(bases[session] ?? Data(), body)
            bases[session] = body
            let middle = String(decoding: body.dropFirst(prefix).dropLast(suffix), as: UTF8.self)
            let patch: [String: Any] = ["h": message, "s": session, "p": prefix, "x": suffix, "m": middle]
            if let line = try? JSONSerialization.data(withJSONObject: patch, options: [.withoutEscapingSlashes]) {
                return Data("P".utf8) + line + Data("\n".utf8)
            }
        }
        let line = (try? JSONSerialization.data(withJSONObject: message, options: [.withoutEscapingSlashes])) ?? Data("{}".utf8)
        return Data("M".utf8) + line + Data("\n".utf8)
    }

    /// 两份开头、结尾各有多少字节一样。不切在一个字符中间。
    static func common(_ old: Data, _ new: Data) -> (prefix: Int, suffix: Int) {
        old.withUnsafeBytes { old in
            new.withUnsafeBytes { new in
                func isContinuation(_ index: Int) -> Bool { index < new.count && new[index] & 0xC0 == 0x80 }
                let shortest = min(old.count, new.count)
                var prefix = 0
                while prefix < shortest, old[prefix] == new[prefix] { prefix += 1 }
                while prefix > 0, isContinuation(prefix) { prefix -= 1 }
                var suffix = 0
                while suffix < shortest - prefix, old[old.count - 1 - suffix] == new[new.count - 1 - suffix] { suffix += 1 }
                while suffix > 0, isContinuation(new.count - suffix) { suffix -= 1 }
                return (prefix, suffix)
            }
        }
    }
}

/// 设备这头：把流还原成 `agentd` 原来的一行一条。
nonisolated struct AgentdRelayExpander {
    private var splitter = AgentdLineSplitter()
    private var bases: [String: Data] = [:]

    mutating func append(_ chunk: Data) throws -> [Data] {
        try splitter.append(chunk).map { try expand($0) }
    }

    private mutating func expand(_ line: Data) throws -> Data {
        let content = Data(line.dropFirst())
        switch line.first {
        case UInt8(ascii: "M"):
            return content
        case UInt8(ascii: "P"):
            guard let patch = try? JSONSerialization.jsonObject(with: content) as? [String: Any],
                  let header = patch["h"] as? [String: Any], let session = patch["s"] as? String, let middle = patch["m"] as? String,
                  let prefix = patch["p"] as? Int, let suffix = patch["x"] as? Int, prefix >= 0, suffix >= 0,
                  prefix + suffix <= bases[session]?.count ?? 0,
                  let rest = try? JSONSerialization.data(withJSONObject: header) else { throw AgentdWire.Failure.malformed }
            let base = bases[session] ?? Data()
            let body = Data(base.prefix(prefix)) + Data(middle.utf8) + Data(base.suffix(suffix))
            bases[session] = body
            return Data(#"{"data":"#.utf8) + body + Data(",".utf8) + rest.dropFirst()
        default:
            throw AgentdWire.Failure.malformed
        }
    }
}
