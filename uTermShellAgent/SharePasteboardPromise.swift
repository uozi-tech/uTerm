import AppKit
import Foundation

// 「粘贴时才取内容」的剪贴板条目由辅助程序来放。
//
// 系统向放剪贴板的进程要内容时，回调固定落在那个进程的主线程上，而且对方 App 一直卡着等（2026-12-22 探针：从后台线程放也一样；
// 要的一方最多等 120 秒）。由 uTerm 或远控进程自己放的话，取一个大文件期间窗口、画面、输入全停。辅助程序的主线程没有
// 别的事，让它去等：它把「有人来取」转给 uTerm，uTerm 在后台取好了再告诉它。等的时间有上限，取不完就先让对方 App
// 回来，不会一直卡着（见 `SharePasteboardPromiser.maxWait`）。

/// 主程序 / 远控进程 → 辅助程序：放一份什么。
nonisolated struct SharePromiseOffer: Codable, Equatable, Sendable {
    var token: UUID
    /// nil = 系统剪贴板；测试给具名的。
    var board: String?
    /// 几个文件条目。图片时为 0。
    var fileCount: Int
    /// 图片的类型（UTI）；nil = 是文件。
    var imageType: String?
    /// 大段文字：每个条目各有哪几种类型。
    var contentTypes: [[String]]? = nil
    var waitSeconds: Double
}

/// 有人来取了。
nonisolated struct SharePromiseRequest: Codable, Equatable, Sendable {
    var id: UUID
    var token: UUID
}

/// 取好了：各文件的位置（顺序和条目一致）；图片是一个存着原始数据的文件，大段文字是一个打包好的文件。
nonisolated struct SharePromiseResult: Codable, Equatable, Sendable {
    var paths: [String]
}

/// 主程序 → 辅助程序：读剪贴板里的内容。
///
/// 自动同步每次拷贝都要读一遍，而内容可能是那个 App 现做的（表格、修图软件），它卡住了读的一方就跟着卡。放在 uTerm 主线程上读，
/// 窗口会停；放在后台线程上读，会和主线程上用同一块剪贴板的 AppKit 撞上而闪退（`NSPasteboard` 的类型缓存不是线程安全的，
/// 2026-12-22 用例里撞出来的）。所以请辅助程序读。
nonisolated struct SharePasteboardRead: Codable, Equatable, Sendable {
    /// nil = 系统剪贴板；测试给具名的。
    var board: String?
    /// 读的必须还是这个版本。
    var change: Int
    /// 要哪几种，每个条目里有的都要。
    var types: [String]
    var maxItems: Int
}

