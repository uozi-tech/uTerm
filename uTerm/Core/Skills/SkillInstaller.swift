import Darwin
import Foundation

nonisolated enum SkillInstallError: Error, LocalizedError, Sendable {
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .failed(let message): return message
        }
    }
}

/// `~/.<tool>/skills/<slug>`（或 `~/.local/bin/utermctl`）的安装状态。
nonisolated enum SkillInstallStatus: Sendable, Equatable {
    /// 目标位置不存在。
    case notInstalled
    /// 符号链接指向**当前 app 包**里的技能，且包内文件在。
    case installed
    /// uTerm 建的链接，但没指向当前 app 包：旧版本指向沙盒容器、app 搬了家、链到了
    /// 另一份 uTerm。启动与打开设置页时自动改指（`SkillInstaller.reconcile`），
    /// 用户不用动手。
    case brokenLink
    /// 目标已被占用：普通文件/真实目录，或符号链接指向与 uTerm 无关的位置。
    case conflict(reason: String)

    var displayLabel: String {
        switch self {
        case .notInstalled: return String(localized: "未安装", comment: "技能安装状态")
        case .installed: return String(localized: "已安装", comment: "技能安装状态")
        case .brokenLink: return String(localized: "需修复", comment: "技能安装状态：链接需要修复")
        case .conflict: return String(localized: "冲突", comment: "技能安装状态：目标位置被占用")
        }
    }

    var canInstall: Bool {
        switch self {
        case .notInstalled, .brokenLink: return true
        case .installed, .conflict: return false
        }
    }

    /// 确认由 uTerm 建的链接都可卸载。
    var canUninstall: Bool {
        switch self {
        case .installed, .brokenLink: return true
        case .notInstalled, .conflict: return false
        }
    }

    var conflictReason: String? {
        if case .conflict(let reason) = self { return reason }
        return nil
    }
}

