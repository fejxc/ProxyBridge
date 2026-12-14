import XCTest
@testable import ProxyBridge

/// U17：日志脱敏 —— 不泄露凭据、密钥路径；过滤 ANSI 控制字符。
final class LogRedactionTests: XCTestCase {

    // MARK: ANSI / 控制字符过滤

    func testCSIEscapeSequencesAreStripped() {
        XCTAssertEqual(LogRedaction.sanitize("\u{1B}[31mRED\u{1B}[0m text"), "RED text")
        XCTAssertEqual(LogRedaction.sanitize("\u{1B}[1;31;42mbold\u{1B}[m"), "bold")
    }

    func testOSCEscapeSequencesAreStripped() {
        XCTAssertEqual(LogRedaction.sanitize("before\u{1B}]0;window title\u{07}after"), "beforeafter")
        XCTAssertEqual(LogRedaction.sanitize("x\u{1B}]2;t\u{1B}\\y"), "xy", "ST 形式（ESC \\）也要清除")
    }

    func testControlCharactersRemovedButNewlineAndTabKept() {
        XCTAssertEqual(LogRedaction.sanitize("a\rb\nc\td\u{7}e"), "ab\nc\td" + "e", "CR/BEL 删除，\\n\\t 保留")
        let sanitized = LogRedaction.sanitize("line1\nline2")
        XCTAssertTrue(sanitized.contains("\n"))
    }

    func testLoneEscapeConsumesNextChar() {
        // 刻意语义：孤立 ESC 按双字节转义序列消费（ESC + 下一字符整体丢弃），
        // 与 ANSI 单字符转义（如 ESC c 清屏）的处理一致。
        XCTAssertEqual(LogRedaction.sanitize("keep\u{1B}drop-next-char?ok"), "keeprop-next-char?ok")
        XCTAssertFalse(LogRedaction.sanitize("a\u{1B}Eb").contains("\u{1B}"))
    }

    func testC1AndUnicodeFormatControlsAreStripped() {
        // C1 控制字符（0x80–0x9F，VT100 8 位转义形态）
        XCTAssertEqual(LogRedaction.sanitize("a\u{9B}31mb"), "a31mb", "CSI 的 C1 形态 0x9B 必须删除")
        // Unicode 格式/双向控制符（Cf）：零宽连接符、RLO、BOM 等
        let bidi = "visually\u{202E}safe"
        XCTAssertFalse(LogRedaction.sanitize(bidi).contains("\u{202E}"), "RLO 双向覆盖符必须删除")
        XCTAssertFalse(LogRedaction.sanitize("zero\u{200D}width").contains("\u{200D}"), "ZWJ 必须删除")
        XCTAssertFalse(LogRedaction.sanitize("b\u{FEFF}om").contains("\u{FEFF}"), "BOM 必须删除")
    }

    func testBroaderKeyPathPatterns() {
        // 任意家目录形态的 .ssh 路径
        XCTAssertTrue(LogRedaction.redact("/home/deploy/.ssh/id_rsa", options: .keyPaths).contains("[密钥路径]"))
        XCTAssertTrue(LogRedaction.redact("/Users/carol/.ssh/my key", options: .keyPaths).contains("[密钥路径]"))
        // 常见私钥/证书后缀（无论目录）
        XCTAssertTrue(LogRedaction.redact("cert /etc/tls/server.pem loaded", options: .keyPaths).contains("[密钥文件]"))
        XCTAssertTrue(LogRedaction.redact("reading ./secrets/token.key", options: .keyPaths).contains("[密钥文件]"))
    }

    func testOverlongMessagesAreTruncated() {
        let long = String(repeating: "a", count: LogRedaction.maxMessageLength + 500)
        let out = LogRedaction.sanitize(long)
        XCTAssertTrue(out.hasSuffix("…(截断)"))
        XCTAssertLessThanOrEqual(out.count, LogRedaction.maxMessageLength + 10)
    }

    // MARK: 敏感内容遮挡

    func testKeyPathsMasked() {
        let out = LogRedaction.redact("identity file /Users/alice/.ssh/id_ed25519 missing", options: .keyPaths)
        XCTAssertFalse(out.contains(".ssh/id_ed25519"))
        XCTAssertTrue(out.contains("[密钥路径]"))
        let out2 = LogRedaction.redact("cannot read ~/.ssh/id_rsa", options: .keyPaths)
        XCTAssertTrue(out2.contains("[密钥路径]"))
    }

    func testUserAtHostMasked() {
        let out = LogRedaction.redact("Connecting to sunyun@10.11.154.192 failed", options: .userHost)
        XCTAssertTrue(out.contains("[用户@主机]"))
        XCTAssertFalse(out.contains("sunyun@"))
    }

    func testIPMasked() {
        let out = LogRedaction.redact("host 192.168.1.100 unreachable", options: .ipAddresses)
        XCTAssertTrue(out.contains("[IP]"))
        XCTAssertFalse(out.contains("192.168.1.100"))
        // 版本号不应被误伤
        let v = LogRedaction.redact("OpenSSH_9.6p1", options: .ipAddresses)
        XCTAssertTrue(v.contains("OpenSSH_9.6p1"), "非 IP 形态（单点）不应被遮挡")
    }

    func testTokensMasked() {
        XCTAssertEqual(LogRedaction.redact("Bearer abcdef1234567890", options: .tokens), "Bearer [凭据]")
        XCTAssertEqual(LogRedaction.redact("token deadbeefdeadbeef", options: .tokens), "token [凭据]")
        let pub = LogRedaction.redact("ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIExampleKeyGoesHere", options: .tokens)
        XCTAssertTrue(pub.contains("[公钥内容]"), "公钥内容不落日志：\(pub)")
    }

    func testExportRedactsEverythingByDefault() {
        let raw = "user sunyun@10.11.154.192 key ~/.ssh/id_ed25519 Bearer abcdef123456"
        let out = LogRedaction.redact(raw, options: .export)
        XCTAssertFalse(out.contains("sunyun@10.11.154.192"))
        XCTAssertFalse(out.contains(".ssh/"))
        XCTAssertFalse(out.contains("abcdef123456"))
    }

    func testSanitizeForStorageMasksIdentityAndCredentials() {
        let stored = LogRedaction.sanitizeForStorage(
            "ssh -i /Users/bob/.ssh/id_ed25519 sunyun@10.11.154.192 10.11.154.193 Bearer abcdef1234567890 \u{1B}[31merr\u{1B}[0m"
        )
        XCTAssertFalse(stored.contains("\u{1B}"))
        XCTAssertFalse(stored.contains(".ssh/"))
        XCTAssertFalse(stored.contains("abcdef1234567890"))
        // 身份类信息（用户名/主机/IP）入库即遮挡：磁盘审计日志与 OSLog
        // 长期留存且可被其他进程读取，不得明文落盘
        XCTAssertFalse(stored.contains("10.11.154.192"), "入库遮挡 IP")
        XCTAssertFalse(stored.contains("sunyun@"), "入库遮挡 用户@主机")
        XCTAssertTrue(stored.contains("[用户@主机]"))
        XCTAssertFalse(stored.contains("10.11.154.193"))
        XCTAssertTrue(stored.contains("[IP]"))
        XCTAssertTrue(stored.contains("err"), "普通文本保留可读性")
    }
}
