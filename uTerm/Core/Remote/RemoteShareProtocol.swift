import Foundation

// 两台 Mac 互传剪贴板与拖放内容（文件、文件夹、截图）的线上格式。
//
// 拷贝时只告诉对方「有这几样东西」（`RemoteShareOffer`：名字、大小，不带路径），真有人粘贴或放下时才取内容。
// 内容不另造传输：走现成的文件请求（48/49）和 RDMA QP2 直传（79/80），只是路径写成 `RemoteSharePath`——
// 一个随机令牌加「第几样东西里的哪个文件」。令牌由持有内容（或暂存目录）的一方发，只在这条连接上有效，
// 换了剪贴板、关了桌面流、断了连接就作废；对端说不出、也用不了别的路径。
//
// 取内容、推内容都由主控端发起（文件请求和 QP2 直传本来就是这个方向）：
// - 被控端拷贝：被控端发 `offer` → 主控端有人粘贴时按令牌来读。
// - 主控端拷贝 / 拖进来：主控端发 `prepare` 要一个暂存目录的令牌 → 写进去 → `commit` 说明怎么用（粘贴、放到某处）。
// - 被控端上有人直接粘贴主控端那份（右键菜单、本机键鼠）：被控端发 `need`，主控端照上一条推过去，`commit(.fulfil)`。
// - 跨屏开着时（不用开画面）：主控端一拷贝就发过去，文字类小内容整份装在 `contents` 里，别的照上一条。两台 Mac 各自
//   连着对方，所以两个方向都由拷贝的那台的主控端发，被控端只管收（`RemoteClipboardSync` / `RemoteClipboardInbox`）。

/// 一样东西。不带路径。
nonisolated struct RemoteShareItem: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        case file, directory, image
        /// 放不进一条消息的文字、富文本（`RemoteClipboardContents` 打包成一个文件）。只发给认得 `clipboard-sync-v1` 的。
        case contents

        /// 剪贴板里的数据，不是磁盘上的文件：不受文件访问的开关管。
        var isData: Bool { self == .image || self == .contents }
    }

    var name: String
    var kind: Kind
    /// 文件的字节数；目录、还没读的图片是 0。
    var size: Int64 = 0
    /// 图片的类型（UTI）。
    var type: String? = nil
    /// `.contents` 里每个条目各有哪几种类型：粘贴之前就要报给系统。
    var layout: [[String]]? = nil
}

/// 一次拷贝的时刻：拷贝那台的 Unix 毫秒，和发出时已经过去了多久。
nonisolated struct RemoteCopyTime: Codable, Equatable, Sendable {
    var at: Int64
    var ago: Int64

    init(at: Int64) {
        self.at = at
        ago = max(0, Self.now() - at)
    }

    static func now() -> Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

    /// 按本机的钟算是什么时候。两台的钟差不多时就用它报的（两边拿同样的数比，结论才一致）；差得多就按「多久以前」算。
    func local(now: Int64 = RemoteCopyTime.now()) -> Int64 {
        let estimate = now &- min(max(0, ago), 1 << 50)
        return at.subtractingReportingOverflow(estimate).overflow || abs(at &- estimate) > 1_000 ? estimate : at
    }
}

/// 剪贴板里的文字、富文本、网址：每个条目几种表示，字节原样。
nonisolated struct RemoteClipboardContents: Codable, Equatable, Sendable {
    static let string = "public.utf8-plain-text"
    static let url = "public.url"
    /// 只带这几种；别的（App 自己的私有格式）对面也认不得。
    static let types = [string, "public.rtf", "public.html", url]
    /// 这么大以内拷贝时就整份发过去。
    static let inlineLimit = 1024 * 1024
    /// 再大就不同步了：内容要一直留在内存里等人粘贴。
    static let limit = 64 * 1024 * 1024
    static let maxItems = 1_000

    var items: [[String: Data]]

    var bytes: Int { items.reduce(0) { $0 + $1.values.reduce(0) { $0 + $1.count } } }
    var layout: [[String]] { items.map { $0.keys.sorted() } }

    static func isUsable(_ layout: [[String]]) -> Bool {
        !layout.isEmpty && layout.count <= maxItems && layout.allSatisfy { !$0.isEmpty && Set($0).isSubset(of: types) }
    }
}

nonisolated struct RemoteShareOffer: Codable, Equatable, Sendable {
    enum Origin: String, Codable, Sendable {
        /// 拷贝进了剪贴板。
        case clipboard
        /// 正在被拖着。
        case drag
    }

    /// 一次最多多少样（访达里一次选中的）。目录里的不算在内。
    static let maxItems = 10_000

    var token: UUID
    var origin: Origin
    var items: [RemoteShareItem]
    /// 一起拷贝、但读不了没报进来的有几样。
    var skipped: Int? = nil
    /// 什么时候拷贝的。有它 = 跨屏自动同步来的，两边都拷贝了时按它分先后。
    var copied: RemoteCopyTime? = nil
    /// 拖着它推过屏幕边缘来的：哪一次（`RemoteScreenBridgeDragEvent.relaySession`）。
    var bridge: UInt32? = nil

    /// 对端给的清单能不能用。
    var isUsable: Bool {
        guard !items.isEmpty, items.count <= Self.maxItems else { return false }
        // 图片、大段文字只会单独一样。
        guard items.allSatisfy({ !$0.kind.isData }) || items.count == 1 else { return false }
        return items[0].kind != .contents || RemoteClipboardContents.isUsable(items[0].layout ?? [])
    }

    var isImage: Bool { items.first?.kind == .image }
    /// 图片或大段文字：不是磁盘上的文件。
    var isData: Bool { items.first?.kind.isData == true }
    /// 已知的总字节数；有目录时偏小（目录里的要走一遍才知道）。
    var knownBytes: Int64 { items.reduce(0) { $0 &+ max(0, $1.size) } }
}

