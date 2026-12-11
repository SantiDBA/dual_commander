import XCTest
@testable import DualCommander

/// FEAT-9c: SMB shares are mounted through an injectable mounter. These tests use a fake that
/// only writes into the private mount point, so no real share and no real mount is involved.
final class FakeSMBMounter: SMBMounting, @unchecked Sendable {
    struct Call: Equatable { let url: String; let mountPoint: String; let user: String?; let password: String? }
    private let lock = NSLock()
    private var _mounts: [Call] = []
    private var _unmounts: [String] = []
    var failWith: String?

    var mounts: [Call] { lock.withLock { _mounts } }
    var unmounts: [String] { lock.withLock { _unmounts } }

    func mount(_ url: URL, at mountPoint: String, user: String?, password: String?) async throws -> String {
        lock.withLock { _mounts.append(Call(url: url.absoluteString, mountPoint: mountPoint, user: user, password: password)) }
        if let failWith { throw SMBError(failWith) }
        try Data("from the share".utf8).write(to: URL(fileURLWithPath: mountPoint).appendingPathComponent("remote.txt"))
        return mountPoint
    }

    func unmount(_ path: String) throws {
        lock.withLock { _unmounts.append(path) }
        // Stands in for the share going away: the mount point is empty again.
        try? FileManager.default.removeItem(atPath: (path as NSString).appendingPathComponent("remote.txt"))
    }
}

final class SMBConnectionInfoTests: XCTestCase {
    func testValidateRefusesUnsafeValues() {
        XCTAssertNoThrow(try SMBConnectionInfo(host: "nas.local", share: "Media Files", user: "me").validate())
        XCTAssertNoThrow(try SMBConnectionInfo(host: "10.0.0.5", share: "x", user: "me", domain: "CORP", port: 4450).validate())
        XCTAssertThrowsError(try SMBConnectionInfo(host: "", share: "x").validate())
        XCTAssertThrowsError(try SMBConnectionInfo(host: "-oexec", share: "x").validate())
        XCTAssertThrowsError(try SMBConnectionInfo(host: "a b", share: "x").validate())
        XCTAssertThrowsError(try SMBConnectionInfo(host: "a/b", share: "x").validate())
        XCTAssertThrowsError(try SMBConnectionInfo(host: "h", share: "").validate())
        XCTAssertThrowsError(try SMBConnectionInfo(host: "h", share: "a/b").validate())
        XCTAssertThrowsError(try SMBConnectionInfo(host: "h", share: "..").validate())
        XCTAssertThrowsError(try SMBConnectionInfo(host: "h", share: "x", user: "a@b").validate())
        XCTAssertThrowsError(try SMBConnectionInfo(host: "h", share: "x", domain: "a;b").validate())
        XCTAssertThrowsError(try SMBConnectionInfo(host: "h", share: "x", port: 0).validate())
    }

    func testURLIsEncodedAndNeverCarriesAPassword() throws {
        XCTAssertEqual(try SMBConnectionInfo(host: "nas.local", share: "Media Files", user: "me").url().absoluteString,
                       "smb://me@nas.local/Media%20Files")
        XCTAssertEqual(try SMBConnectionInfo(host: "h", share: "s", user: "a b", domain: "CORP", port: 4450).url().absoluteString,
                       "smb://CORP;a%20b@h:4450/s")
        XCTAssertEqual(try SMBConnectionInfo(host: "h", share: "s#1").url().absoluteString, "smb://h/s%231")
        XCTAssertEqual(SMBConnectionInfo(host: "h", share: "s", user: "u").display, "smb://u@h/s")
    }

    func testExistingMountIsFoundInTheMountTable() {
        let info = SMBConnectionInfo(host: "NAS.local", share: "Media Files", user: "me")
        let table = [SMBMountEntry(from: "//other@nas.local/Media%20Files", on: "/Volumes/A"),
                     SMBMountEntry(from: "//me@nas.local/Other", on: "/Volumes/B"),
                     SMBMountEntry(from: "//me@nas.local/media%20files", on: "/Volumes/Media Files")]
        XCTAssertEqual(SMBMounts.existing(for: info, in: table), "/Volumes/Media Files")
        let guest = SMBConnectionInfo(host: "nas.local", share: "Pub")
        XCTAssertEqual(SMBMounts.existing(for: guest, in: [SMBMountEntry(from: "//GUEST:@nas.local/Pub", on: "/Volumes/Pub")]),
                       "/Volumes/Pub")
        XCTAssertNil(SMBMounts.existing(for: info, in: []))
        XCTAssertNil(SMBMounts.existing(for: SMBConnectionInfo(host: "nas.local", share: "Media Files", user: "me", domain: "CORP"),
                                        in: [SMBMountEntry(from: "//OTHER;me@nas.local/Media%20Files", on: "/x")]))
    }

    func testRealNetFSFailsCleanlyWhenNothingListens() async throws {
        // 127.0.0.1:1 has no SMB server: NetFS must fail without UI (a password is given) and the
        // private mount point must come back empty. No real share is contacted.
        let (base, point) = try SMBMounts.makeMountPoint(share: "none")
        defer { SMBMounts.removeMountPoint(base: base, point: point) }
        let url = try SMBConnectionInfo(host: "127.0.0.1", share: "none", user: "nobody", port: 1).url()
        do {
            _ = try await NetFSMounter().mount(url, at: point, user: "nobody", password: "x")
            XCTFail("expected an error")
        } catch {
            XCTAssertFalse(error.localizedDescription.isEmpty)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: point), [])
    }

    func testMountTableReadsWithoutFailing() {
        // getfsstat is a plain read of the kernel's mount list; whatever is mounted, it must not crash.
        _ = SMBMounts.current()
    }
}

