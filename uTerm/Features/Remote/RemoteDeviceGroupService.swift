import Foundation
import Observation

/// 设备组（「我的设备」）的 App 级单例：App 开着就在后台调 `RemoteDeviceGroup.refresh()`，不依赖你开着哪一页。
///
/// 这样别的设备想加入时，组里每台设备都会弹输码框（Mac 是 `RemoteDeviceGroupPrompt`，iOS 是
/// `RemoteGroupJoinSheet`）；新设备核对通过后的回执、补签、移除也在后台照常推进。全 App 只有这一个
/// `RemoteDeviceGroup`：两个实例会各自记一份「我在等谁的 Ta」，互相清掉对方回出去的记录。
///
/// 轮询间隔：有页面开着、本机在显示核对码、有别的设备想加入、本机在等别的设备的下一步（`isAwaitingOthers`）、
/// 组里的 Mac 在开通（刚进组的 10 分钟、本机正在替组员问 Mac，`isOpeningHosts`）时 2 秒，否则 10 秒（读一次名册是一次
/// 本地钥匙串查询）。Mac 一直跑；iOS 只在前台跑（`start` / `stop` 跟着前后台，`stop` 时取消还在问 Mac 的请求）。
///
/// 快通道（`RemoteGroupFastChannel`，§7.4）也跟着 `start` / `stop` 起停：别的设备经局域网直接送来记录时马上
/// `refresh()`，不等下一拍。
///
/// 移除、输码加入、离开走这里带验证的入口（`remove` / `submit` / `leave`，先 `RemoteGroupOwnerCheck` 验证本人，§19）；
/// 模型上的同名方法不验证，界面别直接调。
@MainActor
@Observable
final class RemoteDeviceGroupService {
    static let activeInterval: Duration = .seconds(2)
    static let idleInterval: Duration = .seconds(10)

    /// 本机还没有远控身份（从没用过远程控制）时是 nil：后台不生成身份，等打开「我的设备」或身份出现。
    private(set) var model: RemoteDeviceGroup?
    /// 你在弹窗上点了「关闭」时那个请求的状态：状态没变就不再弹（比如「正在核对」），变了（输错了、要输新数）再弹。
    private(set) var hiddenRequests: [UUID: RemoteDeviceGroup.JoinRequest.Status] = [:]
    /// 打开了一份入组邀请（`uterm://join` 链接、扫码、粘贴），等你确认要不要凭它加入。界面确认后调 `acceptInvitation`。
    var pendingInvitation: RemoteGroupInvitation?

    @ObservationIgnored private let makeModel: (_ createsIdentity: Bool) -> RemoteDeviceGroup?
    /// 给模型建快通道（App 里是 `RemoteGroupFastChannel.live`，测试宿主里返回 nil）。参数二：收到新东西时调。
    @ObservationIgnored private let makeFastChannel: (RemoteDeviceGroup, @escaping @Sendable () -> Void) -> RemoteGroupFastChannel?
    /// 开着的快通道，属于此刻的 `model`。
    @ObservationIgnored private(set) var fastChannel: RemoteGroupFastChannel?
    @ObservationIgnored private var fastRefreshQueued = false
    /// 本机配对过的 Mac，交给模型（`RemoteDeviceGroup.hosts`）：发 `host`、替组员开通、收别人替本机开通的结果。
    @ObservationIgnored private(set) weak var hosts: (any RemoteGroupHostAccess)?
    /// 这台 Mac 自己的被控端（只有 Mac 交进来）：把组员记成主控端（`RemoteDeviceGroup.localHost`）。
    @ObservationIgnored private(set) weak var localHost: (any RemoteGroupLocalHost)?
    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private var wake: CheckedContinuation<Void, Never>?
    /// 有几处界面要它勤快些（「我的设备」开着）。
    @ObservationIgnored private var demand = 0
    @ObservationIgnored private var sleepGeneration = 0
    /// 移除、输码加入、离开之前验证本人（§19）。
    @ObservationIgnored let ownerCheck: RemoteGroupOwnerCheck