/// 主控端要往被控端放东西：先说清有哪几样、一共多大，换一个暂存目录的令牌。
nonisolated struct RemoteSharePrepare: Codable, Equatable, Sendable {
    var requestID: UUID
    var items: [RemoteShareItem]
    /// 全部字节数，目录里的也算上。被控端据此看磁盘放不放得下、限定最多写多少。
    var totalBytes: Int64
}

/// 内容都写进暂存目录了，说明怎么用。
nonisolated struct RemoteShareCommit: Codable, Equatable, Sendable {
    enum Action: Codable, Equatable, Sendable {
        /// 放进剪贴板，再替用户按一下 ⌘V。
        case paste
        /// 放到画面上的这个位置（归一化坐标）。
        case drop(x: Float, y: Float)
        /// 答 `need`：被控端上有人在等这份内容。
        case fulfil(requestID: UUID)
    }

    var token: UUID
    var action: Action
}

/// 96 号消息（`desktopShare`）。JSON，低频。`paste` / `drop` 的 `commit` 走桌面通道（要知道贴进哪扇窗口），其余走通道 0。
nonisolated enum RemoteShareMessage: Codable, Equatable, Sendable {
    /// 两个方向：我这边刚拷贝了（或正拖着）这几样东西。
    case offer(RemoteShareOffer)
    /// 两个方向：那一份不算数了（剪贴板又换了、拖放结束了）。
    case withdraw(token: UUID)
    /// 主控端 → 被控端：要一个暂存目录。
    case prepare(RemoteSharePrepare)
    /// 被控端 → 主控端：`prepare` 的回复。没有令牌就是不给，附原因。
    /// `requestID` 是某个令牌时：那个令牌不能再用了（门禁关了），或东西到了却没能粘贴，附原因。
    case prepared(requestID: UUID, token: UUID?, error: String?)
    /// 主控端 → 被控端：写完了，用吧。
    case commit(RemoteShareCommit)
    /// 主控端 → 被控端：这个令牌不用了。推的一半不传了：删掉已经写的；取的已经取完：令牌当场作废。
    case abandon(token: UUID)
    /// 被控端 → 主控端：这边有人在取你那份剪贴板。
    case need(requestID: UUID, token: UUID)
    /// 主控端 → 被控端：`need` 给不了。
    case unavailable(requestID: UUID)
    /// 主控端 → 被控端：你那边正拖着的东西我接过来了，结束你那边的拖放。
    case takeDrag(token: UUID)
    /// 主控端 → 被控端：我这边刚拷贝的文字类内容，整份都在这儿。只发给声明了 `clipboard-sync-v1` 的。
    case contents(RemoteClipboardContents, token: UUID, copied: RemoteCopyTime)

    /// 一条消息最多这么大：一万个长文件名约 2 MB，再大就是对端出错。
    static let maxPayloadBytes = 3_500_000

    func encoded() -> Data { RemoteJSON.encode(self) }

    init(decoding payload: Data) throws {
        guard payload.count <= Self.maxPayloadBytes else { throw RemoteProtocolError.malformedMessage }
        self = try RemoteJSON.decode(RemoteShareMessage.self, from: payload)
        switch self {
        case .offer(let offer):
            guard offer.isUsable else { throw RemoteProtocolError.malformedMessage }
        case .prepare(let request):
            guard !request.items.isEmpty, request.items.count <= RemoteShareOffer.maxItems,
                  request.totalBytes >= 0, request.totalBytes <= 1 << 50 else {
                throw RemoteProtocolError.malformedMessage
            }
        case .commit(let commit):
            if case .drop(let x, let y) = commit.action {
                guard x.isFinite, y.isFinite, (0...1).contains(x), (0...1).contains(y) else {
                    throw RemoteProtocolError.malformedMessage
                }
            }
        case .contents(let contents, _, _):
            guard RemoteClipboardContents.isUsable(contents.layout), contents.bytes <= RemoteClipboardContents.inlineLimit else {
                throw RemoteProtocolError.malformedMessage
            }
        case .withdraw, .prepared, .abandon, .need, .unavailable, .takeDrag:
            break
        }
    }
}

/// 文件请求里指代一次共享的路径：`/.uterm-share/<令牌>[/<条目>]`。条目的写法见 `RemoteShareEntryPath`。
/// 磁盘上没有这个目录；收到它的一方按令牌换成自己记着的东西，令牌不认得就拒绝，绝不当成普通路径去打开。
nonisolated struct RemoteSharePath: Equatable, Sendable {
    static let prefix = "/.uterm-share/"

    var token: UUID
    var entry: String?

    init(token: UUID, entry: String? = nil) {
        self.token = token
        self.entry = entry
    }

    static func matches(_ path: String?) -> Bool { path?.hasPrefix(prefix) == true }

    init?(_ path: String?) {
        guard let path, path.hasPrefix(Self.prefix) else { return nil }
        let rest = path.dropFirst(Self.prefix.count)
        guard rest.utf8.count >= 36, let token = UUID(uuidString: String(rest.prefix(36))) else { return nil }
        self.token = token
        let tail = rest.dropFirst(36)
        if tail.isEmpty {
            entry = nil
        } else {
            guard tail.first == "/", tail.count > 1 else { return nil }
            entry = String(tail.dropFirst())
        }
    }

    var encoded: String { Self.prefix + token.uuidString + (entry.map { "/" + $0 } ?? "") }
}
