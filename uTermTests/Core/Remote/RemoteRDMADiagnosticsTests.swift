import Foundation
import XCTest
@testable import uTerm

/// 雷电 RDMA 诊断解析、Bonjour 局域网接口排序与链路汇总网卡名统计。
@MainActor
final class RemoteRDMADiagnosticsTests: XCTestCase {

    // MARK: - LocalRDMADiagnostics.parse

    /// 真实捕获的 `ibv_devinfo -v` 输出：两口雷电 5 端口未连接（8X × 10 Gbps = 80 Gbps），
    /// 一口 `rdma_en2` 通过雷电 4 线缆以 4X × 10 Gbps = 40 Gbps 连通。
    private static let sampleDevinfo40GActive = """
    hca_id:\trdma_en1
    \ttransport:\t\t\tThunderbolt (100)
    \tnode_guid:\t\t\t30db:5f67:bfda:ac05
    \tphys_port_cnt:\t\t\t1
    \tmax_mr_size:\t\t\t0xfa0000
    \tmax_qp:\t\t\t\t3
    \t\tport:\t1
    \t\t\tstate:\t\t\tPORT_DOWN (1)
    \t\t\tlink_layer:\t\tThunderbolt
    \t\t\tactive_width:\t\t8X (4)
    \t\t\tactive_speed:\t\t10.0 Gbps (4)
    \t\t\tGID[  0]:\t\t12b3:012f:261d:4171:befd:3efb:7970:0bab
    \t\t\tGID[  1]:\t\tfe80::34d6:47ff:fe7f:6cc0

    hca_id:\trdma_en6
    \ttransport:\t\t\tThunderbolt (100)
    \tnode_guid:\t\t\t31db:5f67:bfda:ac05
    \tphys_port_cnt:\t\t\t1
    \tmax_mr_size:\t\t\t0xfa0000
    \tmax_qp:\t\t\t\t3
    \t\tport:\t1
    \t\t\tstate:\t\t\tPORT_DOWN (1)
    \t\t\tlink_layer:\t\tThunderbolt
    \t\t\tactive_width:\t\t8X (4)
    \t\t\tactive_speed:\t\t10.0 Gbps (4)
    \t\t\tGID[  0]:\t\te5e6:f9f2:54ae:4cfd:8536:03f2:a648:7cf0
    \t\t\tGID[  1]:\t\tfe80::34d6:47ff:fe7f:6cc4

    hca_id:\trdma_en2
    \ttransport:\t\t\tThunderbolt (100)
    \tnode_guid:\t\t\t32db:5f67:bfda:ac05
    \tphys_port_cnt:\t\t\t1
    \tmax_mr_size:\t\t\t0xfa0000
    \tmax_qp:\t\t\t\t3
    \t\tport:\t1
    \t\t\tstate:\t\t\tPORT_ACTIVE (4)
    \t\t\tlink_layer:\t\tThunderbolt
    \t\t\tactive_width:\t\t4X (2)
    \t\t\tactive_speed:\t\t10.0 Gbps (4)
    \t\t\tGID[  0]:\t\tc86b:8613:6aaa:482b:a37d:414a:b734:eb46
    \t\t\tGID[  1]:\t\tfe80::34d6:47ff:fe7f:6cc8
    """

    func testParse40GActiveWith80GDownPortsDetectsCableUpgradeCandidate() throws {
        let diag = LocalRDMADiagnostics.parse(statusOutput: "enabled\n", devinfoOutput: Self.sampleDevinfo40GActive)
        XCTAssertTrue(diag.supported)
        XCTAssertTrue(diag.enabled)
        XCTAssertEqual(diag.ports.count, 3)
        XCTAssertEqual(diag.activePorts.map(\.deviceName), ["rdma_en2"])
        XCTAssertEqual(diag.inactivePortCount, 2)
        XCTAssertEqual(diag.maxReportedPortGbps, 80)
        XCTAssertEqual(diag.cableUpgradeCandidate?.deviceName, "rdma_en2")

        let en2 = try XCTUnwrap(diag.ports.first { $0.deviceName == "rdma_en2" })
        XCTAssertTrue(en2.isActive)
        XCTAssertEqual(en2.linkGbps, 40)
        XCTAssertEqual(en2.width, "4X")
        XCTAssertEqual(en2.speedPerLaneGbps, 10.0)
        XCTAssertEqual(en2.maxQP, 3)
        XCTAssertEqual(en2.maxMRBytes, 0xfa0000)
        XCTAssertEqual(en2.domainGID, "c86b:8613:6aaa:482b:a37d:414a:b734:eb46")

        let en1 = try XCTUnwrap(diag.ports.first { $0.deviceName == "rdma_en1" })
        XCTAssertFalse(en1.isActive)
        XCTAssertEqual(en1.linkGbps, 80)
        XCTAssertEqual(en1.width, "8X")
        XCTAssertEqual(en1.domainGID, "12b3:012f:261d:4171:befd:3efb:7970:0bab")

        // JSON 编解码往返保真（XPC 传输用）。
        let encoded = try JSONEncoder().encode(diag)
        let decoded = try JSONDecoder().decode(LocalRDMADiagnostics.self, from: encoded)
        XCTAssertEqual(decoded, diag)
    }

