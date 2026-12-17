import CryptoKit
import XCTest
@testable import uTerm

/// `Noise_NNpsk0_25519_ChaChaPoly_SHA256`：对公开的测试向量。
final class ProviderNoiseTests: XCTestCase {
    /// cacophony 的向量文件（haskell-cryptography/cacophony，`vectors/cacophony.txt`）里
    /// `protocol_name` 为 `Noise_NNpsk0_25519_ChaChaPoly_SHA256` 的那一条，原样抄来。
    /// snow 的向量集里没有单 psk0 的 NN（只有 `NNpsk0+psk2`），所以只有这一条。
    private enum Vector {
        static let prologue = "4a6f686e2047616c74"
        static let psk = "54686973206973206d7920417573747269616e20706572737065637469766521"
        static let initEphemeral = "893e28b9dc6ca8d611ab664754b8ceb7bac5117349a4439a6b0569da977c464a"
        static let respEphemeral = "bbdb4cdbd309f1a1f2e1456967fe288cadd6f712d65dc7b7793d5e63da6b375b"
        static let handshakeHash = "f4d03dc34495c95729ea6de9e1b59004b59733102488b3e24bc441e0be208eaf"
        static let messages: [(payload: String, ciphertext: String)] = [
            ("4c756477696720766f6e204d69736573",
             "ca35def5ae56cec33dc2036731ab14896bc4c75dbb07a61f879f8e3afa4c794479b962b8aff8485742ac32f905ba45369e2465fb59e138a93d67a0d1266b6a54"),
            ("4d757272617920526f746862617264",
             "95ebc60d2b1fa672c1f46a8aa265ef51bfe38e7ccb39ec5be34069f144808843d6062704d5a9c422a8e834423f8c1feada7e8d0d910a1a2cd030fb584221e3"),
            ("462e20412e20486179656b", "e632c3763d7669067383433197a3baddf146e9e70ad4b4e9e59e0f"),
            ("4361726c204d656e676572", "64c6bee32ea91c8474bb4c21d7a700109ad45af77b29764ba5eb1e"),
            ("4a65616e2d426170746973746520536179", "e2fa0bed0603b62d3ccac2ecabbf3fe33f3e86514909b323361626266cb2471cc8"),
            ("457567656e2042f6686d20766f6e2042617765726b", "0c01dc9cec1fe4ddd692e8dd32188aa351088dc91183639a53b57aa4692b5ebdef8b8ca111"),
        ]
    }

    private func hex(_ text: String) -> Data {
        var data = Data()
        var index = text.startIndex
        while index < text.endIndex {
            let next = text.index(index, offsetBy: 2)
            data.append(UInt8(text[index..<next], radix: 16)!)
            index = next
        }
        return data
    }

    func testCacophonyVector() throws {
        var initiator = ProviderNoiseHandshake(
            role: .initiator, prologue: hex(Vector.prologue), psk: hex(Vector.psk),
            ephemeral: try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: hex(Vector.initEphemeral)))
        var responder = ProviderNoiseHandshake(
            role: .responder, prologue: hex(Vector.prologue), psk: hex(Vector.psk),
            ephemeral: try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: hex(Vector.respEphemeral)))

        let first = try initiator.writeFirst(payload: hex(Vector.messages[0].payload))
        XCTAssertEqual(first, hex(Vector.messages[0].ciphertext))
        XCTAssertEqual(try responder.readFirst(first), hex(Vector.messages[0].payload))

        let second = try responder.writeSecond(payload: hex(Vector.messages[1].payload))
        XCTAssertEqual(second, hex(Vector.messages[1].ciphertext))
        XCTAssertEqual(try initiator.readSecond(second), hex(Vector.messages[1].payload))
        XCTAssertEqual(initiator.handshakeHash, hex(Vector.handshakeHash))
        XCTAssertEqual(responder.handshakeHash, hex(Vector.handshakeHash))

        var (initiatorSend, initiatorReceive) = initiator.split()
        var (responderSend, responderReceive) = responder.split()
        for (index, message) in Vector.messages.enumerated().dropFirst(2) {
            // 握手之后两边轮流发，从发起方开始。
            if index % 2 == 0 {
                let sealed = try initiatorSend.seal(hex(message.payload))
                XCTAssertEqual(sealed, hex(message.ciphertext), "第 \(index) 条")
                XCTAssertEqual(try responderReceive.open(sealed), hex(message.payload))
            } else {
                let sealed = try responderSend.seal(hex(message.payload))
                XCTAssertEqual(sealed, hex(message.ciphertext), "第 \(index) 条")
                XCTAssertEqual(try initiatorReceive.open(sealed), hex(message.payload))
            }
        }
    }

    /// 链路里两条握手消息的负载都是空的：各 48 字节；`psk` 或开头不一致都解不开。
    func testEmptyPayloadHandshakeAndMismatches() throws {
        let psk = Data(repeating: 3, count: 32)
        var initiator = ProviderNoiseHandshake(role: .initiator, prologue: Data("UTLK".utf8), psk: psk)
        let first = try initiator.writeFirst()
        XCTAssertEqual(first.count, ProviderNoiseHandshake.emptyMessageBytes)

        var wrongKey = ProviderNoiseHandshake(role: .responder, prologue: Data("UTLK".utf8), psk: Data(repeating: 4, count: 32))
        XCTAssertThrowsError(try wrongKey.readFirst(first), "secret 不对")
        var wrongPrologue = ProviderNoiseHandshake(role: .responder, prologue: Data("UTLX".utf8), psk: psk)
        XCTAssertThrowsError(try wrongPrologue.readFirst(first), "开头（含 ticket）被改过")
        var short = ProviderNoiseHandshake(role: .responder, prologue: Data("UTLK".utf8), psk: psk)
        XCTAssertThrowsError(try short.readFirst(first.prefix(40)))

        var responder = ProviderNoiseHandshake(role: .responder, prologue: Data("UTLK".utf8), psk: psk)
        XCTAssertEqual(try responder.readFirst(first), Data())
        let second = try responder.writeSecond()
        XCTAssertEqual(try initiator.readSecond(second), Data())
        var (send, _) = initiator.split()
        var (_, receive) = responder.split()
        var tampered = try send.seal(Data("hello".utf8))
        tampered[tampered.startIndex] ^= 1
        XCTAssertThrowsError(try receive.open(tampered))
    }
}
