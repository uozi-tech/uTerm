import SwiftUI

/// Mac 面板顶上的动作：新建终端、看屏幕、窗口模式、浏览文件，一枚一块实底卡片（不用玻璃，2026-12-25 用户定）。钉在列表上面，终端列表从它下面滚过。
///
/// 原先每个动作占一整行、各自成组，不滚动只看得到这几行，Mac 上的终端被挤到最下面（2026-12-25 用户反馈）。
struct RemoteMacActionBar: View {
    struct Action: Identifiable {
        enum Kind: Hashable { case terminal, screen, window, files }
        let id: Kind
        var title: String
        /// 画面上不写、读屏念的一句说明。
        var hint: String? = nil
        /// 那台 Mac 的版本支持；不支持的变灰，条下面统一说一句要更新。
        var supported = true
        var busy = false
        let run: () -> Void

        var icon: String {
            switch id {
            case .terminal: "term"
            case .screen: "display"
            case .window: "window"
            case .files: "folder"
            }
        }
    }

    let actions: [Action]
    /// 「在哪个目录打开？」：宽屏上是弹出框，要挂在「新建终端」那一块上，箭头才指得对。
    @Binding var workspaceChoices: RemoteLocalWorkspaces?
    /// 填了自定义地址却走了别的路：说一声，不然用户以为直连生效了。
    var routeNote: String? = nil
    let onPickWorkspace: (String?) -> Void

    var body: some View {
        VStack(spacing: 8) {
            RemoteMacTileLayout {
                ForEach(actions) { action in
                    if action.id == .terminal {
                        tile(action).macWorkspaceDialog($workspaceChoices, onPick: onPickWorkspace)
                    } else {
                        tile(action)
                    }
                }
            }
            if actions.contains(where: { !$0.supported }) {
                Text("需要更新 Mac 上的 uTerm").foregroundStyle(M.text3)
            }
            if let routeNote {
                Text(verbatim: routeNote).foregroundStyle(M.warning)
            }
        }
        .font(M.sans(12))
        .multilineTextAlignment(.center)
        // 钉在顶上：字到辅助功能档不再变大，不把下面的列表挤没。
        .dynamicTypeSize(...M.barTextLimit)
        .padding(.horizontal, 16)
        .padding(.top, 8).padding(.bottom, 10)
    }

    private func tile(_ action: Action) -> some View {
        RemoteMacActionTile(action: action)
    }
}

private struct RemoteMacActionTile: View {
    let action: RemoteMacActionBar.Action
    @Environment(\.mAccent) private var accent

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: MRadius.list, style: .continuous)
        Button(action: action.run) {
            VStack(spacing: 6) {
                Group {
                    if action.busy {
                        ProgressView().controlSize(.small)
                    } else {
                        MIcon(name: action.icon, size: 20, color: action.supported ? accent : M.text4)
                    }
                }
                .frame(height: 24)
                Text(verbatim: action.title)
                    .font(M.sans(13, weight: .medium))
                    .foregroundStyle(action.supported ? M.text : M.text3)
                    .lineLimit(2)
                    .minimumScaleFactor(0.85)
                    .multilineTextAlignment(.center)
            }
            .padding(.horizontal, 8).padding(.vertical, 10)
            .frame(maxWidth: .infinity, minHeight: 68, maxHeight: .infinity)
            .background(M.card, in: shape)
            .contentShape(shape)
        }
        .buttonStyle(MPressStyle())
        .disabled(!action.supported || action.busy)
        .accessibilityHint(Text(verbatim: action.hint ?? ""))
    }
}

/// 等宽等高的一排；一排放不下四块时折成两列。
struct RemoteMacTileLayout: Layout {
    nonisolated static let spacing: CGFloat = 10
    /// 一块至少这么宽，再窄「查看并控制屏幕」就要缩字。
    nonisolated static let minTileWidth: CGFloat = 104

    nonisolated static func columns(count: Int, width: CGFloat) -> Int {
        guard count > 1 else { return 1 }
        let fits = Int((width + spacing) / (minTileWidth + spacing))
        if fits >= count { return count }
        // 四块折成 2 × 2，不排成 3 + 1。
        return min(2, max(1, fits))
    }

    nonisolated func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.replacingUnspecifiedDimensions(by: CGSize(width: 360, height: 0)).width
        let grid = grid(width: width, subviews: subviews)
        let rows = CGFloat(grid.rows)
        return CGSize(width: width, height: rows * grid.tile.height + max(0, rows - 1) * Self.spacing)
    }

    nonisolated func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let grid = grid(width: bounds.width, subviews: subviews)
        for (index, subview) in subviews.enumerated() {
            let origin = CGPoint(x: bounds.minX + CGFloat(index % grid.columns) * (grid.tile.width + Self.spacing),
                                 y: bounds.minY + CGFloat(index / grid.columns) * (grid.tile.height + Self.spacing))
            subview.place(at: origin, proposal: ProposedViewSize(grid.tile))
        }
    }

    private nonisolated func grid(width: CGFloat, subviews: Subviews) -> (columns: Int, rows: Int, tile: CGSize) {
        let columns = Self.columns(count: subviews.count, width: width)
        let tileWidth = max(0, (width - CGFloat(columns - 1) * Self.spacing) / CGFloat(columns))
        let height = subviews.map { $0.sizeThatFits(ProposedViewSize(width: tileWidth, height: nil)).height }.max() ?? 0
        return (columns, (subviews.count + columns - 1) / columns, CGSize(width: tileWidth, height: height))
    }
}

extension View {
    /// 把动作钉在列表顶上：iOS 26 起列表滚到它下面时由系统虚化，更早的系统垫一层底色。
    @ViewBuilder
    func remoteMacActionBar(@ViewBuilder _ bar: () -> some View) -> some View {
        if #available(iOS 26.0, *) {
            safeAreaBar(edge: .top, spacing: 0, content: bar)
                .scrollEdgeEffectStyle(.soft, for: .top)
        } else {
            safeAreaInset(edge: .top, spacing: 0) { bar().background(M.canvas) }
        }
    }
}
