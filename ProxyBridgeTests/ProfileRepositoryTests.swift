import XCTest
@testable import ProxyBridge

/// U18：保存 / 重启 / 删除 profile 的 JSON round-trip 与损坏恢复。
final class ProfileRepositoryTests: XCTestCase {

    private var temp: TempDirectory!

    override func setUp() {
        super.setUp()
        temp = TempDirectory.make()
    }

    override func tearDown() {
        temp.removeAll()
        super.tearDown()
    }

    private func makeRepo() -> ProfileRepository {
        ProfileRepository(directoryURL: temp.url)
    }

    private func sampleDocument() -> ProfilesDocument {
        var profile = ServerProfile(
            name: "实验室 GPU 服务器",
            host: "10.11.154.192",
            sshPort: 20064,
            username: "sunyun",
            authMode: .identityFile,
            identityFilePath: "~/.ssh/id_ed25519",
            remotePort: 7890,
            proxySelectionMode: .manual,
            manualEndpoint: LocalProxyEndpoint(
                host: "127.0.0.1", port: 7897, protocol: .socks5,
                origin: .manual, verifiedAt: Date(timeIntervalSince1970: 1_770_000_000)
            ),
            preferredProtocol: .socks5,
            reconnectEnabled: false,
            connectAtLaunch: true
        )
        profile.id = UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-000000000001")!
        return ProfilesDocument(
            schemaVersion: ProfilesDocument.currentSchemaVersion,
            profiles: [profile],
            currentProfileId: profile.id
        )
    }

    // MARK: Round-trip

    func testMissingFileLoadsEmpty() throws {
        let doc = try makeRepo().load()
        XCTAssertTrue(doc.profiles.isEmpty)
        XCTAssertNil(doc.currentProfileId)
    }

    func testSaveLoadRoundTripPreservesAllFields() throws {
        let repo = makeRepo()
        let original = sampleDocument()
        try repo.save(original)

        let reloaded = try ProfileRepository(directoryURL: temp.url).load()
        XCTAssertEqual(reloaded.profiles, original.profiles, "全字段 round-trip 必须一致")
        XCTAssertEqual(reloaded.currentProfileId, original.currentProfileId)
        XCTAssertEqual(reloaded.schemaVersion, original.schemaVersion)

        let p = reloaded.profiles[0]
        XCTAssertEqual(p.manualEndpoint?.protocol, .socks5)
        XCTAssertEqual(p.manualEndpoint?.verifiedAt, Date(timeIntervalSince1970: 1_770_000_000))
        XCTAssertEqual(p.authMode, .identityFile)
        XCTAssertEqual(p.identityFilePath, "~/.ssh/id_ed25519")
        XCTAssertFalse(p.reconnectEnabled)
        XCTAssertTrue(p.connectAtLaunch)
        XCTAssertTrue(p.httpAdapterEnabled, "新建配置默认保留 Codex HTTP 代理入口")
    }

    func testDeleteProfilePersists() throws {
        let repo = makeRepo()
        var doc = sampleDocument()
        let extra = ServerProfile(name: "第二台", host: "192.168.1.100", sshPort: 22, username: "dev", remotePort: 7891)
        doc.profiles.append(extra)
        doc.currentProfileId = extra.id
        try repo.save(doc)

        doc.profiles.removeAll { $0.id == extra.id }
        doc.currentProfileId = doc.profiles.first?.id
        try repo.save(doc)

        let reloaded = try repo.load()
        XCTAssertEqual(reloaded.profiles.count, 1)
        XCTAssertNotEqual(reloaded.currentProfileId, extra.id)
    }

    // MARK: 损坏恢复