nonisolated enum SharePasteboard {
    /// 盖在互传来的内容上的标记，值是令牌：看见它就知道不是用户刚拷贝的，不再发回去。
    static let marker = NSPasteboard.PasteboardType("com.uozi.uTerm.remote-share")
    /// 约定俗成的「别记录」标记：剪贴板管理工具看到它不来读，免得一拷贝就把内容全取了过来。
    static let transient = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")

    static func board(_ name: String?) -> NSPasteboard {
        name.map { NSPasteboard(name: NSPasteboard.Name($0)) } ?? .general
    }

    /// 放已经取好的文件。只放在本机：通用剪贴板会把它再送回对面那台，也会送到手机上。
    @discardableResult
    static func write(files: [URL], token: UUID, to board: NSPasteboard) -> Int {
        let count = board.prepareForNewContents(with: .currentHostOnly)
        let items = files.map { url -> NSPasteboardItem in
            let item = NSPasteboardItem()
            item.setString(url.absoluteString, forType: .fileURL)
            item.setString(token.uuidString, forType: marker)
            return item
        }
        board.writeObjects(items)
        return count
    }

    /// 放一张图片：原样的数据，另外总有一份 PNG（不少程序只认它）。
    @discardableResult
    static func write(image: Data, type: NSPasteboard.PasteboardType, token: UUID, to board: NSPasteboard) -> Int {
        let count = board.prepareForNewContents(with: .currentHostOnly)
        let item = NSPasteboardItem()
        item.setData(image, forType: type)
        if type != .png, let png = png(from: image) { item.setData(png, forType: .png) }
        item.setString(token.uuidString, forType: marker)
        board.writeObjects([item])
        return count
    }

    /// 放文字、富文本、网址：每个条目几种表示，字节原样。
    @discardableResult
    static func write(contents: [[String: Data]], token: UUID, to board: NSPasteboard) -> Int {
        let count = board.prepareForNewContents(with: .currentHostOnly)
        board.writeObjects(contents.map { held in
            let item = NSPasteboardItem()
            // 文字放在最前：有的 App 只看第一种类型。
            let text = NSPasteboard.PasteboardType.string.rawValue
            for type in held.keys.sorted(by: { $0 == text || ($1 != text && $0 < $1) }) {
                item.setData(held[type]!, forType: NSPasteboard.PasteboardType(type))
            }
            item.setString(token.uuidString, forType: marker)
            return item
        })
        return count
    }

    static func pack(_ contents: [[String: Data]]) -> Data? {
        try? PropertyListSerialization.data(fromPropertyList: contents, format: .binary, options: 0)
    }

    static func unpack(_ data: Data) -> [[String: Data]]? {
        (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [[String: Data]]
    }

    /// 打包成一个文件的那份。
    static func contents(at file: URL) -> [[String: Data]] { (try? Data(contentsOf: file)).flatMap(unpack) ?? [] }

    /// 各条目里要的那几种，字节原样。一种都没有、或已经换了别的回 nil。
    static func read(_ request: SharePasteboardRead) -> [[String: Data]]? {
        let board = board(request.board)
        guard board.changeCount == request.change else { return nil }
        let text = NSPasteboard.PasteboardType.string
        var items = (board.pasteboardItems ?? []).prefix(request.maxItems).compactMap { item -> [String: Data]? in
            let held = request.types.reduce(into: [String: Data]()) { held, type in
                let name = NSPasteboard.PasteboardType(type)
                guard item.types.contains(name) else { return }
                held[type] = name == text ? item.string(forType: text).map { Data($0.utf8) } : item.data(forType: name)
            }
            return held.isEmpty ? nil : held
        }
        // 老式 App 只放别种编码的文字，系统在整块剪贴板上替它转。
        if request.types.contains(text.rawValue), !items.contains(where: { $0[text.rawValue] != nil }), let string = board.string(forType: text) {
            if items.isEmpty { items = [[:]] }
            items[0][text.rawValue] = Data(string.utf8)
        }
        return items.isEmpty || board.changeCount != request.change ? nil : items
    }

    static func png(from data: Data) -> Data? {
        NSBitmapImageRep(data: data)?.representation(using: .png, properties: [:])
    }
}

/// 替主程序守着一份剪贴板条目。放、答系统的回调都在主线程；取好的结果从 XPC 线程交进来。
nonisolated final class SharePasteboardPromiser: @unchecked Sendable {
    static let maxWait: Double = 30
    /// 没取到之后这么久以内再来问的，算同一次粘贴里的其余条目，不再各取一遍；过了就重新放一份，再粘贴时重新去取。
    /// 有的工具一见剪贴板变了就自动来读，重新放又会引它再读一次：所以间隔越来越长，几次都没取到就不放了。
    static let retryDelays: [TimeInterval] = [1, 5, 30]

    private let offer: SharePromiseOffer
    private let lock = NSCondition()
    /// 挂着等「有人来取」的那一次回复。
    private var listener: (@Sendable (SharePromiseRequest?) -> Void)?
    private var asked: SharePromiseRequest?
    private var askedDelivered = false
    private var result: SharePromiseResult?
    /// 大段文字拆开后的样子：几种类型、几个条目要来问好几次，只拆一次。只在主线程上碰。
    private var unpacked: [[String: Data]]?
    /// 刚没取到，过一会儿重新放（见 `republish`）。
    private var failed = false
    private var failures = 0
    /// 等超时过：同一次粘贴里其余的条目不再各等一遍。
    private var gaveUp = false
    private var ended = false
    /// 放好时的版本号。只在主线程上碰。
    private var published = -1
    /// 系统不持有它，只记着地址：在系统说「不需要了」之前必须由这里留着（它也留着这里，到那时一起放掉）。
    private var provider: Provider?

    private let retryDelays: [TimeInterval]

    init(_ offer: SharePromiseOffer, retryDelays: [TimeInterval] = SharePasteboardPromiser.retryDelays) {
        self.offer = offer
        self.retryDelays = retryDelays
    }

    /// 在主线程上。回放好之后的版本号。
    func publish() -> Int {
        let board = SharePasteboard.board(offer.board)
        // 重新放时，清空的那一下系统就会跟旧的那个说「不需要了」：先不认它。
        letGoOfProvider()
        let count = board.prepareForNewContents(with: .currentHostOnly)
        published = count
        let imageType = offer.imageType.map { NSPasteboard.PasteboardType($0) }
        let provider = Provider(self)
        let items = (0..<max(1, offer.contentTypes?.count ?? (imageType == nil ? offer.fileCount : 1))).map { index -> NSPasteboardItem in
            let item = PromiseItem()
            item.position = index
            if let types = offer.contentTypes?[index] {
                item.setDataProvider(provider, forTypes: types.map { NSPasteboard.PasteboardType($0) })
            } else if let imageType {
                item.setDataProvider(provider, forTypes: imageType == .png ? [.png] : [imageType, .png])
            } else {
                item.setDataProvider(provider, forTypes: [.fileURL])
            }
            item.setString(offer.token.uuidString, forType: SharePasteboard.marker)
            item.setData(Data(), forType: SharePasteboard.transient)
            return item
        }
        self.provider = provider
        return board.writeObjects(items) ? count : -1
    }

    /// 在主线程上。没取到的那次，系统记下的是「这一条没有内容」，之后再粘贴不会再来问：得重新放一份。剪贴板已经换了别的就不放。
    private func republish() {
        lock.lock()
        let over = ended || result != nil
        failed = false
        lock.unlock()
        guard !over else { return }
        if SharePasteboard.board(offer.board).changeCount == published { _ = publish() } else { end() }
    }

    /// 在主线程上。系统不再需要这一份了：被别的拷贝顶掉，或每一条都来问过一遍。后一种里没取到的还要重新放，不算完。
    private func finished() {
        // 先不认它了：下面一读版本号，系统会把同一件事再说一遍，照旧走进来就没完没了，直到栈溢出。
        letGoOfProvider()
        let isOurs = SharePasteboard.board(offer.board).changeCount == published
        lock.lock()
        let retrying = failed || asked != nil
        lock.unlock()
        if !(isOurs && retrying) { end() }
    }

    /// 不认现在这个了。系统可能正在它的回调里，这一轮走完再放。
    private func letGoOfProvider() {
        guard let old = provider else { return }
        provider = nil
        DispatchQueue.main.async { withExtendedLifetime(old) {} }
    }

    /// 答系统的那个。每放一次换一个：旧的那份被顶掉时系统也会来说一声，不能当成是现在这份没了。
    private final class Provider: NSObject, NSPasteboardItemDataProvider {
        let owner: SharePasteboardPromiser
        init(_ owner: SharePasteboardPromiser) { self.owner = owner }

        // 系统固定在主线程上调。
        func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
            owner.provide(item, type)
        }

        func pasteboardFinishedWithDataProvider(_ pasteboard: NSPasteboard) {
            if owner.provider === self { owner.finished() }
        }
    }

    private final class PromiseItem: NSPasteboardItem {
        nonisolated(unsafe) var position = 0
    }

    /// 等下一次有人来取。没人来就一直挂着；被别的拷贝顶掉时回 nil。
    func nextRequest(_ reply: @escaping @Sendable (SharePromiseRequest?) -> Void) {
        lock.lock()
        if ended {
            lock.unlock()
            return reply(nil)
        }
        if let asked, !askedDelivered {
            askedDelivered = true
            lock.unlock()
            return reply(asked)
        }
        let old = listener
        listener = reply
        lock.unlock()
        old?(nil)
    }

    /// 取好了（nil = 取不到）。回 true：正等着的那个 App 拿到了；false：它已经等不及走了。
    func fulfill(_ requestID: UUID, _ value: SharePromiseResult?) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard asked?.id == requestID else { return false }
        result = value
        failed = value == nil
        asked = nil
        lock.broadcast()
        if value == nil {
            let delay = retryDelays.indices.contains(failures) ? retryDelays[failures] : nil
            failures += 1
            DispatchQueue.main.asyncAfter(deadline: .now() + (delay ?? 0)) { [weak self] in
                guard delay == nil else { self?.republish(); return }
                self?.end()
                self?.clearIfUntouched()
            }
        }
        defer { gaveUp = false }
        return !gaveUp
    }

    /// 不守了（主程序收回、换了新的一份）。
    func end() {
        lock.lock()
        ended = true
        let waiting = listener
        listener = nil
        lock.broadcast()
        lock.unlock()
        waiting?(nil)
    }

    /// 在主线程上。剪贴板里还是我们放的那份空头条目就清掉：留着它，别的 App 会以为有东西可粘。取过内容的不清。
    func clearIfUntouched() {
        let board = SharePasteboard.board(offer.board)
        lock.lock()
        let delivered = result != nil
        lock.unlock()
        if !delivered, published >= 0, board.changeCount == published { board.clearContents() }
    }

    private func waitForResult() -> SharePromiseResult? {
        lock.lock()
        if let result {
            lock.unlock()
            return result
        }
        guard !ended, !failed, !gaveUp else {
            lock.unlock()
            return nil
        }
        var deliver: (@Sendable (SharePromiseRequest?) -> Void)?
        let request = asked ?? SharePromiseRequest(id: UUID(), token: offer.token)
        if asked == nil {
            asked = request
            deliver = listener
            askedDelivered = listener != nil
            listener = nil
        }
        if let deliver {
            lock.unlock()
            deliver(request)
            lock.lock()
        }
        let deadline = Date().addingTimeInterval(min(Self.maxWait, max(0, offer.waitSeconds)))
        while result == nil, !failed, !ended {
            guard lock.wait(until: deadline) else {
                gaveUp = true
                break
            }
        }
        defer { lock.unlock() }
        return result
    }

    private func provide(_ item: NSPasteboardItem, _ type: NSPasteboard.PasteboardType) {
        guard let result = waitForResult() else { return }
        if offer.contentTypes != nil {
            if unpacked == nil { unpacked = result.paths.first.map { SharePasteboard.contents(at: URL(fileURLWithPath: $0)) } }
            let index = (item as? PromiseItem)?.position ?? 0
            if let unpacked, unpacked.indices.contains(index), let data = unpacked[index][type.rawValue] { item.setData(data, forType: type) }
            return
        }
        if offer.imageType != nil {
            guard let path = result.paths.first, let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return }
            if type.rawValue == offer.imageType {
                item.setData(data, forType: type)
            } else if let png = SharePasteboard.png(from: data) {
                item.setData(png, forType: type)
            }
            return
        }
        let index = (item as? PromiseItem)?.position ?? 0
        guard result.paths.indices.contains(index) else { return }
        item.setString(URL(fileURLWithPath: result.paths[index]).absoluteString, forType: type)
    }
}

