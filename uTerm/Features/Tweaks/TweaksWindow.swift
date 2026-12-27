#if DEBUG
import AppKit
import SwiftUI
import UDesignKit

/// Tweaks 调试窗口（仅 DEBUG）。写入 `TweaksModel.shared`，欢迎页即时联动。
struct TweaksWindow: View {
    var body: some View {
        AppKitHost { TweaksPage() }.windowPageFrame(minWidth: 460, minHeight: 520)
    }
}

private final class TweaksPage: SettingsSectionView {
    init(tweaks: TweaksModel = .shared) {
        super.init()
        func number(_ value: ReferenceWritableKeyPath<TweaksModel, Int>, max: Int, suffix: String = "") -> UDNumberFieldView {
            let field = UDNumberFieldView(value: tweaks[keyPath: value], in: 0...max, width: 60, suffix: suffix) { tweaks[keyPath: value] = $0 }
            observe { [weak field] in field?.value = tweaks[keyPath: value] }
            return field
        }
        let source = UDSegmentedView(selection: tweaks.welcomeSource, options: [(WelcomeSource.real, "真实"), (.empty, "空态"), (.mock, "Mock")]) { tweaks.welcomeSource = $0 }
        let names = UDSegmentedView(selection: tweaks.nameStyle, options: [(MockNameStyle.normal, "正常"), (.long, "超长"), (.mixed, "混合")]) { tweaks.nameStyle = $0 }
        let group = UDSettingsGroupView(title: "Welcome 列表", rows: [
            UDSettingsRowView("数据来源", hint: "覆盖欢迎页列表：真实数据 / 强制空态 / 强制 Mock。", trailing: source),
            UDSettingsRowView("服务器数量", hint: "0–50，超出自动钳到 50。", trailing: number(\.serverCount, max: 50, suffix: "台")),
            UDSettingsRowView("分组数量", hint: "0–6，0 表示全部未分组。", trailing: number(\.groupCount, max: 6)),
            UDSettingsRowView("置顶数量", hint: "前 N 条置顶，点亮侧栏「置顶」分区。", trailing: number(\.pinnedCount, max: 50)),
            UDSettingsRowView("最近数量", hint: "前 N 条带「上次连接」时间，点亮侧栏「最近」分区。", trailing: number(\.recentCount, max: 50)),
            UDSettingsRowView("名称样式", hint: "正常 / 超长（测截断换行）/ 混合极端值。", trailing: names),
        ])
        fill(with: FillView(UDNSColor.bg))
        fill(with: UDDialogStack.group([WindowTitleBarView(title: "Tweaks"), ScrollColumn(group, insets: NSEdgeInsets(top: 24, left: 32, bottom: 32, right: 32))], spacing: 0))
        addSubview(WorkspaceWindowChrome.ChromeView(serverName: "Tweaks"))
    }
}
#endif
