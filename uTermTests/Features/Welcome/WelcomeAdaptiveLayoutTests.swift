import AppKit
import UDesignKit
import XCTest
@testable import uTerm

/// 欢迎窗口主机页在窄窗口下的排版。
///
/// 起因（2026-12-03 用户截图，窗口拉到最窄 720）：详情栏固定 320，列表列只剩 176；行尾的「上次连接」和
/// 分组标签没有 `lineLimit`，被 `HStack` 压到一个字宽——时间成了「2…」，标签逐字换行竖着排，名称只剩「n…」。
/// 标签竖排还把那一行撑高了，而列表的点击 / 悬停是按「每行一样高」换算行号的（`UniformRowHit`）。
@MainActor
final class WelcomeAdaptiveLayoutTests: XCTestCase {

    // MARK: - 两栏怎么分

    /// 欢迎窗口最窄 720，侧栏 224 之后「列表 | 详情」一共 496。
    private let narrowest: CGFloat = 720 - 224

    func testDetailPanelYieldsWidthToTheListInANarrowWindow() {
        XCTAssertEqual(ServerListLayout.detailWidth(available: narrowest), 264)
        XCTAssertEqual(narrowest - ServerListLayout.detailWidth(available: narrowest), 232,
                       "最窄的窗口里列表列是 232，不是以前的 176")
        // 默认窗口 1000 宽：详情栏回到设计稿的 320。
        XCTAssertEqual(ServerListLayout.detailWidth(available: 1000 - 224), 320)
    }

    /// 窗口拉宽的过程中两栏都只增不减（否则拖窗口边时某一栏会来回跳）。
    func testBothColumnsOnlyGrowAsTheWindowWidens() {
        var previousDetail: CGFloat = 0
        var previousList: CGFloat = 0
        for available in stride(from: narrowest, through: 1400, by: 1) {
            let detail = ServerListLayout.detailWidth(available: available)
            let list = available - detail
            XCTAssertGreaterThanOrEqual(detail, previousDetail, "available=\(available)")
            XCTAssertGreaterThanOrEqual(list, previousList, "available=\(available)")
            XCTAssertGreaterThanOrEqual(detail, ServerListLayout.detailMinWidth)
            XCTAssertLessThanOrEqual(detail, ServerListLayout.detailIdealWidth)
            previousDetail = detail
            previousList = list
        }
    }

    /// 详情栏比最小宽度宽的时候，列表列一定已经放得下整行。
    func testDetailPanelOnlyGrowsOnceRowsShowEverything() {
        for available in stride(from: narrowest, through: 1400, by: 1) {
            let detail = ServerListLayout.detailWidth(available: available)
            guard detail > ServerListLayout.detailMinWidth else { continue }
            XCTAssertEqual(ServerRowDensity.fitting(listWidth: available - detail), .full, "available=\(available)")
        }
    }

    // MARK: - 行尾放什么

    func testRowDropsTheGroupChipFirstThenTheTime() {
        XCTAssertEqual(ServerRowDensity.fitting(listWidth: 456), .full)
        XCTAssertEqual(ServerRowDensity.fitting(listWidth: ServerRowDensity.fullMinWidth), .full)
        XCTAssertEqual(ServerRowDensity.fitting(listWidth: ServerRowDensity.fullMinWidth - 1), .noGroup)
        XCTAssertEqual(ServerRowDensity.fitting(listWidth: ServerRowDensity.noGroupMinWidth), .noGroup)
        XCTAssertEqual(ServerRowDensity.fitting(listWidth: ServerRowDensity.noGroupMinWidth - 1), .nameOnly)
        XCTAssertEqual(ServerRowDensity.fitting(listWidth: 232), .nameOnly, "最窄的窗口：只留名称和地址")

        XCTAssertTrue(ServerRowDensity.full.showsGroup)
        XCTAssertTrue(ServerRowDensity.full.showsLastConnected)
        XCTAssertFalse(ServerRowDensity.noGroup.showsGroup)
        XCTAssertTrue(ServerRowDensity.noGroup.showsLastConnected)
        XCTAssertFalse(ServerRowDensity.nameOnly.showsGroup)
        XCTAssertFalse(ServerRowDensity.nameOnly.showsLastConnected)
    }

    // MARK: - 行高

