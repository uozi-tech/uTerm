import AppKit
import SwiftUI
import UDesignKit

/// 远程桌面窗口里的「打开 App」面板：像聚焦一样浮在画面上方，打字搜那台 Mac 上装着的 App，↑↓ 选、回车打开。
///
/// 颜色跟 App 的日间 / 夜间主题走，不跟它所在的窗口：远程桌面窗口固定是深色的（见 `RemoteDesktopDarkWindowAppearance`）。
///
/// 打开后那台 Mac 回来一个窗口，交给 `onOpen`（换成只看它）。没有窗口的 App（菜单栏小工具）留在面板里说明。
struct RemoteAppLauncherPanel: View {
    @Bindable var launcher: RemoteAppLauncher
    let onChoose: (RemoteDesktopApp) -> Void
    let onClose: () -> Void

    private static let rowSpacing: CGFloat = 1
    /// 读 `NSApp` 的外观：主题设置写在它上面（`AppAppearanceSync`），「跟随系统」时它就是系统的。
    @State private var isDark = Self.appIsDark
    @FocusState private var searchFocused: Bool
    /// 只有键盘移动选中项时才滚动列表，鼠标指到哪儿不滚。
    @State private var scrollTarget: String?

    var body: some View {
        VStack(spacing: 0) {
            header
            if let app = launcher.launching {
                Rectangle().fill(UD.border).frame(height: 1)
                waiting(app)
            } else if !launcher.results.isEmpty {
                Rectangle().fill(UD.border).frame(height: 1)
                list
            }
            if let status {
                Rectangle().fill(UD.border).frame(height: 1)
                status
                    .font(UD.font(12)).foregroundStyle(UD.text2)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16).padding(.vertical, 10)
            }
        }
        .frame(maxWidth: 520)
        .background(UD.overlay, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .shadow(color: .black.opacity(isDark ? 0.45 : 0.25), radius: 24)
        .environment(\.colorScheme, isDark ? .dark : .light)
        .onReceive(NSApp.publisher(for: \.effectiveAppearance)) { _ in isDark = Self.appIsDark }
        .onExitCommand(perform: onClose)
        .task {
            // 等面板进了窗口再要焦点：同一轮事件里要会被刚点过的按钮抢回去（同 `UDCommandPalette`）。
            await Task.yield()
            searchFocused = true
            await launcher.load()
        }
    }

    private static var appIsDark: Bool {
        NSApp.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(UD.text3)
            TextField("", text: $launcher.query, prompt: Text("搜索 App").foregroundStyle(UD.text4))
                .textFieldStyle(.plain)
                .font(.system(size: 18))
                .foregroundStyle(UD.text)
                .focused($searchFocused)
                .onSubmit { if let app = launcher.selected { onChoose(app) } }
                .onKeyPress(.upArrow) { move(-1) }
                .onKeyPress(.downArrow) { move(1) }
                .accessibilityLabel(Text("搜索 App"))
                .accessibilityAddTraits(.isSearchField)
            if launcher.isLoading {
                ProgressView().controlSize(.small)
            }
        }
        .padding(.horizontal, 16)
        .frame(height: 52)
    }

    private var list: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: Self.rowSpacing) {
                    ForEach(launcher.results) { app in
                        RemoteAppLauncherRow(app: app, icon: launcher.icons[app.id], selected: app.id == launcher.selectedID) {
                            launcher.selectedID = app.id
                            onChoose(app)
                        }
                        .id(app.id)
                        .onAppear { launcher.needIcon(app) }
                    }
                }
                .padding(6)
            }
            // 结果少时面板跟着收矮。
            .frame(height: min(320, CGFloat(launcher.results.count) * (RemoteAppLauncherRow.height + Self.rowSpacing) + 12))
            .onChange(of: scrollTarget) { _, id in if let id { proxy.scrollTo(id) } }
            .onChange(of: launcher.query) { _, _ in
                scrollTarget = nil
                if let first = launcher.results.first { proxy.scrollTo(first.id, anchor: .top) }
            }
        }
    }

    /// 等那台 Mac 把窗口拿出来（快的不到一秒，大 App 十几秒）：整块换掉列表。留着列表、只把它变灰，看着像卡死了。
    /// 进度条是 Core Animation 画的，主线程忙的时候也照样动。
    private func waiting(_ app: RemoteDesktopApp) -> some View {
        VStack(spacing: 14) {
            if let icon = launcher.icons[app.id] {
                icon.resizable().interpolation(.high).frame(width: 56, height: 56).accessibilityHidden(true)
            }
            Text("正在打开 \(app.name)…").font(UD.font(13.5, weight: .medium)).foregroundStyle(UD.text).lineLimit(1)
            UDIndeterminateBar().frame(width: 160)
            UDButton(title: String(localized: "取消"), style: .secondary) { launcher.cancelLaunch() }
                .padding(.top, 4)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 26)
    }

    /// 列表下面那一行：打不开的原因、没搜到。
    private var status: Text? {
        if launcher.launching != nil { return nil }
        if let note = launcher.note { return Text(verbatim: note) }
        if launcher.results.isEmpty { return launcher.isLoading ? Text("正在读取 App…") : Text("没有匹配的 App") }
        return nil
    }

    private func move(_ delta: Int) -> KeyPress.Result {
        launcher.move(by: delta)
        scrollTarget = launcher.selectedID
        return .handled
    }
}

private struct RemoteAppLauncherRow: View {
    let app: RemoteDesktopApp
    let icon: Image?
    let selected: Bool
    let action: () -> Void

    static let height: CGFloat = 36
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Group {
                    if let icon { icon.resizable().interpolation(.high) } else { Color.clear }
                }
                .frame(width: 24, height: 24)
                .accessibilityHidden(true)
                Text(verbatim: app.name)
                    .font(UD.font(13.5))
                    .foregroundStyle(UD.text)
                    .lineLimit(1)
                Spacer(minLength: 8)
                if app.running {
                    Text("运行中").font(UD.font(11.5)).foregroundStyle(UD.text3)
                }
            }
            .padding(.horizontal, 10)
            .frame(height: Self.height)
            .background {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(selected ? UD.accentSoft : hovering ? UD.rowHover : .clear)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.udPlain)
        .onHover { hovering = $0 }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
