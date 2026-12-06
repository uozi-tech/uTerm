import Foundation
import XCTest
@testable import uTermMobile

/// 前置 VPN 不按 App Store 地区关掉：中国区商店的 iPhone 上，经 VPN 的主机照样能建隧道、在线圆点照样经隧道探。
///
/// 回归：2026-12 起 iOS 版在中国区商店下载的一律报「这个地区的 uTerm 不提供 VPN 功能」，`VPNConnector.configuration`
/// 还没读钥匙串就抛错，在线探测不到 1 ms 判离线（Duo 实测）；Mac 不走商店分发，同一台主机显示在线。
/// 要在中国区账号的真机上跑才分得出新旧行为（模拟器 / 别的地区本来就放行）。
final class VPNRegionAvailabilityTests: XCTestCase {
    private struct Secrets: KeychainReading, Sendable {
        func load(profileID: UUID, kind: SecretKind) throws -> String? { "secret" }
    }

    func testConfigurationIsBuiltRegardlessOfStorefront() async throws {
        let vpn = VPNSnapshot(name: "region", kind: .ikev2SharedSecret, server: "203.0.113.1")
        do {
            _ = try await VPNConnector.configuration(for: vpn, keychain: Secrets())
        } catch {
            XCTFail("组 VPN 协商参数失败：\(error.localizedDescription)")
        }
    }
}
