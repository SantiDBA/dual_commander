import XCTest
@testable import DualCommander

/// FEAT-6: browsing zip and tar archives as read-only panes.
@MainActor
final class ArchiveTests: XCTestCase {
    private var root: URL!
    private let fm = FileManager.default

    override func setUp() async throws {
        root = URL(fileURLWithPath: "/tmp/dcmd-arch-\(UUID().uuidString.prefix(8))")
        let src = root.appendingPathComponent("src")
        try fm.createDirectory(at: src.appendingPathComponent("dir/sub"), withIntermediateDirectories: true)
        try fm.createDirectory(at: src.appendingPathComponent("g"), withIntermediateDirectories: true)
        try fm.createDirectory(at: root.appendingPathComponent("dest"), withIntermediateDirectories: true)
        try "hello".write(toFile: p("src/a b.txt"), atomically: true, encoding: .utf8)
        try "12345".write(toFile: p("src/dir/one"), atomically: true, encoding: .utf8)
        try "123".write(toFile: p("src/dir/sub/two"), atomically: true, encoding: .utf8)
        try "star".write(toFile: p("src/g/a*b"), atomically: true, encoding: .utf8)
        try "br".write(toFile: p("src/g/[x]"), atomically: true, encoding: .utf8)
        try fm.createSymbolicLink(atPath: p("src/dir/link"), withDestinationPath: "one")
        // -D: no directory entries, so the folders must be synthesized from the file paths.
        try sh("/usr/bin/zip", ["-qryD", p("t.zip"), "a b.txt", "dir", "g"], in: p("src"))
        try sh("/usr/bin/tar", ["-czf", p("t.tgz"), "-C", p("src"), "."])
    }

    override func tearDown() async throws { try? fm.removeItem(at: root) }

    private func p(_ rel: String) -> String { PathUtil.normalize(root.appendingPathComponent(rel).path) }

    private func sh(_ exe: String, _ args: [String], in dir: String? = nil) throws {
        let r = Process()
        r.executableURL = URL(fileURLWithPath: exe)
        r.arguments = args
        if let dir { r.currentDirectoryURL = URL(fileURLWithPath: dir) }
        try r.run(); r.waitUntilExit()
        XCTAssertEqual(r.terminationStatus, 0, "\(exe) \(args)")
    }

    private func ssh() async throws -> SSHProvider {
        guard let port = ProcessInfo.processInfo.environment["DCMD_TEST_SSH_PORT"].flatMap(Int.init) else {
            throw XCTSkip("DCMD_TEST_SSH_PORT not set (run scripts/test_sshd.sh start)")
        }
        let s = TestSSH.provider(port: port)
        try await s.connect()
        return s
    }

