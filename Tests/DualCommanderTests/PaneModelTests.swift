import XCTest
@testable import DualCommander

@MainActor
final class PaneModelTests: XCTestCase {
    /// PERF-1: a slow listing that finishes after a newer one must not replace it.
    func testSlowEarlierListingNeverOverwritesANewerOne() async throws {
        let pane = PaneModel(side: .left)
        let fake = FakeProvider()
        await pane.setProvider(fake, home: "/", initialPath: nil)
        fake.hold("/slow")
        let slow = Task { await pane.navigate(to: "/slow") }
        await fake.waitForListing("/slow")
        await pane.navigate(to: "/fast")
        XCTAssertEqual(pane.path, "/fast")
        fake.release("/slow")
        await slow.value
        XCTAssertEqual(pane.path, "/fast")
        XCTAssertEqual(pane.items.filter { !$0.isParent }.map(\.name), ["fake_fast"])
        XCTAssertFalse(pane.isLoading)
    }

    /// PERF-1: switching provider drops a listing still running on the old one.
    func testProviderSwitchDropsOldResults() async throws {
        let pane = PaneModel(side: .left)
        let old = FakeProvider(endpointID: "old")
        await pane.setProvider(old, home: "/", initialPath: nil)
        old.hold("/a")
        let pending = Task { await pane.navigate(to: "/a") }
        await old.waitForListing("/a")
        await pane.setProvider(FakeProvider(endpointID: "new"), home: "/", initialPath: "/b")
        old.release("/a")
        await pending.value
        XCTAssertEqual(pane.path, "/b")
        XCTAssertEqual(pane.items.filter { !$0.isParent }.map(\.name), ["new_b"])
    }

    /// The loading flag stays on while a newer navigation is still running, even when an
    /// older one finishes first.
    func testLoadingStaysOnForTheNewestNavigation() async throws {
        let pane = PaneModel(side: .left)
        let fake = FakeProvider()
        await pane.setProvider(fake, home: "/", initialPath: nil)
        fake.hold("/old"); fake.hold("/new")
        let old = Task { await pane.navigate(to: "/old") }
        await fake.waitForListing("/old")
        let new = Task { await pane.navigate(to: "/new") }
        await fake.waitForListing("/new")
        fake.release("/old")
        await old.value
        XCTAssertTrue(pane.isLoading)
        fake.release("/new")
        await new.value
        XCTAssertFalse(pane.isLoading)
        XCTAssertEqual(pane.path, "/new")
    }
}

/// PERF-2: providers without a batched check fall back to one `exists` per name.
final class ExistingDefaultTests: XCTestCase {
    func testDefaultExistingUsesExists() async throws {
        let p = LocalProvider()
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("dcmd-ex-\(UUID().uuidString.prefix(6))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data().write(to: dir.appendingPathComponent("here"))
        let found = try await p.existing(["here", "gone"], in: dir.path)
        XCTAssertEqual(found, ["here"])
    }
}
