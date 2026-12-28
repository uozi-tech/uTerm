import Foundation
import Observation
import WebKit

/// 用户填过的 tolo 服务器（docs/tolo-servers.md）。每台的网页数据单独存一份，和本机的 Tolo、别的服务器都不通。
/// 这里只记地址和登没登录；登录凭据在那份网页数据里，uTerm 不读也不存密码。
@MainActor @Observable
final class ToloServers {
    nonisolated struct Server: Codable, Identifiable, Equatable, Sendable {
        /// 也是网页数据的标识。
        var id = UUID()
        var origin: URL
        var isSignedIn = false
        var name: String { ToloServers.name(of: origin) }
    }

    nonisolated enum AddressError: Error { case invalid, needsHTTPS }

    static let shared = ToloServers(defaults: .standard)
    nonisolated static let official = URL(string: "https://tolo.uozi.com")!
    nonisolated static let loginCookie = "tolo_session"

    private(set) var all: [Server]
    /// 变了告诉本机 Tolo 的界面，头像菜单里要列。
    @ObservationIgnored var onChange: () -> Void = {}
    /// 开着的窗口里的网页，退出登录前要先收掉。
    @ObservationIgnored var pages: [UUID: ToloServerPage] = [:]
    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults) {
        self.defaults = defaults
        all = defaults.data(forKey: DefaultsKey.toloServers).flatMap { try? JSONDecoder().decode([Server].self, from: $0) } ?? []
    }

    /// 同一个地址只有一台。
    func add(_ origin: URL) -> Server {
        if let known = all.first(where: { $0.origin == origin }) { return known }
        let server = Server(origin: origin)
        all.append(server)
        save()
        return server
    }

    func setSignedIn(_ id: UUID, _ value: Bool) {
        guard let i = all.firstIndex(where: { $0.id == id }), all[i].isSignedIn != value else { return }
        all[i].isSignedIn = value
        save()
    }

    /// 退出登录：告诉服务器这次登录作废，再清掉这一台在这台 Mac 上的全部网页数据。连不上服务器也照样清。
    func signOut(_ id: UUID) async {
        guard let server = all.first(where: { $0.id == id }) else { return }
        all.removeAll { $0.id == id }
        save()
        pages.removeValue(forKey: id)?.close()
        let store = WKWebsiteDataStore(forIdentifier: id)
        let cookies = await store.httpCookieStore.allCookies().filter { $0.name == Self.loginCookie }
        if !cookies.isEmpty { await ToloServerSignIn(origin: server.origin).signOut(cookies) }
        await store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast)
    }

    private func save() {
        defaults.set(try? JSONEncoder().encode(all), forKey: DefaultsKey.toloServers)
        onChange()
    }

    // MARK: 地址

    /// 只留协议、主机和端口。没写协议的当 https；http 只收本机和局域网里的，用之前另外提醒（`isPlain`）。
    nonisolated static func address(_ text: String) throws(AddressError) -> URL {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parts = URLComponents(string: text.contains("://") ? text : "https://" + text), let scheme = parts.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = parts.host?.lowercased(), !host.isEmpty, parts.user == nil, parts.password == nil else { throw .invalid }
        if scheme == "http", !isLocal(host) { throw .needsHTTPS }
        var origin = URLComponents()
        origin.scheme = scheme
        origin.host = host
        origin.port = parts.port == (scheme == "https" ? 443 : 80) ? nil : parts.port
        guard let url = origin.url else { throw .invalid }
        return url
    }

    nonisolated static func isPlain(_ origin: URL) -> Bool { origin.scheme == "http" }

    nonisolated static func name(of origin: URL) -> String { (origin.host() ?? "") + (origin.port.map { ":\($0)" } ?? "") }

    nonisolated static func isLocal(_ host: String) -> Bool {
        let host = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if host.contains(":") { return host == "::1" || ["fe8", "fe9", "fea", "feb", "fc", "fd"].contains { host.hasPrefix($0) } }
        let numbers = host.split(separator: ".", omittingEmptySubsequences: false).map { UInt8($0) }
        if numbers.count == 4, let a = numbers[0], let b = numbers[1], numbers[2] != nil, numbers[3] != nil {
            return a == 127 || a == 10 || a == 192 && b == 168 || a == 172 && (16...31).contains(b) || a == 169 && b == 254
        }
        return host == "localhost" || host.hasSuffix(".local")
    }
}
