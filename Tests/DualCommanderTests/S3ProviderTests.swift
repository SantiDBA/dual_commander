import XCTest
@testable import DualCommander

/// FEAT-9a: runs the real `aws` CLI against `scripts/fake_s3.py` on 127.0.0.1 with dummy
/// credentials in a throwaway config. Never talks to AWS. Skipped when `aws` is missing.
final class FakeS3 {
    let root: URL
    let data: URL
    let port: Int
    let environment: [String: String]
    private let process: Process

    init(denyListBuckets: Bool = false) throws {
        guard let aws = S3Provider.findAWS() else { throw XCTSkip("aws CLI not installed") }
        _ = aws
        root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("dcmd-s3-\(UUID().uuidString.prefix(8))")
        data = root.appendingPathComponent("data")
        let fm = FileManager.default
        try fm.createDirectory(at: data, withIntermediateDirectories: true)
        try fm.createDirectory(at: root.appendingPathComponent("home"), withIntermediateDirectories: true)
        try "[default]\nregion = us-east-1\n[profile other]\nregion = us-east-1\n"
            .write(to: root.appendingPathComponent("config"), atomically: true, encoding: .utf8)
        try "[default]\naws_access_key_id = AKIDTEST\naws_secret_access_key = test\n[other]\naws_access_key_id = AKIDTEST\naws_secret_access_key = test\n"
            .write(to: root.appendingPathComponent("credentials"), atomically: true, encoding: .utf8)

        let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../scripts/fake_s3.py").standardized.path
        process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-I", script, data.path] + (denyListBuckets ? ["--deny-list-buckets"] : [])
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        try process.run()
        let line = String(decoding: out.fileHandleForReading.availableData, as: UTF8.self)
        guard let p = line.split(separator: " ").last.flatMap({ Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) })
        else { process.terminate(); throw XCTSkip("fake S3 did not start: \(line)") }
        port = p
        environment = [
            "PATH": "/usr/bin:/bin",
            "HOME": root.appendingPathComponent("home").path,
            "AWS_CONFIG_FILE": root.appendingPathComponent("config").path,
            "AWS_SHARED_CREDENTIALS_FILE": root.appendingPathComponent("credentials").path,
            "AWS_EC2_METADATA_DISABLED": "true",
        ]
    }

    var endpoint: String { "http://127.0.0.1:\(port)" }

    func provider(bucket: String? = nil, profile: String? = nil) -> S3Provider {
        S3Provider(S3ConnectionInfo(profile: profile, region: "us-east-1", endpoint: endpoint, bucket: bucket),
                   environment: environment)
    }

    func makeBucket(_ name: String) throws {
        try FileManager.default.createDirectory(at: data.appendingPathComponent(name), withIntermediateDirectories: true)
    }

    func object(_ bucket: String, _ key: String) -> URL {
        data.appendingPathComponent(bucket)
            .appendingPathComponent(key.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-._~"))) ?? key)
    }

    func put(_ bucket: String, _ key: String, _ text: String = "") throws {
        try Data(text.utf8).write(to: object(bucket, key))
    }

    func get(_ bucket: String, _ key: String) -> String? {
        FileManager.default.contents(atPath: object(bucket, key).path).map { String(decoding: $0, as: UTF8.self) }
    }

    func keys(_ bucket: String) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: data.appendingPathComponent(bucket).path)) ?? [])
            .compactMap { $0.removingPercentEncoding }.sorted()
    }

    func stop() {
        // waitUntilExit() can hang on a Swift-concurrency thread (no run loop to deliver the exit),
        // so poll instead and escalate to SIGKILL.
        process.terminate()
        let deadline = Date().addingTimeInterval(3)
        while process.isRunning && Date() < deadline { usleep(10_000) }
        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        while process.isRunning { usleep(10_000) }
        try? FileManager.default.removeItem(at: root)
    }
}

