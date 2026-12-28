import Foundation

/// 服务器的网页能去哪。它是别人的页面：留在自己的地址里，链接交给浏览器，别的 App 的链接（含 `uterm://`）一律不理。
nonisolated enum ToloServerRules {
    enum Decision: Equatable {
        case allow
        /// 在浏览器里打开。
        case browser
        /// 第三方登录：换成在浏览器里登（`ToloServerSignIn`）。这里的网页直接过去，有的平台会拒绝，也看不到真的地址栏。
        case signIn(provider: String)
        /// 不是用户点的，整页要去别处：停下来说明。
        case blocked
        case ignore
    }

    static func decide(_ url: URL, isMainFrame: Bool, isUserLink: Bool, origin: URL) -> Decision {
        switch url.scheme?.lowercased() ?? "" {
        case "http", "https":
            if isSame(url, origin) || !isMainFrame { return .allow }
            if let provider = provider(in: url, origin: origin) { return .signIn(provider: provider) }
            return isUserLink ? .browser : .blocked
        case "about", "blob", "data": return isMainFrame && url.absoluteString != "about:blank" ? .ignore : .allow
        case "mailto": return isUserLink ? .browser : .ignore
        default: return .ignore
        }
    }

    static func isSame(_ url: URL, _ origin: URL) -> Bool {
        func port(_ url: URL) -> Int? { url.port ?? (url.scheme?.lowercased() == "https" ? 443 : 80) }
        return url.scheme?.lowercased() == origin.scheme && url.host()?.lowercased() == origin.host()?.lowercased() && port(url) == port(origin)
    }

    /// 登录平台的地址里写着登完回哪：回这台服务器的 `/api/auth/oauth/<平台>/callback` 才算。
    private static func provider(in url: URL, origin: URL) -> String? {
        guard url.scheme == "https" || ToloServers.isLocal(url.host() ?? ""), let back = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "redirect_uri" })?.value.flatMap(URL.init(string:)),
              isSame(back, origin) else { return nil }
        let path = back.pathComponents // ["/", "api", "auth", "oauth", 平台, "callback"]
        guard path.count == 6, Array(path[1...3]) == ["api", "auth", "oauth"], path[5] == "callback", path[4].allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else { return nil }
        return path[4]
    }

    /// 网页里的脚本、框架碰不到这台 Mac 上的服务，包括本机的 Tolo。服务器自己就在本机的，只放行它自己。
    static func contentRules(origin: URL) -> String {
        let blocked = [#"^[a-z]+://localhost[:/]"#, #"^[a-z]+://[^/]*\.localhost[:/]"#, #"^[a-z]+://127\.[0-9.]+[:/]"#, #"^[a-z]+://0\.0\.0\.0[:/]"#, #"^[a-z]+://\[::"#]
        var rules: [[String: Any]] = blocked.map { ["trigger": ["url-filter": $0], "action": ["type": "block"]] }
        let host = NSRegularExpression.escapedPattern(for: (origin.host() ?? "").contains(":") ? "[\(origin.host() ?? "")]" : origin.host() ?? "")
        let port = origin.port.map { ":\($0)" } ?? ""
        for scheme in origin.scheme == "https" ? ["https", "wss"] : ["http", "ws"] {
            rules.append(["trigger": ["url-filter": "^\(scheme)://\(host)\(port)/"], "action": ["type": "ignore-previous-rules"]])
        }
        return (try? JSONSerialization.data(withJSONObject: rules)).map { String(decoding: $0, as: UTF8.self) } ?? ""
    }
}
