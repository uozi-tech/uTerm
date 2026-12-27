import Darwin
import Foundation

/// 同一份数据同时被两个 uTerm 开着时（更新的那一会儿、不同位置各有一份 App），只有一个管 bot：各交各的会把同一句话、
/// 同一次点击交两遍。凭一把文件锁，先来的占着；后来的等着，前一个退出、崩溃，系统放开锁，它就接手。
@MainActor
final class BotOwnership {
    private(set) var isHeld = false
    private let path: String
    private var lock: Int32 = -1

    init(path: String) { self.path = path }

    /// `changed(false)`：别的 uTerm 占着；`changed(true)`：归这一个了，可能是等了一阵之后。
    func take(_ changed: @escaping @MainActor (Bool) -> Void) {
        guard lock < 0 else { return }
        try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        lock = open(path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        // 建不出锁文件时照常工作：宁可没有保护，不能让 bot 停着。
        if lock < 0 || flock(lock, LOCK_EX | LOCK_NB) == 0 {
            isHeld = true
            return changed(true)
        }
        changed(false)
        let lock = lock
        Thread.detachNewThread { [weak self] in
            while flock(lock, LOCK_EX) != 0 { guard errno == EINTR else { return } }
            Task { @MainActor in
                guard let self, self.lock == lock else { return }
                self.isHeld = true
                changed(true)
            }
        }
    }

    /// 测试用：像进程退出那样放开。
    func release() {
        guard lock >= 0 else { return }
        close(lock)
        lock = -1
        isHeld = false
    }
}