/// 辅助程序里的登记处：同一时刻每块剪贴板只守一份。
nonisolated final class SharePasteboardPromises: @unchecked Sendable {
    private let lock = NSLock()
    private var current: [UUID: SharePasteboardPromiser] = [:]

    func publish(_ offer: SharePromiseOffer, reply: @escaping @Sendable (Int) -> Void) {
        let promiser = SharePasteboardPromiser(offer)
        lock.withLock { current[offer.token] = promiser }
        // 要内容的回调走主 RunLoop，放也在主线程上：辅助程序的 Info.plist 因此写着 RunLoopType = NSRunLoop。
        DispatchQueue.main.async { reply(promiser.publish()) }
    }

    func nextRequest(token: UUID, reply: @escaping @Sendable (SharePromiseRequest?) -> Void) {
        guard let promiser = lock.withLock({ current[token] }) else { return reply(nil) }
        promiser.nextRequest { [weak self] request in
            // 同一份可能又放了一遍，别把新的那个划掉。
            if request == nil {
                self?.lock.withLock { if self?.current[token] === promiser { self?.current[token] = nil } }
            }
            reply(request)
        }
    }

    func fulfill(token: UUID, request: UUID, _ result: SharePromiseResult?) -> Bool {
        lock.withLock { current[token] }?.fulfill(request, result) ?? false
    }

    func withdraw(token: UUID) {
        guard let promiser = lock.withLock({ current.removeValue(forKey: token) }) else { return }
        promiser.end()
        DispatchQueue.main.async { promiser.clearIfUntouched() }
    }
}
