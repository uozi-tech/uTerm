import Crypto
import NIOCore
import XCTest
@testable import USSHKit
@testable import uTerm

final class OpenSSHECDSADecoderTests: XCTestCase {

    func testDecodesOpenSSHECDSA() throws {
        for (pem, expected) in [(KeyImportFixtures.ecP256OpenSSH, "p256"),
                                (KeyImportFixtures.ecP384OpenSSH, "p384"),
                                (KeyImportFixtures.ecP521OpenSSH, "p521")] {
            let key = try OpenSSHECDSADecoder.decode(openSSHText: pem)
            switch (expected, key) {
            case ("p256", .p256), ("p384", .p384), ("p521", .p521): break
            default: XCTFail("\(expected) 类型不符：\(key)")
            }
        }
    }

    func testEncryptedOpenSSHECDSARejected() {
        // ecP256OpenSSHEnc 是加密的 ECDSA OpenSSH 密钥，ciphername 非 "none"。
        XCTAssertThrowsError(try OpenSSHECDSADecoder.decode(openSSHText: KeyImportFixtures.ecP256OpenSSHEnc)) {
            guard case PrivateKeyImportError.unsupportedFormat = $0 else {
                return XCTFail("应抛 unsupportedFormat，实际 \($0)")
            }
        }
    }
}

final class ParsedPrivateKeyTests: XCTestCase {
    func testEd25519MapsToAuthenticationMethod() throws {
        let key = Curve25519.Signing.PrivateKey()
        let parsed = ParsedPrivateKey.ed25519(key)
        XCTAssertEqual(parsed.authenticationMethods.count, 1)
        XCTAssertEqual(parsed.kind, .ed25519)
    }

    func testP256MapsToAuthenticationMethod() throws {
        let parsed = ParsedPrivateKey.p256(P256.Signing.PrivateKey())
        XCTAssertEqual(parsed.authenticationMethods.count, 1)
        XCTAssertEqual(parsed.kind, .ecdsaP256)
    }
}

/// PKCS#1 DER → RSA 分量（`RSAKeyMaterial`，迁移前是 `RSAKeyComponents`）。
final class RSAKeyComponentsTests: XCTestCase {
    /// 从 PEM 文本取 DER 的小助手。
    private func der(of pem: String) throws -> [UInt8] {
        try PEMDocument.parse(pem).der
    }

    func testExtractsFromPKCS1() throws {
        let comps = try RSAKeyMaterial.componentsFromPKCS1DER(der(of: KeyImportFixtures.rsaPKCS1))
        // RSA-2048：模数约 256 字节，e 通常为 65537（3 字节），d 与模数同量级。
        XCTAssertGreaterThan(comps.modulus.count, 200)
        XCTAssertFalse(comps.publicExponent.isEmpty)
        XCTAssertGreaterThan(comps.privateExponent.count, 200)
        XCTAssertGreaterThan(comps.prime1.count, 100)
        XCTAssertGreaterThan(comps.prime2.count, 100)
        XCTAssertNoThrow(try RSAKeyMaterial.makeKey(comps))
    }

    func testRejectsGarbage() {
        XCTAssertThrowsError(try RSAKeyMaterial.componentsFromPKCS1DER([0x00, 0x01, 0x02]))
    }
}

/// RSA 私钥签 rsa-sha2-512（迁移前是 USSHKit 自己的 `RSASHA512PrivateKey`，现在是 USSHCore 的 `SSHRSAPrivateKey`）。
final class RSASHA512PrivateKeyTests: XCTestCase {
    private func key() throws -> SSHRSAPrivateKey {
        try RSAKeyMaterial.makeKey(RSAKeyMaterial.componentsFromPKCS1DER(
            PEMDocument.parse(KeyImportFixtures.rsaPKCS1).der))
    }

    func testAlgorithmName() {
        XCTAssertEqual(SSHRSASignatureAlgorithm.rsaSHA2_512.name, "rsa-sha2-512")
    }

