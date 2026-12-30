import XCTest
import CryptoKit
@testable import AppUpdaterCore

/// 固定的 Ed25519 测试向量（与 `scripts/appcast-sign.swift` 生成的签名逐字节一致）。
///
/// ⚠️ 下面这把私钥是**测试专用夹具**（随机生成、只出现在测试里），
/// 与任何真实发版签名私钥无关；真实私钥只留在发版机器的 `~/.config/<app>/appcast-signing-key`。
final class SignatureVectorTests: XCTestCase {
    /// 测试专用私钥（base64 原始 32 字节）
    static let testPrivateKeyBase64 = "jo1OjeIyKEyvvLwdTGDiyHuygZXe8GvDUd0I/a+sGQk="
    /// 对应公钥（base64 原始 32 字节）
    static let testPublicKeyBase64 = "+237X/iIWLvmxLYCU8GVRsHvtGguCVjI1peF7SDxF7w="
    static let signingTag = "TestApp-appcast-v1"
    /// 由 `scripts/appcast-sign.swift sign <testkey> <payload>` 产出的签名
    static let expectedSignatureBase64 = "OTuetQMq3y58G3ZFS/GGdvdgn9ZdExs5bpbokTvP0nHlJct3yVudxMa62FXHwgQP33QYkNrhhgonrzjSo9KBBg=="

    static let expectedPayload = """
    TestApp-appcast-v1
    5:1.2.0
    4:14.0
    37:https://example.com/TestApp-1.2.0.zip
    64:a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1
    42:修复与优化
    - 新功能
    - 修复问题
    1:1
    76:https://gitee.com/example/TestApp/releases/download/v1.2.0/TestApp-1.2.0.zip
    1:2
    5:1.2.0
    25:### 新功能
    - 新功能
    5:1.1.0
    14:- 修复问题

    """

    private func makeFeed() -> AppcastFeed {
        AppcastFeed(
            version: "1.2.0",
            minOS: "14.0",
            zipURL: URL(string: "https://example.com/TestApp-1.2.0.zip")!,
            sha256: String(repeating: "a1", count: 32),
            notes: "修复与优化\n- 新功能\n- 修复问题",
            history: [
                .init(version: "1.2.0", notes: "### 新功能\n- 新功能"),
                .init(version: "1.1.0", notes: "- 修复问题")
            ],
            zipMirrors: [URL(string: "https://gitee.com/example/TestApp/releases/download/v1.2.0/TestApp-1.2.0.zip")!],
            signature: Self.expectedSignatureBase64
        )
    }

    /// 签名原文与发版脚本写出的字节完全一致（域标签 + 长度前缀字段，含多字节 UTF-8 长度）
    func testSigningPayloadMatchesScriptBytes() {
        let payload = makeFeed().signingPayload(signingTag: Self.signingTag)
        XCTAssertEqual(String(decoding: payload, as: UTF8.self), Self.expectedPayload)
        XCTAssertEqual(payload, Data(Self.expectedPayload.utf8))
        // 多字节字段按 UTF-8 字节数计长，不是字符数
        XCTAssertTrue(Self.expectedPayload.contains("\n42:修复与优化"))
        // 纯函数版本与实例方法一致
        let feed = makeFeed()
        let staticPayload = AppcastFeed.signingPayload(signingTag: Self.signingTag, version: feed.version, minOS: feed.minOS,
                                                       zipURL: feed.zipURL, sha256: feed.sha256, notes: feed.notes,
                                                       zipMirrors: feed.zipMirrors, history: feed.history)
        XCTAssertEqual(staticPayload, payload)
    }

    /// 脚本产出的签名可以用公钥验证通过
    func testScriptSignatureVerifiesWithPublicKey() {
        let verifier = AppcastVerifier(publicKeyBase64: Self.testPublicKeyBase64, signingTag: Self.signingTag)
        XCTAssertTrue(verifier.verify(makeFeed()))
        // base64 私钥 → 公钥与记录的测试公钥一致
        let rawKey = Data(base64Encoded: Self.testPrivateKeyBase64)!
        let privateKey = try! Curve25519.Signing.PrivateKey(rawRepresentation: rawKey)
        XCTAssertEqual(privateKey.publicKey.rawRepresentation.base64EncodedString(), Self.testPublicKeyBase64)
        XCTAssertEqual(Data(base64Encoded: Self.testPublicKeyBase64)?.count, 32)
    }

    /// 用同一把测试私钥在 App 侧本地签名，产出的签名同样能通过验签。
    /// 注意：本机 macOS 的 CryptoKit Ed25519 签名带随机化（同一 key + 原文两次签名结果不同），
    /// 所以这里断言「本地签名可被同一公钥验过」，而不是与脚本产出的 base64 逐字节相同；
    /// 脚本产出的签名则固定记录在 `expectedSignatureBase64` 里作为跨实现验证向量。
    func testLocalSigningVerifiesWithSamePublicKey() throws {
        let rawKey = try XCTUnwrap(Data(base64Encoded: Self.testPrivateKeyBase64))
        let privateKey = try Curve25519.Signing.PrivateKey(rawRepresentation: rawKey)
        var feed = makeFeed()
        feed.signature = try privateKey.signature(for: feed.signingPayload(signingTag: Self.signingTag)).base64EncodedString()
        XCTAssertNotEqual(feed.signature, Self.expectedSignatureBase64, "CryptoKit 签名带随机化，不保证与脚本逐字节相同")
        let verifier = AppcastVerifier(publicKeyBase64: Self.testPublicKeyBase64, signingTag: Self.signingTag)
        XCTAssertTrue(verifier.verify(feed), "本地用同一私钥签出的 appcast 也能通过验签")
        // 脚本产出的固定签名同样通过验签（两个实现互相兼容）
        XCTAssertTrue(verifier.verify(makeFeed()), "脚本产出的签名通过验签")
    }

    /// 去掉签名 / 改任何一个字段都验不过
    func testVectorTamperingFails() {
        let verifier = AppcastVerifier(publicKeyBase64: Self.testPublicKeyBase64, signingTag: Self.signingTag)
        var feed = makeFeed()
        feed.signature = nil
        XCTAssertFalse(verifier.verify(feed))
        feed = makeFeed()
        feed.signature = "AAAA"
        XCTAssertFalse(verifier.verify(feed))
        feed = makeFeed()
        feed.notes = "篡改"
        XCTAssertFalse(verifier.verify(feed))
        feed = makeFeed()
        feed.minOS = nil
        XCTAssertFalse(verifier.verify(feed))
    }
}
