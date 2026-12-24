import Network
import XCTest
@testable import uTerm

@MainActor
final class PermissionGuideModelTests: XCTestCase {
    /// 可控的系统能力：记录调用，状态由用例直接改。
    @MainActor
    private final class FakeSystem {
        var control = SystemControlPermission.protectionOverride
        var notification: PermissionStatus = .notAsked
        var notificationAfterRequest: PermissionStatus = .granted
        /// 被控端此刻报的授权；nil = 远控进程还没起来。
        var host: RemoteHostAgentPermissions? = RemoteHostAgentPermissions(screenCapture: false, postEvents: false)
        /// 重启远控进程之后才读得到的授权。
        var hostAfterRestart: RemoteHostAgentPermissions?
        var restartResult = RemoteHostAgentBridge.PermissionRestart.restarted
        var controlRequestSucceeds = true
        var hostQueries = 0
        var restarts = 0
        var opened: [PermissionKind] = []
        var screenCaptureRequests = 0
        var controlRequests = 0
        var localNetworkUpdate: (@MainActor (PermissionStatus) -> Void)?
        var localNetworkStopped = false

        var environment: PermissionGuideEnvironment {
            PermissionGuideEnvironment(
                controlPermission: control,
                notificationStatus: { self.notification },
                requestNotifications: { self.notification = self.notificationAfterRequest },
                hostPermissions: {
                    self.hostQueries += 1
                    return self.host
                },
                requestScreenCapture: { self.screenCaptureRequests += 1 },
                requestControl: {
                    self.controlRequests += 1
                    return self.controlRequestSucceeds
                },
                restartHost: {
                    self.restarts += 1
                    if self.restartResult == .restarted, let fresh = self.hostAfterRestart { self.host = fresh }
                    return self.restartResult
                },
                observeLocalNetwork: { update in
                    self.localNetworkUpdate = update
                    return { self.localNetworkStopped = true }
                },
                openSettings: { self.opened.append($0) },
                relaunch: {})
        }

        func remoteModel() async -> PermissionGuideModel {
            let model = PermissionGuideModel(environment: environment)
            await model.setNeedsRemotePermissions(true)
            return model
        }
    }

    /// `onChange` 是 @Sendable，捕获不了局部 var。用例里只在主线程读写。
    private final class Flag: @unchecked Sendable {
        var isSet = false
    }

    // MARK: - 远控没开

    /// 录屏里的重复授权：远控没开时就申请，授权给了 uTerm，开了远控还得给「uTerm 远程控制」再来一遍。
    func testRemotePermissionsAreNeitherListedNorQueriedWhileRemoteControlIsOff() async {
        let system = FakeSystem()
        let model = PermissionGuideModel(environment: system.environment)

        await model.refresh()

        XCTAssertEqual(model.visibleKinds, [.notifications, .localNetwork])
        XCTAssertEqual(system.hostQueries, 0)
    }

    func testTurningRemoteControlOffForgetsPendingRequests() async {
        let system = FakeSystem()
        let model = await system.remoteModel()
        await model.request(.control)
        XCTAssertTrue(model.isWaiting(for: .control))

        await model.setNeedsRemotePermissions(false)
        await model.setNeedsRemotePermissions(true)

        XCTAssertFalse(model.isWaiting(for: .control))
        XCTAssertEqual(model.status(of: .control), .notGranted)
    }

    // MARK: - 状态

    func testHostPermissionsMapToStatuses() async {
        let system = FakeSystem()
        system.host = RemoteHostAgentPermissions(screenCapture: true, postEvents: false, postEventsPartial: true)
        let model = await system.remoteModel()

        XCTAssertEqual(model.status(of: .screenCapture), .granted)
        XCTAssertEqual(model.status(of: .control), .partial)
        XCTAssertEqual(model.missingKinds, [.notifications, .control], "检测中的本地网络不算缺")
        XCTAssertTrue(model.shouldPoll, "部分授权时直接给出改法，改好后状态自己更新")
    }

    func testStatusStaysCheckingUntilTheHostProcessIsUp() async {
        let system = FakeSystem()
        system.host = nil
        let model = await system.remoteModel()
        XCTAssertEqual(model.status(of: .control), .checking)
    }

    func testUnchangedRefreshDoesNotInvalidateObservers() async {
        let system = FakeSystem()
        let model = await system.remoteModel()

        let invalidated = Flag()
        withObservationTracking {
            _ = model.statuses
        } onChange: {
            invalidated.isSet = true
        }
        await model.refresh()
        XCTAssertFalse(invalidated.isSet, "状态没变时不该让窗口重算")

        system.host?.postEvents = true
        await model.refresh()
        XCTAssertTrue(invalidated.isSet)
    }