    init(makeModel: @escaping (_ createsIdentity: Bool) -> RemoteDeviceGroup? = { RemoteDeviceGroup.live(createsIdentity: $0) },
         makeFastChannel: @escaping (RemoteDeviceGroup, @escaping @Sendable () -> Void) -> RemoteGroupFastChannel? = {
             model, received in RemoteGroupFastChannel.live(for: model) { _ in received() }
         },
         ownerCheck: RemoteGroupOwnerCheck = RemoteGroupOwnerCheck()) {
        self.makeModel = makeModel
        self.makeFastChannel = makeFastChannel
        self.ownerCheck = ownerCheck
    }

    /// 开始后台轮询。重复调用无害。
    func start(hosts: any RemoteGroupHostAccess, localHost: (any RemoteGroupLocalHost)? = nil) {
        self.hosts = hosts
        if let localHost { self.localHost = localHost }
        handHosts()
        guard loop == nil else { return }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                self.tick()
                await self.sleep(self.interval)
            }
        }
    }

    /// 停止后台轮询（iOS 退到后台）。
    func stop() {
        loop?.cancel()
        loop = nil
        fastChannel?.stop()
        fastChannel = nil
        model?.cancelHostWork()
        wakeUp()
    }

    /// 「我的设备」打开时：还没有身份就生成一个（你要用了），马上读一次。
    @discardableResult
    func ensureModel() -> RemoteDeviceGroup? {
        if model == nil { model = makeModel(true) }
        handHosts()
        startFastChannel()
        refresh()
        return model
    }

    /// 页面可见期间挂着它（`.task { await service.keepActive() }`）：轮询改成 2 秒一次，任务取消就恢复。
    func keepActive() async {
        demand += 1
        wakeUp()
        defer { demand -= 1 }
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(3600))
        }
    }

    /// 点了按钮（「加入」、输了码）之后：马上读一次，下一拍也提前。
    func poke() {
        refresh()
        wakeUp()
    }

    // MARK: - 弹窗

    /// 弹窗此刻该问的那个加入请求（组员一侧）：没有就关掉弹窗。
    var pendingRequest: RemoteDeviceGroup.JoinRequest? {
        Self.pending(in: model?.joinRequests ?? [], hidden: hiddenRequests)
    }

    /// 核对通过的（`.admitted`）不弹：弹窗在成功时自己关；你关掉过、状态也没变的不弹。其余按名单顺序取第一个。
    static func pending(in requests: [RemoteDeviceGroup.JoinRequest],
                        hidden: [UUID: RemoteDeviceGroup.JoinRequest.Status]) -> RemoteDeviceGroup.JoinRequest? {
        requests.first { $0.status != .admitted && hidden[$0.id] != $0.status }
    }

    /// 弹窗上的「关闭」：后台继续核对，状态变了再弹。
    func hidePrompt(_ request: RemoteDeviceGroup.JoinRequest) {
        hiddenRequests[request.id] = request.status
    }

    /// 弹窗上的「拒绝」：这一轮不再显示，本机等着的核对也作废。
    func reject(_ request: RemoteDeviceGroup.JoinRequest) {
        model?.dismissJoin(request.id)
        hiddenRequests[request.id] = nil
    }

    /// 弹窗上输满 6 位：先验证本人，再核对。返回有没有发出去（格式不对、验证没过、请求过期、次数用完时为 false，
    /// 弹窗不关，清掉输入可以重输）。
    @discardableResult
    func submit(_ code: String, for request: RemoteDeviceGroup.JoinRequest) async -> Bool {
        guard let model, RemoteGroupJoinCrypto.normalizedCode(code) != nil else { return false }
        guard await ownerCheck.confirm(.admit(name: request.candidate.name)) else { return false }
        let sent = model.submitCode(code, for: request.id)
        wakeUp()
        return sent
    }

    // MARK: - 带验证的操作（界面只调这几个，不直接调模型：`RemoteGroupOwnerCheckLintTests`）

    /// 移除确认里的「移除」：你点的那台在第一个，后面是勾着的连带设备（`RemoteGroupRemovalPlan.ids`）。
    /// 一次移除只验证一次。验证没过什么都不做，返回 false。
    @discardableResult
    func remove(_ ids: [UUID]) async -> Bool {
        guard let model, let first = ids.first else { return false }
        let name = model.members.first { $0.device.id == first }?.device.name ?? RemoteDeviceGroupCopy.unnamedDevice
        guard await ownerCheck.confirm(.remove(name: name, count: ids.count)) else { return false }
        model.remove(ids)
        wakeUp()
        return true
    }

    /// 离开确认里的「离开」。验证没过什么都不做，返回 false。
    @discardableResult
    func leave() async -> Bool {
        guard let model else { return false }
        guard await ownerCheck.confirm(.leave) else { return false }
        model.leave()
        wakeUp()
        return true
    }

    // MARK: - 邀请入组

    /// 出示一份邀请（本机是组员，或还只有自己一台）。快通道要开着，邀请才连得进来。
    func makeInvitation() throws(RemoteDeviceGroup.InvitationError) -> RemoteGroupInvitation {
        guard let model = ensureModel() else { throw .unavailable }
        let invitation = try model.makeInvitation()
        wakeUp()
        return invitation
    }

    /// 凭邀请加入（你确认过之后）。
    func acceptInvitation(_ invitation: RemoteGroupInvitation) throws(RemoteDeviceGroup.InvitationError) {
        pendingInvitation = nil
        guard let model = ensureModel() else { throw .unavailable }
        try model.accept(invitation)
        updateFastChannel()
        poke()
    }

    // MARK: - 轮询

    var interval: Duration {
        Self.isBusy(demand: demand, model: model) ? Self.activeInterval : Self.idleInterval
    }

    static func isBusy(demand: Int, model: RemoteDeviceGroup?) -> Bool {
        guard let model else { return demand > 0 }
        if demand > 0 || model.isAwaitingOthers || model.isOpeningHosts { return true }
        if case .showingCode = model.joinState { return true }
        return model.joinRequests.contains { $0.status != .admitted }
    }

    func tick() {
        if model == nil { model = makeModel(false) }
        handHosts()
        startFastChannel()
        refresh()
    }

    /// 后台轮询在跑、模型有了、快通道还没开时开起来。模型只建一次，快通道也就跟着它。
    private func startFastChannel() {
        guard loop != nil, fastChannel == nil, let model else { return }
        let channel = makeFastChannel(model) { [weak self] in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.fastReceived() } }
        }
        fastChannel = channel
        updateFastChannel()
        channel?.start()
    }

    /// 把组员、本机拿着的邀请、只拨的中继线路交给快通道（每读一轮名册一次）。
    private func updateFastChannel() {
        guard let model, let fastChannel else { return }
        fastChannel.update(members: model.memberDevices, invitations: model.fastChannelInvitations,
                           credentials: model.relayCredentials)
    }

    /// 别的设备经快通道送来了新记录：马上读一次，下一拍也提前（加入的下一步可能就在里面）。刚连上补齐时一下来好几批，
    /// 合并成一次。
    private func fastReceived() {
        guard fastChannel != nil, !fastRefreshQueued else { return }
        fastRefreshQueued = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.fastRefreshQueued = false
                guard self.fastChannel != nil else { return }
                self.refresh()
                self.wakeUp()
            }
        }
    }

    /// 把本机配对过的 Mac 交给模型。还没 `start` 时不动它（不拿 nil 冲掉别处交进去的）。
    private func handHosts() {
        guard let model else { return }
        if let hosts, model.hosts !== hosts { model.hosts = hosts }
        if let localHost, model.localHost !== localHost { model.localHost = localHost }
    }

    private func refresh() {
        guard let model else { return }
        model.refresh()
        updateFastChannel()
        // 核对通过的请求收起来：弹窗已经关了，名单里看得到它。不收的话它一直在列表里，轮询也一直是快的。
        for request in model.joinRequests where request.status == .admitted {
            model.dismissJoin(request.id)
        }
        // 关掉过的请求没了，就不用再记着。
        let live = Set(model.joinRequests.map(\.id))
        let kept = hiddenRequests.filter { live.contains($0.key) }
        if kept != hiddenRequests { hiddenRequests = kept }
    }

    /// 睡到下一拍，或被 `wakeUp` 提前叫醒（页面刚打开、刚点了按钮）。
    private func sleep(_ duration: Duration) async {
        sleepGeneration &+= 1
        let generation = sleepGeneration
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            wake = continuation
            Task { [weak self] in
                try? await Task.sleep(for: duration)
                // 只叫醒自己这一觉：提前醒过之后，这个计时器不能把下一觉也叫醒。
                guard let self, self.sleepGeneration == generation else { return }
                self.wakeUp()
            }
        }
    }

    private func wakeUp() {
        wake?.resume()
        wake = nil
    }
}
