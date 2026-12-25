import AppKit
import UniformTypeIdentifiers

/// `FileBrowserModel` 的 macOS 专属部分：远程条目拖出到 Finder / 拖到别的目录，
/// 以及交给「外部打开」的主机描述。浏览状态机本体（两端共享）在 `FileBrowserModel.swift`。
extension FileBrowserModel {
    /// 当前连接的主机（外部打开 / 交给 uTable 用）。尚未 connect 时为 nil。
    var connectedHost: ExternalOpenHost? {
        guard let profile = connectedProfile else { return nil }
        return ExternalOpenHost(id: profile.id, name: profile.name,
                                usesJumpHost: profile.jumpHost != nil)
    }

    /// 「下载…」：一个文件问存成什么，多个文件问放进哪个文件夹。进度都在传输队列里。
    func downloadChoosingDestination(_ files: [RemoteEntry]) {
        guard files.count > 1 else {
            guard let file = files.first else { return }
            let panel = NSSavePanel()
            panel.nameFieldStringValue = file.name
            guard panel.runModal() == .OK, let url = panel.url else { return }
            Task { _ = await downloadWithProgress(entry: file, to: url) }
            return
        }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = String(localized: "下载")
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        // 名字与远端路径在这一刻定下来：下载排队期间用户可能切走目录。
        for (file, url) in zip(files, Self.downloadURLs(for: files.map(\.name), in: folder)) {
            let path = Self.join(currentPath, file.name)
            Task {
                _ = await downloadWithProgress(remotePath: path, fileName: file.name,
                                               size: Self.int64Size(file.size), to: url)
            }
        }
    }

    /// 一批文件在 `folder` 里的落盘位置：远端给的名字先清洗，与已有文件或同批重名的加序号
    /// （「a 2.txt」），不覆盖任何东西。同批比对不分大小写 —— Mac 的磁盘默认不分。
    static func downloadURLs(for names: [String], in folder: URL) -> [URL] {
        var taken: Set<String> = []
        return names.map { name in
            let safe = ExternalFileStager.sanitizedFileName(name) as NSString
            let ext = safe.pathExtension
            var candidate = safe as String
            var number = 2
            while taken.contains(candidate.lowercased())
                || FileManager.default.fileExists(atPath: folder.appendingPathComponent(candidate).path) {
                candidate = "\(safe.deletingPathExtension) \(number)" + (ext.isEmpty ? "" : ".\(ext)")
                number += 1
            }
            taken.insert(candidate.lowercased())
            return folder.appendingPathComponent(candidate, isDirectory: false)
        }
    }

    func remoteDragItem(for entry: RemoteEntry) -> RemoteFileDragItem {
        RemoteFileDragItem(
            scopeID: remoteDragScopeID,
            path: Self.join(currentPath, entry.name),
            name: entry.name,
            isDirectory: entry.isDirectory)
    }

    func remoteDragProvider(for entry: RemoteEntry) -> NSItemProvider {
        let item = remoteDragItem(for: entry)
        let provider = RemoteFileDragPayload.itemProvider(item: item)
        provider.suggestedName = entry.name

        guard !entry.isDirectory else { return provider }
        let size = Self.int64Size(entry.size)
        let type = Self.contentType(forFileName: entry.name)
        provider.registerFileRepresentation(
            forTypeIdentifier: type.identifier,
            fileOptions: [],
            visibility: .all
        ) { [weak self] completion in
            let progress = Progress(totalUnitCount: max(1, size))
            Task { @MainActor [weak self] in
                guard let self else {
                    completion(nil, false, CocoaError(.userCancelled))
                    return
                }
                let destinationURL: URL
                do {
                    destinationURL = try Self.promisedDownloadURL(fileName: item.name)
                } catch {
                    completion(nil, false, error)
                    return
                }
                guard await self.downloadWithProgress(
                    remotePath: item.path,
                    fileName: item.name,
                    size: size,
                    to: destinationURL) else {
                    completion(nil, false, NSError(
                        domain: "uTerm.RemoteFileDrag",
                        code: 1,
                        userInfo: [NSLocalizedDescriptionKey: String(localized: "下载失败")]))
                    return
                }
                progress.completedUnitCount = progress.totalUnitCount
                completion(destinationURL, false, nil)
            }
            return progress
        }
        return provider
    }

    @discardableResult
    func moveRemoteDragItem(_ item: RemoteFileDragItem, into target: RemoteEntry) async -> Bool {
        guard target.isDirectory else { return false }
        return await moveRemoteDragItem(item, intoDirectory: Self.join(currentPath, target.name))
    }

    @discardableResult
    func moveRemoteDragItem(_ item: RemoteFileDragItem,
                            intoDirectory targetDirectoryPath: String) async -> Bool {
        guard let provider = sftpProvider, item.scopeID == remoteDragScopeID else { return false }
        let source = RemotePath.normalized(item.path)
        let targetDirectory = RemotePath.normalized(targetDirectoryPath)
        guard Self.canMoveRemoteDragItem(
            sourcePath: source,
            itemName: item.name,
            isDirectory: item.isDirectory,
            targetDirectoryPath: targetDirectory) else { return false }

        let destination = Self.join(targetDirectory, item.name)
        do {
            try await provider.rename(source, to: destination)
            await refresh()
            return true
        } catch {
            report(error, action: String(localized: "移动", comment: "操作名，接在「…失败：原因」前"))
            return false
        }
    }

    private static func canMoveRemoteDragItem(sourcePath: String,
                                              itemName: String,
                                              isDirectory: Bool,
                                              targetDirectoryPath: String) -> Bool {
        guard !itemName.isEmpty, sourcePath != "/" else { return false }
        let destination = join(targetDirectoryPath, itemName)
        guard destination.remoteKey != sourcePath.remoteKey else { return false }
        if isDirectory {
            guard targetDirectoryPath.remoteKey != sourcePath.remoteKey else { return false }
            // 逐字节的前缀（`hasPrefix` 按字符比，NFC / NFD 的同名目录会被当成彼此的子目录）。
            guard !targetDirectoryPath.utf8.starts(with: (sourcePath + "/").utf8) else { return false }
        }
        return true
    }

    private static func contentType(forFileName fileName: String) -> UTType {
        let ext = (fileName as NSString).pathExtension
        if !ext.isEmpty, let type = UTType(filenameExtension: ext) {
            return type
        }
        return .data
    }

    /// 拖出到 Finder 的文件承诺落盘路径：独立 0700 随机目录 + 清洗过的文件名
    /// （`ExternalFileStager`，与外部打开 / iOS 下载同一套）。
    ///
    /// 不在落盘后收紧到 0600：这份文件会被系统交给拖放目标（桌面 / Finder 窗口），
    /// 用户拿到的就是它，权限应保持 SFTP 下载的默认值。
    private static func promisedDownloadURL(fileName: String) throws -> URL {
        try ExternalFileStager.prepareDestination(
            suggestedName: fileName,
            rootDirectory: FileManager.default.temporaryDirectory
                .appendingPathComponent("uterm-drag-downloads", isDirectory: true))
    }
}