/// 纯 Foundation 的技能安装器：在 `~/.<tool>/skills/<slug>` 建**直接指向 app 包内**
/// `Contents/Resources/Skills/<slug>` 的符号链接。
///
/// 为什么链到包内、而不是链到 app 自己写出的一份：
/// - **沙盒容器对别家开发者的进程不可读**。macOS 27 起访问别家的 app 数据容器默认拒绝、
///   不再弹窗；没给完全磁盘访问权限的 AI CLI 顺着链接读容器里的 `SKILL.md` 直接 `EPERM`
///   （实测：同一个无授权进程读容器文件 `EPERM`，读 `uTerm.app` 包内文件、列包内目录都行）。
/// - **沙盒 app 写出的文件必带 `com.apple.quarantine`**，可执行文件直接 exec 必 `EPERM`，
///   而且沙盒进程摘不掉（见 `SkillInstallerTests.testAppWrittenFileIsQuarantinedAndCannotBeExecuted`）。
///   包内文件随 app 签名、公证，没有这个问题。
/// - Sparkle 原地替换 app，技能内容自动跟着升级，不需要任何物化/自检。
///
/// 代价是链接绑死 app 路径，所以有 `reconcile`：启动时把 uTerm 建过的链接整包改指到
/// 当前 app 包（**正在运行的那份 uTerm 说了算**）。
///
/// `home` 与 `bundleURL` 可注入便于测试；生产用真实家目录与 `Bundle.main`。
nonisolated struct SkillInstaller: Sendable {
    let definition: SkillDefinition
    let homeDirectoryURL: URL
    /// 技能所在的 app 包（`…/uTerm.app`）。
    let bundleURL: URL

    init(
        definition: SkillDefinition,
        homeDirectoryURL: URL = SkillTarget.realHomeDirectoryURL,
        bundleURL: URL = Bundle.main.bundleURL
    ) {
        self.definition = definition
        self.homeDirectoryURL = homeDirectoryURL
        self.bundleURL = bundleURL.standardizedFileURL
    }

    /// 链接目标：`<bundle>/Contents/Resources/Skills/<slug>`。
    var sourceDirectoryURL: URL {
        Self.skillsDirectoryURL(inBundle: bundleURL)
            .appending(path: definition.slug, directoryHint: .isDirectory)
            .standardizedFileURL
    }

    static func skillsDirectoryURL(inBundle bundleURL: URL) -> URL {
        bundleURL
            .appending(path: "Contents/Resources/Skills", directoryHint: .isDirectory)
            .standardizedFileURL
    }

    func targetLinkURL(for target: SkillTarget) -> URL {
        target.skillsDirectoryURL(homeDirectoryURL: homeDirectoryURL)
            .appending(path: definition.slug)
    }

    /// 用户是否在用该工具：以其 CLI 配置目录 `<home>/.<tool>` 是否存在为判据。
    /// 跟随符号链接（软链到真实目录也算）。这是技能可安装的判据，与桌面 app 无关。
    func isToolPresent(_ target: SkillTarget) -> Bool {
        var isDirectory: ObjCBool = false
        let exists = FileManager.default.fileExists(
            atPath: target.configDirectoryURL(homeDirectoryURL: homeDirectoryURL).path,
            isDirectory: &isDirectory
        )
        return exists && isDirectory.boolValue
    }

    /// 当前 app 包装不了技能的原因；nil 表示可以装。
    var unavailableReason: String? {
        if let reason = Self.transientBundleReason(bundleURL) { return reason }
        guard Self.fileType(at: sourceDirectoryURL.appending(path: "SKILL.md")) == S_IFREG else {
            return String(localized: "uTerm.app 里缺少技能文件（\(definition.slug)），重新安装 uTerm 即可。")
        }
        return nil
    }

    /// app 跑在**会消失的位置**时拒绝建链接，否则链上去很快就悬空：
    /// - App Translocation：从「下载」里直接双击、没拖进「应用程序」时，系统把 app 挂到
    ///   一个随机的只读路径上运行；
    /// - 磁盘映像里直接运行（只读卷，推出即没）。
    /// 两者都是只读卷，`/AppTranslocation/` 再兜一道。
    static func transientBundleReason(_ bundleURL: URL) -> String? {
        let readOnly = (try? bundleURL.resourceValues(forKeys: [.volumeIsReadOnlyKey]))?
            .volumeIsReadOnly == true
        guard readOnly || bundleURL.path.contains("/AppTranslocation/") else { return nil }
        return String(localized: "uTerm 正从临时位置运行（磁盘映像，或下载后没拖进「应用程序」），先把 uTerm.app 移到「应用程序」文件夹再安装。")
    }

    func status(for target: SkillTarget) -> SkillInstallStatus {
        let link = targetLinkURL(for: target)
        guard let type = Self.fileType(at: link) else {
            return .notInstalled
        }
        guard type == S_IFLNK else {
            return .conflict(reason: type == S_IFDIR
                ? String(localized: "已存在同名目录（非 uTerm 创建）")
                : String(localized: "已存在同名文件（非 uTerm 创建）"))
        }
        guard let resolved = Self.linkDestination(of: link) else {
            return .conflict(reason: String(localized: "无法读取符号链接目标"))
        }
        // 故意按字面路径比较、不做 resolvingSymlinksInPath：链接是用绝对路径建的，
        // 存的就是这个路径。解析符号链接反而可能在 /var → /private/var 这类前缀上误判。
        if resolved.path == sourceDirectoryURL.path {
            return Self.fileType(at: sourceDirectoryURL) == S_IFDIR ? .installed : .brokenLink
        }
        if Self.looksLikeManagedSkillLocation(resolved, slug: definition.slug) {
            return .brokenLink
        }
        return .conflict(reason: String(localized: "符号链接指向其它位置：\(resolved.path)"))
    }

    /// 建（或改指）链接。真冲突抛错，不覆盖用户文件；app 在临时位置或包内缺技能时
    /// 抛错且**不动**既有链接。
    func install(target: SkillTarget) throws {
        if let reason = unavailableReason {
            throw SkillInstallError.failed(String(localized: "\(target.displayName)：\(reason)"))
        }
        let link = targetLinkURL(for: target)
        switch status(for: target) {
        case .installed:
            return // 幂等
        case .conflict(let reason):
            throw SkillInstallError.failed(String(localized: "\(target.displayName)：\(reason)"))
        case .brokenLink:
            // 只删这条已确认是 uTerm 建的符号链接，不碰它指向的东西。
            do {
                try FileManager.default.removeItem(at: link)
            } catch {
                throw SkillInstallError.failed(
                    String(localized: "\(target.displayName)：无法替换旧链接（\(error.localizedDescription)）")
                )
            }
        case .notInstalled:
            break
        }
        do {
            try FileManager.default.createDirectory(
                at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: sourceDirectoryURL)
        } catch {
            throw SkillInstallError.failed(
                String(localized: "\(target.displayName)：无法写入 \(link.path)（\(error.localizedDescription)）")
            )
        }
    }

    /// 仅删除「确认由 uTerm 建的」符号链接；其它情况抛错且不动文件。
    func uninstall(target: SkillTarget) throws {
        switch status(for: target) {
        case .installed, .brokenLink:
            try FileManager.default.removeItem(at: targetLinkURL(for: target))
        case .notInstalled:
            return
        case .conflict(let reason):
            throw SkillInstallError.failed(String(localized: "\(target.displayName)：未删除（\(reason)）"))
        }
    }

    /// 这个路径是不是 uTerm 建过的技能链接会指向的地方：
    /// - 当前形态：`<X>.app/Contents/Resources/Skills/<slug>`（app 搬家、另一份 uTerm）；
    /// - 旧形态：`…/uTerm/Skills/<slug>`（1.12 – 1.16 物化在 Application Support，
    ///   沙盒版在容器里）。
    static func looksLikeManagedSkillLocation(_ url: URL, slug: String) -> Bool {
        let parts = url.standardizedFileURL.pathComponents
        guard parts.count >= 3, parts[parts.count - 1] == slug, parts[parts.count - 2] == "Skills"
        else { return false }
        if parts[parts.count - 3] == "uTerm" { return true }
        return parts.count >= 6
            && parts[parts.count - 3] == "Resources"
            && parts[parts.count - 4] == "Contents"
            && parts[parts.count - 5].hasSuffix(".app")
    }

    /// 这个路径看起来是不是某个 uTerm 副本**包内**的客户端，即末四段为
    /// `<X>.app/Contents/Resources/<name>`。app 换了位置（或另一份拷贝）时，
    /// 旧链接靠这个判成「我们建的、只是指向旧位置」，而不是与 uTerm 无关的冲突。
    static func looksLikeBundledClient(_ url: URL, executableName: String) -> Bool {
        let parts = url.standardizedFileURL.pathComponents
        guard parts.count >= 4 else { return false }
        return parts[parts.count - 1] == executableName
            && parts[parts.count - 2] == "Resources"
            && parts[parts.count - 3] == "Contents"
            && parts[parts.count - 4].hasSuffix(".app")
    }

    /// 读符号链接目标并规范成绝对路径（相对目标按链接所在目录解析）。
    static func linkDestination(of link: URL) -> URL? {
        guard let destination = try? FileManager.default
            .destinationOfSymbolicLink(atPath: link.path) else { return nil }
        return (destination as NSString).isAbsolutePath
            ? URL(fileURLWithPath: destination).standardizedFileURL
            : link.deletingLastPathComponent().appending(path: destination).standardizedFileURL
    }

    /// `lstat` 的文件类型位（不跟随符号链接）。路径不存在返回 nil。
    static func fileType(at url: URL) -> mode_t? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return nil }
        return info.st_mode & S_IFMT
    }

    /// 对每个元素执行操作；保留首个错误并在全部跑完后抛出（整包尽力而为）。
    static func forEach<T>(_ items: [T], _ operation: (T) throws -> Void) throws {
        var firstError: Error?
        for item in items {
            do { try operation(item) } catch { if firstError == nil { firstError = error } }
        }
        if let firstError { throw firstError }
    }
}