final class S3ConnectionInfoTests: XCTestCase {
    func testValidateRefusesUnsafeValues() {
        XCTAssertNoThrow(try S3ConnectionInfo(profile: "work-1", region: "eu-west-1", endpoint: nil, bucket: "my.bucket-1").validate())
        XCTAssertNoThrow(try S3ConnectionInfo(endpoint: "https://minio.example:9000").validate())
        XCTAssertThrowsError(try S3ConnectionInfo(profile: "--debug").validate())
        XCTAssertThrowsError(try S3ConnectionInfo(profile: "a b").validate())
        XCTAssertThrowsError(try S3ConnectionInfo(region: "us east").validate())
        XCTAssertThrowsError(try S3ConnectionInfo(endpoint: "file:///etc").validate())
        XCTAssertThrowsError(try S3ConnectionInfo(endpoint: "-x").validate())
        XCTAssertThrowsError(try S3ConnectionInfo(bucket: "a/b").validate())
        XCTAssertThrowsError(try S3ConnectionInfo(bucket: "-b").validate())
    }

    func testEndpointIDRoundTripsAndIgnoresEmptyFields() {
        let info = S3ConnectionInfo(profile: "work", region: "eu-west-1", endpoint: "http://127.0.0.1:9000/x?y", bucket: "b&c")
        let id = S3Provider.endpointID(for: info)
        XCTAssertTrue(id.hasPrefix("s3:"))
        XCTAssertEqual(S3Provider.info(fromEndpointID: id), info)
        XCTAssertEqual(S3Provider.endpointID(for: S3ConnectionInfo(profile: "", region: "", endpoint: "", bucket: "")),
                       S3Provider.endpointID(for: S3ConnectionInfo()))
        XCTAssertNil(S3Provider.info(fromEndpointID: "ssh://a@b:22"))
    }

    func testRestorePlanReopensS3Panes() {
        let info = S3ConnectionInfo(profile: "work", bucket: "b")
        let p = PaneSession(path: "/b/x", endpoint: S3Provider.endpointID(for: info), sortColumn: .name,
                            ascending: true, showHidden: false)
        XCTAssertEqual(RestorePlan.make(p, saved: [], sshHosts: []), .s3(info, "/b/x"))
    }

    func testAWSArgumentsCarryProfileRegionAndEndpoint() {
        let s3 = S3Provider(S3ConnectionInfo(profile: "work", region: "eu-west-1", endpoint: "http://h:1"), environment: [:])
        XCTAssertEqual(s3.baseArguments, ["--profile", "work", "--region", "eu-west-1", "--endpoint-url", "http://h:1"])
        XCTAssertEqual(S3Provider(S3ConnectionInfo(), environment: [:]).baseArguments, [])
    }

    func testProfilesComeFromConfigAndCredentialsSectionNames() throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("dcmd-s3p-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try "[default]\nregion = x\n[profile work]\n[sso-session s]\n[ profile  spaced ]\n[profile bad name]\n"
            .write(to: dir.appendingPathComponent("config"), atomically: true, encoding: .utf8)
        try "[default]\n[ci]\n[work]\n"
            .write(to: dir.appendingPathComponent("credentials"), atomically: true, encoding: .utf8)
        let env = ["AWS_CONFIG_FILE": dir.appendingPathComponent("config").path,
                   "AWS_SHARED_CREDENTIALS_FILE": dir.appendingPathComponent("credentials").path]
        XCTAssertEqual(S3Provider.profiles(environment: env), ["ci", "default", "spaced", "work"])
        XCTAssertEqual(S3Provider.profiles(environment: ["HOME": dir.appendingPathComponent("none").path]), [])
    }

    func testPathMapping() throws {
        XCTAssertEqual(try S3Provider.location("/b/dir/f.txt").bucket, "b")
        XCTAssertEqual(try S3Provider.location("/b/dir/f.txt").key, "dir/f.txt")
        XCTAssertEqual(try S3Provider.location("/b").key, "")
        XCTAssertEqual(try S3Provider.location("/b/").key, "")
        XCTAssertThrowsError(try S3Provider.location("/"))
    }
}

