import CryptoKit
import XCTest
@testable import uTerm

/// 请求签名与一个 Provider 的参考实现逐字节对齐。
///
/// 下面的样本由那个实现的校验代码生成（2026-12-14）：固定的私钥（标量 0x01…0x20）、固定的请求，
/// 它算出的被签名文本与它签出的签名。反方向也核过一次：CryptoKit 用同一把钥匙签同一段文本，
/// 那个实现的校验函数接受。ECDSA 的签名每次不同，所以反方向没法钉成样本，这里只钉住文本与格式。
final class ProviderSigningTests: XCTestCase {
    private let scalar = Data(base64Encoded: "AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA=")!
    private let publicKey = "BFFcPW6545a5BNP+yn9U/c0MwemXvzddylFa0KbDtANfRTa+OlDzGPv5pUdZAqIhUCvvDVfgjFOyzApW8X2fk1Q="

    private let withEverything = ProviderSignedRequest(
        method: "post", path: "/fleet/v1/targets/mac_a%20b/sessions", body: Data(#"{"want":["screen","input"]}"#.utf8),
        deviceID: "0b6f4c1e-8a57-4f0e-9d3b-2f7a51c6e9aa", tokenID: "tok_123", timestamp: "1797235200",
        nonce: "q83vEjRWeJCrze8SNFZ4kA", idempotencyKey: "5f0c9a2e-1111-4222-8333-444455556666")
    private let bare = ProviderSignedRequest(
        method: "GET", path: "/v1/targets", body: Data(), deviceID: "0b6f4c1e-8a57-4f0e-9d3b-2f7a51c6e9aa",
        tokenID: "", timestamp: "1797235200", nonce: "AAAAAAAAAAAAAAAAAAAAAA", idempotencyKey: nil)

    func testCanonicalTextMatchesTheReference() {
        XCTAssertEqual(withEverything.canonical, """
            POST
            /fleet/v1/targets/mac_a%20b/sessions
            a3d43e15825fd1636785c9f8c3c8d386023810e0d234a2c2a68829ebe9d71d51
            0b6f4c1e-8a57-4f0e-9d3b-2f7a51c6e9aa
            tok_123
            1797235200
            q83vEjRWeJCrze8SNFZ4kA
            idempotency-key:5f0c9a2e-1111-4222-8333-444455556666
            """)
        // 没有令牌时那一行是空的，没有 Idempotency-Key 时最后一行整个没有，结尾也没有换行。
        XCTAssertEqual(bare.canonical, """
            GET
            /v1/targets
            e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855
            0b6f4c1e-8a57-4f0e-9d3b-2f7a51c6e9aa

            1797235200
            AAAAAAAAAAAAAAAAAAAAAA
            """)
    }

    func testReferenceSignaturesVerifyAndTheKeyEncodingMatches() throws {
        let key = try P256.Signing.PrivateKey(rawRepresentation: scalar)
        XCTAssertEqual(key.publicKey.x963Representation.base64EncodedString(), publicKey, "公钥是 X9.63 未压缩点的 base64")
        let samples = [
            (withEverything, "MEYCIQCVm12RTul7e9G3FMnm68IJvmbexKQSWBbETUfEdMOHzAIhAI5qh9+QLZccKW9wCPmU4D7WkKrJtmPD9fbx1acZNls0"),
            (bare, "MEQCIG7GDNMKUO9Fg8GQT7RBV2CIsMdFRl9A63FQV6ICUR+EAiBlEFYAohDOjBK9Ou/oKZljGDb4WX8DoZZ6KJzUKP/qIA=="),
        ]
        for (request, encoded) in samples {
            let signature = try P256.Signing.ECDSASignature(derRepresentation: XCTUnwrap(Data(base64Encoded: encoded)))
            XCTAssertTrue(key.publicKey.isValidSignature(signature, for: Data(request.canonical.utf8)))
        }
    }

    func testOwnSignatureIsDERAndVerifies() throws {
        let key = ProviderDeviceKeys.SoftwareKey(try P256.Signing.PrivateKey(rawRepresentation: scalar))
        let encoded = try withEverything.signature(with: key)
        let signature = try P256.Signing.ECDSASignature(derRepresentation: XCTUnwrap(Data(base64Encoded: encoded)))
        let verifier = try P256.Signing.PublicKey(x963Representation: key.publicKey)
        XCTAssertTrue(verifier.isValidSignature(signature, for: Data(withEverything.canonical.utf8)))
    }

    func testStoredKeyRestoresToTheSameKey() throws {
        let key = ProviderDeviceKeys.generate(preferEnclave: false)
        let restored = try ProviderDeviceKeys.restore(key.stored)
        XCTAssertEqual(restored.publicKey, key.publicKey)
        XCTAssertEqual(key.publicKey.count, 65)
        XCTAssertThrowsError(try ProviderDeviceKeys.restore(Data()))
        XCTAssertThrowsError(try ProviderDeviceKeys.restore(Data([9, 1, 2, 3])))
    }

    func testRequestCarriesTheSignedHeadersAndSignsTheEscapedPath() throws {
        let key = ProviderDeviceKeys.generate(preferEnclave: false)
        var requester = ProviderRequester(endpoint: ProviderTestFixture.endpoint, transport: ProviderFakeTransport { _, _ in
            ProviderFakeTransport.json(200, [:])
        }, clientVersion: "3.2.0")
        requester.now = { Date(timeIntervalSince1970: 1_797_235_200) }
        requester.nonce = { "fixed-nonce" }
        let body = Data("{}".utf8)
        let request = try requester.request(
            method: "POST", path: ["v1", "targets", "mac a/b", "sessions"], body: body,
            identity: ProviderRequestIdentity(deviceID: "device-1", key: key, tokenID: "tok-1", bearer: "secret"),
            idempotencyKey: "idem-1")

        // 目标编号里的空格与斜杠都转义掉：它对客户端不透明，不能让它多出一段路径。
        XCTAssertEqual(request.url?.absoluteString, "https://provider.example.com/fleet/v1/targets/mac%20a%2Fb/sessions")
        XCTAssertEqual(request.value(forHTTPHeaderField: "UTerm-Device-Id"), "device-1")
        XCTAssertEqual(request.value(forHTTPHeaderField: "UTerm-Token-Id"), "tok-1")
        XCTAssertEqual(request.value(forHTTPHeaderField: "UTerm-Timestamp"), "1797235200")
        XCTAssertEqual(request.value(forHTTPHeaderField: "UTerm-Nonce"), "fixed-nonce")
        XCTAssertEqual(request.value(forHTTPHeaderField: "UTerm-Client-Version"), "3.2.0")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Idempotency-Key"), "idem-1")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer secret")
        XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
        XCTAssertFalse(request.httpShouldHandleCookies)

        let signed = ProviderSignedRequest(method: "POST", path: "/fleet/v1/targets/mac%20a%2Fb/sessions", body: body,
                                           deviceID: "device-1", tokenID: "tok-1", timestamp: "1797235200",
                                           nonce: "fixed-nonce", idempotencyKey: "idem-1")
        let signature = try P256.Signing.ECDSASignature(derRepresentation: XCTUnwrap(
            Data(base64Encoded: XCTUnwrap(request.value(forHTTPHeaderField: "UTerm-Signature")))))
        XCTAssertTrue(try P256.Signing.PublicKey(x963Representation: key.publicKey)
            .isValidSignature(signature, for: Data(signed.canonical.utf8)))
    }