// MARK: - 自动对齐

nonisolated extension SkillInstaller {
    /// 把一个工具下 uTerm 建过的技能链接**整包**对齐到当前 app 包：旧链接改指、catalog
    /// 里新增的技能补上、已并入别处的旧技能（`SkillDefinition.retiredSlugs`）摘掉。
    ///
    /// - 该工具下一条 uTerm 的链接都没有（没装过、用户卸载了）→ 不动，尊重用户的选择；
    ///   只有旧技能的链接也算装过 —— 这正是从四份技能升级上来的老用户；
    /// - app 在临时位置（或包内缺技能）→ 不动，免得把能用的链接改指到马上会消失的路径；
    /// - 真冲突的位置不动，其余照样对齐，跑完抛首个错误。
    static func reconcile(_ installers: [SkillInstaller], target: SkillTarget) throws {
        guard let first = installers.first,
              first.isToolPresent(target),
              first.unavailableReason == nil
        else { return }
        let retired = retiredLinks(homeDirectoryURL: first.homeDirectoryURL, target: target)
        let statuses = installers.map { $0.status(for: target) }
        guard !retired.isEmpty || statuses.contains(where: { $0 == .installed || $0 == .brokenLink })
        else { return }
        let installed = Result { try forEach(installers) { try $0.install(target: target) } }
        try removeRetiredLinks(homeDirectoryURL: first.homeDirectoryURL, target: target)
        try installed.get()
    }

    /// 该工具下 uTerm 建过的旧技能链接（`SkillDefinition.retiredSlugs`）。只认指向技能目录
    /// 形态（包内或旧副本）的符号链接，用户自己的同名文件/目录/别处的链接不算。
    static func retiredLinks(homeDirectoryURL: URL, target: SkillTarget) -> [URL] {
        let directory = target.skillsDirectoryURL(homeDirectoryURL: homeDirectoryURL)
        return SkillDefinition.retiredSlugs.compactMap { slug in
            let link = directory.appending(path: slug)
            guard fileType(at: link) == S_IFLNK,
                  let resolved = linkDestination(of: link),
                  looksLikeManagedSkillLocation(resolved, slug: slug)
            else { return nil }
            return link
        }
    }

    /// 摘掉 `retiredLinks`。删的是链接本身，不碰它指向的东西。
    static func removeRetiredLinks(homeDirectoryURL: URL, target: SkillTarget) throws {
        try forEach(retiredLinks(homeDirectoryURL: homeDirectoryURL, target: target)) { link in
            do {
                try FileManager.default.removeItem(at: link)
            } catch {
                throw SkillInstallError.failed(
                    String(localized: "\(target.displayName)：无法删除旧技能链接 \(link.lastPathComponent)（\(error.localizedDescription)）")
                )
            }
        }
    }

    /// 启动时跑一次（后台）：全部工具的技能链接、以及开关开着的 `~/.local/bin/utermctl`
    /// 对齐到当前 app 包，然后清掉旧版本物化在容器里的技能副本。
    ///
    /// 这是老用户的升级路径：1.12 – 1.16 的链接指向沙盒容器，macOS 27 上别的进程读不到。
    /// 升级后第一次启动就自动改指，不用打开设置页、也不用重装。
    ///
    /// 测试宿主里不调（`BackgroundLaunchMode.isRunningInTestHost`），否则跑一次测试就会
    /// 把开发机上真实的 `~/.claude/skills` 改指到 DerivedData 里的测试构建。
    static func reconcileOnLaunch(isInstalled: Bool = AppInstallLocation.isCurrentInstalled) {
        // 开发构建（DerivedData、worktree 里编出来的）不动链接：改指向它之后，utermctl 的按需启动会拉起这个
        // 开发构建，它又以本机身份注册中继、顶掉正式版。调试命令行用 UTERM_CONTROL_SOCKET 指过去。
        guard isInstalled else {
            AppLogger.info("开发构建不对齐技能与 utermctl 的链接", category: "skills")
            return
        }
        Task.detached(priority: .utility) {
            let installers = SkillDefinition.catalog.map { SkillInstaller(definition: $0) }
            for target in SkillTarget.allCases {
                do {
                    try reconcile(installers, target: target)
                } catch {
                    AppLogger.warn(
                        "启动期对齐 \(target.displayName) 的技能链接失败：\(error.localizedDescription)",
                        category: "skills"
                    )
                }
            }
            if UserDefaults.standard.bool(forKey: BinLinkInstaller.enabledDefaultsKey) {
                let binLink = BinLinkInstaller()
                if binLink.status().canInstall {
                    do {
                        try binLink.install()
                    } catch {
                        AppLogger.warn(
                            "启动期对齐 ~/.local/bin/utermctl 失败：\(error.localizedDescription)",
                            category: "skills"
                        )
                    }
                }
            }
            removeLegacySourceIfUnused(installers: installers)
            if UserDefaults.standard.bool(forKey: ComputeDockRulesInstaller.hasActivatedRDMADefaultsKey) {
                ComputeDockRulesInstaller().reconcileAll(rdmaEligible: true)
            }
        }
    }

    /// 旧版本物化出的技能副本：`<容器>/Application Support/uTerm/Skills`。
    static var legacySourceRootURL: URL {
        ControlProtocol.applicationSupportDirectory
            .appending(path: "Skills", directoryHint: .isDirectory)
            .standardizedFileURL
    }

    /// 没有任何链接再指向旧副本时把它删掉（它在 uTerm 自己的容器里，删得动）。
    /// 还有链接指着（比如那个位置冲突、没对齐成功）就留着，不把现状弄得更糟。
    static func removeLegacySourceIfUnused(
        installers: [SkillInstaller],
        legacyRoot: URL = legacySourceRootURL
    ) {
        guard fileType(at: legacyRoot) == S_IFDIR else { return }
        let prefix = legacyRoot.path.hasSuffix("/") ? legacyRoot.path : legacyRoot.path + "/"
        // 旧技能的链接也可能还指着旧副本（这一处没对齐成功），同样要留着。
        let slugs = installers.map(\.definition.slug) + SkillDefinition.retiredSlugs
        let home = installers.first?.homeDirectoryURL ?? SkillTarget.realHomeDirectoryURL
        for slug in slugs {
            for target in SkillTarget.allCases {
                let link = target.skillsDirectoryURL(homeDirectoryURL: home).appending(path: slug)
                guard fileType(at: link) == S_IFLNK,
                      let resolved = linkDestination(of: link)
                else { continue }
                if resolved.path.hasPrefix(prefix) { return }
            }
        }
        do {
            try FileManager.default.removeItem(at: legacyRoot)
        } catch {
            AppLogger.warn(
                "删除旧的技能副本失败：\(error.localizedDescription)", category: "skills")
        }
    }
}

