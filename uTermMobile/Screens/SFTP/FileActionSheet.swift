import UDesignKit
import SwiftUI

// MARK: - 下钻页自绘内联头部
// 根操作单与下钻页（权限 / 简介）整栈都隐藏系统导航栏，下钻页改用这套自绘头部。
// 这样下钻推进时系统栏不再发生「隐藏→显示」的过渡：顶部安全区 inset 全程恒定，
// ScrollView 不会在推进动画里追赶 inset 变化 → 不再「padding 先很小再抖动」掉帧。
struct MSheetNavHeader: View {
    let title: String
    @Environment(\.dismiss) private var dismiss
    @Environment(\.mAccent) private var accent

    var body: some View {
        HStack(spacing: 10) {
            Button {
                dismiss()                 // 栈内有下钻条目 → 仅回退一级，不关整张操作单
            } label: {
                MIcon(name: "back", size: 16, color: accent, weight: .semibold)
                    .frame(width: 34, height: 34)
                    .background(M.button)
                    .clipShape(Circle())
                    .frame(width: M.minTarget, height: M.minTarget)
                    .contentShape(Rectangle())
            }
            .buttonStyle(MPressStyle())
            .accessibilityLabel("返回")
            Text(title).font(M.sans(16, weight: .semibold)).foregroundStyle(M.text).lineLimit(1)
            Spacer(minLength: 0)
        }
        // 头部钉在滚动区外，按弹窗边距排：返回钮的 34pt 圆在 44pt 命中区里居中，命中区让出 5pt，
        // 圆的左缘正好落在 `contentInset`。
        .padding(.leading, MSheetMetrics.contentInset - (M.minTarget - 34) / 2)
        .padding(.trailing, MSheetMetrics.contentInset).padding(.top, M.topBreath).padding(.bottom, 5)
        // pinned 头部需不透明底，避免内容滚动时透出；与下方内容同为 canvas，只靠底边 hairline 分区。
        .background(M.canvas)
        .overlay(alignment: .bottom) { Rectangle().fill(M.divider).frame(height: 1) }
    }
}

// MARK: - chmod 编辑器（设计稿 PermissionSheet），作为操作单内的下钻页

struct PermissionGrid: View {
    let entry: RemoteEntry
    /// 父级负责实际 chmod 并关闭整张操作单。
    var onApply: (UInt32) -> Void
    @Environment(\.mAccent) private var accent
    @State private var bits: [Bool]

    init(entry: RemoteEntry, onApply: @escaping (UInt32) -> Void) {
        self.entry = entry
        self.onApply = onApply
        _bits = State(initialValue: POSIXPermissionBits.bits(
            from: POSIXPermissionBits.initialMode(for: entry)))
    }

    private let classes: [(String, Int)] = [
        (String(localized: "所有者", comment: "文件权限：所有者"), 0),
        (String(localized: "群组", comment: "文件权限：所属群组"), 3),
        (String(localized: "其他", comment: "文件权限：其他用户"), 6),
    ]
    private let cols: [(String, Int)] = [
        (String(localized: "读", comment: "文件权限：读"), 0),
        (String(localized: "写", comment: "文件权限：写"), 1),
        (String(localized: "执行", comment: "文件权限：执行"), 2),
    ]

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                HStack(spacing: 14) {
                    Text(POSIXPermissionBits.octal(bits)).font(M.mono(30, weight: .bold))
                        .foregroundStyle(accent).tracking(1)
                    Rectangle().fill(M.divider).frame(width: 1, height: 26)
                    Text(POSIXPermissionBits.symbolic(bits, typeChar: POSIXPermissionBits.typeChar(for: entry)))
                        .font(M.mono(16)).foregroundStyle(M.text2).tracking(1)
                }
                .padding(.vertical, 18)