    func testCorruptFileThrowsAndCanBeQuarantined() throws {
        let fileURL = temp.url.appendingPathComponent("profiles.json")
        try #"{"profiles": [broken json"#.data(using: .utf8)!.write(to: fileURL)

        let repo = makeRepo()
        XCTAssertThrowsError(try repo.load()) { error in
            guard case ProfileRepositoryError.corrupted = error else {
                return XCTFail("应抛出 .corrupted，实际 \(error)")
            }
        }

        let quarantined = try repo.quarantineCorruptFile()
        XCTAssertTrue(FileManager.default.fileExists(atPath: quarantined.path), "损坏文件应被改名保留")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))

        let doc = try repo.load()
        XCTAssertTrue(doc.profiles.isEmpty, "隔离后重新加载为空文档")
    }

    /// 逐条容错：个别条目损坏只隔离坏条目，其余服务器照常加载。
    func testPartiallyCorruptFileKeepsGoodEntries() throws {
        let fileURL = temp.url.appendingPathComponent("profiles.json")
        let goodID = UUID()
        let json = """
        {"schemaVersion":1,"currentProfileId":"\(goodID.uuidString)","profiles":[
        {"id":"\(goodID.uuidString)","name":"好服务器","host":"good.example.com","sshPort":22,"username":"u","authMode":"agent","remotePort":7890},
        {"id":"\(UUID().uuidString)","name":"坏服务器","sshPort":"not-a-number"}]}
        """
        try json.data(using: .utf8)!.write(to: fileURL)

        let repo = makeRepo()
        let doc = try repo.load()
        XCTAssertEqual(doc.profiles.count, 1, "好条目应照常加载")
        XCTAssertEqual(doc.profiles.first?.id, goodID)
        XCTAssertEqual(doc.currentProfileId, goodID)
        XCTAssertEqual(repo.lastLoadCorruptedEntryCount, 1)
        let sides = try FileManager.default.contentsOfDirectory(at: temp.url, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("corrupt-profiles-") }
        XCTAssertEqual(sides.count, 1, "坏条目应隔离至 corrupt-profiles-*.json")
    }

    /// 版本门：高于当前版本的 schemaVersion 拒绝解码，原文件不动。
    func testFutureSchemaVersionIsRejected() throws {
        let fileURL = temp.url.appendingPathComponent("profiles.json")
        try #"{"schemaVersion":99,"currentProfileId":null,"profiles":[]}"#.data(using: .utf8)!.write(to: fileURL)
        let repo = makeRepo()
        let original = try Data(contentsOf: fileURL)
        XCTAssertThrowsError(try repo.load()) { error in
            XCTAssertEqual(error as? ProfileRepositoryError, .unsupportedVersion(99))
        }
        XCTAssertThrowsError(try repo.save(.empty()))
        XCTAssertEqual(try Data(contentsOf: fileURL), original)
    }

    // MARK: 防御性去重

    func testDuplicateProfileIDsAreDeduplicatedOnLoad() throws {
        let fileURL = temp.url.appendingPathComponent("profiles.json")
        let id = "AAAAAAAA-BBBB-CCCC-DDDD-000000000001"
        let json = """
        {"schemaVersion":1,"currentProfileId":"\(id)","profiles":[
          {"id":"\(id)","name":"A","host":"a.example.com","sshPort":22,"username":"u","authMode":"agent","remotePort":7890,"proxySelectionMode":"automatic","preferredProtocol":"http","reconnectEnabled":true,"connectAtLaunch":false},
          {"id":"\(id)","name":"B","host":"b.example.com","sshPort":22,"username":"u","authMode":"agent","remotePort":7891,"proxySelectionMode":"automatic","preferredProtocol":"http","reconnectEnabled":true,"connectAtLaunch":false}
        ]}
        """
        try json.data(using: .utf8)!.write(to: fileURL)

        let doc = try makeRepo().load()
        XCTAssertEqual(doc.profiles.count, 1, "重复 id 去重后只保留首个")
        XCTAssertEqual(doc.profiles.first?.name, "A")
        XCTAssertEqual(doc.profiles.first?.connectionMode, .automatic, "旧配置应自动迁移到自动选择")
        XCTAssertEqual(doc.profiles.first?.remoteSocksPort, 17_890)
        XCTAssertEqual(doc.profiles.first?.remoteHTTPPort, 7_890)
        XCTAssertTrue(doc.profiles.first?.httpAdapterEnabled ?? false, "旧配置升级后默认保留 Codex 的 7890 HTTP 入口")
        XCTAssertEqual(doc.currentProfileId?.uuidString, id)
    }

    func testExplicitHTTPAdapterOptOutSurvivesRoundTrip() throws {
        let repo = makeRepo()
        var document = sampleDocument()
        document.profiles[0].httpAdapterEnabled = false
        try repo.save(document)

        let reloaded = try repo.load()
        XCTAssertFalse(reloaded.profiles[0].httpAdapterEnabled)
    }

    func testStaleCurrentProfileIdFallsBackToFirst() throws {
        let fileURL = temp.url.appendingPathComponent("profiles.json")
        let ghost = UUID(uuidString: "99999999-9999-9999-9999-999999999999")!
        let real = UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-000000000001")!
        let json = """
        {"schemaVersion":1,"currentProfileId":"\(ghost.uuidString)","profiles":[
          {"id":"\(real.uuidString)","name":"A","host":"a.example.com","sshPort":22,"username":"u","authMode":"agent","remotePort":7890,"proxySelectionMode":"automatic","preferredProtocol":"http","reconnectEnabled":true,"connectAtLaunch":false}
        ]}
        """
        try json.data(using: .utf8)!.write(to: fileURL)

        let doc = try makeRepo().load()
        XCTAssertEqual(doc.currentProfileId, real, "悬空的 currentProfileId 应回退到首个 profile")
    }

    // MARK: 默认服务器

    func testDefaultProfileIdRoundTripsAndLegacyFilesDecodeAsNil() throws {
        let fileURL = temp.url.appendingPathComponent("profiles.json")
        let real = UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-000000000002")!
        let json = """
        {"schemaVersion":1,"currentProfileId":"\(real.uuidString)","defaultProfileId":"\(real.uuidString)","profiles":[
          {"id":"\(real.uuidString)","name":"A","host":"a.example.com","sshPort":22,"username":"u","authMode":"agent","remotePort":7890,"proxySelectionMode":"automatic","preferredProtocol":"http","reconnectEnabled":true,"connectAtLaunch":false}
        ]}
        """
        try json.data(using: .utf8)!.write(to: fileURL)
        let saved = try makeRepo().load()
        XCTAssertEqual(saved.defaultProfileId, real)

        // 重新落盘再读：字段在 round-trip 中不丢
        try makeRepo().save(saved)
        XCTAssertEqual(try makeRepo().load().defaultProfileId, real)

        // 旧格式文件没有该字段 → 解码为 nil，不报错
        let legacy = """
        {"schemaVersion":1,"currentProfileId":"\(real.uuidString)","profiles":[]}
        """
        try legacy.data(using: .utf8)!.write(to: fileURL)
        XCTAssertNil(try makeRepo().load().defaultProfileId, "旧文件缺 defaultProfileId 必须解码为 nil")
    }

    // MARK: 存储 URL

    func testDefaultDirectoryIsInApplicationSupport() {
        let url = ProfileRepository.defaultDirectory()
        XCTAssertTrue(url.path.contains("Application Support"), "存储必须在用户 Application Support")
        XCTAssertTrue(url.path.contains("ProxyBridge"))
    }
}