    func testParseFull80GActiveHasNoCableUpgradeCandidate() {
        let devinfo = Self.sampleDevinfo40GActive.replacingOccurrences(of: "active_width:\t\t4X (2)",
                                                                       with: "active_width:\t\t8X (4)")
        let diag = LocalRDMADiagnostics.parse(statusOutput: "enabled\n", devinfoOutput: devinfo)
        XCTAssertTrue(diag.supported)
        XCTAssertTrue(diag.enabled)
        XCTAssertEqual(diag.maxReportedPortGbps, 80)
        XCTAssertEqual(diag.activePorts.first?.linkGbps, 80)
        XCTAssertNil(diag.cableUpgradeCandidate)
    }

    func testParseDisabledStatus() {
        let diag = LocalRDMADiagnostics.parse(statusOutput: "disabled\n", devinfoOutput: nil)
        XCTAssertTrue(diag.supported)
        XCTAssertFalse(diag.enabled)
        XCTAssertTrue(diag.ports.isEmpty)
        XCTAssertEqual(diag.inactivePortCount, 0)
        XCTAssertNil(diag.maxReportedPortGbps)
        XCTAssertNil(diag.cableUpgradeCandidate)
    }

    func testParseUnsupportedOrNilOutputs() {
        let bothNil = LocalRDMADiagnostics.parse(statusOutput: nil, devinfoOutput: nil)
        XCTAssertFalse(bothNil.supported)
        XCTAssertFalse(bothNil.enabled)
        XCTAssertTrue(bothNil.ports.isEmpty)

        let empty = LocalRDMADiagnostics.parse(statusOutput: "   \n", devinfoOutput: "")
        XCTAssertFalse(empty.supported)
        XCTAssertFalse(empty.enabled)
        XCTAssertTrue(empty.ports.isEmpty)

        let unsupported = LocalRDMADiagnostics.parse(statusOutput: "RDMA is not supported\n", devinfoOutput: nil)
        XCTAssertFalse(unsupported.supported)
        XCTAssertFalse(unsupported.enabled)
        XCTAssertTrue(unsupported.ports.isEmpty)
    }

    // MARK: - RemoteMacDirectory.interfaceNames

    func testInterfaceNamesSortsWiredBeforeWiFiDeduplicatesAndIgnoresInvalidUUID() {
        let macA = UUID()
        let macB = UUID()
        let parsed = RemoteMacDirectory.interfaceNames([
            (macA.uuidString, "en0", false),
            (macA.uuidString, "bridge0", true),
            (macA.uuidString, "en0", false),
            (macA.uuidString, "en5", true),
            (macA.uuidString, "en5", false),
            (macA.uuidString, "", true),
            (macB.uuidString, "en0", false),
            ("not-a-uuid", "bridge0", true),
            (nil, "en0", false),
        ])
        XCTAssertEqual(parsed.count, 2)
        XCTAssertEqual(parsed[macA], ["bridge0", "en5", "en0"])
        XCTAssertEqual(parsed[macB], ["en0"])
    }

    // MARK: - RemotePathProbeSummary.summarize interfaceName

    func testSummarizePicksMostFrequentSuccessfulInterfaceAndTieBreaksAlphabetically() throws {
        func lanResult(connected: Bool, iface: String?) -> RemotePathProbeResult {
            var r = RemotePathProbeResult(mode: .localNetwork, connected: connected)
            r.interfaceName = iface
            r.setupMillis = connected ? 40 : nil
            r.roundTripMillis = connected ? 1.2 : nil
            r.lossPercent = connected ? 0 : nil
            return r
        }

        // 失败轮次里的网卡不计入，成功里 bridge0 出现 2 次胜过 en0 的 1 次。
        let majority = RemotePathProbeSummary.summarize([
            lanResult(connected: false, iface: "en0"),
            lanResult(connected: false, iface: "en0"),
            lanResult(connected: true, iface: "en0"),
            lanResult(connected: true, iface: "bridge0"),
            lanResult(connected: true, iface: "bridge0"),
        ])
        XCTAssertEqual(majority.first?.interfaceName, "bridge0")

        // 平票按字母序取前者（bridge0 < en0）。
        let tie = RemotePathProbeSummary.summarize([
            lanResult(connected: true, iface: "en0"),
            lanResult(connected: true, iface: "bridge0"),
        ])
        XCTAssertEqual(tie.first?.interfaceName, "bridge0")

        // 全失败时没有接口名。
        let allFailed = RemotePathProbeSummary.summarize([
            lanResult(connected: false, iface: "bridge0"),
        ])
        XCTAssertNil(allFailed.first?.interfaceName)

        // 向后兼容：旧版 JSON 没有 interfaceName 字段时正常解码为 nil。
        let legacyJSON = Data("""
        {"id":"\(UUID().uuidString)","date":0,"round":1,"mode":"localNetwork","note":"","network":"有线","connected":true}
        """.utf8)
        let decoded = try JSONDecoder().decode(RemotePathProbeResult.self, from: legacyJSON)
        XCTAssertNil(decoded.interfaceName)
    }
}