    func testSignatureVerifiesAgainstPublicKey() throws {
        let key = try key()
        let message = Array("payload".utf8)
        let sig = try key.signature(for: message, algorithm: .rsaSHA2_512)
        XCTAssertEqual(sig.algorithm, .rsaSHA2_512)
        XCTAssertTrue(key.publicKey.isValidSignature(sig, for: message, algorithm: .rsaSHA2_512))
        // 期望的算法对不上（降级到别的算法）直接判假。
        XCTAssertFalse(key.publicKey.isValidSignature(sig, for: message, algorithm: .rsaSHA2_256))
    }
}

/// RSA 公钥 blob（`string "ssh-rsa" ‖ mpint e ‖ mpint n`）与验签。
final class RSASHA512PublicKeyTests: XCTestCase {
    func testKeyTypeIsSSHRSA() {
        // 公钥类型名是 ssh-rsa；rsa-sha2-512 是签名算法名（RFC 8332）。
        XCTAssertEqual(SSHRSAPublicKey.keyType, "ssh-rsa")
    }

    func testBlobIsMPIntEThenN() throws {
        let comps = try RSAKeyMaterial.componentsFromPKCS1DER(PEMDocument.parse(KeyImportFixtures.rsaPKCS1).der)
        let pub = try SSHRSAPublicKey(modulus: comps.modulus, publicExponent: comps.publicExponent)
        var buffer = ByteBuffer(bytes: pub.sshBlob)
        func readString() -> [UInt8]? {
            guard let length = buffer.readInteger(as: UInt32.self) else { return nil }
            return buffer.readBytes(length: Int(length))
        }
        XCTAssertEqual(readString(), Array("ssh-rsa".utf8))
        // mpint：高位为 1 时补一个 0x00。
        let e = try XCTUnwrap(readString())
        XCTAssertEqual(Array(e.drop { $0 == 0 }), Array(comps.publicExponent.drop { $0 == 0 }))
        let n = try XCTUnwrap(readString())
        XCTAssertEqual(n.first, 0x00, "模数高位为 1，mpint 要补 0x00")
        XCTAssertEqual(Array(n.dropFirst()), Array(comps.modulus.drop { $0 == 0 }))
        XCTAssertEqual(buffer.readableBytes, 0)
        XCTAssertEqual(try SSHRSAPublicKey(sshBlob: pub.sshBlob), pub)
    }

    func testValidatesRealSignature() throws {
        let comps = try RSAKeyMaterial.componentsFromPKCS1DER(PEMDocument.parse(KeyImportFixtures.rsaPKCS1).der)
        let key = try RSAKeyMaterial.makeKey(comps)
        let message = Array("verify-me".utf8)
        let sig = try SSHRSASignature(sshBlob: key.signature(for: message, algorithm: .rsaSHA2_512).sshBlob)
        let pub = try SSHRSAPublicKey(modulus: comps.modulus, publicExponent: comps.publicExponent)
        XCTAssertTrue(pub.isValidSignature(sig, for: message, algorithm: .rsaSHA2_512))
    }
}

/// RSA 签名 blob 的线格式（`string 算法名 ‖ string 签名`，RFC 8332 §3）。
final class RSASHA512SignatureTests: XCTestCase {
    func testPrefix() {
        XCTAssertEqual(SSHRSASignatureAlgorithm(name: "rsa-sha2-512"), .rsaSHA2_512)
    }

    func testWriteReadRoundTrip() throws {
        let raw: [UInt8] = Array(0..<40)
        let sig = SSHRSASignature(algorithm: .rsaSHA2_512, bytes: raw)
        let decoded = try SSHRSASignature(sshBlob: sig.sshBlob)
        XCTAssertEqual(decoded.bytes, raw)
        XCTAssertEqual(decoded.algorithm, .rsaSHA2_512)
    }