    private func makeProfile(group: String?) -> ServerProfile {
        let profile = ServerProfile()
        profile.name = "network-gateway-production"
        profile.host = "47.56.188.52"
        profile.username = "root"
        profile.group = group
        profile.lastConnectedAt = Date(timeIntervalSinceNow: -330 * 86_400)
        return profile
    }

    /// 不管列多宽、组名多长，行里的东西都不出界、不互相压住，标签和时间不折行也不被压窄。
    func testRowContentsNeverOverlapOrWrap() throws {
        for group in [nil, "阿里", "a-very-long-group-name-that-never-fits-anywhere"] as [String?] {
            for width in [150, 176, 232, 280, 330, 456, 900] as [CGFloat] {
                let row = ServerRow()
                row.show(.init(profile: makeProfile(group: group), tint: .systemOrange))
                _ = WelcomeFixture.mount(row, size: NSSize(width: width, height: ServerRowLayout.height), self)
                let density = ServerRowDensity.fitting(listWidth: width), context = "width=\(width) group=\(group ?? "nil")"
                let chip = WelcomeFixture.views(UDBadgeView.self, in: row).first { !$0.isHiddenOrHasHiddenAncestor }
                XCTAssertEqual(chip != nil, density.showsGroup, context)
                let visible = (WelcomeFixture.views(NSTextField.self, in: row) as [NSView] + [chip].compactMap { $0 }).filter { !$0.isHiddenOrHasHiddenAncestor }
                XCTAssertEqual(visible.count, 2 + (density.showsLastConnected ? 1 : 0) + (density.showsGroup ? 1 : 0), context)
                for view in visible {
                    let frame = view.convert(view.bounds, to: row)
                    XCTAssertGreaterThanOrEqual(frame.minX, 0, context)
                    XCTAssertLessThanOrEqual(frame.maxX, width - ServerRowLayout.contentPadding + 2, context)
                    XCTAssertLessThan(frame.height, 24, "不许折行：\(context)")
                }
                if let chip {
                    XCTAssertLessThanOrEqual(chip.frame.width, ServerRowLayout.groupChipMaxWidth + 0.5, context)
                    let time = try XCTUnwrap(visible.compactMap { $0 as? UDLabel }.first)
                    XCTAssertGreaterThanOrEqual(time.frame.width, time.intrinsicContentSize.width - 1, "时间不被压窄：\(context)")
                }
            }
        }
    }

    // MARK: - 详情栏底部的两枚次操作

    /// 320 宽时两枚并排（简体中文），264 宽放不下就上下叠，不截字；都装得进最矮的窗口。
    func testHostDetailActionsReflowInANarrowPanel() throws {
        try XCTSkipUnless(Locale.preferredLanguages.first?.hasPrefix("zh-Hans") == true, "按钮文字的宽度按简体中文量")
        let host = makeProfile(group: "阿里")
        let model = try WelcomeFixture.model(hosts: [host], groups: ["阿里"])
        func secondary(width: CGFloat) throws -> [NSRect] {
            let panel = HostDetailPanel(profile: host, model: model)
            _ = WelcomeFixture.mount(panel, size: NSSize(width: width, height: 480 - WelcomeHeader.height), self)
            let pair = try XCTUnwrap(WelcomeFixture.views(DetailButtonPair.self, in: panel).first)
            for button in WelcomeFixture.views(DetailButton.self, in: panel) {
                XCTAssertTrue(panel.bounds.contains(button.convert(button.bounds, to: panel)), "\(button.title) 顶出了详情栏")
            }
            return WelcomeFixture.views(DetailButton.self, in: pair).map(\.frame)
        }
        let wide = try secondary(width: ServerListLayout.detailIdealWidth), narrow = try secondary(width: ServerListLayout.detailMinWidth)
        XCTAssertEqual(wide[0].minY, wide[1].minY, "并排")
        XCTAssertEqual(wide[0].width, wide[1].width, accuracy: 0.5, "等宽")
        XCTAssertEqual(narrow[1].minY - narrow[0].minY, DetailButton.height + DetailButton.spacing, accuracy: 0.5, "上下叠")
    }

