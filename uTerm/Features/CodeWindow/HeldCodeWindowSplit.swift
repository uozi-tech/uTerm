import Foundation

/// 接回上次留下的会话时，把一个窗口的会话分成「回 Code 窗口的」和「回终端（工作区）窗口的」（本机与 SSH 两个恢复器共用）。
///
/// - Code 窗口写的布局（`HeldSessionLayout.windowRole` 是 Code）：Code 里的会话回 Code 窗口，用原来的窗口 id；
/// - 旧版写的、终端窗口里带着 Code 标签页的布局：Code 标签页连同它里面的会话拆到那台主机的 Code 窗口，其余照旧回终端窗口；
///   一个窗口里只有 Code 标签页（没有别的会话活着）时，Code 窗口沿用原来的窗口 id 和位置；
/// - 工具认不出来的会话（`CodeTabRecord.adoptableRuns` 不收的）照普通终端标签接回终端窗口，不丢；
/// - Code 里一个会话都没活着的不开 Code 窗口（没有会话带着它的布局，有意的简化）。
///
/// 同一台主机拆出来几份（重启前几个窗口里各有一个 Code 标签页）的由 `merge` 并成一份：每台主机一扇 Code 窗口。
nonisolated enum HeldCodeWindowSplit {
    /// 回终端（工作区）窗口的那一份。
    struct TerminalPart: Equatable {
        var windowID: UUID
        var sessions: [UUID]
        /// 去掉了 Code 的布局（树里 Code 的 id 不是会话，接回时照「布局里有、会话没了」丢掉）。
        var layout: HeldSessionLayout?
    }

    /// 回一台主机 Code 窗口的那一份。
    struct CodePart: Equatable {
        var host: CodeWindowHost
        var windowID: UUID
        var sessions: [UUID]
        /// 只带这台主机的 Code（`codeTabs`），标成 Code 窗口写的。
        var layout: HeldSessionLayout
    }

    struct Result: Equatable {
        var terminal: TerminalPart?
        var code: [CodePart]
    }

    /// `live`：这个窗口里还活着的会话（按恢复器的顺序）。`host`：一个 Code 记录是哪台主机的；nil = 不开（主机已经删了）。
    static func split(windowID: UUID, live: [UUID], layout: HeldSessionLayout?,
                      host: (CodeTabRecord) -> CodeWindowHost?, newID: () -> UUID = { UUID() }) -> Result {
        guard let layout, let records = layout.codeTabs, !records.isEmpty else {
            return Result(terminal: live.isEmpty ? nil : TerminalPart(windowID: windowID, sessions: live, layout: layout),
                          code: [])
        }
        let runs = CodeTabRecord.adoptableRuns(records, live: Set(live))
        var hosts: [CodeWindowHost] = []
        var grouped: [CodeWindowHost: (records: [CodeTabRecord], sessions: Set<UUID>)] = [:]
        for record in records {
            guard let host = host(record), let adoptable = runs[record.id], !adoptable.isEmpty else { continue }
            if grouped[host] == nil { hosts.append(host) }
            grouped[host, default: ([], [])].records.append(record)
            grouped[host]?.sessions.formUnion(adoptable.map(\.session))
        }
        let inCode = grouped.values.reduce(into: Set<UUID>()) { $0.formUnion($1.sessions) }
        let remaining = live.filter { !inCode.contains($0) }
        let isCodeWindow = layout.isCodeWindow

        var terminal: TerminalPart?
        if !remaining.isEmpty {
            var stripped = layout
            stripped.codeTabs = nil
            stripped.windowRole = nil
            terminal = TerminalPart(windowID: isCodeWindow ? newID() : windowID, sessions: remaining, layout: stripped)
        }
        // 原来的窗口 id 给谁：Code 窗口写的给 Code；终端窗口里只剩 Code 的也给 Code（第一台主机）。
        var keepsWindowID = isCodeWindow || terminal == nil
        var code: [CodePart] = []
        for host in hosts {
            guard let group = grouped[host] else { continue }
            var codeLayout = layout
            codeLayout.codeTabs = group.records
            codeLayout.windowRole = HeldSessionLayout.codeWindowRole
            codeLayout.windowOrder = nil
            if !keepsWindowID { codeLayout.window = nil }
            code.append(CodePart(host: host, windowID: keepsWindowID ? windowID : newID(),
                                 sessions: live.filter(group.sessions.contains), layout: codeLayout))
            keepsWindowID = false
        }
        return Result(terminal: terminal, code: code)
    }

    /// 同一台主机的几份并成一份：最新的那份布局为底，别的那几份的 Code 记录接在后面（接回后几处 Code 再并成一个，
    /// `TerminalWindowModel.consolidateCode`），会话一个不少。保持各主机第一次出现的先后。
    static func merge(_ parts: [CodePart]) -> [CodePart] {
        var hosts: [CodeWindowHost] = []
        var grouped: [CodeWindowHost: [CodePart]] = [:]
        for part in parts {
            if grouped[part.host] == nil { hosts.append(part.host) }
            grouped[part.host, default: []].append(part)
        }
        return hosts.compactMap { host in
            guard let group = grouped[host], var base = group.max(by: { $0.layout.revision < $1.layout.revision })
            else { return nil }
            guard group.count > 1 else { return base }
            let others = group.filter { $0.windowID != base.windowID }
            base.layout.codeTabs = (base.layout.codeTabs ?? []) + others.flatMap { $0.layout.codeTabs ?? [] }
            var seen = Set(base.sessions)
            for session in others.flatMap(\.sessions) where seen.insert(session).inserted { base.sessions.append(session) }
            return base
        }
    }
}
