import CoreGraphics

/// 文件表各列的宽度，列宽之和不超过表宽。放不下时先压缩各列，再依次让出权限、所有者两列
/// （检视器里都看得到）；服务器不给属主时所有者那列也不占位。宽度为 0 = 这一列不显示。
struct SFTPFileTableColumnWidths: Equatable {
    static let horizontalPadding: CGFloat = 16
    static let iconWidth: CGFloat = 30
    static let spacing: CGFloat = 12

    private static let minimumName: CGFloat = 240
    private static let maximumName: CGFloat = 720
    /// 文件名窄过它就让出一列。
    private static let narrowestName: CGFloat = 120

    private static let ownerRange: ClosedRange<CGFloat> = 88...112
    private static let permissionsRange: ClosedRange<CGFloat> = 60...72
    // 下限 146：容纳 `yyyy-MM-dd HH:mm:ss`（19 字符等宽 ≈137pt）压缩时也不截断。
    private static let modifiedRange: ClosedRange<CGFloat> = 146...156
    private static let sizeRange: ClosedRange<CGFloat> = 64...84

    let name: CGFloat
    let owner: CGFloat
    let permissions: CGFloat
    let modified: CGFloat
    let size: CGFloat

    var showsOwner: Bool { owner > 0 }
    var showsPermissions: Bool { permissions > 0 }

    init(containerWidth: CGFloat, hasOwners: Bool = true) {
        let contentWidth = max(0, containerWidth - Self.horizontalPadding * 2)
        // 图标、名称、修改时间、大小四列总在，列间三道间距。
        let available = contentWidth - Self.iconWidth - Self.spacing * 3
        let required = Self.modifiedRange.lowerBound + Self.sizeRange.lowerBound
        let ownerCost = Self.ownerRange.lowerBound + Self.spacing
        let permissionsCost = Self.permissionsRange.lowerBound + Self.spacing

        let showsOwner = hasOwners && available - required - ownerCost >= Self.narrowestName
        let showsPermissions = available - required - (showsOwner ? ownerCost : 0) - permissionsCost
            >= Self.narrowestName

        let ranges = [Self.modifiedRange, Self.sizeRange]
            + (showsOwner ? [Self.ownerRange] : [])
            + (showsPermissions ? [Self.permissionsRange] : [])
        let minimumMetadata = ranges.reduce(0) { $0 + $1.lowerBound }
        let preferredMetadata = ranges.reduce(0) { $0 + $1.upperBound }
        let availableForColumns = available - Self.spacing * CGFloat(ranges.count - 2)
        let progress = min(1, max(0, (availableForColumns - Self.minimumName - minimumMetadata)
            / (preferredMetadata - minimumMetadata)))
        func width(_ range: ClosedRange<CGFloat>) -> CGFloat {
            range.lowerBound + (range.upperBound - range.lowerBound) * progress
        }

        owner = showsOwner ? width(Self.ownerRange) : 0
        permissions = showsPermissions ? width(Self.permissionsRange) : 0
        modified = width(Self.modifiedRange)
        size = width(Self.sizeRange)
        name = min(Self.maximumName,
                   max(0, availableForColumns - owner - permissions - modified - size))
    }

    var occupiedContentWidth: CGFloat {
        let optional = [owner, permissions].filter { $0 > 0 }
        return Self.iconWidth + name + modified + size + optional.reduce(0, +)
            + Self.spacing * CGFloat(3 + optional.count)
    }
}
