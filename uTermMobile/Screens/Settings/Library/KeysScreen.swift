import SwiftUI
import SwiftData

/// SSH 密钥库（真实 `SSHKey`）。生成（纯 Swift）/ 导入已有私钥 / 展示 / 复制公钥 / 删除；
/// 详情含使用主机与危险区。添加入口两处（顶栏 + 菜单、列表上方按钮组）都同时给「生成」「导入」。
struct KeysScreen: View {
    @Environment(\.mAccent) private var accent
    @Query(sort: [SortDescriptor(\SSHKey.createdAt, order: .reverse)]) private var keys: [SSHKey]
    /// 「用了这把钥匙的主机数」的数据源。
    ///
    /// 改前是行体里 `context.fetch(FetchDescriptor<ServerProfile>())` ——
    /// **每渲染一行就把整张 `ServerProfile` 表取出来物化一遍**再 filter，
    /// 十把钥匙就是十趟全表 fetch。`KeyDetailSheet` 本来就是用 `@Query` 拿的，
    /// 列表页照它写即可。
    @Query private var hosts: [ServerProfile]
    @State private var detail: SSHKey?
    @State private var generating = false
    @State private var importing = false

    var body: some View {
        // 一趟建「keyID → 台数」，行体只查表。
        let usage = keyUsage

        return Group {
            if keys.isEmpty {
                MEmptyState(icon: "key", title: String(localized: "密钥库为空"),
                            message: String(localized: "生成新的 SSH 密钥，或导入已有私钥。私钥保存在钥匙串，开启 iCloud 钥匙串后会同步到你的其他设备。"),
                            actionTitle: String(localized: "生成密钥"), action: { generating = true },
                            secondaryTitle: String(localized: "导入密钥"), secondaryIcon: "import",
                            secondaryAction: { importing = true })
            } else {
                ScrollView {
                    VStack(spacing: 0) {
                        MAdaptiveStack(spacing: 10) {
                            MBtn(title: String(localized: "生成密钥"), icon: "plus", kind: .tinted, full: true, height: 44) { generating = true }
                            MBtn(title: String(localized: "导入密钥"), icon: "import", kind: .secondary, full: true, height: 44) { importing = true }
                        }
                        .padding(.horizontal, 16).padding(.top, 4).padding(.bottom, 10)
                        MInsetGroup {
                            ForEach(Array(keys.enumerated()), id: \.element.id) { idx, key in
                                MInsetRow(icon: "key", iconColor: M.warning, label: key.name,
                                          sub: String(localized: "\(key.typeLabel) · \(usage[key.id] ?? 0) 台主机"), chevron: true,
                                          last: idx == keys.count - 1,
                                          onTap: { detail = key })
                            }
                        }
                        Text("\(keys.count) 个密钥 · 私钥保存在钥匙串，经 iCloud 钥匙串同步")
                            .font(M.sans(12)).foregroundStyle(M.text4)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 22).padding(.top, 2)
                    }
                    .padding(.top, 12)
                    .mReadableColumn()
                }
            }
        }
        .background(M.canvas)
        .navigationTitle("SSH 密钥")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                MMenu {
                    Button { generating = true } label: { Label("生成密钥", systemImage: "plus") }
                    Button { importing = true } label: { Label("导入密钥", systemImage: "square.and.arrow.down") }
                } label: {
                    MIcon(name: "plus", size: 18, color: accent)
                }
                .accessibilityLabel("添加密钥")
            }
        }
        .sheet(isPresented: $generating) { KeyGenSheet().mSheetContentMargins() }
        .sheet(isPresented: $importing) { KeyImportSheet().mSheetContentMargins() }
        .sheet(item: $detail) { key in
            KeyDetailSheet(key: key).presentationDragIndicator(.visible).mSheetContentMargins()
        }
    }

    /// keyID → 使用它的主机数，一趟过。
    private var keyUsage: [UUID: Int] { SSHKeyLibrary.usageCounts(hosts) }
}

struct KeyDetailSheet: View {
    let key: SSHKey
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var context
    @Query private var hosts: [ServerProfile]
    @State private var pendingDelete = false
    /// 点了删除：先退出这一页，等页面真的不在了（`onDisappear`）再删。先删再 dismiss 的话，退场动画期间
    /// body 还会读已删除的模型（标题、提示里的名字），SwiftData 会直接崩（同 `HostsScreen` 里记的那次）。
    @State private var deleteOnDisappear = false