final class S3ProviderTests: XCTestCase {
    var fake: FakeS3!
    var s3: S3Provider!
    let local = LocalProvider()
    var tmp: URL!

    override func setUp() async throws {
        fake = try FakeS3()
        try fake.makeBucket("bk")
        try fake.makeBucket("other")
        s3 = fake.provider()
        tmp = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("dcmd-s3l-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        fake?.stop()
        if let tmp { try? FileManager.default.removeItem(at: tmp) }
    }

    private func prog(_ total: Int64) -> TransferProgress {
        let p = TransferProgress(); p.setTotal(total); return p
    }

    private func names(_ path: String) async throws -> [String] {
        try await s3.list(path).map { $0.name + ($0.isDirectory ? "/" : "") }.sorted()
    }

    func testRootListsBuckets() async throws {
        let v1 = try await s3.homeDirectory()
        XCTAssertEqual(v1, "/")
        let v2 = try await names("/")
        XCTAssertEqual(v2, ["bk/", "other/"])
        XCTAssertTrue(s3.isRemote)
        XCTAssertFalse(s3.isReadOnly)
    }

    func testRootFallsBackToTheConfiguredBucketWhenListingBucketsIsDenied() async throws {
        fake.stop()
        fake = try FakeS3(denyListBuckets: true)
        try fake.makeBucket("bk")
        let fixed = fake.provider(bucket: "bk")
        let v3 = try await fixed.homeDirectory()
        XCTAssertEqual(v3, "/bk")
        let v4 = try await fixed.list("/").map(\.name)
        XCTAssertEqual(v4, ["bk"])
        do {
            _ = try await fake.provider().list("/")
            XCTFail("expected AccessDenied")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("AccessDenied"), error.localizedDescription)
        }
    }

    func testListShowsFilesFoldersAndMarkers() async throws {
        try fake.put("bk", "a.txt", "hello")
        try fake.put("bk", "dir/inner.txt", "x")
        try fake.put("bk", "empty/")
        try fake.put("bk", "empty/sub/")
        try fake.put("bk", "with space+plus.txt", "y")
        let v5 = try await names("/bk")
        XCTAssertEqual(v5, ["a.txt", "dir/", "empty/", "with space+plus.txt"])
        let v6 = try await names("/bk/empty")
        XCTAssertEqual(v6, ["sub/"])
        let v7 = try await names("/bk/empty/sub")
        XCTAssertEqual(v7, [])
        let a = try await s3.list("/bk").first { $0.name == "a.txt" }!
        XCTAssertEqual(a.size, 5)
        XCTAssertEqual(a.path, "/bk/a.txt")
        XCTAssertLessThan(abs(a.modified.timeIntervalSinceNow), 120)
        let dir = try await s3.list("/bk").first { $0.name == "dir" }!
        XCTAssertEqual(dir.path, "/bk/dir")
        XCTAssertTrue(dir.isDirectory)
    }

    func testListOfAMissingFolderOrBucketThrows() async throws {
        do { _ = try await s3.list("/nobucket"); XCTFail("expected an error") } catch {}
        do { _ = try await s3.list("/bk/nothing"); XCTFail("expected an error") } catch {}
    }

    func testExistsAndExisting() async throws {
        try fake.put("bk", "a.txt", "1")
        try fake.put("bk", "d/x", "2")
        try fake.put("bk", "m/")
        for path in ["/bk", "/bk/a.txt", "/bk/d", "/bk/m"] {
            let found = try await s3.exists(path)
            XCTAssertTrue(found, path)
        }
        for path in ["/bk/a", "/bk/a.txt/x", "/bk/zz", "/nobucket"] {
            let found = try await s3.exists(path)
            XCTAssertFalse(found, path)
        }
        let v8 = try await s3.existing(["a.txt", "d", "m", "zz"], in: "/bk")
        XCTAssertEqual(v8, ["a.txt", "d", "m"])
    }

