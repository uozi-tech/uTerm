import SwiftUI

/// 远程桌面的手势说明，从「更多」菜单打开。三指、四指手势看不见摸不着，要有个地方能查。
struct RemoteDesktopGestureGuide: View {
    let touchMode: Bool
    /// 只看一个窗口时没有切换桌面这些事，只剩开关键盘。
    let wholeScreen: Bool
    /// iPad 的四指手势归系统（切换 App、回主屏幕），到不了画布。
    var fourFingers = UIDevice.current.userInterfaceIdiom != .pad
    /// 再放一遍引导（`RemoteDesktopGestureIntro`）；nil = 这里不提供。
    var replayIntro: (() -> Void)?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if touchMode {
                        row("点按", "单击")
                        row("拖动", "滚动")
                    } else {
                        row("滑动", "移动鼠标指针")
                        row("点按", "单击")
                    }
                    row("按住后移动", "拖动窗口、选中文字")
                    row("双指点按", "右键点按")
                    row("双指拖动", touchMode ? "滚动，放大后移动画面" : "滚动")
                    row("双指张合", "缩放画面")
                } header: {
                    Text(touchMode ? "触摸屏模式" : "触控板模式")
                }
                .listRowBackground(M.card)
                Section {
                    row("按住浮动按钮", "快捷面板")
                    row("三指点按", "弹出或收起键盘")
                    if wholeScreen {
                        row("三指左右扫", "切换桌面")
                        row("三指上扫", "调度中心")
                        row("三指下扫", "当前 App 的窗口")
                        if fourFingers {
                            row("四指左右扫", "回到上一个 App")
                            row("四指上扫", "聚焦搜索")
                            row("四指下扫", "显示桌面")
                        }
                    }
                } header: {
                    Text("快捷手势")
                } footer: {
                    if wholeScreen {
                        Text("扫动手势使用那台 Mac 上设置的键盘快捷键。关掉了某个快捷键，对应的手势就不会生效。")
                    }
                }
                .listRowBackground(M.card)
                if let replayIntro {
                    Section {
                        Button("再看一遍引导") {
                            dismiss()
                            replayIntro()
                        }
                        .tint(M.text)
                    }
                    .listRowBackground(M.card)
                }
            }
            // 盖在 Mac 的画面上：用不透明的底色（同 `RemoteDesktopWindowPicker`）。
            .scrollContentBackground(.hidden)
            .background(M.canvas)
            .navigationTitle("手势")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }.tint(M.text)
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationBackground(M.canvas)
    }

    private func row(_ gesture: LocalizedStringKey, _ action: LocalizedStringKey) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 16) {
            Text(gesture).foregroundStyle(M.text)
            Spacer(minLength: 0)
            Text(action).foregroundStyle(M.text2).multilineTextAlignment(.trailing)
        }
        .accessibilityElement(children: .combine)
    }
}

#Preview {
    RemoteDesktopGestureGuide(touchMode: false, wholeScreen: true)
}