// MARK: - ~/.local/bin/utermctl（可选）

/// 把 app 包内的客户端再往 `~/.local/bin/utermctl` 链一条，让它进用户的 PATH。
///
/// **默认关**（设置页开关，`UserDefaults` 键 `control.linkToLocalBin`）。技能自带的
/// `~/.<tool>/skills/uterm/bin/utermctl` 才是主路径 —— 装了技能就一定能跑，不依赖
/// 用户的 shell 环境；这条链接只是给「在自己终端里也想直接敲 utermctl」的人省一步。
///
/// 链接目标是 `uTerm.app/Contents/Resources/utermctl`，与技能目录里那份同源（构建期从
/// 同一个 `scripts/utermctl` 拷进包里），app 升级时两边同时更新。app 搬家后由
/// `SkillInstaller.reconcileOnLaunch` 自动改指。
///
/// 冲突规则与 `SkillInstaller` 一致：只认自己建的符号链接，同名真实文件（比如用户
/// 自己编译的同名工具）判 `conflict` 且绝不覆盖。
///
/// 沙盒下要能写到这里，`uTerm.entitlements` 必须有
/// `temporary-exception.files.home-relative-path.read-write` 的 `/.local/bin/`，以及给没有
/// `~/.local` 的账号建这一层用的字面路径 `/.local`。
nonisolated struct BinLinkInstaller: Sendable {
    /// 设置页开关落的 `UserDefaults` 键。
    static let enabledDefaultsKey = DefaultsKey.controlLinkToLocalBin
    static let executableName = "utermctl"

    let homeDirectoryURL: URL
    let bundleURL: URL

    init(
        homeDirectoryURL: URL = SkillTarget.realHomeDirectoryURL,
        bundleURL: URL = Bundle.main.bundleURL
    ) {
        self.homeDirectoryURL = homeDirectoryURL
        self.bundleURL = bundleURL.standardizedFileURL
    }

    /// `<bundle>/Contents/Resources/utermctl`。
    var sourceURL: URL {
        bundleURL
            .appending(path: "Contents/Resources", directoryHint: .isDirectory)
            .appending(path: Self.executableName)
            .standardizedFileURL
    }

    /// `<home>/.local/bin`。
    var binDirectoryURL: URL {
        homeDirectoryURL
            .appending(path: ".local", directoryHint: .isDirectory)
            .appending(path: "bin", directoryHint: .isDirectory)
            .standardizedFileURL
    }

    /// `<home>/.local/bin/utermctl`。
    var linkURL: URL {
        binDirectoryURL.appending(path: Self.executableName)
    }

    func status() -> SkillInstallStatus {
        let name = Self.executableName
        guard let type = SkillInstaller.fileType(at: linkURL) else {
            return .notInstalled
        }
        guard type == S_IFLNK else {
            return .conflict(reason: type == S_IFDIR
                ? String(localized: "~/.local/bin/\(name) 是一个目录")
                : String(localized: "~/.local/bin/\(name) 已被别的文件占用（非 uTerm 创建）"))
        }
        guard let resolved = SkillInstaller.linkDestination(of: linkURL) else {
            return .conflict(reason: String(localized: "无法读取符号链接目标"))
        }
        if resolved.path == sourceURL.path {
            return SkillInstaller.fileType(at: sourceURL) == nil ? .brokenLink : .installed
        }
        // 我们自己建的、只是指向旧位置：app 搬家/另一份 uTerm 的包内脚本，或 1.12 – 1.16
        // 物化出的 `…/uTerm/Skills/uterm-run/bin/utermctl`。
        if SkillInstaller.looksLikeBundledClient(resolved, executableName: name)
            || looksLikeLegacyMaterializedClient(resolved) {
            return .brokenLink
        }
        return .conflict(reason: String(localized: "符号链接指向其它位置：\(resolved.path)"))
    }

    private func looksLikeLegacyMaterializedClient(_ url: URL) -> Bool {
        let parts = url.standardizedFileURL.pathComponents
        guard parts.count >= 5,
              parts[parts.count - 1] == Self.executableName,
              parts[parts.count - 2] == "bin"
        else { return false }
        let skillRoot = url.deletingLastPathComponent().deletingLastPathComponent()
        return SkillInstaller.looksLikeManagedSkillLocation(
            skillRoot, slug: SkillDefinition.legacyClientSlug)
    }

    /// 建 `~/.local/bin` → 建（或改指）链接。真冲突抛错，绝不覆盖用户的文件。
    func install() throws {
        if let reason = SkillInstaller.transientBundleReason(bundleURL) {
            throw SkillInstallError.failed(reason)
        }
        guard SkillInstaller.fileType(at: sourceURL) != nil else {
            throw SkillInstallError.failed(String(localized: "uTerm.app 里缺少 \(Self.executableName)，重新安装 uTerm 即可。"))
        }
        switch status() {
        case .installed:
            return // 幂等
        case .conflict(let reason):
            throw SkillInstallError.failed(reason)
        case .brokenLink:
            // 已确认是 uTerm 建的**符号链接**，删掉重建即可 —— 删的是链接本身。
            do {
                try FileManager.default.removeItem(at: linkURL)
            } catch {
                throw SkillInstallError.failed(
                    String(localized: "无法替换既有的 ~/.local/bin/\(Self.executableName)（\(error.localizedDescription)）")
                )
            }
        case .notInstalled:
            break
        }
        do {
            try FileManager.default.createDirectory(
                at: binDirectoryURL, withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(at: linkURL, withDestinationURL: sourceURL)
        } catch {
            throw SkillInstallError.failed(
                String(localized: "无法写入 \(linkURL.path)（\(error.localizedDescription)）")
            )
        }
    }

    /// 只删「确认由 uTerm 建的」符号链接。
    func uninstall() throws {
        switch status() {
        case .installed, .brokenLink:
            try FileManager.default.removeItem(at: linkURL)
        case .notInstalled:
            return
        case .conflict(let reason):
            throw SkillInstallError.failed(String(localized: "未删除（\(reason)）"))
        }
    }
}

// MARK: - 雷电 RDMA 算力底座全局规则自动维护

/// 为实际启用过雷电 RDMA 的用户自动在已安装 uTerm 技能的 AI CLI 全局规则文件
/// （`~/.claude/CLAUDE.md`、`~/.gemini/GEMINI.md`、`~/.codex/AGENTS.md`）中维护受管段落。
///
/// 严守三条边界：
/// 1. **非 RDMA 用户零打扰**：未激活过雷电 RDMA（`rdmaEligible == false`）时绝不创建或修改任何文件；
/// 2. **尊重工具安装选择与显式退订**：只对「已安装 `uterm` 技能」的 target 维护；若存在退订哨兵
///    `~/.local/bin/.uterm-no-agent-rules`（由 `utermctl workspace agent-rules --disable` 建立）则跳过；
/// 3. **只改受管标记内部**：用 `<!-- uterm-compute-dock -->` … `<!-- /uterm-compute-dock -->` 包裹，
///    用户的其它规则一字不动；卸载某工具的 uTerm 技能时自动摘除该段落（文件若因此变空则顺手删掉空文件）。
nonisolated struct ComputeDockRulesInstaller: Sendable {
    static let hasActivatedRDMADefaultsKey = "skills.hasActivatedRDMA"
    static let optOutRelativePath = ".local/bin/.uterm-no-agent-rules"
    static let startMarker = "<!-- uterm-compute-dock -->"
    static let endMarker = "<!-- /uterm-compute-dock -->"
    static let claudeHookCommand = "~/.local/bin/utermctl workspace claude-hook"
    static let claudeHookMarker = "utermctl workspace claude-hook"
    static let claudeHookTimeoutSeconds = 5

    static let controllerBlock: String = [
        startMarker,
        "## Thunderbolt 5 RDMA Compute & Storage Dock (uTerm)",
        "",
        "This Mac is paired with a Thunderbolt (RDMA zero-copy) compute & storage Mac via `utermctl` (`~/.local/bin/utermctl` or the `uterm` skill). All compute dock commands **automatically fall back to local execution with 0 errors when unplugged/offline**.",
        "",
        "- **Default for builds & tests**: Run compilation and test commands (`xcodebuild`, `swift build`/`test`, `go build`/`test`, `cargo build`/`test`, `make build`/`test`, `pnpm`/`npm` build & test, etc.) via `utermctl offload -- <command>` by default — do **not** skip offload just because a change looks small or targets a single module/test. Works for any repository under `~/Workspace` (auto delta-syncs to `/Users/Shared/Workspace/<org>/<repo>` and shares `/Users/Shared/Workspace/.uterm/cas-cache`; pass `--pull <rel-path>` to pull artifacts back via RDMA).",
        "- **When to run locally instead**: Only bypass `utermctl offload` when a command requires local-only resources — e.g. local code-signing certificates/Keychain, an attached physical device, a local iOS Simulator / interactive GUI window, or inspecting local-only runtime state.",
        "- **Full XCTest suites**: Use `utermctl shard-test --scheme <Scheme>` to shard test classes 65:35 across the remote + local Mac concurrently using historical timings (`~/.uterm/test-timings.json`).",
        "- **Workspace management**: `utermctl workspace status` / `utermctl workspace init` / `utermctl workspace sync` (if a repository is outside `~/Workspace`, register it once with `utermctl workspace init --remote-path /Users/Shared/Workspace/<org>/<repo>`).",
        "- **Parallel background agent sandboxes**: Use `utermctl workspace spawn-agent --branch <branch> [--command \"<cmd>\"]` to spin up an isolated APFS CoW `git worktree` on the remote Mac without touching the local working tree.",
        "- For full flags & JSON schemas, read the `uterm` skill (`references/compute-dock.md`).",
        endMarker,
    ].joined(separator: "\n")

    let homeDirectoryURL: URL
    let bundleURL: URL

    init(
        homeDirectoryURL: URL = SkillTarget.realHomeDirectoryURL,
        bundleURL: URL = Bundle.main.bundleURL
    ) {
        self.homeDirectoryURL = homeDirectoryURL.standardizedFileURL
        self.bundleURL = bundleURL.standardizedFileURL
    }

    var optOutFileURL: URL {
        homeDirectoryURL.appending(path: Self.optOutRelativePath).standardizedFileURL
    }

    var isOptedOut: Bool {
        SkillInstaller.fileType(at: optOutFileURL) != nil
    }

    /// 首次或再次检测到雷电 RDMA 激活时由主程序调用：记下资格并在后台幂等对齐全部已安装工具的规则段落。
    static func noteRDMAActivated(
        defaults: UserDefaults = .standard,
        isInstalled: Bool = AppInstallLocation.isCurrentInstalled
    ) {
        let firstTime = !defaults.bool(forKey: hasActivatedRDMADefaultsKey)
        if firstTime {
            defaults.set(true, forKey: hasActivatedRDMADefaultsKey)
        }
        guard isInstalled else { return }
        Task.detached(priority: .utility) {
            ComputeDockRulesInstaller().reconcileAll(rdmaEligible: true)
        }
    }

    func reconcileAll(rdmaEligible: Bool) {
        guard rdmaEligible, !isOptedOut else { return }
        for target in SkillTarget.allCases {
            try? reconcile(target: target, rdmaEligible: rdmaEligible)
        }
    }

    func reconcile(target: SkillTarget, rdmaEligible: Bool) throws {
        guard rdmaEligible, !isOptedOut,
              let fileURL = target.globalInstructionFileURL(homeDirectoryURL: homeDirectoryURL)
        else { return }
        let uTermSkill = SkillInstaller(
            definition: .uTerm, homeDirectoryURL: homeDirectoryURL, bundleURL: bundleURL)
        guard uTermSkill.isToolPresent(target), uTermSkill.status(for: target) == .installed else {
            return
        }
        // 读不了、不是 UTF-8、标记不成对（缺一个或重复）一律不动：宁可不写，也不能盖掉用户的规则。
        if let file = Self.readRulesFile(fileURL),
           let updated = Self.upsertingBlock(Self.controllerBlock, into: file.text),
           updated != file.text {
            try Data(updated.utf8).write(to: file.writeURL, options: .atomic)
        }
        if target == .claude {
            try reconcileClaudeHook()
        }
    }

    func remove(target: SkillTarget) throws {
        if let fileURL = target.globalInstructionFileURL(homeDirectoryURL: homeDirectoryURL),
           SkillInstaller.fileType(at: fileURL) != nil,
           let file = Self.readRulesFile(fileURL),
           file.text.contains(Self.startMarker) || file.text.contains(Self.endMarker),
           let stripped = Self.removingBlock(from: file.text),
           stripped != file.text {
            if stripped.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               SkillInstaller.fileType(at: fileURL) == S_IFREG {
                try? FileManager.default.removeItem(at: fileURL)
            } else {
                try Data(stripped.utf8).write(to: file.writeURL, options: .atomic)
            }
        }
        if target == .claude {
            try removeClaudeHook()
        }
    }

    private func reconcileClaudeHook() throws {
        guard let settingsURL = SkillTarget.claude.claudeSettingsFileURL(homeDirectoryURL: homeDirectoryURL),
              let file = Self.readRulesFile(settingsURL),
              let updated = Self.upsertingClaudeHook(into: file.text),
              updated != file.text
        else { return }
        try Data(updated.utf8).write(to: file.writeURL, options: .atomic)
    }

    private func removeClaudeHook() throws {
        guard let settingsURL = SkillTarget.claude.claudeSettingsFileURL(homeDirectoryURL: homeDirectoryURL),
              SkillInstaller.fileType(at: settingsURL) != nil,
              let file = Self.readRulesFile(settingsURL),
              let updated = Self.removingClaudeHook(from: file.text),
              updated != file.text
        else { return }
        try Data(updated.utf8).write(to: file.writeURL, options: .atomic)
    }

    private static var managedClaudeHookEntry: [String: Any] {
        [
            "matcher": "Bash",
            "hooks": [
                [
                    "type": "command",
                    "command": claudeHookCommand,
                    "timeout": claudeHookTimeoutSeconds,
                ] as [String: Any],
            ],
        ]
    }

    private static func isManagedClaudeHookEntry(_ entry: Any) -> Bool {
        guard let dict = entry as? [String: Any],
              (dict["matcher"] as? String) == "Bash",
              let hooks = dict["hooks"] as? [Any]
        else { return false }
        return hooks.contains { item in
            guard let itemDict = item as? [String: Any],
                  let command = itemDict["command"] as? String
            else { return false }
            return command.contains(claudeHookMarker)
        }
    }

    private static func isExactManagedClaudeHookEntry(_ entry: Any) -> Bool {
        guard let dict = entry as? [String: Any],
              dict.count == 2,
              (dict["matcher"] as? String) == "Bash",
              let hooks = dict["hooks"] as? [Any],
              hooks.count == 1,
              let item = hooks[0] as? [String: Any],
              item.count == 3,
              (item["type"] as? String) == "command",
              (item["command"] as? String) == claudeHookCommand,
              let timeout = item["timeout"] as? NSNumber,
              CFGetTypeID(timeout) != CFBooleanGetTypeID(),
              timeout.intValue == claudeHookTimeoutSeconds
        else { return false }
        return true
    }

    private static func parseClaudeSettingsObject(_ text: String) -> [String: Any]? {
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return [:]
        }
        guard let data = text.data(using: .utf8),
              let raw = try? JSONSerialization.jsonObject(with: data, options: []),
              let root = raw as? [String: Any]
        else { return nil }
        if let hooksAny = root["hooks"] {
            guard let hooks = hooksAny as? [String: Any] else { return nil }
            if let preAny = hooks["PreToolUse"], !(preAny is [Any]) {
                return nil
            }
        }
        return root
    }

    private static func serializeClaudeSettings(_ root: [String: Any]) -> String? {
        guard JSONSerialization.isValidJSONObject(root),
              let data = try? JSONSerialization.data(
                  withJSONObject: root,
                  options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
              ),
              var text = String(data: data, encoding: .utf8)
        else { return nil }
        if !text.hasSuffix("\n") { text.append("\n") }
        return text
    }

    /// 往 `~/.claude/settings.json` 写入受管 `PreToolUse` Hook；已存在且一致返回原文（不重写），损坏 JSON 返回 nil。
    static func upsertingClaudeHook(into existing: String) -> String? {
        guard var root = parseClaudeSettingsObject(existing) else { return nil }
        var hooks = (root["hooks"] as? [String: Any]) ?? [:]
        let pre = (hooks["PreToolUse"] as? [Any]) ?? []
        let managed = pre.filter { isManagedClaudeHookEntry($0) }
        if managed.count == 1, isExactManagedClaudeHookEntry(managed[0]) {
            return existing
        }
        var updatedPre = pre.filter { !isManagedClaudeHookEntry($0) }
        updatedPre.append(managedClaudeHookEntry)
        hooks["PreToolUse"] = updatedPre
        root["hooks"] = hooks
        return serializeClaudeSettings(root)
    }

    /// 从 `~/.claude/settings.json` 摘除受管 `PreToolUse` Hook；本来没有返回原文，损坏 JSON 返回 nil。
    static func removingClaudeHook(from existing: String) -> String? {
        guard var root = parseClaudeSettingsObject(existing) else { return nil }
        guard var hooks = root["hooks"] as? [String: Any],
              let pre = hooks["PreToolUse"] as? [Any],
              pre.contains(where: { isManagedClaudeHookEntry($0) })
        else { return existing }
        let remaining = pre.filter { !isManagedClaudeHookEntry($0) }
        if remaining.isEmpty {
            hooks.removeValue(forKey: "PreToolUse")
        } else {
            hooks["PreToolUse"] = remaining
        }
        if hooks.isEmpty {
            root.removeValue(forKey: "hooks")
        } else {
            root["hooks"] = hooks
        }
        return serializeClaudeSettings(root)
    }

    /// 规则文件的内容与真正要写的位置。不存在（父目录在）时内容为空、写到原路径；是符号链接时写到它指向的文件
    /// （原子写会把链接本身换成普通文件，用户用 dotfiles 管理的链接就断了）。读不了、不是 UTF-8、
    /// 链接悬空或指向的不是普通文件时回 nil。与 `utermctl` 的 `read_agent_rules_file` 同一口径。
    static func readRulesFile(_ fileURL: URL) -> (text: String, writeURL: URL)? {
        guard let type = SkillInstaller.fileType(at: fileURL) else {
            var isDirectory: ObjCBool = false
            let parent = fileURL.deletingLastPathComponent().path
            guard FileManager.default.fileExists(atPath: parent, isDirectory: &isDirectory),
                  isDirectory.boolValue else { return nil }
            return ("", fileURL)
        }
        var writeURL = fileURL
        if type == S_IFLNK {
            guard let real = Darwin.realpath(fileURL.path, nil) else { return nil }
            writeURL = URL(fileURLWithPath: String(cString: real))
            free(real)
        }
        guard SkillInstaller.fileType(at: writeURL) == S_IFREG,
              let data = try? Data(contentsOf: writeURL),
              let text = String(data: data, encoding: .utf8)
        else { return nil }
        return (text, writeURL)
    }

    enum BlockState: Equatable {
        /// 没有受管段落。
        case absent
        /// 正好一对标记，开始在前。
        case single
        /// 缺一个、重复或颠倒：不动它。
        case malformed
    }

    static func blockState(of text: String) -> BlockState {
        let starts = text.components(separatedBy: startMarker).count - 1
        let ends = text.components(separatedBy: endMarker).count - 1
        if starts == 0, ends == 0 { return .absent }
        guard starts == 1, ends == 1,
              let start = text.range(of: startMarker), let end = text.range(of: endMarker),
              start.upperBound <= end.lowerBound
        else { return .malformed }
        return .single
    }

    /// 写入或替换受管段落；标记残缺时回 nil（调用方不写）。
    static func upsertingBlock(_ block: String, into existing: String) -> String? {
        switch blockState(of: existing) {
        case .malformed:
            return nil
        case .single:
            guard let startRange = existing.range(of: startMarker),
                  let endRange = existing.range(of: endMarker) else { return nil }
            var copy = existing
            copy.replaceSubrange(startRange.lowerBound..<endRange.upperBound, with: block)
            if !copy.hasSuffix("\n") { copy.append("\n") }
            return copy
        case .absent:
            break
        }
        if existing.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return block + "\n"
        }
        let separator: String
        if existing.hasSuffix("\n\n") {
            separator = ""
        } else if existing.hasSuffix("\n") {
            separator = "\n"
        } else {
            separator = "\n\n"
        }
        return existing + separator + block + "\n"
    }

    /// 摘掉受管段落（顺带吞掉追加时多出来的一个空行）；没有段落原样返回，标记残缺时回 nil。
    static func removingBlock(from existing: String) -> String? {
        switch blockState(of: existing) {
        case .malformed:
            return nil
        case .absent:
            return existing
        case .single:
            break
        }
        guard let startRange = existing.range(of: startMarker),
              let endRange = existing.range(of: endMarker) else { return nil }
        var lower = startRange.lowerBound
        var upper = endRange.upperBound
        if upper < existing.endIndex, existing[upper] == "\n" {
            upper = existing.index(after: upper)
        }
        // 最多吞掉追加段落前多出来的一个空行，保留前文原本的结尾换行。
        if lower > existing.startIndex {
            let prev = existing.index(before: lower)
            if existing[prev] == "\n", prev > existing.startIndex,
               existing[existing.index(before: prev)] == "\n" {
                lower = prev
            }
        }
        var copy = existing
        copy.removeSubrange(lower..<upper)
        return copy
    }
}