    func testNonceIsUnpaddedBase64URLOfSixteenBytes() {
        let nonces = Set((0..<50).map { _ in ProviderRandom.nonce() })
        XCTAssertEqual(nonces.count, 50)
        for nonce in nonces {
            XCTAssertEqual(nonce.count, 22)
            XCTAssertNil(nonce.rangeOfCharacter(from: CharacterSet(charactersIn: "+/=")))
        }
    }
}

final class ProviderWireTests: XCTestCase {
    func testEndpointAcceptsOnlyHTTPSAndDropsTheTrailingSlash() {
        XCTAssertEqual(ProviderEndpoint(" https://Provider.example.com/fleet/ ")?.text, "https://Provider.example.com/fleet")
        XCTAssertEqual(ProviderEndpoint("https://provider.example.com")?.url("v1", "meta").absoluteString,
                       "https://provider.example.com/v1/meta")
        for bad in ["http://provider.example.com", "provider.example.com", "https://", "https://a.example/x?y=1",
                    "https://user:pw@a.example", "ftp://a.example", "http://127.0.0.1:8080"] {
            XCTAssertNil(ProviderEndpoint(bad), bad)
        }
        XCTAssertNotNil(ProviderEndpoint("http://127.0.0.1:8080", allowsLoopbackHTTP: true))
        XCTAssertNil(ProviderEndpoint("http://provider.example.com", allowsLoopbackHTTP: true), "回环之外不放行明文")
    }

