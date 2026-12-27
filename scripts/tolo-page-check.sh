#!/usr/bin/env bash
# 内嵌 Tolo 的网页对着真的后端跑一遍：登录、快捷键归属（⌘W ⌘N ⌘D ⌘K ⌘B）、释放和重新加载。
# 窗口在屏幕外，不抢前台；临时的主目录和数据目录，不登记任何东西。先跑 scripts/build-tolo.sh。
set -euo pipefail

cd "$(dirname "$0")/.."
[ -x build/tolo/uterm-tolo ] || { echo "先跑 scripts/build-tolo.sh" >&2; exit 1; }
work="$(mktemp -d /tmp/uterm-tolo.XXXXXX)"
trap 'pkill -f -- "--data $work/" 2>/dev/null && sleep 3; rm -rf "$work"' EXIT
mkdir "$work/home"
cat > "$work/main.swift" <<'SWIFT'
import AppKit
import WebKit

let data = URL(fileURLWithPath: CommandLine.arguments[1])
let app = NSApplication.shared
app.setActivationPolicy(.prohibited)

/// 菜单里和 uTerm 一样有这几个键；记下哪些真的到了菜单。
final class Target: NSObject {
    var hits: [String] = []
    @objc func hit(_ item: NSMenuItem) { hits.append(item.keyEquivalent) }
}
let target = Target(), menu = NSMenu(), item = NSMenuItem(), file = NSMenu(title: "File")
for key in ["w", "n", "d", "k", "b"] { file.addItem(withTitle: key, action: #selector(Target.hit(_:)), keyEquivalent: key).target = target }
item.submenu = file
menu.addItem(item)
app.mainMenu = menu

var failed = false
func check(_ ok: Bool, _ what: String) { print(ok ? "ok   \(what)" : "FAIL \(what)"); if !ok { failed = true } }
func wait(_ seconds: Double = 20, _ done: () async -> Bool) async -> Bool {
    let end = Date().addingTimeInterval(seconds)
    while await !done() {
        if Date() > end { return false }
        try? await Task.sleep(for: .milliseconds(50))
    }
    return true
}

/// 窗口在屏幕外，关掉遮挡检测，不然动画不走。只在这个脚本里用。
func keepAnimating(_ web: WKWebView) {
    let selector = Selector(("_setWindowOcclusionDetectionEnabled:"))
    guard web.responds(to: selector) else { return }
    unsafeBitCast(web.method(for: selector), to: (@convention(c) (AnyObject, Selector, Bool) -> Void).self)(web, selector, false)
}

Task { @MainActor in
    var connects = 0
    let store = WKWebsiteDataStore.nonPersistent()
    let login = ToloLogin(cookies: store.httpCookieStore) {
        connects += 1
        return .init(origin: URL(string: try String(contentsOf: data.appending(path: "address"), encoding: .utf8))!,
                     key: try String(contentsOf: data.appending(path: "data/standalone.key"), encoding: .utf8))
    }
    let page = ToloPage(make: {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = store
        configuration.userContentController.addScriptMessageHandler(login, contentWorld: .page, name: "toloSession")
        let web = ToloWebView(frame: .zero, configuration: configuration)
        keepAnimating(web)
        return web
    }, load: { web in
        if let origin = try? await login.signIn() { web.load(URLRequest(url: origin.appending(path: "/workspace"))) }
    })
    let window = NSWindow(contentRect: NSRect(x: -5000, y: -5000, width: 1200, height: 800), styleMask: [.titled], backing: .buffered, defer: false)
    window.contentView = page
    window.orderBack(nil)
    page.setShown(true)

    func js(_ text: String) async -> String {
        (try? await page.web?.callAsyncJavaScript("return String(\(text))", arguments: [:], in: nil, contentWorld: .page) as? String) ?? "nil"
    }
    func press(_ key: String, _ code: UInt16, _ modifiers: NSEvent.ModifierFlags = .command) {
        let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime,
                                     windowNumber: window.windowNumber, context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: code)!
        _ = window.performKeyEquivalent(with: event) || menu.performKeyEquivalent(with: event)
    }
    /// 左边那一栏在不在。
    func hasSidebar() async -> Bool {
        await js("[...document.querySelectorAll('*')].some(e => { const r = e.getBoundingClientRect(); return r.left < 5 && r.width > 250 && r.width < 420 && r.height > 500 })") == "true"
    }
    let ready = "Boolean(window.toloPage) && document.body.innerText.length > 40"

    check(await wait { await js(ready) == "true" }, "登录后打开工作区")
    connects = 0
    async let one = login.signIn()
    async let two = login.signIn()
    _ = try? await (one, two)
    check(connects == 1, "同时登录合成一次")

    try? await Task.sleep(for: .seconds(1))
    window.makeFirstResponder(page.web)
    press("w", 13)
    press("n", 45)
    check(target.hits == ["w", "n"], "⌘W ⌘N 归 uTerm")
    target.hits = []
    press("d", 2)
    let before = await hasSidebar()
    press("b", 11)
    let closed = await wait(5) { await !hasSidebar() }
    press("b", 11)
    let opened = await wait(5) { await hasSidebar() }
    check(before && closed && opened, "⌘B 收起、展开 Tolo 的侧栏")
    let text = await js("document.body.innerText")
    press("k", 40)
    check(await wait(5) { await js("document.body.innerText") != text }, "⌘K 打开 Tolo 的搜索")
    check(target.hits.isEmpty, "⌘D ⌘B ⌘K 不到 uTerm 的菜单 \(target.hits)")

    page.setShown(false)
    let released = await page.release()
    check(released == .released && page.web == nil, "释放 \(released)")
    page.setShown(true)
    check(await wait { await js(ready) == "true" }, "重新加载")
    exit(failed ? 1 : 0)
}
app.run()
SWIFT
swiftc -swift-version 5 -default-isolation MainActor -enable-upcoming-feature NonisolatedNonsendingByDefault -o "$work/check" "$work/main.swift" \
    uTerm/Features/Tolo/Tolo{Login,Page,AttentionFeed}.swift uTermShellAgent/ToloReport.swift 2>&1 | { grep error: || true; }
CFFIXED_USER_HOME="$work/home" build/tolo/uterm-tolo --data "$work/data" --ports 28380-28389 --computer check > "$work/log" 2>&1 &
for _ in $(seq 300); do [ -f "$work/data/address" ] && break; sleep 0.1; done
"$work/check" "$work/data"
