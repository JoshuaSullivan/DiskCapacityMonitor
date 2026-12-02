import CryptoKit
import XCTest
@testable import DiskCapacityMonitor

final class GitCleanupServiceTests: XCTestCase {
    private var root: URL!
    private var repository: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("dcm-git-\(UUID().uuidString)")
        repository = root.appendingPathComponent("repo with spaces")
        try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: true)
        try git(["init", "--initial-branch=main"])
        try git(["config", "user.name", "DCM Tests"])
        try git(["config", "user.email", "dcm-tests@example.invalid"])
        try git(["config", "commit.gpgsign", "false"])
        try git(["config", "core.hooksPath", "/dev/null"])
        try Data("base".utf8).write(to: repository.appendingPathComponent("file"))
        try git(["add", "file"])
        try git(["commit", "-m", "base"])
        let remote = root.appendingPathComponent("origin.git")
        try git(["init", "--bare", "--initial-branch=main", remote.path])
        try git(["remote", "add", "origin", remote.path])
        try git(["push", "--set-upstream", "origin", "main"])
        try git(["symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/main"])
    }

    override func tearDownWithError() throws {
        if let root { try FileManager.default.removeItem(at: root) }
    }

    func testOnlyFullyMergedInactiveFeatureBranchesAreRemovedAndWorktreesAreDeduplicated() throws {
        try git(["branch", "feature/merged"])
        try git(["branch", "--set-upstream-to=origin/main", "feature/merged"])
        try git(["branch", "release/keep"])
        try git(["branch", "backup/keep"])
        try git(["switch", "-c", "feature/unmerged"])
        try commit("unmerged")
        try git(["switch", "main"])
        let worktree = root.appendingPathComponent("linked worktree")
        try git(["worktree", "add", "-b", "feature/checked-out", worktree.path, "main"])

        let service = withoutLFS()
        let plans = try service.inspect([repository, worktree])
        XCTAssertEqual(plans.count, 1)
        XCTAssertEqual(plans[0].branches.map(\.name), ["feature/merged"])
        let before = try git(["show-ref"]).standardOutput
        let result = service.clean(plans, removeMergedBranches: true, runMaintenance: false)

        XCTAssertTrue(result.errors.isEmpty, result.errors.joined(separator: "\n"))
        XCTAssertFalse(try branchExists("feature/merged"))
        XCTAssertFalse(try GitCleanupService.execute(
            in: repository, arguments: ["config", "--get", "branch.feature/merged.remote"]
        ).succeeded)
        for branch in ["main", "release/keep", "backup/keep", "feature/unmerged", "feature/checked-out"] {
            XCTAssertTrue(try branchExists(branch))
        }
        XCTAssertTrue(before.contains("refs/remotes/origin/main"))
        XCTAssertTrue(try git(["show-ref"]).standardOutput.contains("refs/remotes/origin/main"))
        XCTAssertEqual(try String(contentsOf: worktree.appendingPathComponent("file"), encoding: .utf8), "base")
    }

    func testBranchThatAdvancesAfterPreviewIsKept() throws {
        try git(["branch", "feature/merged"])
        let service = withoutLFS()
        let plans = try service.inspect([repository])
        try git(["switch", "feature/merged"])
        try commit("new work")
        let advanced = try git(["rev-parse", "HEAD"]).standardOutput
        try git(["switch", "main"])

        let result = service.clean(plans, removeMergedBranches: true, runMaintenance: false)
        XCTAssertTrue(result.errors.isEmpty)
        XCTAssertEqual(try git(["rev-parse", "feature/merged"]).standardOutput, advanced)
        XCTAssertTrue(result.summary.contains("tip changed"))
    }

    func testBranchCheckedOutAfterPreviewIsKept() throws {
        try git(["branch", "feature/merged"])
        let service = withoutLFS()
        let plans = try service.inspect([repository])
        try git(["worktree", "add", root.appendingPathComponent("new worktree").path, "feature/merged"])

        let result = service.clean(plans, removeMergedBranches: true, runMaintenance: false)
        XCTAssertTrue(result.errors.isEmpty)
        XCTAssertTrue(try branchExists("feature/merged"))
        XCTAssertTrue(result.summary.contains("checked out"))
    }

    func testAtomicOldValueCheckPreservesBranchAdvancedDuringDeletion() throws {
        try git(["branch", "feature/merged"])
        try git(["switch", "-c", "feature/new-work"])
        try commit("new work")
        let advanced = try git(["rev-parse", "HEAD"]).standardOutput.trimmingCharacters(in: .whitespacesAndNewlines)
        try git(["switch", "main"])
        let service = GitCleanupService { directory, arguments in
            if arguments.starts(with: ["lfs", "env"]) { return self.noLFS }
            if arguments.starts(with: ["update-ref", "-d"]) {
                _ = try GitCleanupService.execute(in: directory, arguments: [
                    "update-ref", "refs/heads/feature/merged", advanced,
                ])
            }
            return try GitCleanupService.execute(in: directory, arguments: arguments)
        }
        let plans = try service.inspect([repository])
        let result = service.clean(plans, removeMergedBranches: true, runMaintenance: false)

        XCTAssertFalse(result.errors.isEmpty)
        XCTAssertEqual(try git(["rev-parse", "feature/merged"]).standardOutput.trimmingCharacters(in: .whitespacesAndNewlines), advanced)
    }

    func testSquashMergedBranchesAreNotAssumedSafeToDelete() throws {
        try git(["switch", "-c", "feature/squashed"])
        try commit("squashed work")
        try git(["switch", "main"])
        try git(["merge", "--squash", "feature/squashed"])
        try git(["commit", "-m", "squash"])
        try git(["push", "origin", "main"])

        let service = withoutLFS()
        let plans = try service.inspect([repository])
        XCTAssertFalse(plans[0].branches.contains { $0.name == "feature/squashed" })
        let result = service.clean(plans, removeMergedBranches: true, runMaintenance: false)
        XCTAssertTrue(result.errors.isEmpty)
        XCTAssertTrue(try branchExists("feature/squashed"))
    }

    func testLFSUsesRemoteVerificationForUnreachableObjectsAndLeavesUnverifiedObjects() throws {
        let cache = repository.appendingPathComponent(".git/lfs/objects")
        let verified = cache.appendingPathComponent("aa/bb/\(String(repeating: "a", count: 64))")
        let unverified = cache.appendingPathComponent("cc/dd/\(String(repeating: "c", count: 64))")
        for file in [verified, unverified] {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(repeating: 42, count: 65_536).write(to: file)
        }
        var pruneCalls = 0
        let service = GitCleanupService { directory, arguments in
            if arguments == ["lfs", "env"] {
                return ShellResult(exitCode: 0, standardOutput: "Endpoint=https://example.invalid/lfs\nLocalMediaDir=\(cache.path)\n", standardError: "")
            }
            if arguments.contains("prune") {
                XCTAssertTrue(arguments.contains("lfs.fetchexclude="))
                XCTAssertTrue(arguments.contains("lfs.pruneremotetocheck=origin"))
                XCTAssertTrue(arguments.contains("--verify-remote"))
                XCTAssertTrue(arguments.contains("--verify-unreachable"))
                XCTAssertTrue(arguments.contains("--when-unverified=continue"))
                XCTAssertFalse(arguments.contains("--force"))
                XCTAssertFalse(arguments.contains("--recent"))
                pruneCalls += 1
                if !arguments.contains("--dry-run") { try FileManager.default.removeItem(at: verified) }
                return ShellResult(exitCode: 0, standardOutput: "1 verified, 1 not on remote", standardError: "")
            }
            return try GitCleanupService.execute(in: directory, arguments: arguments)
        }
        let plans = try service.inspect([repository])
        XCTAssertTrue(FileManager.default.fileExists(atPath: verified.path))
        let result = service.clean(plans, removeMergedBranches: false, runMaintenance: false)

        XCTAssertTrue(result.errors.isEmpty)
        XCTAssertEqual(pruneCalls, 2)
        XCTAssertGreaterThan(result.bytesReclaimed, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: verified.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: unverified.path))
        XCTAssertEqual(try String(contentsOf: repository.appendingPathComponent("file"), encoding: .utf8), "base")
    }

    func testCustomLFSStorageAndFailedVerificationAreNeverPruned() throws {
        let common = repository.appendingPathComponent(".git")
        for custom in [true, false] {
            var actualPruneCalls = 0
            let cache = custom ? root.appendingPathComponent("shared-lfs") : common.appendingPathComponent("lfs/objects")
            let service = GitCleanupService { directory, arguments in
                if arguments == ["lfs", "env"] {
                    return ShellResult(exitCode: 0, standardOutput: "Endpoint=https://example.invalid/lfs\nLocalMediaDir=\(cache.path)\n", standardError: "")
                }
                if arguments.contains("prune") {
                    if !arguments.contains("--dry-run") { actualPruneCalls += 1 }
                    return ShellResult(exitCode: 1, standardOutput: "", standardError: "Remote verification failed.")
                }
                return try GitCleanupService.execute(in: directory, arguments: arguments)
            }
            let plans = try service.inspect([repository])
            XCTAssertNil(plans[0].lfsDirectory)
            _ = service.clean(plans, removeMergedBranches: false, runMaintenance: false)
            XCTAssertEqual(actualPruneCalls, 0)
        }
    }

    func testMaintenanceRemovesDuplicateLooseObjectsWithoutExpiringHistory() throws {
        try git(["repack", "-a"])
        let before = try git(["count-objects", "-v"]).standardOutput
        XCTAssertFalse(before.contains("prune-packable: 0\n"))
        let service = withoutLFS()
        let plans = try service.inspect([repository])
        let result = service.clean(plans, removeMergedBranches: false, runMaintenance: true)

        XCTAssertTrue(result.errors.isEmpty, result.errors.joined(separator: "\n"))
        XCTAssertTrue(try git(["count-objects", "-v"]).standardOutput.contains("prune-packable: 0\n"))
        XCTAssertEqual(try String(contentsOf: repository.appendingPathComponent("file"), encoding: .utf8), "base")
    }

    func testRealLFSPruneKeepsCurrentAndUnuploadedObjects() throws {
        let version = try GitCleanupService.execute(in: repository, arguments: ["lfs", "version"])
        try XCTSkipUnless(version.succeeded, "Git LFS is needed for the local-remote integration test.")
        try git(["config", "filter.lfs.clean", "git-lfs clean -- %f"])
        try git(["config", "filter.lfs.smudge", "git-lfs smudge -- %f"])
        try git(["config", "filter.lfs.process", "git-lfs filter-process"])
        try git(["config", "filter.lfs.required", "true"])
        try git(["lfs", "track", "*.bin"])
        let payload = repository.appendingPathComponent("payload.bin")
        try Data(repeating: 31, count: 65_536).write(to: payload)
        try git(["add", ".gitattributes", "payload.bin"])
        try git(["commit", "-m", "old LFS payload"])
        let oldOID = SHA256.hash(data: try Data(contentsOf: payload)).map { String(format: "%02x", $0) }.joined()
        try Data(repeating: 47, count: 65_536).write(to: payload)
        try git(["add", "payload.bin"])
        try git(["commit", "-m", "current LFS payload"])
        try git(["lfs", "push", "--all", "origin"])
        try git(["push", "origin", "main"])
        let server = try LFSTestServer(objects: root.appendingPathComponent("origin.git/lfs/objects"))
        defer { server.stop() }
        try git(["config", "lfs.url", server.endpoint])
        try git(["config", "lfs.fetchexclude", "*.bin"])

        let cache = repository.appendingPathComponent(".git/lfs/objects")
        let currentOID = SHA256.hash(data: try Data(contentsOf: payload)).map { String(format: "%02x", $0) }.joined()
        let unuploadedData = Data(repeating: 59, count: 65_536)
        let unuploadedOID = SHA256.hash(data: unuploadedData).map { String(format: "%02x", $0) }.joined()
        let unuploaded = cache.appendingPathComponent("\(unuploadedOID.prefix(2))/\(unuploadedOID.dropFirst(2).prefix(2))/\(unuploadedOID)")
        try FileManager.default.createDirectory(at: unuploaded.deletingLastPathComponent(), withIntermediateDirectories: true)
        try unuploadedData.write(to: unuploaded)
        let service = GitCleanupService()
        let plans = try service.inspect([repository])
        XCTAssertNotNil(plans[0].lfsDirectory, plans[0].lfsPreview)
        let result = service.clean(plans, removeMergedBranches: false, runMaintenance: false)

        XCTAssertTrue(result.errors.isEmpty, result.errors.joined(separator: "\n"))
        for oid in [currentOID, unuploadedOID] {
            let path = cache.appendingPathComponent("\(oid.prefix(2))/\(oid.dropFirst(2).prefix(2))/\(oid)").path
            XCTAssertTrue(FileManager.default.fileExists(atPath: path), oid)
        }
        let oldPath = cache.appendingPathComponent("\(oldOID.prefix(2))/\(oldOID.dropFirst(2).prefix(2))/\(oldOID)").path
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldPath))
        XCTAssertEqual(try Data(contentsOf: payload), Data(repeating: 47, count: 65_536))
        XCTAssertEqual(try git(["config", "--get", "lfs.fetchexclude"]).standardOutput, "*.bin\n")
    }

    func testLocalFileLFSVerificationIsSkipped() throws {
        let cache = repository.appendingPathComponent(".git/lfs/objects")
        var pruneCalls = 0
        let service = GitCleanupService { directory, arguments in
            if arguments == ["lfs", "env"] {
                return ShellResult(
                    exitCode: 0,
                    standardOutput: "Endpoint=file:///local/remote.git\nLocalMediaDir=\(cache.path)\n",
                    standardError: ""
                )
            }
            if arguments.contains("prune") { pruneCalls += 1 }
            return try GitCleanupService.execute(in: directory, arguments: arguments)
        }
        let plans = try service.inspect([repository])
        XCTAssertNil(plans[0].lfsDirectory)
        _ = service.clean(plans, removeMergedBranches: false, runMaintenance: false)
        XCTAssertEqual(pruneCalls, 0)
    }

    func testSharedGitObjectStoreIsNotGarbageCollected() throws {
        let objects = repository.appendingPathComponent(".git/objects")
        let shared = root.appendingPathComponent("shared-objects")
        try FileManager.default.moveItem(at: objects, to: shared)
        try FileManager.default.createSymbolicLink(at: objects, withDestinationURL: shared)
        let service = withoutLFS()
        let plans = try service.inspect([repository])
        let result = service.clean(plans, removeMergedBranches: false, runMaintenance: true)
        XCTAssertTrue(result.errors.isEmpty)
        XCTAssertTrue(result.summary.contains("object store is symlinked"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: shared.path))
    }

    func testMissingOriginHeadIsResolvedWithoutChangingRemoteRefs() throws {
        try git(["symbolic-ref", "--delete", "refs/remotes/origin/HEAD"])
        try git(["branch", "feature/merged"])
        let plans = try withoutLFS().inspect([repository])
        XCTAssertEqual(plans[0].branches.map(\.name), ["feature/merged"])
        XCTAssertFalse(try GitCleanupService.execute(
            in: repository, arguments: ["symbolic-ref", "--quiet", "refs/remotes/origin/HEAD"]
        ).succeeded)
    }

    private var noLFS: ShellResult {
        ShellResult(exitCode: 1, standardOutput: "", standardError: "Git LFS unavailable.")
    }

    private final class LFSTestServer {
        let endpoint: String
        private let process: Process

        init(objects: URL) throws {
            let script = """
            import http.server, json, pathlib, sys
            root = pathlib.Path(sys.argv[1])
            class Handler(http.server.BaseHTTPRequestHandler):
                def log_message(self, *args): pass
                def do_POST(self):
                    request = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
                    objects = []
                    for item in request['objects']:
                        oid = item['oid']
                        path = root / oid[:2] / oid[2:4] / oid
                        value = {'oid': oid, 'size': item['size']}
                        if path.is_file():
                            value['actions'] = {'download': {'href': 'http://127.0.0.1:%s/objects/%s' % (self.server.server_port, oid)}}
                        else:
                            value['error'] = {'code': 404, 'message': 'Object not uploaded'}
                        objects.append(value)
                    data = json.dumps({'transfer': 'basic', 'objects': objects}).encode()
                    self.send_response(200)
                    self.send_header('Content-Type', 'application/vnd.git-lfs+json')
                    self.send_header('Content-Length', str(len(data)))
                    self.end_headers()
                    self.wfile.write(data)
            server = http.server.HTTPServer(('127.0.0.1', 0), Handler)
            print(server.server_port, flush=True)
            server.serve_forever()
            """
            let output = Pipe()
            process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            process.arguments = ["-u", "-c", script, objects.path]
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            try process.run()
            var port = Data()
            while let byte = try output.fileHandleForReading.read(upToCount: 1), !byte.isEmpty, byte != Data([10]) {
                port.append(byte)
            }
            guard let value = String(data: port, encoding: .utf8), UInt16(value) != nil else {
                if process.isRunning { process.terminate() }
                process.waitUntilExit()
                throw NSError(domain: "GitCleanupTests", code: 1, userInfo: [
                    NSLocalizedDescriptionKey: "Couldn't start the loopback LFS test endpoint.",
                ])
            }
            endpoint = "http://127.0.0.1:\(value)/lfs"
        }

        func stop() {
            if process.isRunning { process.terminate() }
            process.waitUntilExit()
        }
    }

    private func withoutLFS() -> GitCleanupService {
        GitCleanupService { directory, arguments in
            if arguments == ["lfs", "env"] { return self.noLFS }
            return try GitCleanupService.execute(in: directory, arguments: arguments)
        }
    }

    @discardableResult
    private func git(_ arguments: [String]) throws -> ShellResult {
        let result = try GitCleanupService.execute(
            in: repository, arguments: ["-c", "core.hooksPath=/dev/null"] + arguments
        )
        guard result.succeeded else {
            throw NSError(domain: "GitCleanupTests", code: Int(result.exitCode), userInfo: [
                NSLocalizedDescriptionKey: result.standardError,
            ])
        }
        return result
    }

    private func commit(_ value: String) throws {
        try Data(value.utf8).write(to: repository.appendingPathComponent("file"))
        try git(["add", "file"])
        try git(["commit", "-m", value])
    }

    private func branchExists(_ name: String) throws -> Bool {
        try GitCleanupService.execute(
            in: repository, arguments: ["show-ref", "--verify", "--quiet", "refs/heads/\(name)"]
        ).succeeded
    }
}