    func testRequestingNotificationsUpdatesStatus() async {
        let system = FakeSystem()
        let model = PermissionGuideModel(environment: system.environment)
        await model.refresh()
        XCTAssertEqual(model.status(of: .notifications), .notAsked)

        await model.request(.notifications)

        XCTAssertEqual(model.status(of: .notifications), .granted)
    }

    // MARK: - 键盘与鼠标

    /// 27.3 起申请不弹框，要由 uTerm 打开设置页；授权即时生效，轮询就能看到，不提示重启。
    func testControlOnProtectionOverrideSystemsOpensSettingsAndUpdatesByPolling() async {
        let system = FakeSystem()
        let model = await system.remoteModel()

        await model.request(.control)
        XCTAssertEqual(system.controlRequests, 1)
        XCTAssertEqual(system.opened, [.control])
        XCTAssertTrue(model.shouldPoll)

        system.host?.postEvents = true
        await model.refresh()
        XCTAssertEqual(model.status(of: .control), .granted)
        XCTAssertFalse(model.shouldPoll)
        await model.appBecameActive()
        XCTAssertEqual(system.restarts, 0, "已经看到了就不动远控进程")
    }

    /// 虚拟机里看到的：漏掉系统的变更通知时，跑着的进程一直查到旧值。切回来换一个新进程兜住。
    func testControlFallsBackToANewHostProcessWhenTheLiveQueryIsStale() async {
        let system = FakeSystem()
        let model = await system.remoteModel()
        await model.request(.control)
        await model.appBecameActive()
        XCTAssertEqual(system.restarts, 1)
        XCTAssertFalse(model.offersRelaunch(for: .control), "新进程也没读到：用户还没授权，不提重启 uTerm")

        system.hostAfterRestart = RemoteHostAgentPermissions(screenCapture: false, postEvents: true)
        await model.appBecameActive()
        XCTAssertEqual(model.status(of: .control), .granted)
    }

    func testPartialGrantNeverRestartsTheHostProcess() async {
        let system = FakeSystem()
        system.host = RemoteHostAgentPermissions(screenCapture: true, postEvents: false, postEventsPartial: true)
        let model = await system.remoteModel()
        await model.appBecameActive()
        XCTAssertEqual(system.restarts, 0)
    }

    /// 更早的系统自己弹框，再开设置页两个窗口会叠在一起；切回来先换一个新的远控进程重读，不用重启 uTerm。
    func testControlOnOlderSystemsRestartsOnlyTheHostProcess() async {
        for permission in [SystemControlPermission.accessibility, .deviceControl] {
            let system = FakeSystem()
            system.control = permission
            system.hostAfterRestart = RemoteHostAgentPermissions(screenCapture: true, postEvents: true)
            let model = await system.remoteModel()

            await model.request(.control)
            XCTAssertEqual(system.opened, [], "\(permission)")
            XCTAssertFalse(model.shouldPoll, "问多少遍都是进程里的旧值")
            XCTAssertFalse(model.offersRelaunch(for: .control), "还没试过换进程，先不提重启 uTerm")

            await model.appBecameActive()
            XCTAssertEqual(system.restarts, 1)
            XCTAssertEqual(model.status(of: .control), .granted)
            XCTAssertFalse(model.offersRelaunch(for: .control))
        }
    }

    func testOlderSystemsFallBackToRelaunchWhenANewHostProcessStillSeesNothing() async {
        let system = FakeSystem()
        system.control = .accessibility
        let model = await system.remoteModel()
        await model.request(.control)
        await model.appBecameActive()

        XCTAssertTrue(model.offersRelaunch(for: .control))

        // 刚重启过、这次没再动：退路不能一闪就没。
        system.restartResult = .tooSoon
        await model.appBecameActive()
        XCTAssertTrue(model.offersRelaunch(for: .control))
    }

    /// 虚拟机里真走一遍时发现：先授权了键盘与鼠标，再点屏幕录制，「重新启动」立刻就冒出来。
    func testRelaunchFallbackDoesNotCarryOverToTheNextPermission() async {
        let system = FakeSystem()
        system.control = .accessibility
        system.hostAfterRestart = RemoteHostAgentPermissions(screenCapture: false, postEvents: true)
        let model = await system.remoteModel()
        await model.request(.control)
        await model.appBecameActive()
        XCTAssertEqual(model.status(of: .control), .granted)

        await model.request(.screenCapture)
        XCTAssertFalse(model.offersRelaunch(for: .screenCapture))
        await model.appBecameActive()
        XCTAssertTrue(model.offersRelaunch(for: .screenCapture))
    }