    func testMakeDirectory() async throws {
        try await s3.makeDirectory("/bk/new")
        XCTAssertEqual(fake.keys("bk"), ["new/"])
        let v9 = try await names("/bk")
        XCTAssertEqual(v9, ["new/"])
        do { try await s3.makeDirectory("/bk/new"); XCTFail("expected exists") } catch {}
        try fake.put("bk", "file", "x")
        do { try await s3.makeDirectory("/bk/file"); XCTFail("expected exists") } catch {}
        do { try await s3.makeDirectory("/newbucket"); XCTFail("buckets cannot be created") } catch {}
    }

    func testWriteReadAndStamp() async throws {
        try await s3.writeFile("/bk/n.txt", data: Data("0123456789".utf8))
        XCTAssertEqual(fake.get("bk", "n.txt"), "0123456789")
        let full = try await s3.readPrefix("/bk/n.txt", maxBytes: 100)
        XCTAssertEqual(String(decoding: full.data, as: UTF8.self), "0123456789")
        XCTAssertFalse(full.truncated)
        let cut = try await s3.readPrefix("/bk/n.txt", maxBytes: 4)
        XCTAssertEqual(String(decoding: cut.data, as: UTF8.self), "0123")
        XCTAssertTrue(cut.truncated)
        try fake.put("bk", "empty.txt")
        let empty = try await s3.readPrefix("/bk/empty.txt", maxBytes: 4)
        XCTAssertEqual(empty.data, Data())
        XCTAssertFalse(empty.truncated)
        let stamp = try await s3.fileStamp("/bk/n.txt")
        XCTAssertEqual(stamp.size, 10)
        XCTAssertLessThan(abs(Double(stamp.mtime) - Date().timeIntervalSince1970), 120)
        do { _ = try await s3.fileStamp("/bk/missing"); XCTFail("expected an error") } catch {}
    }

    func testRenameFileAndFolderKeepsMarkers() async throws {
        try fake.put("bk", "a.txt", "A")
        try await s3.rename("/bk/a.txt", to: "/bk/b.txt")
        XCTAssertEqual(fake.keys("bk"), ["b.txt"])

        try fake.put("bk", "d/")
        try fake.put("bk", "d/x.txt", "X")
        try fake.put("bk", "d/e/")
        try await s3.rename("/bk/d", to: "/bk/z")
        XCTAssertEqual(fake.keys("bk"), ["b.txt", "z/", "z/e/", "z/x.txt"])
        XCTAssertEqual(fake.get("bk", "z/x.txt"), "X")

        try fake.put("bk", "c.txt", "C")
        do { try await s3.rename("/bk/c.txt", to: "/bk/b.txt"); XCTFail("expected exists") } catch {}
        XCTAssertEqual(fake.get("bk", "b.txt"), "A")
    }

    func testCopyWithinAcrossBuckets() async throws {
        try fake.put("bk", "d/x.txt", "X")
        try fake.put("bk", "d/e/")
        try await s3.copyWithin("/bk/d", to: "/other/d2")
        XCTAssertEqual(fake.keys("other"), ["d2/e/", "d2/x.txt"])
        XCTAssertEqual(fake.keys("bk"), ["d/e/", "d/x.txt"])
        try await s3.copyWithin("/bk/d/x.txt", to: "/other/y.txt")
        XCTAssertEqual(fake.get("other", "y.txt"), "X")
    }

    func testDelete() async throws {
        try fake.put("bk", "a.txt", "A")
        try fake.put("bk", "d/")
        try fake.put("bk", "d/x", "X")
        try fake.put("bk", "d/e/")
        try fake.put("bk", "dd.txt", "keep")
        try await s3.delete(["/bk/a.txt", "/bk/d"], toTrash: true)
        XCTAssertEqual(fake.keys("bk"), ["dd.txt"])
        do { try await s3.delete(["/bk"], toTrash: false); XCTFail("buckets are not deleted") } catch {}
    }

