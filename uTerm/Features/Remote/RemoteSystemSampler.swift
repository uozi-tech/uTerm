import Darwin
import Foundation

/// 读本机的系统指标。CPU 与网速按相邻两次之差算，所以第一次 `sample()` 这两项为 nil。
///
/// 跑在带沙盒的远控进程里，只用沙盒放行的接口（2026-12-20 探针逐项核过）。磁盘容量要读几毫秒到几十毫秒，别在主线程上调。
nonisolated struct RemoteSystemSampler {
    /// `mach_host_self()` 每调一次多一个端口引用，只取一次。
    private static let host = mach_host_self()

    private var ticks: host_cpu_load_info?
    private var traffic: (received: UInt64, sent: UInt64, at: ContinuousClock.Instant)?
    private var disk: (available: UInt64, total: UInt64, at: ContinuousClock.Instant)?

    /// 磁盘容量变得慢、读得贵：上次读的没超过 `diskLifetime` 就接着用。
    mutating func sample(diskLifetime: Duration = .seconds(30)) -> RemoteSystemStats {
        let now = ContinuousClock.now
        let rates = networkRates(now: now)
        refreshDisk(now: now, lifetime: diskLifetime)
        var load = 0.0
        let hasLoad = getloadavg(&load, 1) == 1
        return RemoteSystemStats(cpu: cpuUsage(), cores: ProcessInfo.processInfo.activeProcessorCount,
                                 load: hasLoad ? load : nil,
                                 memoryUsed: Self.memoryUsed(), memoryTotal: ProcessInfo.processInfo.physicalMemory,
                                 diskAvailable: disk?.available, diskTotal: disk?.total,
                                 received: rates?.received, sent: rates?.sent,
                                 uptime: Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1e9)
    }

    // MARK: - CPU

    private mutating func cpuUsage() -> Double? {
        guard let current: host_cpu_load_info = Self.statistics(HOST_CPU_LOAD_INFO, host_statistics) else { return nil }
        defer { ticks = current }
        return ticks.flatMap { Self.cpuUsage(from: $0, to: current) }
    }

    /// 计数是 32 位的，核多的机器开机不到一个月就会绕回去，所以按绕回相减。
    static func cpuUsage(from old: host_cpu_load_info, to new: host_cpu_load_info) -> Double? {
        let user = UInt64(new.cpu_ticks.0 &- old.cpu_ticks.0)
        let system = UInt64(new.cpu_ticks.1 &- old.cpu_ticks.1)
        let idle = UInt64(new.cpu_ticks.2 &- old.cpu_ticks.2)
        let nice = UInt64(new.cpu_ticks.3 &- old.cpu_ticks.3)
        let busy = user + system + nice
        return busy + idle > 0 ? Double(busy) / Double(busy + idle) : nil
    }

    // MARK: - 内存

    /// App 内存 + 联动内存 + 已压缩，同「活动监视器」。
    private static func memoryUsed() -> UInt64? {
        guard let vm: vm_statistics64 = statistics(HOST_VM_INFO64, host_statistics64) else { return nil }
        let app = UInt64(vm.internal_page_count) - min(UInt64(vm.purgeable_count), UInt64(vm.internal_page_count))
        return (app + UInt64(vm.wire_count) + UInt64(vm.compressor_page_count)) * UInt64(getpagesize())
    }

    private static func statistics<Info>(
        _ flavor: Int32,
        _ read: (host_t, host_flavor_t, host_info_t?, UnsafeMutablePointer<mach_msg_type_number_t>?) -> kern_return_t
    ) -> Info? {
        let words = MemoryLayout<Info>.size / MemoryLayout<integer_t>.size
        var count = mach_msg_type_number_t(words)
        return withUnsafeTemporaryAllocation(of: Info.self, capacity: 1) { buffer in
            let status = buffer.baseAddress!.withMemoryRebound(to: integer_t.self, capacity: words) {
                read(host, flavor, $0, &count)
            }
            return status == KERN_SUCCESS ? buffer[0] : nil
        }
    }

    // MARK: - 磁盘

    private mutating func refreshDisk(now: ContinuousClock.Instant, lifetime: Duration) {
        if let disk, now - disk.at < lifetime { return }
        let keys: Set<URLResourceKey> = [.volumeTotalCapacityKey, .volumeAvailableCapacityForImportantUsageKey,
                                         .volumeAvailableCapacityKey]
        guard let values = try? URL(fileURLWithPath: "/").resourceValues(forKeys: keys),
              let total = values.volumeTotalCapacity, total > 0 else { return }
        // 有的卷报不出「含可清除的」（给 0），退回实际空着的。
        let important = values.volumeAvailableCapacityForImportantUsage ?? 0
        let available = important > 0 ? important : Int64(values.volumeAvailableCapacity ?? 0)
        disk = (UInt64(max(0, available)), UInt64(total), now)
    }

    // MARK: - 网络

    private mutating func networkRates(now: ContinuousClock.Instant) -> (received: Double, sent: Double)? {
        let total = Self.networkBytes()
        let previous = traffic
        traffic = (total.received, total.sent, now)
        // 拔掉一块网卡，合计会变小：这一拍不算。
        guard let previous, total.received >= previous.received, total.sent >= previous.sent else { return nil }
        let seconds = (now - previous.at) / .seconds(1)
        guard seconds > 0 else { return nil }
        return (Double(total.received - previous.received) / seconds, Double(total.sent - previous.sent) / seconds)
    }

    /// 各物理网卡（`en*`）收发的累计字节。VPN、网桥的流量最后也从 `en*` 走，算进来会重复。
    /// 走 `IFMIB` 是因为 `NET_RT_IFLIST2` 给沙盒里的进程只报低 32 位（2026-12-20 探针）。
    private static func networkBytes() -> (received: UInt64, sent: UInt64) {
        guard let list = if_nameindex() else { return (0, 0) }
        defer { if_freenameindex(list) }
        var received: UInt64 = 0
        var sent: UInt64 = 0
        var entry = list
        while entry.pointee.if_index != 0, let name = entry.pointee.if_name {
            defer { entry += 1 }
            guard strncmp(name, "en", 2) == 0 else { continue }
            var mib = [CTL_NET, PF_LINK, NETLINK_GENERIC, IFMIB_IFDATA, Int32(entry.pointee.if_index), IFDATA_GENERAL]
            var row = ifmibdata()
            var size = MemoryLayout<ifmibdata>.size
            guard sysctl(&mib, UInt32(mib.count), &row, &size, nil, 0) == 0 else { continue }
            received += row.ifmd_data.ifi_ibytes
            sent += row.ifmd_data.ifi_obytes
        }
        return (received, sent)
    }
}

