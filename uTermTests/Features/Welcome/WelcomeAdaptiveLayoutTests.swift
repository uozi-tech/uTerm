import AppKit
import SwiftUI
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

    /// 密度是行判等的一部分：列宽跨过一档，行要重画。
    func testDensityIsPartOfRowEquality() {
        let profile = makeProfile(group: "阿里")
        func row(_ density: ServerRowDensity) -> ServerRow {
            ServerRow(profile: profile, query: "", isSelected: false, groupColor: nil, density: density,
                      onTap: {}, onDoubleTap: {})
        }
        XCTAssertEqual(row(.full), row(.full))
        XCTAssertNotEqual(row(.full), row(.noGroup))
        XCTAssertNotEqual(row(.noGroup), row(.nameOnly))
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

    private func height(of view: some View, width: CGFloat) -> CGFloat {
        let host = NSHostingView(rootView: view.frame(width: width))
        host.layoutSubtreeIfNeeded()
        return host.fittingSize.height
    }

    /// 截图里的那个问题：列一窄，带分组标签的行就比别的行高。不管列多宽、组名多长、行尾放几项，行高都一样。
    func testRowHeightIsTheSameAtEveryWidthGroupAndDensity() {
        let groups: [String?] = [nil, "阿里", "hintay", "a-very-long-group-name-that-never-fits-anywhere"]
        let reference = height(of: ServerRow(profile: makeProfile(group: "vps"), query: "", isSelected: false,
                                             groupColor: nil, onTap: {}, onDoubleTap: {}),
                               width: 600)
        XCTAssertGreaterThan(reference, 40, "参照行高得是个像样的数：\(reference)")

        for width in [150, 176, 232, 280, 330, 456] as [CGFloat] {
            for group in groups {
                // `.full` 在 176 宽下就是改之前的情形：该截断的是名称，标签不许折行。
                for density in [ServerRowDensity.fitting(listWidth: width), .full] {
                    let row = ServerRow(profile: makeProfile(group: group), query: "", isSelected: false,
                                        groupColor: .orange, density: density, onTap: {}, onDoubleTap: {})
                    XCTAssertEqual(height(of: row, width: width), reference, accuracy: 0.5,
                                   "width=\(width) group=\(group ?? "nil") density=\(density)")
                }
            }
        }
    }

    /// 分组标签单行、按自己的宽度占位，组名再长也只到上限。
    func testGroupChipStaysOnOneLineAndIsCapped() {
        func size(_ label: String) -> CGSize {
            let host = NSHostingView(rootView: UDGroupChip(label, tint: nil).singleLine())
            host.layoutSubtreeIfNeeded()
            return host.fittingSize
        }
        let short = size("阿里")
        let long = size("a-very-long-group-name-that-never-fits-anywhere")
        XCTAssertLessThan(short.width, 60, "短组名按自己的宽度占位，不撑到上限")
        XCTAssertEqual(long.width, ServerRowLayout.groupChipMaxWidth, accuracy: 0.5)
        XCTAssertEqual(long.height, short.height, accuracy: 0.5, "组名长也还是一行")
    }

    // MARK: - 详情栏底部的两枚次操作

    /// 并排放得下就并排，放不下就上下叠（不截字）。
    func testSecondaryActionsStackWhenTheyDoNotFitSideBySide() {
        let pair = DetailActionPair {
            Color.clear.frame(width: 100, height: 38)
            Color.clear.frame(width: 100, height: 38)
        }
        // 一格 = (宽 − 8) / 2，每枚还要两侧各留 4。
        XCTAssertEqual(height(of: pair, width: 224), 38, accuracy: 0.5, "一格 108：并排")
        XCTAssertEqual(height(of: pair, width: 223), 38 * 2 + 9, accuracy: 0.5, "一格 107.5：上下叠")
    }

    /// 真的详情栏：320 宽时两枚按钮照旧并排（简体中文），264 宽放不下、叠成两行，栏高多出一行按钮。
    func testHostDetailActionsReflowInANarrowPanel() throws {
        try XCTSkipUnless(Locale.preferredLanguages.first?.hasPrefix("zh-Hans") == true,
                          "按钮文字的宽度按简体中文量")
        let profile = makeProfile(group: "阿里")
        func actionsHeight(width: CGFloat) -> CGFloat {
            let panel = HostDetailPanel(profile: profile, width: width,
                                        onConnect: {}, onOpenTerminal: {}, onBrowseSFTP: {}, onOpenCode: {})
            let host = NSHostingView(rootView: panel)
            host.layoutSubtreeIfNeeded()
            return host.fittingSize.height
        }
        let wide = actionsHeight(width: ServerListLayout.detailIdealWidth)
        let narrow = actionsHeight(width: ServerListLayout.detailMinWidth)
        XCTAssertEqual(narrow - wide, 38 + 9, accuracy: 1, "窄栏比宽栏正好多一行次操作按钮")
    }
}