    /// 主操作和次操作一样高，上下间距也一样；并排和上下叠都算。
    func testHostDetailActionsShareHeightAndSpacing() throws {
        let host = makeProfile(group: "阿里")
        let model = try WelcomeFixture.model(hosts: [host], groups: ["阿里"])
        for width in [ServerListLayout.detailIdealWidth, ServerListLayout.detailMinWidth] {
            let panel = HostDetailPanel(profile: host, model: model)
            _ = WelcomeFixture.mount(panel, size: NSSize(width: width, height: 480 - WelcomeHeader.height), self)
            let frames = WelcomeFixture.views(DetailButton.self, in: panel).map { $0.convert($0.bounds, to: panel) }
            XCTAssertEqual(frames.count, 3)
            for frame in frames { XCTAssertEqual(frame.height, DetailButton.height, accuracy: 0.5) }
            let rows = Set(frames.map { $0.minY.rounded() }).sorted()
            for (lower, upper) in zip(rows, rows.dropFirst()) {
                XCTAssertEqual(upper - lower - DetailButton.height, DetailButton.spacing, accuracy: 1, "\(width) 宽时间距不一")
            }
        }
    }

    /// 主操作带同色柔光，不可用时没有；次操作没有。上层一路不裁切，柔光才看得全。
    func testOnlyThePrimaryActionGlows() throws {
        let host = makeProfile(group: "阿里")
        let panel = HostDetailPanel(profile: host, model: try WelcomeFixture.model(hosts: [host], groups: ["阿里"]))
        _ = WelcomeFixture.mount(panel, size: NSSize(width: ServerListLayout.detailIdealWidth, height: 480), self)
        let buttons = WelcomeFixture.views(DetailButton.self, in: panel)
        let primary = try XCTUnwrap(buttons.first { $0.fill != nil })
        let glow = try XCTUnwrap(primary.shadow)
        // 截图（`cacheDisplay`）会把翻转视图的阴影上下画反，看不出错，这里按坐标核对。
        let end = primary.convert(NSPoint(x: 0, y: glow.shadowOffset.height), to: nil), start = primary.convert(NSPoint.zero, to: nil)
        XCTAssertLessThan(end.y, start.y, "柔光要往下落")
        XCTAssertTrue(buttons.filter { $0 !== primary }.allSatisfy { $0.shadow == nil })
        var view: NSView? = primary
        while let current = view, current !== panel {
            XCTAssertFalse(current.clipsToBounds || current.layer?.masksToBounds == true, "\(type(of: current)) 会切掉柔光")
            view = current.superview
        }
        primary.isEnabled = false
        XCTAssertNil(primary.shadow)
        primary.isEnabled = true
        XCTAssertNotNil(primary.shadow)
    }

    // MARK: - 快捷命令

    func testQuickCommandPanelYieldsInANarrowWindow() {
        XCTAssertEqual(QuickCommandList.panelWidth(available: narrowest), 280)
        XCTAssertEqual(QuickCommandList.panelWidth(available: 1000 - 224), 360)
    }

    /// 详情和表单在最窄、最宽两档都不出界，长命令名和长主机名截断或换行。
    func testQuickCommandDetailAndFormFit() throws {
        let host = makeProfile(group: "阿里")
        host.name = String(repeating: "很长的主机名", count: 10)
        let model = try WelcomeFixture.model(hosts: [host], pane: .quickCommands)
        let command = QuickCommandStore(context: model.context).create(name: String(repeating: "很长的命令名", count: 10), serverIDs: [host.id],
                                                                       command: String(repeating: "echo long && ", count: 20), intent: "", aiAssisted: false)
        for width in [CGFloat(280), 360] {
            let detail = QuickCommandDetail(command: command, model: model, onEdit: {}, onRun: {}, onDelete: {})
            let form = QuickCommandForm(hosts: [QuickCommandHostRef(id: host.id, name: host.name, group: host.group, username: host.username, host: host.host, port: 22)],
                                        editing: command, onCancel: {}, onSave: { _ in })
            for page in [detail, form] as [NSView] {
                _ = WelcomeFixture.mount(page, size: NSSize(width: width, height: 402), self)
                XCTAssertEqual(page.frame.width, width)
                for control in WelcomeFixture.views(NSControl.self, in: page) where !control.isHiddenOrHasHiddenAncestor && !(control is NSTableView) {
                    let frame = control.convert(control.bounds, to: page)
                    XCTAssertGreaterThanOrEqual(frame.minX, -0.5, "\(control)")
                    XCTAssertLessThanOrEqual(frame.maxX, width + 0.5, "\(control)")
                }
            }
        }
    }
}
