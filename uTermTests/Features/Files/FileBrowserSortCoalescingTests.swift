import XCTest
@testable import uTerm

/// 改一次排序只完整重排一遍：一次改几项（点列头换列、别的窗口改了偏好同步过来）时攒到最后排一次，
/// 值没变不排。改前每个排序属性的 didSet 各排一遍，点一下列头排 2 遍、同步偏好排 4 遍。
@MainActor
final class FileBrowserSortCoalescingTests: XCTestCase {
    private func makeModel() async -> FileBrowserModel {
        let names = ["b.txt", "a.txt", "c", ".hidden"]
        let entries = names.enumerated().map { index, name in
            RemoteEntry(name: name,
                        posixPermissions: index == 2 ? 0o040755 : 0o100644,
                        size: index == 2 ? nil : UInt64(index + 1) * 10, modifiedAt: nil)
        }
        let mock = MockSFTP(tree: ["/home/user": entries])
        let model = FileBrowserModel(
            testProvider: mock, startPath: "/home/user",
            sortOptions: RemoteEntrySortOptions(key: .name, ascending: true, foldersFirst: true, showHidden: false))
        await model.refresh()
        return model
    }

    func testSwitchingSortColumnSortsOnce() async {
        let model = await makeModel()
        let before = model.sortPassCount

        model.setSort(.size)

        XCTAssertEqual(model.sortPassCount - before, 1)
        XCTAssertEqual(model.sortKey, .size)
        XCTAssertTrue(model.sortAscending, "换列从升序开始")
        XCTAssertEqual(model.sortedEntries,
                       RemoteEntrySort.sorted(model.entries, options: model.sortOptions))
    }

    func testSameColumnTogglesDirectionAndSortsOnce() async {
        let model = await makeModel()
        let before = model.sortPassCount

        model.setSort(.name)

        XCTAssertEqual(model.sortPassCount - before, 1)
        XCTAssertFalse(model.sortAscending)
        XCTAssertEqual(model.sortedEntries,
                       RemoteEntrySort.sorted(model.entries, options: model.sortOptions))
    }

    func testAssigningUnchangedValueDoesNotSort() async {
        let model = await makeModel()
        let before = model.sortPassCount

        model.showHidden = false
        model.sortKey = .name

        XCTAssertEqual(model.sortPassCount, before)
    }

    func testSinglePropertyChangeStillSortsImmediately() async {
        let model = await makeModel()
        XCTAssertFalse(model.sortedEntries.contains { $0.name == ".hidden" })

        model.showHidden = true

        XCTAssertTrue(model.sortedEntries.contains { $0.name == ".hidden" })
    }
}