    private var usedBy: [ServerProfile] { SSHKeyLibrary.users(of: key, in: hosts) }
    /// 危险区卡片：`MBtn` 的 `lg` 圆角 + 卡片内边距 14pt。
    private let dangerRadius = MRadius.concentric(MRadius.lg, inset: 14)

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    MInsetGroup(header: String(localized: "信息")) {
                        MInsetRow(label: String(localized: "名称"), value: key.name)
                        MInsetRow(label: String(localized: "算法"), value: key.typeLabel, valueMono: true)
                        MInsetRow(label: String(localized: "注释", comment: "SSH 公钥末尾的注释字段"), value: key.comment.isEmpty ? "—" : key.comment)
                        MInsetRow(label: String(localized: "口令保护"), value: key.hasPassphrase ? String(localized: "是", comment: "口令保护：有") : String(localized: "否", comment: "口令保护：无"), last: true)
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        MSectionCap(text: String(localized: "指纹")).padding(.horizontal, 20)
                        MCopyField(value: key.fingerprint).padding(.horizontal, 16)
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        MSectionCap(text: String(localized: "公钥")).padding(.horizontal, 20)
                        MCopyField(value: key.publicKey).padding(.horizontal, 16)
                    }

                    VStack(alignment: .leading, spacing: 10) {
                        MSectionCap(text: String(localized: "使用此密钥的主机 · \(usedBy.count)")).padding(.horizontal, 20)
                        if usedBy.isEmpty {
                            Text("暂未被任何主机使用").font(M.sans(12.5)).foregroundStyle(M.text4)
                                .frame(maxWidth: .infinity).padding(.vertical, 16)
                                .overlay { RoundedRectangle(cornerRadius: MRadius.list).stroke(M.border, style: StrokeStyle(lineWidth: 1, dash: [4])) }
                                .padding(.horizontal, 16)
                        } else {
                            FlowChipsView(hosts: usedBy).padding(.horizontal, 16)
                        }
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        Text("删除此密钥").font(M.sans(14, weight: .semibold)).foregroundStyle(M.danger)
                        Text("密钥将从钥匙串删除，经 iCloud 钥匙串同步的设备上也会删除；使用此密钥的 \(usedBy.count) 台主机将无法连接。")
                            .font(M.sans(12.5)).foregroundStyle(M.text2).lineSpacing(2)
                        MBtn(title: String(localized: "删除密钥"), icon: "trash", kind: .dangerTint, height: 42) { pendingDelete = true }
                            .fixedSize().padding(.top, 4)
                    }
                    .padding(14).frame(maxWidth: .infinity, alignment: .leading)
                    .background(M.danger.opacity(0.06))
                    // 与左下角「删除密钥」钮同心：钮距卡片边 14pt
                    .overlay { RoundedRectangle(cornerRadius: dangerRadius).stroke(M.danger.opacity(0.22), lineWidth: 1) }
                    .clipShape(RoundedRectangle(cornerRadius: dangerRadius))
                    .padding(.horizontal, 16)
                }
                .padding(.vertical, 12)
                .mReadableColumn()
            }
            .background(M.canvas)
            .navigationTitle(key.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } }
            }
            .alert("删除密钥「\(key.name)」？", isPresented: $pendingDelete) {
                Button("删除", role: .destructive) { delete() }
                Button("取消", role: .cancel) {}
            } message: { Text("此操作无法撤销。") }
        }
        .onDisappear {
            guard deleteOnDisappear else { return }
            deleteOnDisappear = false
            // 连带把引用它的主机 keyID 置空（改前漏了：主机仍指着一把已不存在的密钥）。
            SSHKeyLibrary(context: context).delete(key)
        }
    }

    private func delete() {
        deleteOnDisappear = true
        dismiss()
    }
}

/// 简单的横向流式标签（使用主机 chip）。
/// 按主机 ID 排，不按名字：两台同名主机按名字做 ID 会撞，少画一个标签。
struct FlowChipsView: View {
    let hosts: [ServerProfile]
    @Environment(\.mAccent) private var accent
    var body: some View {
        FlowLayout(spacing: 7) {
            ForEach(hosts, id: \.id) { host in
                HStack(spacing: 6) {
                    MDot(color: accent, size: 6)
                    Text(host.name).font(M.mono(12.5)).foregroundStyle(M.text2)
                }
                .padding(.horizontal, 11).padding(.vertical, 5)
                .background(M.fillFaint)
                .clipShape(Capsule())
            }
        }
    }
}