/// 被控端一直记着最近两分钟的 CPU：谁来看，第一份就带上整段曲线，不用从空白攒起。
/// 没人看时每 2 秒也只是读几个计数（约 0.4 ms），磁盘容量十分钟才读一次。
@MainActor
final class RemoteSystemRecorder {
    private(set) var cpuHistory: [Double] = []
    private var latest: RemoteSystemStats?
    private var recordedAt: ContinuousClock.Instant?
    private var watchers: [UUID: (RemoteSystemStats) -> Void] = [:]
    private var loop: Task<Void, Never>?

    private var isWatched: Bool { !watchers.isEmpty }

    func start() {
        guard loop == nil else { return }
        loop = Task.detached(priority: .utility) { [weak self] in
            var sampler = RemoteSystemSampler()
            // CPU 与网速要两次才算得出来：先垫一次。
            _ = sampler.sample()
            try? await Task.sleep(for: .milliseconds(500))
            while !Task.isCancelled, let watched = await self?.isWatched {
                await self?.record(sampler.sample(diskLifetime: watched ? .seconds(30) : .seconds(600)))
                try? await Task.sleep(for: RemoteSystemStats.interval, tolerance: .milliseconds(200))
            }
        }
    }

    func stop() {
        loop?.cancel()
        loop = nil
    }

    /// 开始把指标交给 `send`，手上有的马上给；传 nil 就是不看了。
    func watch(_ watcher: UUID, _ send: ((RemoteSystemStats) -> Void)?) {
        watchers[watcher] = send
        if let send, let latest { send(withHistory(latest)) }
    }

    func record(_ stats: RemoteSystemStats, at now: ContinuousClock.Instant = .now) {
        // Mac 睡过、停过一阵：中间缺了一段，接在一起画就不对了，从头来。
        let continues = recordedAt.map { now - $0 < RemoteSystemStats.interval * 5 } ?? false
        if !continues { cpuHistory.removeAll() }
        recordedAt = now
        latest = stats
        if let cpu = stats.cpu { cpuHistory = Array((cpuHistory + [cpu]).suffix(RemoteSystemStats.historyLimit)) }
        for send in watchers.values { send(continues ? stats : withHistory(stats)) }
    }

    private func withHistory(_ stats: RemoteSystemStats) -> RemoteSystemStats {
        var stats = stats
        stats.cpuHistory = cpuHistory
        return stats
    }
}