                VStack(spacing: 0) {
                    HStack(spacing: 0) {
                        Text("类别").font(M.sans(11.5, weight: .semibold)).foregroundStyle(M.text3)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(.leading, 16)
                        ForEach(cols, id: \.0) { c in
                            Text(c.0).font(M.sans(11.5, weight: .semibold)).foregroundStyle(M.text3).frame(width: 64)
                        }
                    }
                    // 表头与行同在卡片面上，只靠底边 hairline 分区（不再叠一层更深的底色）。
                    .padding(.vertical, 9)
                    .overlay(alignment: .bottom) { Rectangle().fill(M.divider).frame(height: 1) }

                    ForEach(Array(classes.enumerated()), id: \.element.0) { ci, cls in
                        HStack(spacing: 0) {
                            Text(cls.0).font(M.sans(14.5)).foregroundStyle(M.text)
                                .frame(maxWidth: .infinity, alignment: .leading).padding(.leading, 16)
                            ForEach(cols, id: \.0) { col in
                                let idx = cls.1 + col.1
                                MCheck(String(localized: "\(cls.0)：\(col.0)", comment: "改权限的格子：哪一类用户的哪一项权限，如「属主：读」"),
                                       checked: bits[idx]) { _ in bits[idx].toggle() }.frame(width: 64)
                            }
                        }
                        .padding(.vertical, 4).frame(minHeight: 52)   // 勾选格 44pt + 上下 4 = 默认档的 52pt
                        .overlay(alignment: .top) { if ci > 0 { Rectangle().fill(M.divider).frame(height: 1) } }
                    }
                }
                .background(M.card)
                .clipShape(RoundedRectangle(cornerRadius: MRadius.list))
                .padding(.horizontal, 16)

                MBtn(title: String(localized: "应用", comment: "应用权限修改"), full: true, height: 48) { onApply(POSIXPermissionBits.mode(from: bits)) }
                    .padding(.horizontal, 16).padding(.top, 20)
            }
            .padding(.vertical, 8)
        }
        .background(M.canvas)
        .safeAreaInset(edge: .top, spacing: 0) { MSheetNavHeader(title: String(localized: "权限", comment: "文件权限")) }
        // 整栈隐藏导航栏，这个标题不显示；只给导航项一个页名（`MobileNavigationRouteTests` 靠它认出推进来的是哪一页）。
        .navigationTitle(String(localized: "权限", comment: "文件权限"))
        .toolbarVisibility(.hidden, for: .navigationBar)   // 整栈隐藏系统栏：下钻全程 top inset 恒定
    }
}

// MARK: - 文件简介

struct FileInfoView: View {
    let entry: RemoteEntry
    let fullPath: String
    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                MInsetGroup(header: String(localized: "信息", comment: "文件简介分组")) {
                    MInsetRow(label: String(localized: "名称"), value: entry.name)
                    MInsetRow(label: String(localized: "类型", comment: "文件类型"), value: entry.kind.label)
                    if !entry.isDirectory, entry.size != nil {
                        MInsetRow(label: String(localized: "大小", comment: "文件大小"), value: entry.sizeText)
                    }
                    if entry.permissions != nil {
                        MInsetRow(label: String(localized: "权限", comment: "文件权限"), value: entry.octalText, valueMono: true)
                    }
                    MInsetRow(label: String(localized: "路径", comment: "文件路径"), value: fullPath, valueMono: true, last: true)
                }
            }
            .padding(.top, 12)
        }
        .background(M.canvas)
        .safeAreaInset(edge: .top, spacing: 0) { MSheetNavHeader(title: String(localized: "简介", comment: "文件简介")) }
        // 整栈隐藏导航栏，这个标题不显示；只给导航项一个页名（`MobileNavigationRouteTests` 靠它认出推进来的是哪一页）。
        .navigationTitle(String(localized: "简介", comment: "文件简介"))
        .toolbarVisibility(.hidden, for: .navigationBar)   // 整栈隐藏系统栏：下钻全程 top inset 恒定
    }
}

/// 操作单内容真实高度测量 key（抽屉按内容贴合）。
private struct FileSheetHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 420
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}

// MARK: - 系统分享面板桥接

struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}

// MARK: - 文件操作单（设计稿 FileActionSheet · 长按上下文菜单）

/// 操作单里往下推的两页。目的地登记在单子自己那层栈的根上（闭包里拿 `entry` / `onChmod`，路由不带它们）。
enum FileActionRoute: Hashable {
    case permissions
    case info
}

struct FileActionSheet: View {
    let entry: RemoteEntry
    let fullPath: String
    var onEnter: () -> Void
    var onCopyPath: () -> Void
    var onRename: () -> Void
    var onDownload: () -> Void
    /// 应用 chmod（由内部下钻的 PermissionGrid 回调，父级落地后关单）。
    var onChmod: (UInt32) -> Void
    var onDelete: () -> Void
    @Environment(\.mAccent) private var accent
    @State private var path: [FileActionRoute]