@MainActor
final class SMBConnectTests: XCTestCase {
    var root: URL!
    var storeDir: URL!
    var fake: FakeSMBMounter!

    override func setUp() async throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("dcmd-smbt-\(UUID().uuidString.prefix(8))")
        storeDir = root.appendingPathComponent("store")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("home"), withIntermediateDirectories: true)
        fake = FakeSMBMounter()
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func model(table: [SMBMountEntry] = []) async -> AppModel {
        let m = AppModel(store: ConnectionStore(directory: storeDir), launch: LaunchOptions())
        m.smbMounter = fake
        m.smbMountTable = { table }
        let home = root.appendingPathComponent("home").path
        await m.left.setProvider(LocalProvider(), home: home, initialPath: nil)
        await m.right.setProvider(LocalProvider(), home: home, initialPath: nil)
        return m
    }

    private let info = SMBConnectionInfo(host: "nas.local", share: "Media Files", user: "me")

    func testConnectMountsIntoAPrivateFolderAndOpensItLocally() async throws {
        let m = await model()
        try await m.connectSMB(side: .right, info: info, password: "pw")
        XCTAssertEqual(fake.mounts.count, 1)
        let call = fake.mounts[0]
        XCTAssertEqual(call.url, "smb://me@nas.local/Media%20Files")
        XCTAssertEqual(call.user, "me")
        XCTAssertEqual(call.password, "pw")
        XCTAssertTrue(call.mountPoint.hasPrefix(NSTemporaryDirectory()), call.mountPoint)
        XCTAssertEqual((call.mountPoint as NSString).lastPathComponent, "Media Files")
        let base = (call.mountPoint as NSString).deletingLastPathComponent
        let mode = try FileManager.default.attributesOfItem(atPath: base)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o700)

        XCTAssertEqual(m.right.path, call.mountPoint)
        XCTAssertFalse(m.right.provider.isRemote)
        XCTAssertEqual(m.right.items.filter { !$0.isParent }.map(\.name), ["remote.txt"])
        XCTAssertEqual(m.active, .right)
        XCTAssertEqual(m.smbMounts.map(\.path), [call.mountPoint])
        XCTAssertEqual(m.smbMounts.first?.owned, true)
        XCTAssertEqual(m.smbMount(containing: call.mountPoint + "/sub")?.path, call.mountPoint)
        XCTAssertNil(m.smbMount(containing: call.mountPoint + " 2"))
    }

    func testDisconnectMovesPanesHomeUnmountsAndRemovesTheMountPoint() async throws {
        let m = await model()
        try await m.connectSMB(side: .left, info: info, password: nil)
        let point = m.left.path
        await m.right.navigate(to: point)
        try await m.disconnectSMB(side: .left)
        XCTAssertEqual(fake.unmounts, [point])
        let home = root.appendingPathComponent("home").path
        XCTAssertEqual(m.left.path, home)
        XCTAssertEqual(m.right.path, home)
        XCTAssertFalse(FileManager.default.fileExists(atPath: (point as NSString).deletingLastPathComponent))
        XCTAssertTrue(m.smbMounts.isEmpty)
    }

    func testAShareAlreadyMountedIsReusedAndNeverUnmounted() async throws {
        let existing = root.appendingPathComponent("Volumes/Media Files")
        try FileManager.default.createDirectory(at: existing, withIntermediateDirectories: true)
        let m = await model(table: [SMBMountEntry(from: "//me@nas.local/Media%20Files", on: existing.path)])
        try await m.connectSMB(side: .left, info: info, password: "pw")
        XCTAssertEqual(fake.mounts, [])
        XCTAssertEqual(m.left.path, existing.path)
        XCTAssertEqual(m.smbMounts.first?.owned, false)
        try await m.disconnectSMB(side: .left)
        XCTAssertEqual(fake.unmounts, [])
        XCTAssertTrue(FileManager.default.fileExists(atPath: existing.path))
        XCTAssertEqual(m.left.path, root.appendingPathComponent("home").path)
        m.unmountOwnedSMB()
        XCTAssertEqual(fake.unmounts, [])
    }

    func testFailedMountRemovesThePrivateFolderAndKeepsThePane() async throws {
        let m = await model()
        fake.failWith = "Authentication failed"
        let before = m.left.path
        do {
            try await m.connectSMB(side: .left, info: info, password: "bad")
            XCTFail("expected an error")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Authentication failed"), error.localizedDescription)
        }
        let base = (fake.mounts[0].mountPoint as NSString).deletingLastPathComponent
        XCTAssertFalse(FileManager.default.fileExists(atPath: base))
        XCTAssertEqual(m.left.path, before)
        XCTAssertTrue(m.smbMounts.isEmpty)
    }

    func testInvalidInfoNeverReachesTheMounter() async throws {
        let m = await model()
        do {
            try await m.connectSMB(side: .left, info: SMBConnectionInfo(host: "-x", share: "s"), password: nil)
            XCTFail("expected an error")
        } catch {}
        XCTAssertEqual(fake.mounts, [])
    }

    func testQuitUnmountsOnlyOwnedMounts() async throws {
        let m = await model()
        try await m.connectSMB(side: .left, info: info, password: nil)
        let point = m.left.path
        m.unmountOwnedSMB()
        XCTAssertEqual(fake.unmounts, [point])
        XCTAssertFalse(FileManager.default.fileExists(atPath: (point as NSString).deletingLastPathComponent))
    }

    func testDisconnectOutsideAnyShareSaysSo() async throws {
        let m = await model()
        do {
            try await m.disconnectSMB(side: .left)
            XCTFail("expected an error")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("not inside"), error.localizedDescription)
        }
    }
}
