import SwiftData
import SwiftUI
import XCTest
@testable import uTerm

final class KnownHostTests: XCTestCase {
    private func makeContext() throws -> ModelContext {
        let config = ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        let container = try ModelContainer(for: KnownHost.self, configurations: config)
        return ModelContext(container)
    }

    func testDefaultsAreSane() {
        let h = KnownHost()
        XCTAssertEqual(h.port, 22)
        XCTAssertEqual(h.host, "")
        XCTAssertEqual(h.keyBlob, Data())
    }

    func testInsertAndFetch() throws {
        let ctx = try makeContext()
        let h = KnownHost()
        h.host = "example.com"
        h.port = 2222
        h.keyTypeRaw = "ssh-ed25519"
        h.keyBlob = Data([1, 2, 3])
        h.fingerprint = "SHA256:abc"
        ctx.insert(h)
        try ctx.save()

        let fetched = try ctx.fetch(FetchDescriptor<KnownHost>())
        XCTAssertEqual(fetched.count, 1)
        XCTAssertEqual(fetched.first?.host, "example.com")
        XCTAssertEqual(fetched.first?.port, 2222)
        XCTAssertEqual(fetched.first?.keyBlob, Data([1, 2, 3]))
        XCTAssertEqual(fetched.first?.fingerprint, "SHA256:abc")
    }
}

// USSHKit 也有个 public 的同名类型；本文件只 import uTerm，typealias 明确钉住 app 侧的那个，
// 免得日后谁补上 `@testable import USSHKit` 就变歧义。
private typealias SSHHostKeyPolicy = uTerm.SSHHostKeyPolicy

@MainActor
final class SSHHostKeyPolicyTests: XCTestCase {
    func test_allCases_order() {
        XCTAssertEqual(SSHHostKeyPolicy.allCases, [.strict, .ask, .none])
    }

    func test_rawValues() {
        XCTAssertEqual(SSHHostKeyPolicy.strict.rawValue, "strict")
        XCTAssertEqual(SSHHostKeyPolicy.ask.rawValue,    "ask")
        XCTAssertEqual(SSHHostKeyPolicy.none.rawValue,   "none")
    }

    func test_init_unknown_returns_nil() {
        XCTAssertNil(SSHHostKeyPolicy(rawValue: "garbage"))
        XCTAssertNil(SSHHostKeyPolicy(rawValue: ""))
    }

    func test_localizedLabels() {
        XCTAssertEqual(SSHHostKeyPolicy.strict.localizedLabel, "严格")
        XCTAssertEqual(SSHHostKeyPolicy.ask.localizedLabel,    "询问")
        XCTAssertEqual(SSHHostKeyPolicy.none.localizedLabel,   "忽略")
    }

    func test_id_equals_rawValue() {
        XCTAssertEqual(SSHHostKeyPolicy.strict.id, "strict")
    }
}

@MainActor
final class ServerGroupTintTests: XCTestCase {

    func testColorsMapsEveryGroupNameToItsHex() {
        let groups = [
            ServerGroup(name: "prod", colorHex: "#f87171"),
            ServerGroup(name: "dev", colorHex: "#60a5fa"),
        ]
        let colors = ServerGroupTint.colors(for: groups)
        XCTAssertEqual(colors.count, 2)
        XCTAssertEqual(colors["prod"], ServerGroupTint.color(hex: "#f87171"))
        XCTAssertEqual(colors["dev"], ServerGroupTint.color(hex: "#60a5fa"))
    }

    func testColorsKeepsFirstGroupWhenNamesCollide() {
        let groups = [
            ServerGroup(name: "prod", colorHex: "#f87171"),
            ServerGroup(name: "prod", colorHex: "#60a5fa"),
        ]
        XCTAssertEqual(ServerGroupTint.colors(for: groups)["prod"],
                       ServerGroupTint.color(hex: "#f87171"))
    }

    func testLookupReturnsNilForMissingOrEmptyGroup() {
        let colors = ["prod": ServerGroupTint.color(hex: "#f87171")]
        XCTAssertNil(ServerGroupTint.color(for: nil, colors: colors))
        XCTAssertNil(ServerGroupTint.color(for: "", colors: colors))
        XCTAssertNil(ServerGroupTint.color(for: "staging", colors: colors))
        XCTAssertEqual(ServerGroupTint.color(for: "prod", colors: colors), colors["prod"])
    }

    func testHexColorMatchesSRGBComponentsAndModelColor() {
        XCTAssertEqual(ServerGroupTint.color(hex: "#f87171"),
                       Color(.sRGB, red: 248.0 / 255, green: 113.0 / 255, blue: 113.0 / 255))
        XCTAssertEqual(ServerGroup(name: "x", colorHex: "60a5fa").color,
                       ServerGroupTint.color(hex: "#60a5fa"))
        // 非法输入回退中性灰 #9aa7b5
        XCTAssertEqual(ServerGroupTint.color(hex: "not-a-hex"), ServerGroupTint.color(hex: "#9aa7b5"))
    }
}

@MainActor
final class StartupBehaviorTests: XCTestCase {
    func testStartupBehaviorGateCanOnlyBeClaimedOnce() {
        let gate = StartupBehaviorGate()

        XCTAssertTrue(gate.claim())
        XCTAssertFalse(gate.claim())
        XCTAssertTrue(gate.hasApplied)
    }

    func test_allCases_order_and_count() {
        XCTAssertEqual(StartupBehavior.allCases, [.welcome, .restore, .lastHost])
    }

    func test_rawValues() {
        XCTAssertEqual(StartupBehavior.welcome.rawValue,  "welcome")
        XCTAssertEqual(StartupBehavior.restore.rawValue,  "restore")
        XCTAssertEqual(StartupBehavior.lastHost.rawValue, "last-host")
    }

    func test_init_from_unknown_raw_returns_nil() {
        XCTAssertNil(StartupBehavior(rawValue: "garbage"))
        XCTAssertNil(StartupBehavior(rawValue: ""))
    }

    func test_init_from_known_rawValues() {
        XCTAssertEqual(StartupBehavior(rawValue: "welcome"),   .welcome)
        XCTAssertEqual(StartupBehavior(rawValue: "restore"),   .restore)
        XCTAssertEqual(StartupBehavior(rawValue: "last-host"), .lastHost)
    }

    func test_localizedLabels() {
        XCTAssertEqual(StartupBehavior.welcome.localizedLabel,  "欢迎页")
        XCTAssertEqual(StartupBehavior.restore.localizedLabel,  "上次会话")
        XCTAssertEqual(StartupBehavior.lastHost.localizedLabel, "上次主机")
    }

    func test_id_equals_rawValue() {
        XCTAssertEqual(StartupBehavior.welcome.id,  "welcome")
        XCTAssertEqual(StartupBehavior.lastHost.id, "last-host")
    }
}