    func testWriteUsesSSHStringFraming() throws {
        let sig = SSHRSASignature(algorithm: .rsaSHA2_512, bytes: [0xAA, 0xBB])
        // SSH string：uint32 长度前缀 + 字节；先是算法名，再是签名。
        let name = Array("rsa-sha2-512".utf8)
        XCTAssertEqual(sig.sshBlob, [0, 0, 0, UInt8(name.count)] + name + [0, 0, 0, 2, 0xAA, 0xBB])
    }
}

/// 用私钥签、用分量重建的公钥验（迁移前是 `RSASHA512Signer`）。
final class RSASHA512SignerTests: XCTestCase {
    private func components() throws -> SSHRSAPrivateKeyComponents {
        try RSAKeyMaterial.componentsFromPKCS1DER(PEMDocument.parse(KeyImportFixtures.rsaPKCS1).der)
    }

    func testSignThenVerifyRoundTrips() throws {
        let comps = try components()
        let key = try RSAKeyMaterial.makeKey(comps)
        let message = Array("uterm-rsa-sha512".utf8)
        let sig = try key.signature(for: message, algorithm: .rsaSHA2_512)
        XCTAssertFalse(sig.bytes.isEmpty)
        // 用同一对公钥分量验签 —— 自洽证明签名正确。
        let publicKey = try SSHRSAPublicKey(modulus: comps.modulus, publicExponent: comps.publicExponent)
        XCTAssertTrue(publicKey.isValidSignature(sig, for: message, algorithm: .rsaSHA2_512))
    }

    func testWrongMessageFailsVerification() throws {
        let comps = try components()
        let key = try RSAKeyMaterial.makeKey(comps)
        let sig = try key.signature(for: Array("message-A".utf8), algorithm: .rsaSHA2_512)
        let publicKey = try SSHRSAPublicKey(modulus: comps.modulus, publicExponent: comps.publicExponent)
        XCTAssertFalse(publicKey.isValidSignature(sig, for: Array("message-B".utf8), algorithm: .rsaSHA2_512))
    }
}

final class SFTPDownloadLimitTests: XCTestCase {
    func testClampedSizeRejectsHostileUInt64WithoutOverflowing() {
        XCTAssertEqual(SFTPSession.clampedSize(nil), 0)
        XCTAssertEqual(SFTPSession.clampedSize(42), 42)
        XCTAssertEqual(SFTPSession.clampedSize(UInt64.max), Int64.max)
    }
}

final class SSHWireFormatTests: XCTestCase {

    func testWriteString() {
        var w = SSHWireWriter()
        w.writeString([0xAA, 0xBB])
        XCTAssertEqual(w.bytes, [0, 0, 0, 2, 0xAA, 0xBB])
    }

    func testWriteUInt32() {
        var w = SSHWireWriter()
        w.writeUInt32(1)
        XCTAssertEqual(w.bytes, [0, 0, 0, 1])
    }

    func testMpintPrependsZeroWhenHighBitSet() {
        var w = SSHWireWriter()
        w.writeMPInt([0xFF, 0x01])           // 最高位为 1 -> 前补 0x00
        XCTAssertEqual(w.bytes, [0, 0, 0, 3, 0x00, 0xFF, 0x01])
    }

    func testMpintStripsLeadingZerosThenNoPrepend() {
        var w = SSHWireWriter()
        w.writeMPInt([0x00, 0x00, 0x7F, 0x10]) // 去前导零，最高位 0 -> 不补
        XCTAssertEqual(w.bytes, [0, 0, 0, 2, 0x7F, 0x10])
    }

    func testReaderRoundTrip() throws {
        var w = SSHWireWriter()
        w.writeString(Array("ssh-rsa".utf8))
        w.writeUInt32(7)
        var r = SSHWireReader(w.bytes)
        XCTAssertEqual(try r.readString(), Array("ssh-rsa".utf8))
        XCTAssertEqual(try r.readUInt32(), 7)
        XCTAssertTrue(r.isAtEnd)
    }

    func testReaderOverrunThrows() {
        var r = SSHWireReader([0, 0, 0, 9, 1, 2])
        XCTAssertThrowsError(try r.readString())
    }
}