    func testFailedControlRequestIsReportedInsteadOfAskingAsAnotherProcess() async {
        let system = FakeSystem()
        system.controlRequestSucceeds = false
        let model = await system.remoteModel()

        await model.request(.control)

        XCTAssertTrue(model.hostUnavailable)
        XCTAssertFalse(model.isWaiting(for: .control))
        XCTAssertEqual(system.opened, [])
    }

    // MARK: - 屏幕录制

    func testScreenCaptureIsRereadByRestartingTheHostProcess() async {
        let system = FakeSystem()
        system.hostAfterRestart = RemoteHostAgentPermissions(screenCapture: true, postEvents: false)
        let model = await system.remoteModel()

        await model.appBecameActive()
        XCTAssertEqual(system.restarts, 0, "没点过「去授权」就不重启")

        await model.request(.screenCapture)
        XCTAssertEqual(system.screenCaptureRequests, 1)
        XCTAssertEqual(system.opened, [], "系统弹框自带「打开系统设置」")

        await model.appBecameActive()
        XCTAssertEqual(model.status(of: .screenCapture), .granted)
        XCTAssertFalse(model.isWaiting(for: .screenCapture))
    }

    func testScreenCaptureOffersRelaunchOnlyWhenTheHostProcessCannotRestart() async {
        let system = FakeSystem()
        let model = await system.remoteModel()
        await model.request(.screenCapture)

        await model.appBecameActive()
        XCTAssertFalse(model.offersRelaunch(for: .screenCapture), "新进程也没读到：用户还没打开开关")

        system.restartResult = .unavailable
        await model.appBecameActive()
        XCTAssertTrue(model.offersRelaunch(for: .screenCapture))
    }

    func testConnectedDevicePostponesTheRestart() async {
        let system = FakeSystem()
        system.restartResult = .busy
        let model = await system.remoteModel()
        await model.request(.screenCapture)
        await model.appBecameActive()

        XCTAssertTrue(model.isHeldByConnectedDevice(.screenCapture))
        XCTAssertFalse(model.offersRelaunch(for: .screenCapture))
    }

    // MARK: - 本地网络与窗口

    func testLocalNetworkRequestOpensSettingsInsteadOfPrompting() async {
        let system = FakeSystem()
        let model = PermissionGuideModel(environment: system.environment)

        await model.request(.localNetwork)

        XCTAssertEqual(system.opened, [.localNetwork])
    }

    func testLocalNetworkObserverDrivesStatusAndStops() {
        let system = FakeSystem()
        let model = PermissionGuideModel(environment: system.environment)

        model.start()
        system.localNetworkUpdate?(.notGranted)
        XCTAssertEqual(model.status(of: .localNetwork), .notGranted)
        system.localNetworkUpdate?(.granted)
        XCTAssertEqual(model.status(of: .localNetwork), .granted)

        model.stop()
        XCTAssertTrue(system.localNetworkStopped)
    }

    func testPresentsOncePerRevisionAndNeverInBackground() {
        let current = PermissionGuideWindow.revision
        XCTAssertTrue(PermissionGuideWindow.shouldPresentAtLaunch(presentedRevision: 0, startsHidden: false, isTestHost: false))
        XCTAssertFalse(PermissionGuideWindow.shouldPresentAtLaunch(presentedRevision: current, startsHidden: false, isTestHost: false))
        XCTAssertFalse(PermissionGuideWindow.shouldPresentAtLaunch(presentedRevision: 0, startsHidden: true, isTestHost: false))
        XCTAssertFalse(PermissionGuideWindow.shouldPresentAtLaunch(presentedRevision: 0, startsHidden: false, isTestHost: true))
    }

    func testOnlyPolicyDeniedCountsAsLocalNetworkRefusal() {
        let denied = NWError.dns(DNSServiceErrorType(kDNSServiceErr_PolicyDenied))
        XCTAssertTrue(LocalNetworkPermissionProbe.isPolicyDenied(denied))
        XCTAssertFalse(LocalNetworkPermissionProbe.isPolicyDenied(.dns(DNSServiceErrorType(kDNSServiceErr_NoSuchRecord))))
        XCTAssertFalse(LocalNetworkPermissionProbe.isPolicyDenied(.posix(.ECONNREFUSED)))
    }
}