    func testLinkCarriesOnlyTheAddress() {
        let link = URL(string: "uterm://provider?v=1&u=https%3A%2F%2Fprovider.example.com%2Ffleet")!
        XCTAssertEqual(ProviderEndpoint.fromLink(link)?.text, "https://provider.example.com/fleet")
        XCTAssertNil(ProviderEndpoint.fromLink(URL(string: "uterm://provider?v=2&u=https%3A%2F%2Fa.example")!), "不认识的版本")
        XCTAssertNil(ProviderEndpoint.fromLink(URL(string: "uterm://pair?v=1&u=https%3A%2F%2Fa.example")!))
        XCTAssertNil(ProviderEndpoint.fromLink(URL(string: "uterm://provider?v=1&u=http%3A%2F%2Fa.example")!), "链接里也只收 https")
    }

    func testTimesWithAndWithoutFractionalSeconds() throws {
        XCTAssertEqual(ProviderJSON.date(from: "2026-12-14T08:10:00Z")?.timeIntervalSince1970, 1_797_235_800)
        // 服务端常见的序列化带纳秒，自带的 .iso8601 策略解不了。
        let nanos = try XCTUnwrap(ProviderJSON.date(from: "2026-12-14T08:10:00.123456789Z"))
        XCTAssertEqual(nanos.timeIntervalSince1970, 1_797_235_800.123456789, accuracy: 0.000_01)
        XCTAssertEqual(ProviderJSON.date(from: "2026-12-14T16:10:00.5+08:00")?.timeIntervalSince1970, 1_797_235_800.5)
        XCTAssertNil(ProviderJSON.date(from: "2026-12-14T08:10:00.Z"))
        XCTAssertNil(ProviderJSON.date(from: "yesterday"))

        let grant = try ProviderJSON.decoder().decode(ProviderSessionGrant.self, from: Data("""
            {"session":"s","transport":"framed-ws-v1","privilege":"control","screen":{"url":"wss://a/s"},
             "subprotocols":["a","b"],"expiresAt":"2026-12-14T08:10:00.000000001Z","maxLifetimeSeconds":900,"later":1}
            """.utf8))
        XCTAssertNil(grant.input)
        XCTAssertTrue(grant.isSupported)
    }

    func testUnknownValuesDoNotBreakTheCatalogue() throws {
        let payload = try ProviderJSON.decoder().decode(ProviderCatalogPayload.self, from: Data("""
            {"revision":"r1","targets":[
              {"id":"a","kind":"mac","name":"studio","privilege":"control",
               "features":["screen","pointer","hologram"],"availability":{"state":"ready"}},
              {"id":"b","kind":"watch-vm","name":"new thing","privilege":"observe",
               "features":[],"availability":{"state":"hibernating","code":"asleep","reason":"zzz"}}
            ]}
            """.utf8))
        XCTAssertEqual(payload.targets[0].knownKind, .mac)
        XCTAssertTrue(payload.targets[0].acceptsInput)
        XCTAssertNil(payload.targets[1].knownKind, "不认识的类别照样列出")
        XCTAssertFalse(payload.targets[1].canControl)
        XCTAssertFalse(payload.targets[1].availability.isReady)

        XCTAssertTrue(ProviderMeta(name: "x", protocolVersions: [1, 2], transports: ["new-thing", "framed-ws-v1"]).isSupported)
        XCTAssertFalse(ProviderMeta(name: "x", protocolVersions: [2], transports: ["framed-ws-v1"]).isSupported)
        XCTAssertFalse(ProviderMeta(name: "x", protocolVersions: [1], transports: ["new-thing"]).isSupported)
    }

    func testVerificationAddressMustBeHTTPS() {
        var grant = ProviderAuthorizationGrant(deviceCode: "d", userCode: "ABCD-2345", verificationUri: "https://a.example/authorize",
                                               verificationUriComplete: "https://a.example/authorize?user_code=ABCD-2345",
                                               expiresAt: Date(), intervalSeconds: 0)
        XCTAssertEqual(grant.verificationURL?.query, "user_code=ABCD-2345")
        XCTAssertEqual(grant.pollInterval, 1, "间隔至少 1 秒，Provider 给 0 也不连着打")
        grant.verificationUriComplete = "javascript:alert(1)"
        XCTAssertNil(grant.verificationURL, "Provider 给的地址不是 https 就不打开")
    }
}