    /// `path` 只给测试用：开出来就停在某个下钻页上。
    init(entry: RemoteEntry, fullPath: String,
         onEnter: @escaping () -> Void, onCopyPath: @escaping () -> Void, onRename: @escaping () -> Void,
         onDownload: @escaping () -> Void, onChmod: @escaping (UInt32) -> Void, onDelete: @escaping () -> Void,
         path: [FileActionRoute] = []) {
        self.entry = entry
        self.fullPath = fullPath
        self.onEnter = onEnter
        self.onCopyPath = onCopyPath
        self.onRename = onRename
        self.onDownload = onDownload
        self.onChmod = onChmod
        self.onDelete = onDelete
        _path = State(initialValue: path)
    }

    private var isFolder: Bool { entry.isDirectory }
    private var subtitle: String { "\(entry.sizeOrKindText) · \(entry.octalText)" }

    var body: some View {
        // 权限 / 简介在本单内**下钻 + 返回**，不再各开新抽屉（复用导航返回）。
        // 固定 detent（非按内容贴合）→ 推进时不改抽屉高度、无抖动。
        NavigationStack(path: $path) {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    header.padding(.bottom, 8)
                    if isFolder { actionRow("folder-tag", String(localized: "进入文件夹"), action: onEnter) }
                    actionRow("download", String(localized: "下载", comment: "下载文件"), action: onDownload)
                    actionRow("copy", String(localized: "拷贝路径"), action: onCopyPath)
                    actionRow("edit", String(localized: "重命名"), action: onRename)
                    NavigationLink(value: FileActionRoute.permissions) {
                        actionLabel("lock", String(localized: "权限…"), chevron: true)
                    }.buttonStyle(MRowStyle())
                    NavigationLink(value: FileActionRoute.info) {
                        actionLabel("info", String(localized: "简介", comment: "文件简介"), chevron: true)
                    }.buttonStyle(MRowStyle())
                    Rectangle().fill(M.divider).frame(height: 1).padding(.vertical, 8)
                    actionRow("trash", String(localized: "删除", comment: "删除文件"), danger: true, action: onDelete)
                }
                .padding(.horizontal, MSheetMetrics.screenInset).padding(.top, 18).padding(.bottom, 30)
            }
            .scrollBounceBehavior(.basedOnSize)
            .background(M.canvas)
            .toolbarVisibility(.hidden, for: .navigationBar)   // 根（动作单）自绘头部；整栈同一隐藏 API → 下钻无栏过渡
            .navigationDestination(for: FileActionRoute.self) { route in
                switch route {
                case .permissions: PermissionGrid(entry: entry, onApply: onChmod)
                case .info: FileInfoView(entry: entry, fullPath: fullPath)
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private var header: some View {
        HStack(spacing: 12) {
            MIcon(name: isFolder ? "folder" : "file", size: 18, color: accent)
                .frame(width: 38, height: 38).background(accent.opacity(0.14))
                .clipShape(RoundedRectangle(cornerRadius: MRadius.md))
            VStack(alignment: .leading, spacing: 1) {
                Text(entry.name).font(M.sans(16, weight: .semibold)).foregroundStyle(M.text).lineLimit(1)
                Text(subtitle).font(M.mono(12.5)).foregroundStyle(M.text3).lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 6).padding(.top, 4).padding(.bottom, 14)
        .overlay(alignment: .bottom) { Rectangle().fill(M.divider).frame(height: 1) }
    }

    private func actionRow(_ icon: String, _ label: String, danger: Bool = false, chevron: Bool = false,
                           action: @escaping () -> Void) -> some View {
        Button(action: action) { actionLabel(icon, label, danger: danger, chevron: chevron) }
            .buttonStyle(MRowStyle())
    }

    private func actionLabel(_ icon: String, _ label: String,
                             danger: Bool = false, chevron: Bool = false) -> some View {
        HStack(spacing: 13) {
            MIcon(name: icon, size: 19, color: danger ? M.danger : M.text2)
            Text(label).font(M.sans(15.5)).foregroundStyle(danger ? M.danger : M.text)
            Spacer()
            if chevron { MIcon(name: "chev", size: 13, color: M.text4, weight: .semibold) }
        }
        .padding(.horizontal, 8).padding(.vertical, 13)
        .contentShape(Rectangle())
        .clipShape(RoundedRectangle(cornerRadius: MRadius.lg))
    }
}