    func testUploadAndDownloadKeepEmptyFoldersAndQuarantine() async throws {
        let src = tmp.appendingPathComponent("up")
        try FileManager.default.createDirectory(at: src.appendingPathComponent("sub/empty"), withIntermediateDirectories: true)
        try Data("a".utf8).write(to: src.appendingPathComponent("a.txt"))
        try Data("b".utf8).write(to: src.appendingPathComponent("sub/b.txt"))
        let item = FileItem(name: "up", path: src.path, isDirectory: true)
                try await Transfer.run(item: item, size: 2, from: local, to: s3, destination: "/bk/up", move: false, progress: prog(2))
        XCTAssertEqual(fake.keys("bk"), ["up/", "up/a.txt", "up/sub/b.txt", "up/sub/empty/"])

        let back = tmp.appendingPathComponent("back")
        let remote = try await s3.list("/bk").first { $0.name == "up" }!
        let size = try await Transfer.size(of: remote, in: s3)
        XCTAssertEqual(size, 2)
        try await Transfer.run(item: remote, size: size, from: s3, to: local, destination: back.path, move: true,
                               progress: prog(size))
        XCTAssertEqual(try String(contentsOf: back.appendingPathComponent("sub/b.txt")), "b")
        var isDir: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: back.appendingPathComponent("sub/empty").path, isDirectory: &isDir))
        XCTAssertTrue(isDir.boolValue)
        XCTAssertNotNil(Quarantine.value(back.appendingPathComponent("a.txt")))
        XCTAssertEqual(fake.keys("bk"), [], "a move deletes the source")
    }

    func testSingleFileTransfersAndSummary() async throws {
        let f = tmp.appendingPathComponent("f.bin")
        try Data(repeating: 7, count: 3000).write(to: f)
        try await Transfer.run(item: FileItem(name: "f.bin", path: f.path, isDirectory: false, size: 3000), size: 3000,
                               from: local, to: s3, destination: "/bk/g.bin", move: false,
                               progress: prog(3000))
        XCTAssertEqual(FileManager.default.contents(atPath: fake.object("bk", "g.bin").path)?.count, 3000)
        try fake.put("bk", "d/x", "12")
        try fake.put("bk", "d/e/")
        let items = try await s3.list("/bk")
        let summary = try await Transfer.summary(of: items, in: s3)
        XCTAssertEqual(summary.files, 2)
        XCTAssertEqual(summary.folders, 2)
        XCTAssertEqual(summary.bytes, 3002)
        let sizes = try await Transfer.sizes(of: items.sorted { $0.name < $1.name }, in: s3)
        XCTAssertEqual(sizes, [2, 3000])
    }

    func testCopyBetweenTwoS3PanesOfTheSameAccountStaysServerSide() async throws {
        try fake.put("bk", "f.txt", "F")
        let other = fake.provider(bucket: "other")
        XCTAssertNotEqual(s3.endpointID, other.endpointID)
        let before = TempFiles.shared.stagesMade
        let item = try await s3.list("/bk").first { $0.name == "f.txt" }!
        try await Transfer.run(item: item, size: 1, from: s3, to: other, destination: "/other/f.txt", move: true,
                               progress: prog(1))
        XCTAssertEqual(fake.get("other", "f.txt"), "F")
        XCTAssertEqual(fake.keys("bk"), [])
        XCTAssertEqual(TempFiles.shared.stagesMade, before)
    }

    func testProfileIsPassedToTheCLI() async throws {
        let p = fake.provider(profile: "other")
        let v10 = try await p.list("/").map(\.name)
        XCTAssertEqual(v10, ["bk", "other"])
        let missing = fake.provider(profile: "missing")
        do { _ = try await missing.list("/"); XCTFail("expected an unknown profile error") } catch {}
    }
}
