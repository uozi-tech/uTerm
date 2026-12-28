import AppKit
import SwiftUI
import UDesignKit
import UniformTypeIdentifiers
import UPaneGroups

/// 工作区中央上半部的预览、编辑区：共享组件 `UPaneGroupView` 的 uTerm 装配层。载荷是 `FileBuffer`，内容是按 `FileKind`
/// 分派的正文，空组是「最近打开」，底下一条状态。
///
/// VS Code 的编辑组模型：分屏的叶子是组，每组自带标签条，全区域唯一一个活动组。挂载、保活、按下即激活、五区拖放都在组件里。
final class PreviewArea: SettingsSectionView {
    /// - Parameter onRequestClose: 请求关闭某个标签（改过没存的先问，由上层做）。参数是**标签** id，不是文档 id：同一个文件可以在两个组里各有一个标签。
    init(model: FilePreviewModel, onRequestClose: @escaping (UUID) -> Void) {
        super.init()
        // 标签条 40 高，与左侧文件树头、右侧 Agent 头、下方终端标签条同高。复用文件标签的拖拽类型：终端区的窗格认它，
        // 预览标签能拖进终端窗格。分屏时不画聚焦组的强调色外框（与终端区一致）。
        // 正文铺满、不做凹槽：当前行高亮两端被削圆、与卡边隔开一截（实机反馈「不需要圆角」）。
        let groups = UPaneGroupView(model: model.panes, dragType: .utermFileBufferID, style: .cardDivided, stripHeight: WorkspacePaneHeaderLayout.height, showsActiveGroupRing: false)
        groups.descriptor = Self.descriptor
        groups.content = { tab, gate in
            let host = NSHostingView(rootView: PreviewPaneBody(model: model, buffer: tab.payload, gate: gate))
            host.sizingOptions = []
            return host
        }
        groups.emptyGroup = { _ in RecentFilesPage(model: model) }
        groups.onRequestClose = { onRequestClose($0.id) }
        groups.tabMenu = { tab in
            // 「关闭其他 / 关闭右侧」按本组算（VS Code 语义）。
            let siblings = model.panes.groups.values.first { $0.tabs.contains { $0.id == tab.id } }?.tabs.map(\.id) ?? [tab.id]
            return PreviewTabMenu.make(buffer: tab.payload, isTransient: tab.isTransient, targetTabID: tab.id, orderedTabIDs: siblings, onKeepOpen: { model.keepTab(tab.id) }, onRequestClose: onRequestClose)
        }
        groups.setContentHuggingPriority(.init(1), for: .vertical)
        fill(with: UDDialogStack.group([groups, PreviewStatusBar(model: model).pinned(height: PreviewStatusBar.height)], spacing: 0))
    }

    /// 在每枚标签自己的观察里求值：一个文件改没改过只刷新它自己那一枚。
    private static func descriptor(for tab: UPaneTab<FileBuffer>) -> UPaneTabDescriptor {
        let buffer = tab.payload
        return UPaneTabDescriptor(title: buffer.displayName, icon: .system(icon(for: buffer.kind)), isDirty: buffer.isDirty, help: buffer.remotePath)
    }

    static func icon(for kind: FileKind) -> String {
        switch kind {
        case .code: "doc.text"
        case .markdown: "doc.richtext"
        case .image: "photo"
        case .plainText: "doc"
        }
    }
}

/// 一个已挂载面板的正文。所有打开的文件都挂着编辑器，焦点请求只交给当前那一个，否则藏着的编辑器也会去抢焦点。
private struct PreviewPaneBody: View {
    let model: FilePreviewModel
    let buffer: FileBuffer
    let gate: ActivePaneGate

    var body: some View {
        PreviewBufferBody(buffer: buffer, focusRequest: gate.isActive ? model.editorFocusRequest : nil, onLoadMarkdownImage: { source, buffer in
            try await model.loadMarkdownImage(source: source, referencedBy: buffer)
        })
    }
}
