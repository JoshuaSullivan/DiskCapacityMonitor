import Darwin
import XCTest

@testable import DiskCapacityMonitor

final class DerivedDataCleanupTests: XCTestCase {
    private var root: URL!
    private var data: URL!
    private var repository: URL!
    private let fm = FileManager.default

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent("dcm-derived-data-\(UUID().uuidString)")
            .resolvingSymlinksInPath()
        data = root.appendingPathComponent("DerivedData")
        repository = root.appendingPathComponent("repo with spaces")
        try fm.createDirectory(at: data, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let root { try fm.removeItem(at: root) }
    }

    private var noGit: DerivedDataCleanup.Command {
        { _, _ in ShellResult(exitCode: 128, standardOutput: "", standardError: "fatal: not a git repository") }
    }

    @discardableResult
    private func entry(_ name: String, workspace: URL? = nil) throws -> URL {
        let url = data.appendingPathComponent(name)
        try fm.createDirectory(at: url.appendingPathComponent("Build/nested"), withIntermediateDirectories: true)
        try Data(repeating: 42, count: 8192).write(to: url.appendingPathComponent("Build/nested/product"))
        if let workspace {
            try PropertyListSerialization.data(
                fromPropertyList: ["WorkspacePath": workspace.path], format: .binary, options: 0
            ).write(to: url.appendingPathComponent("info.plist"))
        }
        return url
    }

    private func git(_ arguments: [String], in directory: URL? = nil) throws {
        let result = try GitCleanupService.execute(in: directory ?? repository, arguments: arguments)
        XCTAssertTrue(result.succeeded, result.standardError)
        guard result.succeeded else { throw DerivedDataError(result.standardError) }
    }

    private func makeRepository() throws {
        try fm.createDirectory(at: repository, withIntermediateDirectories: true)
        try git(["init", "--initial-branch=main"])
        try git([
            "-c", "user.name=Tests", "-c", "user.email=tests@example.invalid",
            "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null",
            "commit", "--allow-empty", "-m", "fixture",
        ])
    }

    func testMainLinkedDetachedAndMissingWorkspacePathsAreProtected() throws {
        try makeRepository()
        let linked = root.appendingPathComponent("linked worktree\nwith newline")
        let detached = root.appendingPathComponent("detached")
        try git(["worktree", "add", "-b", "feature/test", linked.path])
        try git(["worktree", "add", "--detach", detached.path])
        try entry("main", workspace: repository.appendingPathComponent("Missing.xcworkspace"))
        try entry("linked", workspace: linked.appendingPathComponent("Missing.xcodeproj"))
        try entry("detached", workspace: detached)
        try entry("stale", workspace: root.appendingPathComponent("removed/App.xcworkspace"))

        let snapshot = try DerivedDataCleanup().scan(at: data)

        XCTAssertEqual(snapshot.entries.filter { $0.classification == .protected }.count, 3)
        XCTAssertEqual(snapshot.entries.first { $0.id == "stale" }?.classification, .stale)
        XCTAssertTrue(snapshot.entries.first { $0.id == "detached" }?.reason.contains("Detached HEAD") == true)
    }

    func testRemovedWorktreeIsStaleAndPrefixCollisionIsNotProtected() throws {
        try makeRepository()
        let linked = root.appendingPathComponent("removed-worktree")
        try git(["worktree", "add", "-b", "feature/removed", linked.path])
        try entry("removed", workspace: linked)
        try git(["worktree", "remove", linked.path])
        try entry("main", workspace: repository)
        try entry("prefix", workspace: root.appendingPathComponent("repo with spaces-extra/App.xcodeproj"))

        let entries = try DerivedDataCleanup().scan(at: data).entries

        XCTAssertEqual(entries.first { $0.id == "removed" }?.classification, .stale)
        XCTAssertEqual(entries.first { $0.id == "prefix" }?.classification, .stale)
    }

    func testMultipleRepositoriesAndSymlinkAliasesAreProtected() throws {
        try makeRepository()
        let other = root.appendingPathComponent("other")
        try fm.createDirectory(at: other, withIntermediateDirectories: true)
        try git(["init", "--initial-branch=main"], in: other)
        let alias = root.appendingPathComponent("alias")
        try fm.createSymbolicLink(at: alias, withDestinationURL: repository)
        try entry("alias", workspace: alias.appendingPathComponent("Absent.xcworkspace"))
        try entry("other", workspace: other)

        let entries = try DerivedDataCleanup().scan(at: data).entries

        XCTAssertTrue(
            entries.allSatisfy { $0.classification == .protected },
            entries.map { "\($0.id): \($0.reason)" }.joined(separator: "\n")
        )
    }