    private func waitIdle(_ m: AppModel) async {
        for _ in 0..<2000 where m.isBusy || m.jobs.count > 0 { try? await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertFalse(m.isBusy)
    }

    private func names(_ items: [FileItem]) -> Set<String> { Set(items.filter { !$0.isParent }.map(\.name)) }

    private func text(_ rel: String) -> String? { try? String(contentsOfFile: p(rel), encoding: .utf8) }

    /// A local pane on `root` that entered `archive` with Return.
    private func modelInside(_ archive: String, remote: Bool = false) async throws -> AppModel {
        let m = AppModel()
        if remote {
            await m.left.setProvider(try await ssh(), home: root.path, initialPath: root.path)
        } else {
            await m.left.setProvider(LocalProvider(), home: root.path, initialPath: root.path)
        }
        await m.right.setProvider(LocalProvider(), home: p("dest"), initialPath: p("dest"))
        m.active = .left
        m.open(in: m.left, ids: [p(archive)])
        await waitIdle(m)
        XCTAssertTrue(m.left.provider is ArchiveProvider, m.errorMessage ?? "not inside \(archive)")
        return m
    }

    // MARK: Provider

    func testDetectsArchiveNames() {
        for n in ["a.zip", "b.JAR", "c.tar", "d.tgz", "e.tar.gz", "f.tbz2", "g.tar.bz2", "h.txz", "i.tar.xz"] {
            XCTAssertTrue(ArchiveProvider.isArchive(n), n)
        }
        for n in ["a.gz", "zip", "notes.txt", "x.zipx"] { XCTAssertFalse(ArchiveProvider.isArchive(n), n) }
    }

    func testListsZipAndTgzWithSynthesizedFolders() async throws {
        for file in ["t.zip", "t.tgz"] {
            let a = try await ArchiveProvider.open(p(file))
            XCTAssertTrue(a.isReadOnly)
            XCTAssertTrue(a.isRemote, "inner paths are never local files")
            XCTAssertEqual(a.title, file)
            let top = try await a.list("/")
            XCTAssertEqual(names(top), ["a b.txt", "dir", "g"], file)
            let dir = try await a.list("/dir")
            XCTAssertEqual(names(dir), ["one", "sub", "link"], file)
            XCTAssertEqual(dir.first { $0.name == "one" }?.size, 5)
            XCTAssertEqual(dir.first { $0.name == "one" }?.path, "/dir/one")
            XCTAssertEqual(dir.first { $0.name == "sub" }?.isDirectory, true)
            XCTAssertEqual(dir.first { $0.name == "link" }?.isSymlink, true)
            let exists = try await a.exists("/dir/sub/two")
            XCTAssertTrue(exists)
            let stamp = try await a.fileStamp("/dir/sub/two")
            XCTAssertEqual(stamp.size, 3)
            let dirItem = try XCTUnwrap(top.first { $0.name == "dir" })
            let summary = try await Transfer.summary(of: [dirItem], in: a)
            XCTAssertEqual(summary, TreeSummary(files: 3, folders: 2, bytes: 8), file)
            let size = try await Transfer.size(of: dirItem, in: a)
            XCTAssertEqual(size, 8)
            do { _ = try await a.list("/nope"); XCTFail("missing folder") } catch {}
            await a.close()
        }
    }

    func testReadsEntriesWithGlobCharactersAndTruncates() async throws {
        let a = try await ArchiveProvider.open(p("t.tgz"))
        let star = try await a.readPrefix("/g/a*b", maxBytes: 100)
        XCTAssertEqual(String(decoding: star.data, as: UTF8.self), "star")
        XCTAssertFalse(star.truncated)
        let br = try await a.readPrefix("/g/[x]", maxBytes: 100)
        XCTAssertEqual(String(decoding: br.data, as: UTF8.self), "br")
        let cut = try await a.readPrefix("/a b.txt", maxBytes: 2)
        XCTAssertEqual(String(decoding: cut.data, as: UTF8.self), "he")
        XCTAssertTrue(cut.truncated)
    }

    func testArchivesAreReadOnly() async throws {
        let a = try await ArchiveProvider.open(p("t.zip"))
        do { try await a.makeDirectory("/new"); XCTFail("mkdir") } catch {}
        do { try await a.rename("/dir", to: "/d2"); XCTFail("rename") } catch {}
        do { try await a.delete(["/dir"], toTrash: false); XCTFail("delete") } catch {}
        do { try await a.writeFile("/a b.txt", data: Data()); XCTFail("write") } catch {}
        XCTAssertFalse(LocalProvider().isReadOnly)
    }

    func testHostileMembersNeverEscapeTheStage() async throws {
        let script = """
            import io, sys, tarfile
            with tarfile.open(sys.argv[1], "w") as t:
                for name in ["../escape.txt", "/abs.txt", "ok/../../x", "ok/fine.txt"]:
                    data = name.encode()
                    info = tarfile.TarInfo(name); info.size = len(data)
                    t.addfile(info, io.BytesIO(data))
            """
        try sh("/usr/bin/python3", ["-I", "-c", script, p("evil.tar")])
        let a = try await ArchiveProvider.open(p("evil.tar"))
        let all = try await a.list("/")
        XCTAssertFalse(all.contains { $0.name.contains("..") })
        let ok = try await a.list("/ok")
        XCTAssertEqual(names(ok), ["fine.txt"], "entries with .. are dropped")
        XCTAssertGreaterThan(a.skipped, 0)

        let stage = p("stage")
        try fm.createDirectory(atPath: stage, withIntermediateDirectories: true)
        for item in all where !item.isParent { _ = try? await a.extract(item.path, into: stage) }
        XCTAssertFalse(fm.fileExists(atPath: p("escape.txt")))
        XCTAssertFalse(fm.fileExists(atPath: p("x")))
        XCTAssertFalse(fm.fileExists(atPath: "/abs.txt"), "a leading / is stripped")
        XCTAssertEqual(text("stage/ok/fine.txt"), "ok/fine.txt")
    }

    // MARK: Panes

    func testEnterAndLeaveAnArchive() async throws {
        let m = try await modelInside("t.zip")
        let pane = m.left
        XCTAssertEqual(pane.path, "/")
        XCTAssertEqual(pane.items.first?.isParent, true, "the archive root offers ..")
        XCTAssertEqual(pane.tabTitle, "t.zip")
        XCTAssertEqual(pane.session.endpoint, LocalProvider().endpointID, "sessions keep the real folder")
        XCTAssertEqual(pane.session.path, root.path)
        await pane.navigate(to: "/dir")
        await pane.goUp()
        XCTAssertEqual(pane.path, "/")
        await pane.goUp()
        XCTAssertTrue(pane.provider is LocalProvider)
        XCTAssertEqual(pane.path, root.path)
        XCTAssertEqual(pane.selection, [p("t.zip")], "the archive stays under the cursor")
    }

    func testEditingInsideAnArchiveIsRefused() async throws {
        let m = try await modelInside("t.zip")
        m.left.selection = ["/a b.txt"]
        XCTAssertNil(m.requestEdit())
        XCTAssertTrue(m.errorMessage?.contains("read-only") == true, m.errorMessage ?? "no error")
        XCTAssertTrue(m.editors.isEmpty)
    }

    /// SEC-2: a script inside an archive asks before it is extracted and opened.
    func testOpeningAScriptInsideAnArchiveAsksFirst() async throws {
        try "# empty".write(toFile: p("src/x.py"), atomically: true, encoding: .utf8)
        try sh("/usr/bin/zip", ["-q", p("risk.zip"), "x.py"], in: p("src"))
        let m = try await modelInside("risk.zip")
        m.open(in: m.left, ids: ["/x.py"])
        XCTAssertEqual(m.riskyOpen?.item.name, "x.py", "no confirmation before opening a script")
        XCTAssertFalse(m.isBusy, "nothing is extracted until the user answers")
        XCTAssertTrue(m.riskyOpenMessage.contains("that archive"), m.riskyOpenMessage)
        XCTAssertFalse(m.riskyOpenMessage.contains("server"), m.riskyOpenMessage)
    }

    /// F7, F2 and F8 say "read-only" up front instead of failing after the dialog.
    func testChangingDialogsAreRefusedInsideAnArchive() async throws {
        let m = try await modelInside("t.zip")
        m.left.selection = ["/a b.txt"]
        for (name, request, shown) in [
            ("F7", { m.requestMkdir() }, { m.showMkdir }),
            ("F2", { m.requestRename() }, { m.showRename }),
            ("F8", { m.requestDelete() }, { m.showDeleteConfirm }),
        ] as [(String, () -> Void, () -> Bool)] {
            m.errorMessage = nil
            request()
            XCTAssertFalse(shown(), "\(name) opened its dialog")
            XCTAssertTrue(m.errorMessage?.contains("read-only") == true, "\(name): \(m.errorMessage ?? "no error")")
        }
    }

    func testNestedArchive() async throws {
        try sh("/usr/bin/tar", ["-cf", p("outer.tar"), "-C", root.path, "t.zip"])
        let m = try await modelInside("outer.tar")
        m.open(in: m.left, ids: ["/t.zip"])
        await waitIdle(m)
        XCTAssertEqual(m.left.provider.title, "t.zip")
        XCTAssertEqual(names(m.left.items), ["a b.txt", "dir", "g"])
        await m.left.goUp()
        XCTAssertEqual(m.left.provider.title, "outer.tar")
        XCTAssertEqual(m.left.selection, ["/t.zip"])
        await m.left.goUp()
        XCTAssertTrue(m.left.provider is LocalProvider)
    }

    func testNewTabInsideAnArchiveOpensTheRealFolder() async throws {
        let m = try await modelInside("t.tgz")
        await m.newTab(side: .left)
        XCTAssertTrue(m.left.provider is LocalProvider)
        XCTAssertEqual(m.left.path, root.path)
    }

    func testCopyFileAndFolderToALocalPane() async throws {
        let m = try await modelInside("t.tgz")
        m.left.selection = ["/a b.txt", "/dir"]
        m.copySelection()
        await waitIdle(m)
        XCTAssertNil(m.errorMessage)
        XCTAssertEqual(text("dest/a b.txt"), "hello")
        XCTAssertEqual(text("dest/dir/sub/two"), "123")
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: p("dest/dir/link")), "one")
        XCTAssertNil(Quarantine.value(URL(fileURLWithPath: p("dest/a b.txt"))), "a local archive is not quarantined")
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: p("dest")).sorted(), ["a b.txt", "dir"])
    }

    func testFilesFromAQuarantinedArchiveAreQuarantined() async throws {
        try Quarantine.mark(URL(fileURLWithPath: p("t.zip")))
        let m = try await modelInside("t.zip")
        m.left.selection = ["/dir"]
        m.copySelection()
        await waitIdle(m)
        XCTAssertEqual(text("dest/dir/one"), "12345")
        XCTAssertNotNil(Quarantine.value(URL(fileURLWithPath: p("dest/dir/one"))))
    }

    func testCopyToTheSSHServer() async throws {
        let m = try await modelInside("t.zip")
        let remote = try await ssh()
        await m.right.setProvider(remote, home: p("dest"), initialPath: p("dest"))
        m.left.selection = ["/dir", "/g"]
        m.copySelection()
        await waitIdle(m)
        XCTAssertNil(m.errorMessage)
        XCTAssertEqual(text("dest/dir/sub/two"), "123")
        XCTAssertEqual(text("dest/g/a*b"), "star")
        XCTAssertEqual(text("dest/g/[x]"), "br")
    }

    func testMoveOutOfAndCopyIntoAnArchiveAreRefused() async throws {
        let m = try await modelInside("t.zip")
        m.left.selection = ["/a b.txt"]
        m.moveSelection()
        await waitIdle(m)
        XCTAssertTrue(m.errorMessage?.contains("read-only") == true, m.errorMessage ?? "no error")
        XCTAssertFalse(fm.fileExists(atPath: p("dest/a b.txt")))

        m.errorMessage = nil
        try "x".write(toFile: p("dest/new.txt"), atomically: true, encoding: .utf8)
        await m.right.reload()
        m.active = .right
        m.right.selection = [p("dest/new.txt")]
        m.copySelection()
        await waitIdle(m)
        XCTAssertTrue(m.errorMessage?.contains("read-only") == true, m.errorMessage ?? "no error")
    }

    func testRemoteArchiveIsDownloadedAndItsFilesQuarantined() async throws {
        let m = try await modelInside("t.zip", remote: true)
        let a = try XCTUnwrap(m.left.provider as? ArchiveProvider)
        XCTAssertTrue(a.quarantined, "an archive from a server is untrusted")
        XCTAssertNotEqual(a.archivePath, p("t.zip"), "browsed from a private copy")
        let item = try XCTUnwrap(m.left.items.first { $0.name == "a b.txt" })
        let local = try await m.localCopy(of: item, from: a)
        XCTAssertEqual(try String(contentsOf: local, encoding: .utf8), "hello")
        XCTAssertNotNil(Quarantine.value(local))

        let copy = a.archivePath
        await m.left.goUp()
        XCTAssertTrue(m.left.provider is SSHProvider)
        for _ in 0..<200 where fm.fileExists(atPath: copy) { try? await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertFalse(fm.fileExists(atPath: copy), "the private copy goes when the archive is left")
        await m.left.provider.close()
    }
}
