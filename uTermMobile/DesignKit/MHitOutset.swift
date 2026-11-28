import SwiftUI

extension View {
    /// 把可点的范围向外撑出去，看得见的大小与排版尺寸都不变：先加内边距、在撑大的那块上定命中形状，
    /// 再用负的内边距把排版尺寸还原。小图标按钮（36×32 之类）点不准时用它凑够 44pt，不用把整条栏撑高。
    ///
    /// 撑出去的部分会盖住相邻视图的命中区（后排的在上面），所以撑的量不要超过和邻居之间的空隙。
    func mHitOutset(horizontal: CGFloat = 0, vertical: CGFloat = 0) -> some View {
        padding(.horizontal, horizontal)
            .padding(.vertical, vertical)
            .contentShape(Rectangle())
            .padding(.horizontal, -horizontal)
            .padding(.vertical, -vertical)
    }
}