    func testUnknownMetadataCachesNonGitAndOfflineSourcesAreAmbiguous() throws {
        try entry("companion-hash")
        try entry("ModuleCache.noindex")
        let corrupt = try entry("corrupt")
        try Data("not a plist".utf8).write(to: corrupt.appendingPathComponent("info.plist"))
        let relative = try entry("relative")
        try PropertyListSerialization.data(
            fromPropertyList: ["WorkspacePath": "relative/path"], format: .xml, options: 0
        ).write(to: relative.appendingPathComponent("info.plist"))
        try entry("non-git", workspace: root)
        try entry("offline", workspace: URL(fileURLWithPath: "/Volumes/dcm-offline-\(UUID())/App.xcodeproj"))
        let denied = root.appendingPathComponent("denied")
        try fm.createDirectory(at: denied, withIntermediateDirectories: true)
        try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: denied.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: denied.path) }
        try entry("inaccessible", workspace: denied.appendingPathComponent("App.xcodeproj"))

        let entries = try DerivedDataCleanup(command: noGit).scan(at: data).entries

        XCTAssertEqual(entries.count, 7)
        XCTAssertTrue(entries.allSatisfy { $0.classification == .ambiguous })
    }

    func testGitFailureCannotEstablishStaleness() throws {
        try entry("unknown", workspace: root.appendingPathComponent("missing/App.xcodeproj"))
        let service = DerivedDataCleanup { _, _ in
            ShellResult(exitCode: 1, standardOutput: "", standardError: "permission denied")
        }

        XCTAssertEqual(try service.scan(at: data).entries.first?.classification, .ambiguous)
    }

    func testWorktreeListingFailureStillProtectsIndependentlyVerifiedCheckouts() throws {
        try makeRepository()
        let linked = root.appendingPathComponent("linked")
        try git(["worktree", "add", "-b", "feature/linked", linked.path])
        try entry("main", workspace: repository.appendingPathComponent("Missing.xcodeproj"))
        try entry("linked", workspace: linked.appendingPathComponent("Missing.xcodeproj"))
        let service = DerivedDataCleanup { directory, arguments in
            if arguments.starts(with: ["worktree", "list"]) {
                return ShellResult(exitCode: 1, standardOutput: "", standardError: "injected listing failure")
            }
            return try GitCleanupService.execute(in: directory, arguments: arguments)
        }

        XCTAssertTrue(try service.scan(at: data).entries.allSatisfy { $0.classification == .protected })
    }

    func testBrokenGitRegistrationIsNotProofOfStaleness() throws {
        try fm.createDirectory(at: repository, withIntermediateDirectories: true)
        try Data("gitdir: /missing/git/admin/path".utf8).write(to: repository.appendingPathComponent(".git"))
        try entry("broken", workspace: repository.appendingPathComponent("Missing.xcodeproj"))

        XCTAssertEqual(try DerivedDataCleanup().scan(at: data).entries.first?.classification, .ambiguous)
    }

    func testWorktreeCreatedAfterReviewIsProtectedBeforeRemoval() async throws {
        try makeRepository()
        let linked = root.appendingPathComponent("new-worktree")
        try entry("main", workspace: repository)
        let folder = try entry("new", workspace: linked.appendingPathComponent("Missing.xcodeproj"))
        let service = DerivedDataCleanup()
        let snapshot = try service.scan(at: data)
        XCTAssertEqual(snapshot.entries.first { $0.id == "new" }?.classification, .stale)
        try git(["worktree", "add", "-b", "feature/new", linked.path])

        let report = await service.clean(snapshot, selection: ["new"], mode: .smart)

        XCTAssertEqual(report.count(.skipped), 1)
        XCTAssertTrue(fm.fileExists(atPath: folder.path))
    }

    func testTotalDeletesOnlySelectionIncludingHiddenAndLooseItems() async throws {
        let keep = try entry("keep")
        let remove = try entry("remove", workspace: root.appendingPathComponent("missing"))
        let cache = try entry("ModuleCache.noindex")
        let hidden = data.appendingPathComponent(".hidden")
        try Data("hidden".utf8).write(to: hidden)
        let service = DerivedDataCleanup(command: noGit)
        let snapshot = try service.scan(at: data)
        let newEntry = try entry("created-after-scan")
        var updates: [DerivedDataProgress] = []

        let result = await service.clean(
            snapshot, selection: ["remove", "ModuleCache.noindex", ".hidden", "../outside"], mode: .total,
            progress: { updates.append($0) }
        )

        XCTAssertEqual(result.count(.deleted), 3)
        XCTAssertEqual(result.notStarted, 0)
        XCTAssertGreaterThan(result.estimatedBytesRemoved, 0)
        XCTAssertTrue(fm.fileExists(atPath: keep.path))
        XCTAssertTrue(fm.fileExists(atPath: newEntry.path))
        XCTAssertTrue(fm.fileExists(atPath: data.path))
        for url in [remove, cache, hidden] { XCTAssertFalse(fm.fileExists(atPath: url.path)) }
        XCTAssertEqual(updates.filter { $0.currentItem != nil }.count, 3)
        XCTAssertEqual(updates.filter { $0.currentItem == nil }.map(\.processed), [0, 1, 2, 3])
        XCTAssertTrue(updates.allSatisfy { $0.total == 3 })
    }

    func testSmartNeverDeletesProtectedEvenIfSelectionIsForged() async throws {
        try makeRepository()
        let folder = try entry("active", workspace: repository)
        let service = DerivedDataCleanup()
        let snapshot = try service.scan(at: data)

        let result = await service.clean(snapshot, selection: ["active"], mode: .smart)

        XCTAssertEqual(result.count(.skipped), 1)
        XCTAssertTrue(fm.fileExists(atPath: folder.path))
        let total = await service.clean(snapshot, selection: ["active"], mode: .total)
        XCTAssertEqual(total.count(.deleted), 1)
        XCTAssertTrue(fm.fileExists(atPath: repository.path))
    }

    func testNewCheckoutAndChangedMetadataRequireFreshReview() async throws {
        let workspace = repository.appendingPathComponent("Missing.xcodeproj")
        let folder = try entry("new-checkout", workspace: workspace)
        let changed = try entry("changed", workspace: root.appendingPathComponent("missing"))
        let service = DerivedDataCleanup()
        let snapshot = try service.scan(at: data)
        XCTAssertTrue(snapshot.entries.allSatisfy { $0.classification == .stale })
        try makeRepository()
        try PropertyListSerialization.data(
            fromPropertyList: ["WorkspacePath": root.appendingPathComponent("different").path],
            format: .xml, options: 0
        ).write(to: changed.appendingPathComponent("info.plist"))

        let result = await service.clean(snapshot, selection: ["new-checkout", "changed"], mode: .smart)

        XCTAssertEqual(result.count(.skipped), 2)
        XCTAssertTrue(fm.fileExists(atPath: folder.path))
        XCTAssertTrue(fm.fileExists(atPath: changed.path))
    }

    func testReplacedRootAndReplacedEntryAreSkipped() async throws {
        let item = try entry("item")
        let service = DerivedDataCleanup(command: noGit)
        let snapshot = try service.scan(at: data)
        try fm.moveItem(at: item, to: root.appendingPathComponent("old-item"))
        try entry("item")

        let replaced = await service.clean(snapshot, selection: ["item"], mode: .total)
        XCTAssertEqual(replaced.count(.skipped), 1)
        try fm.moveItem(at: data, to: root.appendingPathComponent("old-root"))
        try fm.createDirectory(at: data, withIntermediateDirectories: true)
        let sentinel = try entry("item")

        let replacedRoot = await service.clean(snapshot, selection: ["item"], mode: .total)
        XCTAssertEqual(replacedRoot.count(.skipped), 1)
        XCTAssertTrue(fm.fileExists(atPath: sentinel.path))
    }

    func testTopLevelAndNestedSymlinksNeverDeleteTheirTargets() async throws {
        let outside = root.appendingPathComponent("outside")
        try fm.createDirectory(at: outside, withIntermediateDirectories: true)
        let sentinel = outside.appendingPathComponent("source")
        try Data("keep".utf8).write(to: sentinel)
        let nested = try entry("nested")
        try fm.createSymbolicLink(at: nested.appendingPathComponent("link"), withDestinationURL: outside)
        let link = data.appendingPathComponent("link")
        try fm.createSymbolicLink(at: link, withDestinationURL: outside)
        let service = DerivedDataCleanup(command: noGit)
        let snapshot = try service.scan(at: data)
        XCTAssertEqual(snapshot.entries.first { $0.id == "link" }?.sizeBytes, 0)

        let result = await service.clean(snapshot, selection: ["nested", "link"], mode: .total)

        XCTAssertEqual(result.count(.deleted), 2)
        XCTAssertEqual(try String(contentsOf: sentinel, encoding: .utf8), "keep")
        XCTAssertNil(try DerivedDataFileSystem.identity(at: link))
    }

    func testChangedRootSymlinkIsSkipped() async throws {
        try entry("item")
        let alias = root.appendingPathComponent("data-alias")
        try fm.createSymbolicLink(at: alias, withDestinationURL: data)
        let service = DerivedDataCleanup(command: noGit)
        let snapshot = try service.scan(at: alias)
        try fm.removeItem(at: alias)
        let elsewhere = root.appendingPathComponent("elsewhere")
        try fm.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: alias, withDestinationURL: elsewhere)

        let result = await service.clean(snapshot, selection: ["item"], mode: .total)

        XCTAssertEqual(result.count(.skipped), 1)
        XCTAssertTrue(fm.fileExists(atPath: data.appendingPathComponent("item").path))
    }

    func testFailureContinuesAndDoesNotCountFailedBytes() async throws {
        try entry("a-fail")
        try entry("b-success")
        let service = DerivedDataCleanup(command: noGit) { parent, name, identity in
            if name == "a-fail" { throw DerivedDataError("Injected removal failure") }
            try DerivedDataFileSystem.remove(parent: parent, name: name, expected: identity)
        }
        let snapshot = try service.scan(at: data)

        let result = await service.clean(snapshot, selection: ["a-fail", "b-success"], mode: .total)

        XCTAssertEqual(result.count(.failed), 1)
        XCTAssertEqual(result.count(.deleted), 1)
        XCTAssertEqual(result.estimatedBytesRemoved, snapshot.entries.first { $0.id == "b-success" }?.sizeBytes)
        XCTAssertTrue(fm.fileExists(atPath: data.appendingPathComponent("a-fail").path))
    }

    func testStopFinishesCurrentItemAndLeavesProgressPartial() async throws {
        try entry("a")
        try entry("b")
        var stop = false
        var updates: [DerivedDataProgress] = []
        let service = DerivedDataCleanup(command: noGit) { parent, name, identity in
            stop = true
            try DerivedDataFileSystem.remove(parent: parent, name: name, expected: identity)
        }
        let snapshot = try service.scan(at: data)

        let result = await service.clean(
            snapshot, selection: ["a", "b"], mode: .total,
            shouldStop: { stop }, progress: { updates.append($0) }
        )

        XCTAssertEqual(result.count(.deleted), 1)
        XCTAssertEqual(result.notStarted, 1)
        XCTAssertEqual(updates.last?.processed, 1)
        XCTAssertEqual(updates.last?.total, 2)
        XCTAssertTrue(fm.fileExists(atPath: data.appendingPathComponent("b").path))
    }

    func testMissingAndEmptySelectionAreNotSuccesses() async throws {
        let item = try entry("missing")
        let service = DerivedDataCleanup(command: noGit)
        let snapshot = try service.scan(at: data)
        try fm.removeItem(at: item)

        let missing = await service.clean(snapshot, selection: ["missing"], mode: .total)
        let empty = await service.clean(snapshot, selection: [], mode: .total)

        XCTAssertEqual(missing.count(.skipped), 1)
        XCTAssertEqual(missing.estimatedBytesRemoved, 0)
        XCTAssertTrue(empty.outcomes.isEmpty)
    }

    func testUnsafeRootsAndSourceCheckoutRootsAreRejected() throws {
        let service = DerivedDataCleanup(command: noGit)
        for url in [
            URL(fileURLWithPath: "/"), URL(fileURLWithPath: "/Volumes"),
            FileManager.default.homeDirectoryForCurrentUser,
            URL(fileURLWithPath: "/Volumes/ExternalData"),
        ] {
            XCTAssertThrowsError(try service.scan(at: url), url.path)
        }
        try makeRepository()
        XCTAssertThrowsError(try DerivedDataCleanup().scan(at: repository))
        let alias = root.appendingPathComponent("unsafe-alias")
        try fm.createSymbolicLink(at: alias, withDestinationURL: fm.homeDirectoryForCurrentUser)
        XCTAssertThrowsError(try service.scan(at: alias))
    }

    func testFilesystemDeviceMismatchRefusesDeletion() throws {
        try entry("item")
        let descriptor = try DerivedDataFileSystem.openDirectory(data)
        defer { close(descriptor) }
        let identity = try XCTUnwrap(DerivedDataFileSystem.identity(at: data.appendingPathComponent("item")))

        XCTAssertThrowsError(
            try DerivedDataFileSystem.measure(
                parent: descriptor, name: "item", device: identity.device &+ 1
            ))
        XCTAssertTrue(fm.fileExists(atPath: data.appendingPathComponent("item").path))
    }
}
